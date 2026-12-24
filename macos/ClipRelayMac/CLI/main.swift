// `cliprelay`: send files or text to the paired Android phone from the terminal.
// Talks to the running ClipRelay menu bar app (which owns the encrypted phone link)
// over a user-only local socket. Designed to be easy for scripts and AI agents:
// blocking by default, real exit codes, and --json output.

import ClipRelayIPC
import Foundation

let usage = """
cliprelay: send files or text from this Mac to your paired Android phone (via the ClipRelay app).

USAGE
  cliprelay send [options] <path>...    Send files or folders (folders are zipped).
                                        Files arrive in Downloads/ClipRelay on the phone.
  cliprelay text [options] <text>|-     Put text on the phone's clipboard ("-" reads stdin).
  cliprelay status [--json]             Show paired phones and whether they are connected.

OPTIONS
  --json                 Machine-readable output: one JSON object per line on stdout.
  --no-wait              Return once queued instead of waiting for delivery.
  --connect-timeout SEC  How long to wait for the phone to connect (default 20).
  -q, --quiet            No progress output.
  -h, --help             Show this help.
  --version              Print the CLI version.

EXIT CODES
  0  delivered (or queued with --no-wait)
  1  a transfer failed
  2  no phone connected / not paired / ClipRelay app unavailable
  3  file not found
  64 usage error

Both devices must be on the same Wi-Fi for file transfers. Transfers are end-to-end encrypted.
"""

enum Exit: Int32 {
    case ok = 0, failed = 1, unavailable = 2, notFound = 3, usage = 64
}

func fail(_ message: String, _ code: Exit) -> Never {
    FileHandle.standardError.write(Data("cliprelay: \(message)\n".utf8))
    exit(code.rawValue)
}

// MARK: - Arguments

var args = Array(CommandLine.arguments.dropFirst())
var json = false
var wait = true
var quiet = false
var connectTimeout = 20.0
var positional: [String] = []
var endOfOptions = false

var i = 0
while i < args.count {
    let a = args[i]
    if endOfOptions || !a.hasPrefix("-") || a == "-" {
        positional.append(a)
    } else {
        switch a {
        case "--": endOfOptions = true
        case "--json": json = true
        case "--no-wait": wait = false
        case "-q", "--quiet": quiet = true
        case "-h", "--help": print(usage); exit(0)
        case "--version": print("cliprelay \(CLIProtocol.version)"); exit(0)
        case "--connect-timeout":
            i += 1
            guard i < args.count, let v = Double(args[i]), v >= 0 else { fail("--connect-timeout needs seconds", .usage) }
            connectTimeout = v
        default:
            fail("unknown option \(a) (see cliprelay --help)", .usage)
        }
    }
    i += 1
}

guard let command = positional.first else {
    print(usage)
    exit(Exit.usage.rawValue)
}
let operands = Array(positional.dropFirst())
let interactive = isatty(STDERR_FILENO) == 1 && !quiet && !json

// MARK: - Connecting to the app

/// Connects to the menu bar app, launching it in the background if needed.
func connectToApp() -> LineConnection {
    do {
        return try LineConnection.connect()
    } catch let error as LocalSocketError where error.isSandboxDenied {
        let message = "a sandbox blocked access to the ClipRelay app's local socket. "
            + "Run this command outside the sandbox (request escalated permissions), "
            + "or allow network access for sandboxed commands."
        if json {
            emitJSON(["type": "result", "ok": false, "error": "sandbox_denied", "message": message])
        }
        fail(message, .unavailable)
    } catch {}
    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launch.arguments = ["-g", "-b", "org.cliprelay.mac"]
    launch.standardOutput = FileHandle.nullDevice
    launch.standardError = FileHandle.nullDevice
    try? launch.run()
    launch.waitUntilExit()
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
        if let conn = try? LineConnection.connect() { return conn }
        Thread.sleep(forTimeInterval: 0.3)
    }
    if json {
        print(#"{"type":"result","ok":false,"error":"app_unavailable","message":"ClipRelay app is not running"}"#)
    }
    fail("the ClipRelay app is not running and could not be started. Install it from https://cliprelay.org", .unavailable)
}

func exitCode(forError code: String?) -> Exit {
    switch code {
    case "not_found": return .notFound
    case "not_connected", "not_paired", "peer_outdated", "app_unavailable": return .unavailable
    case "bad_request", "unknown_command": return .usage
    default: return .failed
    }
}

