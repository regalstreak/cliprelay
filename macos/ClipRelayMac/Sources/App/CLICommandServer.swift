// Serves requests from the `cliprelay` command-line tool (used by people and AI agents)
// over the local socket defined in ClipRelayIPC.
//
// Requests (one JSON object per line):
//   {"cmd":"status"}
//   {"cmd":"send","paths":["/abs/file", ...],"wait":true,"connectTimeout":20}
//   {"cmd":"text","text":"...","connectTimeout":20}
// Responses for "send" stream as: queued → progress* → done (one per transfer) → result.
// Every request ends with exactly one {"type":"result","ok":Bool,...} line.

import ClipRelayIPC
import Foundation
import os

final class CLICommandServer {
    struct Hooks {
        var statuses: () -> [PhoneStatus]
        var sendFiles: ([URL], @escaping (FileSendOutcome) -> Void) -> Void
        var sendText: (String) -> Void
    }

    private let logger = Logger(subsystem: "org.cliprelay", category: "CLI")
    private let hooks: Hooks
    private var listener: LocalSocketListener?

    // Main-thread state
    private var waiters: [String: SendWaiter] = [:]
    /// Results that arrived before their waiter registered (fast or immediate failures).
    private var recentResults: [String: [String: Any]] = [:]
    private var recentOrder: [String] = []

    private let socketPath: String

    init(hooks: Hooks, socketPath: String = CLIProtocol.socketPath) {
        self.hooks = hooks
        self.socketPath = socketPath
    }

