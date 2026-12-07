import ChirpCore
import Darwin
import Foundation
import os

/// The app's end of the MCP server (Docs/ARCHITECTURE.md, Agents). `chirp-mcp`, which an agent starts, connects
/// to a Unix socket in Chirp's data folder and passes JSON-RPC lines both ways. The socket exists only while
/// Settings › Agents is on. It is the owner's only (0600 in a 0700 folder), and every connection's user is
/// checked against ours, so no other user and no other machine can reach it. There is no network port.
final class AgentServer: @unchecked Sendable {
    static let shared = AgentServer()

    private let queue = DispatchQueue(label: "com.jakeflavin.chirp.agents")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    private var socketPath = ""

    /// The tools offered right now, kept up to date by `AgentCenter` as features are switched.
    private let offered = OSAllocatedUnfairLock<[AgentTool]>(initialState: AgentCatalog.available(features: .all))

    func setTools(_ tools: [AgentTool]) { offered.withLock { $0 = tools } }
    var tools: [AgentTool] { offered.withLock { $0 } }

    /// Listens at `path` while running; closes every connection and removes the socket when stopped.
    func setRunning(_ running: Bool, path: String) {
        queue.async { [self] in
            if running {
                if listenFD >= 0, path != socketPath { stop() }
                start(path)
            } else {
                stop()
            }
        }
    }

    private func start(_ path: String) {
        guard listenFD < 0 else { return }
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The folder holds the library too: only its owner may enter it.
        chmod(folder, 0o700)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Log.write("agents", "the socket's path is too long to listen on (\(bytes.count) bytes)")
            close(fd)
            return
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            bytes.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            Log.write("agents", "could not listen for agents (error \(errno))")
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        listenFD = fd
        socketPath = path
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClient() }
        source.resume()
        acceptSource = source
        Log.write("agents", "listening for agents")
    }

    private func stop() {
        guard listenFD >= 0 else { return }
        acceptSource?.cancel()
        acceptSource = nil
        close(listenFD)
        listenFD = -1
        for client in clients.values { client.close() }
        clients = [:]
        unlink(socketPath)
        Log.write("agents", "stopped listening for agents")
    }

    private func acceptClient() {
        let fd = accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        // The same user only.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
            close(fd)
            return
        }
        // The relay writes back with blocking writes, so a slow reader never loses a line.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let client = Client(fd: fd, queue: queue, server: self) { [weak self] fd in self?.clients[fd] = nil }
        clients[fd] = client
        client.start()
    }

    /// One agent connection: reads lines, answers each through its MCP session.
    final class Client: @unchecked Sendable {
        let fd: Int32
        private let queue: DispatchQueue
        private weak var server: AgentServer?
        private var source: DispatchSourceRead?
        private var buffer = Data()
        private var session = MCPSession(appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
        private let onClose: (Int32) -> Void
        private var closed = false
        /// The program that started the relay, from the relay's first line.
        private var program = ""
        private var greeted = false
        /// Calls still running, by request id, so the agent can cancel them.
        private var running: [String: Task<Void, Never>] = [:]

        init(fd: Int32, queue: DispatchQueue, server: AgentServer, onClose: @escaping (Int32) -> Void) {
            self.fd = fd
            self.queue = queue
            self.server = server
            self.onClose = onClose
        }

        func start() {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            source.setCancelHandler { [fd] in Darwin.close(fd) }
            source.resume()
            self.source = source
        }

        private func readAvailable() {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { close(); return }
            buffer.append(contentsOf: chunk[0..<count])
            // A line longer than this is not an MCP message: the connection is dropped.
            guard buffer.count < 8_000_000 else { close(); return }
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                handle(line)
            }
        }

        private func handle(_ line: String) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            guard let message = JSON.parse(line) else {
                send(["jsonrpc": "2.0", "id": .null, "error": ["code": -32700, "message": "Parse error"]])
                return
            }
            // The relay's own first line says which program started it. It is not part of MCP.
            if !greeted, let relay = message["chirp-relay"] {
                greeted = true
                program = relay["program"]?.string ?? ""
                return
            }
            greeted = true
            switch session.handle(message, tools: server?.tools ?? []) {
            case .none: break
            case .reply(let json): send(json)
            case .cancel(let request):
                running.removeValue(forKey: request.line())?.cancel()
            case .callTool(let id, let name, let arguments, let agent, let token):
                let key = id.line()
                let program = program
                let queue = queue
                let task = Task { @MainActor [weak self] in
                    let call = AgentCall(agent: agent, program: program) { [weak self] done, total, message in
                        guard let token else { return }
                        queue.async { self?.send(MCPSession.progress(token: token, done: done, total: total, message: message)) }
                    }
                    let result = await AgentCenter.shared.run(name, arguments: arguments, call: call)
                    guard let self else { return }
                    self.queue.async {
                        // A call the agent cancelled gets no answer (MCP: the request is gone).
                        guard self.running.removeValue(forKey: key) != nil else { return }
                        self.send(MCPSession.reply(id: id, result: result))
                    }
                }
                running[key] = task
            }
        }

        private func send(_ json: JSON) {
            guard !closed else { return }
            var data = Data(json.line().utf8)
            data.append(0x0A)
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written > 0 { offset += written } else if errno == EAGAIN || errno == EINTR { usleep(1000) } else { break }
                }
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            for task in running.values { task.cancel() }
            running = [:]
            source?.cancel()
            onClose(fd)
        }
    }
}

/// Who is calling and how to tell them about progress, for one tool call.
struct AgentCall: Sendable {
    var agent: String
    /// The program that started the relay, as a path.
    var program: String
    /// Sends a progress notification when the agent asked for one: done so far, the total if known, and a line.
    var progress: @Sendable (Double, Double?, String?) -> Void
}
