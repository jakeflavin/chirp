import Darwin
import Foundation

// chirp-mcp: the small program an AI agent starts to use Chirp's MCP server (Docs/ARCHITECTURE.md, Agents).
// It passes lines between the agent (stdio) and Chirp's socket. It has no models and never reads the library:
// Chirp does all the work and asks the person. If Chirp isn't running and agents are on, it opens Chirp in the
// background and waits a few seconds. If it still can't connect, it answers every request with a plain error
// so the agent can tell the person what to do.
//
// Usage: chirp-mcp [--data-dir <folder>]   (the folder only for a test copy started with the same flag)

let arguments = CommandLine.arguments
let dataDir = arguments.firstIndex(of: "--data-dir").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }

/// Chirp.app, which this program sits inside (Contents/MacOS/chirp-mcp).
let appURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? "com.jakeflavin.chirp"

let folder = dataDir ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Chirp").path)
let socketPath = (folder as NSString).appendingPathComponent("agent.sock")
let unavailable = "Chirp isn’t running, or agents are switched off in Chirp’s Settings › Agents."

func connectSocket() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        bytes.withUnsafeBytes { raw.copyMemory(from: $0) }
    }
    let ok = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
    if ok {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }
    close(fd)
    return nil
}

/// Opens Chirp in the background, only when agents were switched on (otherwise it would start for nothing).
func openChirp() -> Bool {
    guard dataDir == nil, UserDefaults(suiteName: bundleID)?.bool(forKey: "agents.on") == true else { return false }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = ["-g", "-j", appURL.path]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try? task.run()
    task.waitUntilExit()
    return true
}

/// The program that started this one, so the person is asked about the right app.
func parentProgram() -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    let length = proc_pidpath(getppid(), &buffer, UInt32(buffer.count))
    guard length > 0 else { return "" }
    return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

var connection = connectSocket()
if connection == nil, openChirp() {
    let deadline = Date().addingTimeInterval(8)
    while connection == nil, Date() < deadline {
        usleep(250_000)
        connection = connectSocket()
    }
}

guard let fd = connection else {
    // Answer each request with an error; notifications get no reply.
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
            let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = message["id"], !(id is NSNull), message["method"] != nil
        else { continue }
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": unavailable]]
        if let out = try? JSONSerialization.data(withJSONObject: reply) {
            FileHandle.standardOutput.write(out + Data([0x0A]))
        }
    }
    exit(0)
}

// The first line says which program this is for. Chirp reads it before any MCP message.
let hello = try! JSONSerialization.data(withJSONObject: ["chirp-relay": ["program": parentProgram()]])
_ = writeAll(fd, hello + Data([0x0A]))

// Chirp → agent on its own thread; agent → Chirp here. Either side closing ends the program.
let reader = Thread {
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n < 0, errno == EINTR { continue }
        if n <= 0 { exit(0) }
        if !writeAll(STDOUT_FILENO, Data(buffer[0..<n])) { exit(0) }
    }
}
reader.start()

var input = [UInt8](repeating: 0, count: 65_536)
while true {
    let n = read(STDIN_FILENO, &input, input.count)
    if n < 0, errno == EINTR { continue }
    if n <= 0 { break }
    if !writeAll(fd, Data(input[0..<n])) { break }
}
shutdown(fd, SHUT_WR)
// The agent closed its end: give Chirp a moment to answer the last request, then go.
let grace = Date().addingTimeInterval(2)
while Date() < grace { usleep(100_000) }
exit(0)