    func start() {
        do {
            let listener = try LocalSocketListener(path: socketPath)
            self.listener = listener
            let thread = Thread { [weak self] in
                while let conn = listener.accept() {
                    let worker = Thread { self?.serve(conn) }
                    worker.name = "cli-client"
                    worker.start()
                }
            }
            thread.name = "cli-listener"
            thread.start()
            logger.notice("CLI socket listening at \(listener.path, privacy: .public)")
        } catch {
            logger.error("CLI socket failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        listener?.close()
        listener = nil
    }

    // MARK: Transfer events (main thread, from AppDelegate)

    func fileProgress(transferId: String, bytes: Int64, total: Int64) {
        waiters[transferId]?.progress(id: transferId, bytes: bytes, total: total)
    }

    func fileFinished(transferId: String, name: String, outbound: Bool, error: String?, peer: String?) {
        guard outbound else { return }
        var event: [String: Any] = ["type": "done", "id": transferId, "name": name, "ok": error == nil]
        if let peer { event["peer"] = peer }
        if let error { event["error"] = error }
        if let waiter = waiters.removeValue(forKey: transferId) {
            waiter.finish(id: transferId, event: event)
        } else {
            recentResults[transferId] = event
            recentOrder.append(transferId)
            if recentOrder.count > 200 {
                recentResults.removeValue(forKey: recentOrder.removeFirst())
            }
        }
    }

    // MARK: Client handling (client thread)

    private func serve(_ conn: LineConnection) {
        defer { conn.close() }
        guard conn.peerUID == getuid() else { return }
        guard let request = try? conn.readMessage(), let cmd = request["cmd"] as? String else {
            conn.send(["type": "result", "ok": false, "error": "bad_request", "message": "Expected a JSON request"])
            return
        }
        switch cmd {
        case "status":
            let phones = DispatchQueue.main.sync { hooks.statuses() }
            conn.send([
                "type": "result", "ok": true, "protocol": CLIProtocol.version,
                "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
                "connected": phones.contains { $0.connected },
                "phones": phones.map { ["name": $0.name, "connected": $0.connected, "supportsFiles": $0.supportsFiles] }
            ])
        case "send":
            handleSend(request, conn)
        case "text":
            handleText(request, conn)
        default:
            conn.send(["type": "result", "ok": false, "error": "unknown_command", "message": "Unknown command: \(cmd)"])
        }
    }

    /// Waits (up to `timeout`) for a phone that can receive files; returns false on timeout.
    private func waitForPhone(timeout: Double, needsFiles: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let phones = DispatchQueue.main.sync { hooks.statuses() }
            if phones.contains(where: { $0.connected && (!needsFiles || $0.supportsFiles) }) { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func notConnectedResult(_ conn: LineConnection) {
        let phones = DispatchQueue.main.sync { hooks.statuses() }
        if phones.isEmpty {
            conn.send(["type": "result", "ok": false, "error": "not_paired",
                       "message": "No phone is paired. Pair one from the ClipRelay menu bar icon."])
        } else if phones.contains(where: { $0.connected }) {
            conn.send(["type": "result", "ok": false, "error": "peer_outdated",
                       "message": "The connected phone's ClipRelay app is too old to receive files."])
        } else {
            conn.send(["type": "result", "ok": false, "error": "not_connected",
                       "message": "No phone connected. Open ClipRelay on the phone and keep it near the Mac."])
        }
    }

    private func handleText(_ request: [String: Any], _ conn: LineConnection) {
        guard let text = request["text"] as? String, !text.isEmpty else {
            conn.send(["type": "result", "ok": false, "error": "bad_request", "message": "Missing text"])
            return
        }
        guard text.utf8.count <= 100 * 1024 else {
            conn.send(["type": "result", "ok": false, "error": "too_large",
                       "message": "Text is over 100 KiB; send it as a file instead."])
            return
        }
        let timeout = (request["connectTimeout"] as? Double) ?? 20
        guard waitForPhone(timeout: timeout, needsFiles: false) else {
            notConnectedResult(conn)
            return
        }
        DispatchQueue.main.sync { hooks.sendText(text) }
        conn.send(["type": "result", "ok": true, "message": "Sent to the phone clipboard"])
    }

    private func handleSend(_ request: [String: Any], _ conn: LineConnection) {
        let paths = (request["paths"] as? [String]) ?? []
        let urls = paths.map { URL(fileURLWithPath: $0) }
        let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty, missing.isEmpty else {
            conn.send(["type": "result", "ok": false, "error": "not_found",
                       "message": urls.isEmpty ? "No files given" : "Not found: \(missing.map(\.path).joined(separator: ", "))"])
            return
        }
        let wait = (request["wait"] as? Bool) ?? true
        let timeout = (request["connectTimeout"] as? Double) ?? 20
        guard waitForPhone(timeout: timeout, needsFiles: true) else {
            notConnectedResult(conn)
            return
        }

        let waiter = SendWaiter(conn: conn)
        let queuedSignal = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [self] in
            hooks.sendFiles(urls) { [self] outcome in
                switch outcome {
                case .failed(let code, let message):
                    conn.send(["type": "result", "ok": false, "error": code, "message": message])
                    waiter.markFailedBeforeQueue()
                case .queued(let transfers):
                    conn.send(["type": "queued", "transfers": transfers.map { t -> [String: Any] in
                        var o: [String: Any] = ["id": t.id, "name": t.name, "size": t.size]
                        if let peer = t.peer { o["peer"] = peer }
                        return o
                    }])
                    waiter.expect(transfers.map(\.id))
                    for t in transfers {
                        if let early = recentResults.removeValue(forKey: t.id) {
                            waiter.finish(id: t.id, event: early)
                        } else if wait {
                            waiters[t.id] = waiter
                        }
                    }
                }
                queuedSignal.signal()
            }
        }
        queuedSignal.wait()
        if waiter.failedBeforeQueue { return }
        if !wait {
            conn.send(["type": "result", "ok": true, "queued": waiter.expectedCount,
                       "message": "Queued; transfers continue in the ClipRelay app"])
            return
        }
        waiter.waitUntilDone()
        conn.send(["type": "result", "ok": waiter.failed == 0, "sent": waiter.sent, "failed": waiter.failed])
    }
}

/// Collects transfer events for one `send` request.
private final class SendWaiter {
    private let conn: LineConnection
    private let lock = NSLock()
    private var pending = Set<String>()
    private let done = DispatchSemaphore(value: 0)
    private(set) var sent = 0
    private(set) var failed = 0
    private(set) var expectedCount = 0
    private(set) var failedBeforeQueue = false

    init(conn: LineConnection) { self.conn = conn }

    func markFailedBeforeQueue() { failedBeforeQueue = true }

    func expect(_ ids: [String]) {
        lock.lock()
        pending = Set(ids)
        expectedCount = ids.count
        let empty = pending.isEmpty
        lock.unlock()
        if empty { done.signal() }
    }

    func progress(id: String, bytes: Int64, total: Int64) {
        conn.send(["type": "progress", "id": id, "bytes": bytes, "total": total])
    }

    func finish(id: String, event: [String: Any]) {
        conn.send(event)
        lock.lock()
        guard pending.remove(id) != nil else { lock.unlock(); return }
        if event["ok"] as? Bool == true { sent += 1 } else { failed += 1 }
        let empty = pending.isEmpty
        lock.unlock()
        if empty { done.signal() }
    }

    func waitUntilDone() { done.wait() }
}