func emitJSON(_ obj: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
       let line = String(data: data, encoding: .utf8) {
        print(line)
        fflush(stdout)
    }
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

/// Sends one request and processes streamed replies until the final result.
func run(_ request: [String: Any], onEvent: ([String: Any]) -> Void = { _ in }) -> [String: Any] {
    let conn = connectToApp()
    defer { conn.close() }
    guard conn.send(request) else { fail("lost connection to the ClipRelay app", .unavailable) }
    while true {
        let msg: [String: Any]?
        do { msg = try conn.readMessage() } catch { fail("bad reply from the ClipRelay app", .failed) }
        guard let msg else { fail("the ClipRelay app closed the connection", .unavailable) }
        if json { emitJSON(msg) }
        if msg["type"] as? String == "result" { return msg }
        onEvent(msg)
    }
}

func finish(_ result: [String: Any]) -> Never {
    if result["ok"] as? Bool == true { exit(Exit.ok.rawValue) }
    let code = result["error"] as? String
    if !json { FileHandle.standardError.write(Data("cliprelay: \(result["message"] as? String ?? code ?? "failed")\n".utf8)) }
    exit((code == nil ? Exit.failed : exitCode(forError: code)).rawValue)
}

// MARK: - Commands

switch command {
case "status":
    let result = run(["cmd": "status"])
    if !json {
        let phones = result["phones"] as? [[String: Any]] ?? []
        if phones.isEmpty { print("No phone paired.") }
        for p in phones {
            let name = p["name"] as? String ?? "Phone"
            let connected = p["connected"] as? Bool == true
            let files = p["supportsFiles"] as? Bool == true
            print("\(name): \(connected ? "connected" : "not connected")\(connected && !files ? " (app too old for files)" : "")")
        }
    }
    let anyConnected = result["connected"] as? Bool == true
    exit(result["ok"] as? Bool == true ? (anyConnected ? Exit.ok : Exit.unavailable).rawValue : Exit.failed.rawValue)

case "send":
    guard !operands.isEmpty else { fail("send needs at least one path", .usage) }
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let paths = operands.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, relativeTo: cwd).standardizedFileURL.path }
    for p in paths where !FileManager.default.fileExists(atPath: p) {
        if json { emitJSON(["type": "result", "ok": false, "error": "not_found", "message": "Not found: \(p)"]) }
        fail("not found: \(p)", .notFound)
    }
    var names: [String: String] = [:]
    var lastDraw = Date.distantPast
    let result = run(["cmd": "send", "paths": paths, "wait": wait, "connectTimeout": connectTimeout]) { event in
        guard !json else { return }
        switch event["type"] as? String {
        case "queued":
            for t in event["transfers"] as? [[String: Any]] ?? [] {
                if let id = t["id"] as? String { names[id] = t["name"] as? String }
            }
        case "progress":
            guard interactive, Date().timeIntervalSince(lastDraw) > 0.2,
                  let id = event["id"] as? String,
                  let bytes = (event["bytes"] as? NSNumber)?.int64Value,
                  let total = (event["total"] as? NSNumber)?.int64Value, total > 0 else { return }
            lastDraw = Date()
            let pct = Int(Double(bytes) / Double(total) * 100)
            FileHandle.standardError.write(Data("\r\u{1B}[K\(names[id] ?? "file"): \(pct)% of \(formatBytes(total))".utf8))
        case "done":
            if interactive { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            let name = event["name"] as? String ?? "file"
            let peer = event["peer"] as? String ?? "phone"
            if event["ok"] as? Bool == true {
                if !quiet { print("Sent \(name) to \(peer)") }
            } else {
                FileHandle.standardError.write(Data("cliprelay: failed to send \(name): \(event["error"] as? String ?? "unknown error")\n".utf8))
            }
        default: break
        }
    }
    if !json && !quiet && !wait && result["ok"] as? Bool == true {
        print("Queued \(result["queued"] as? Int ?? 0) transfer(s); ClipRelay will finish them in the background.")
    }
    finish(result)

case "text":
    var text = operands.joined(separator: " ")
    if operands == ["-"] || (operands.isEmpty && isatty(STDIN_FILENO) == 0) {
        text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    }
    guard !text.isEmpty else { fail("text needs some text (or '-' to read stdin)", .usage) }
    let result = run(["cmd": "text", "text": text, "connectTimeout": connectTimeout])
    if !json && !quiet && result["ok"] as? Bool == true { print("Copied to the phone clipboard") }
    finish(result)

default:
    fail("unknown command '\(command)' (see cliprelay --help)", .usage)
}
