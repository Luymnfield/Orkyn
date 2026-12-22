import Darwin
import Foundation

/// Connects a conversation's CLI to the tools of the running app: pictures, video, music, photos and computer control.
/// The CLI starts `toolula agent-tools`, which only relays MCP messages to the app over a private socket.
/// The app does the work, because macOS grants screen and input access to the app and not to a CLI.
public enum AgentTools {
    public static let server = "orkyn"

    public static func socket(_ layout: CorePathLayout = .default) -> URL { layout.data.appendingPathComponent("agent-tools.sock") }

    /// Nil when the app is closed, the tools are switched off, or no helper is next to this executable.
    static func command(_ session: UUID, layout: CorePathLayout = .default) -> (path: String, arguments: [String])? {
        let socket = socket(layout).path
        guard FileManager.default.fileExists(atPath: socket), let executable = Bundle.main.executableURL else { return nil }
        let helper = executable.lastPathComponent == "toolula" ? executable : executable.deletingLastPathComponent().appendingPathComponent("toolula")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        return (helper.path, ["agent-tools", "--session", session.uuidString, "--socket", socket])
    }

    /// The app asks for approval itself, per app and conversation, so the CLI does not ask a second time.
    static func arguments(_ provider: NativeAgent, _ command: (path: String, arguments: [String])) -> [String] {
        func json(_ value: Any) -> String {
            (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "null"
        }
        switch provider {
        case .claude:
            let entry: AgentJSON = ["type": "stdio", "command": command.path, "args": command.arguments]
            return ["--mcp-config", json(["mcpServers": [server: entry]]), "--allowedTools", "mcp__\(server)"]
        case .codex:
            // JSON strings and arrays of strings are valid TOML.
            return ["command=\(json(command.path))", "args=\(json(command.arguments))", "default_tools_approval_mode=\"approve\"",
                    "startup_timeout_sec=20", "tool_timeout_sec=7200"].flatMap { ["-c", "mcp_servers.\(server).\($0)"] }
        default:
            return []   // Passed in the protocol. See `acp`.
        }
    }

    static func acp(_ command: (path: String, arguments: [String])?) -> [AgentJSON] {
        guard let command else { return [] }
        return [["name": server, "command": command.path, "args": command.arguments, "env": [AgentJSON]()]]
    }

    // MARK: Relay process

    public static func connect(_ path: String) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { close(fd); return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = write(fd, raw.baseAddress! + sent, raw.count - sent)
                if count > 0 { sent += count } else if errno != EINTR { return false }
            }
            return true
        }
    }

    /// Copies until either side closes.
    public static func relay(session: UUID, socket: String) {
        signal(SIGPIPE, SIG_IGN)
        guard let fd = connect(socket), writeAll(fd, Data("{\"session\":\"\(session.uuidString)\"}\n".utf8)) else { return offline() }
        func copy(_ from: Int32, _ to: Int32) {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(from, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0, writeAll(to, Data(buffer[..<count])) else { return }
            }
        }
        DispatchQueue.global().async { copy(STDIN_FILENO, fd); exit(0) }
        copy(fd, STDOUT_FILENO)
    }

    /// The app has just quit. An empty tool list keeps the CLI from reporting a broken server.
    private static func offline() {
        while let line = readLine() {
            guard let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? AgentJSON, let id = frame["id"],
                  let method = frame["method"] as? String else { continue }
            var reply: AgentJSON = ["jsonrpc": "2.0", "id": id]
            switch method {
            case "initialize":
                let version = (frame["params"] as? AgentJSON)?["protocolVersion"] as? String ?? "2025-06-18"
                reply["result"] = ["protocolVersion": version, "capabilities": ["tools": AgentJSON()], "serverInfo": ["name": server, "version": "1"]] as AgentJSON
            case "tools/list": reply["result"] = ["tools": [AgentJSON]()]
            case "ping": reply["result"] = AgentJSON()
            default: reply["error"] = ["code": -32601, "message": "Orkyn is not running."] as AgentJSON
            }
            guard let data = try? JSONSerialization.data(withJSONObject: reply), writeAll(STDOUT_FILENO, data + Data([10])) else { return }
        }
    }
}

// MARK: - Approvals the app itself asks for

extension AgentRuntime {
    public enum ToolAnswer: Sendable { case pending, allowed, denied }
    /// Marks requests whose answer goes to the app and not to the CLI.
    static let toolKey = "orkyn:"

    /// The folder of a conversation whose turn is running now.
    public func runningDirectory(_ session: UUID) throws -> String? {
        try sql.query("""
            SELECT w.path FROM agent_turns t JOIN agent_sessions s ON s.id=t.session_id JOIN worktrees w ON w.id=s.worktree_id
            WHERE t.session_id=? AND t.owner_pid IS NOT NULL AND t.cancel_requested=0
            """, [.text(session.uuidString)]).first?.string("path")
    }

    /// Nil when the turn has ended in the meantime.
    public func askTool(_ session: UUID, tool: String, detail: String) throws -> UUID? {
        let id = UUID()
        let added = try sql.run("""
            INSERT INTO agent_reviews(id,session_id,turn_id,provider_key,directory,tool,detail)
            SELECT ?,t.session_id,t.turn_id,?,w.path,?,? FROM agent_turns t JOIN agent_sessions s ON s.id=t.session_id
            JOIN worktrees w ON w.id=s.worktree_id WHERE t.session_id=? AND t.owner_pid IS NOT NULL AND t.cancel_requested=0
            """, [.text(id.uuidString), .text(Self.toolKey + id.uuidString), .text(tool), .text(detail), .text(session.uuidString)])
        return added == 1 ? id : nil
    }

    /// Reads an answer once. The request also disappears, as denied, when its turn ends.
    public func toolAnswer(_ id: UUID) throws -> ToolAnswer {
        guard let row = try sql.query("SELECT decision FROM agent_reviews WHERE id=?", [.text(id.uuidString)]).first else { return .denied }
        guard row.int("decision") != nil else { return .pending }
        try withdrawTool(id)
        return row.bool("decision") ? .allowed : .denied
    }

    public func withdrawTool(_ id: UUID) throws {
        try sql.run("DELETE FROM agent_reviews WHERE id=? AND provider_key LIKE '\(Self.toolKey)%'", [.text(id.uuidString)])
    }
}
