import ClipRelayIPC
import XCTest
@testable import ClipRelay

final class CLICommandServerTests: XCTestCase {
    private var socketPath: String!
    private var server: CLICommandServer!
    private var phones: [PhoneStatus] = []
    private var sentText: String?
    private var sendHandler: (([URL], @escaping (FileSendOutcome) -> Void) -> Void)?

    override func setUp() {
        super.setUp()
        // Short path: sun_path is limited to 104 bytes.
        socketPath = "/tmp/crt-\(UUID().uuidString.prefix(8)).sock"
        server = CLICommandServer(hooks: .init(
            statuses: { [unowned self] in phones },
            sendFiles: { [unowned self] urls, completion in sendHandler?(urls, completion) },
            sendText: { [unowned self] text in sentText = text }
        ), socketPath: socketPath)
        server.start()
    }

    override func tearDown() {
        server.stop()
        super.tearDown()
    }

    /// Runs a request on a background thread (the server hops to main) and collects all replies.
    private func request(_ req: [String: Any], timeout: TimeInterval = 5) throws -> [[String: Any]] {
        let done = expectation(description: "reply")
        var replies: [[String: Any]] = []
        var failure: Error?
        DispatchQueue.global().async { [socketPath] in
            do {
                let conn = try LineConnection.connect(path: socketPath!)
                defer { conn.close() }
                conn.send(req)
                while let msg = try conn.readMessage() {
                    replies.append(msg)
                    if msg["type"] as? String == "result" { break }
                }
            } catch { failure = error }
            done.fulfill()
        }
        wait(for: [done], timeout: timeout)
        if let failure { throw failure }
        return replies
    }

    func testStatusReportsPhones() throws {
        phones = [PhoneStatus(name: "Pixel", connected: true, supportsFiles: true)]
        let result = try XCTUnwrap(request(["cmd": "status"]).last)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["connected"] as? Bool, true)
        XCTAssertEqual((result["phones"] as? [[String: Any]])?.first?["name"] as? String, "Pixel")
    }

    func testSendNotConnected() throws {
        phones = [PhoneStatus(name: "Pixel", connected: false, supportsFiles: false)]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("crt-\(UUID().uuidString).txt")
        try Data("hi".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try XCTUnwrap(request(["cmd": "send", "paths": [file.path], "connectTimeout": 0]).last)
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["error"] as? String, "not_connected")
    }

    func testSendMissingFile() throws {
        let result = try XCTUnwrap(request(["cmd": "send", "paths": ["/nonexistent/x"]]).last)
        XCTAssertEqual(result["error"] as? String, "not_found")
    }

    func testSendWaitsForDeliveryIncludingEarlyResults() throws {
        phones = [PhoneStatus(name: "Pixel", connected: true, supportsFiles: true)]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("crt-\(UUID().uuidString).txt")
        try Data("hi".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        sendHandler = { [unowned self] urls, completion in
            XCTAssertEqual(urls.map(\.path), [file.path])
            // "a" finishes before the request learns about it; "b" finishes later.
            server.fileFinished(transferId: "a", name: "x.txt", outbound: true, error: nil, peer: "Pixel")
            completion(.queued([
                QueuedFileTransfer(id: "a", name: "x.txt", size: 2, peer: "Pixel"),
                QueuedFileTransfer(id: "b", name: "x.txt", size: 2, peer: "Pixel2"),
            ]))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [unowned self] in
                server.fileProgress(transferId: "b", bytes: 1, total: 2)
                server.fileFinished(transferId: "b", name: "x.txt", outbound: true, error: "boom", peer: "Pixel2")
            }
        }
        let replies = try request(["cmd": "send", "paths": [file.path]])
        XCTAssertEqual(replies.map { $0["type"] as? String }, ["queued", "done", "progress", "done", "result"])
        let result = try XCTUnwrap(replies.last)
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["sent"] as? Int, 1)
        XCTAssertEqual(result["failed"] as? Int, 1)
    }

    func testTextGoesToClipboardHook() throws {
        phones = [PhoneStatus(name: "Pixel", connected: true, supportsFiles: false)]
        let result = try XCTUnwrap(request(["cmd": "text", "text": "hello"]).last)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(sentText, "hello")
    }

    func testSocketIsUserOnly() throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
}
