// Local command channel between the `cliprelay` CLI and the ClipRelay menu bar app.
//
// The menu bar app owns the encrypted BLE session with the phone, so the CLI cannot talk
// to the phone directly. Instead the app listens on a Unix domain socket that only the
// current user can reach (0700 directory, 0600 socket, peer-uid check), and the CLI sends
// newline-delimited JSON requests over it. See CLIProtocol for the message shapes.

import Foundation

public enum CLIProtocol {
    /// Bump when request/response shapes change incompatibly.
    public static let version = 1

    /// `CLIPRELAY_SOCKET` overrides the default (used by tests).
    public static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["CLIPRELAY_SOCKET"], !override.isEmpty {
            return override
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("ClipRelay/cli.sock").path
    }
}

public enum LocalSocketError: Error, LocalizedError {
    case pathTooLong(String)
    case syscall(String, Int32)
    case malformedMessage

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let p): return "Socket path too long: \(p)"
        case .syscall(let name, let err): return "\(name) failed: \(String(cString: strerror(err)))"
        case .malformedMessage: return "Malformed message"
        }
    }

    /// True when a sandbox (e.g. an AI agent's command sandbox) denied the connection.
    public var isSandboxDenied: Bool {
        if case .syscall(_, let err) = self { return err == EPERM || err == EACCES }
        return false
    }

    /// True when nothing is listening (app not running / stale socket file).
    public var isNotListening: Bool {
        if case .syscall(_, let err) = self { return err == ENOENT || err == ECONNREFUSED }
        return false
    }
}

private func makeAddress(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < capacity else { throw LocalSocketError.pathTooLong(path) }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    return addr
}

/// A connected socket exchanging one JSON object per line.
public final class LineConnection {
    public let fd: Int32
    private var buffer = Data()
    private let writeLock = NSLock()
    private var closed = false

    public init(fd: Int32) {
        self.fd = fd
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func connect(path: String = CLIProtocol.socketPath) throws -> LineConnection {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalSocketError.syscall("socket", errno) }
        var addr = try makeAddress(path)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LocalSocketError.syscall("connect", err)
        }
        return LineConnection(fd: fd)
    }

    /// Sends one JSON object followed by a newline. Returns false if the peer is gone.
    @discardableResult
    public func send(_ object: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return false
        }
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        if closed { return false }
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    /// Reads the next JSON object. Returns nil at end of stream.
    public func readMessage() throws -> [String: Any]? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if line.isEmpty { continue }
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw LocalSocketError.malformedMessage
                }
                return obj
            }
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n == 0 { return nil }
            if n < 0 {
                if errno == EINTR { continue }
                throw LocalSocketError.syscall("read", errno)
            }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > 4 * 1024 * 1024 { throw LocalSocketError.malformedMessage }
        }
    }

    public func close() {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    /// Effective uid of the peer process (Unix sockets only).
    public var peerUID: uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }
}

/// Listening Unix socket, reachable only by the current user.
public final class LocalSocketListener {
    public let path: String
    private var fd: Int32 = -1

    public init(path: String = CLIProtocol.socketPath) throws {
        self.path = path
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        unlink(path) // stale socket from a previous run

        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalSocketError.syscall("socket", errno) }
        var addr = try makeAddress(path)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LocalSocketError.syscall("bind", err)
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LocalSocketError.syscall("listen", err)
        }
    }

    /// Blocks until a client connects. Returns nil once the listener is closed.
    public func accept() -> LineConnection? {
        while fd >= 0 {
            let client = Darwin.accept(fd, nil, nil)
            if client >= 0 { return LineConnection(fd: client) }
            if errno == EINTR || errno == ECONNABORTED { continue }
            return nil
        }
        return nil
    }

    public func close() {
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR) // wakes a thread blocked in accept()
        Darwin.close(fd)
        fd = -1
        unlink(path)
    }
}
