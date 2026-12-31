import Darwin
import Foundation
import SwiftTerm

/// Wait condition supported by `TerminalSession.wait(for:timeout:)`.
public enum TerminalWaitCondition: String, Codable, Sendable {
    case exit
    case tuiIdle = "tui-idle"
}

/// Snapshot metadata for an active or exited PTY terminal session.
public struct TerminalInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: String { handle }
    public var handle: String
    public var worktreeId: String?
    public var workDir: String
    public var title: String
    public var command: String?
    public var pid: Int32
    public var running: Bool
    public var exitCode: Int32?
    public var createdAt: Date
    public var lastActivityAt: Date
}

/// Listening TCP port associated with a worktree or terminal process tree.
public struct ListeningPort: Codable, Sendable, Identifiable, Hashable {
    public var id: String { "\(pid):\(port)" }
    public var port: Int
    public var pid: Int32
    public var processName: String
    public var address: String
    public var worktreeId: String?
}

/// Real PTY-backed terminal session (`forkpty` + `zsh`) with bounded output buffer and cursor reads.
public final class TerminalSession: LocalProcessDelegate, @unchecked Sendable {
    public let handle: String
    public let worktreeId: String?
    public let workDir: String
    public var title: String
    public let command: String?
    public let createdAt: Date

    private let lock = NSLock()
    private var process: LocalProcess!
    private var size: winsize
    public private(set) var pid: Int32 = -1
    private var buffer = Data()
    private let screen: AgentTerminalScreen?

    public var screenText: String? {
        lock.lock()
        defer { lock.unlock() }
        return screen?.text
    }
    private var display: (@MainActor @Sendable (Data) -> Void)?

    /// Deliver the initial bytes and all subsequent chunks in order, even across a
    /// split UTF-8 scalar or control sequence. One renderer lives for the PTY lifetime.
    public func attachDisplay(_ receive: @escaping @MainActor @Sendable (Data) -> Void) {
        lock.lock()
        display = receive
        let initial = buffer
        DispatchQueue.main.async { receive(initial) }
        lock.unlock()
    }

    private let maxBufferBytes = 512 * 1024
    private var totalBytesWritten: Int = 0
    private var _running = true
    private var _exitCode: Int32?
    private var _lastActivityAt = Date()

    /// Comes back after the app was closed. Not for terminals that a bot, a fleet or a conversation drives.
    public let keeps: Bool
    private let again: String?
    private let agent: String?
    /// What was here before the app was closed.
    public let restored: SavedTerminal?
    private var folder: String
    private var _above: Int?
    /// Something was run here. Until then a restored terminal has nothing new to save.
    private var _used = false
    private var saved: (bytes: Int, folder: String, above: Int?)?
    private var subscribers: [UUID: @Sendable (String) -> Void] = [:]

    public init(
        handle: String = "term_" + UUID().uuidString.prefix(8).lowercased(),
        worktreeId: String? = nil,
        workDir: String,
        title: String = "zsh",
        command: String? = nil,
        shell: String = "/bin/zsh",
        arguments: [String]? = nil,
        rows: UInt16 = 32,
        cols: UInt16 = 110,
        extraEnv: [String: String] = [:],
        keeps: Bool = false,
        again: String? = nil,
        agent: String? = nil,
        restored: SavedTerminal? = nil,
        history: Data = Data()
    ) throws {
        self.keeps = keeps
        self.again = again ?? command
        self.agent = agent
        self.restored = restored
        self.folder = workDir
        self.buffer = history
        self.totalBytesWritten = history.count
        self.screen = arguments == nil ? nil : AgentTerminalScreen(rows: rows, cols: cols)
        self.handle = handle
        self.worktreeId = worktreeId
        self.workDir = workDir
        self.title = title
        self.command = command
        self.createdAt = Date()

        self.size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        let args = arguments ?? (command.flatMap { $0.isEmpty ? nil : ["-l", "-i", "-c", $0] } ?? ["-l", "-i"])
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        if let worktreeId { env["TOOLULA_WORKTREE_ID"] = worktreeId }
        env["TOOLULA_WORKTREE_PATH"] = workDir
        ClaudeAccounts.merge(extraEnv, into: &env)
        // A controlling terminal is required for job control, /dev/tty and Ctrl+C.
        process = LocalProcess(delegate: self)
        process.killEscalationDelay = 1
        try process.startProcessChecked(executable: shell, args: args,
                                        environment: env.map { $0.key + "=" + $0.value },
                                        currentDirectory: workDir).get()
        pid = process.shellPid
    }

    deinit { close() }

    public var used: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _used
    }

    /// How many lines the person has scrolled up.
    public func scrolled(above: Int?) {
        lock.lock()
        _above = above
        lock.unlock()
    }

    /// Writes what changed since the last time.
    func save(to store: RestoreStore) {
        guard keeps else { return }
        let now = info.running ? Self.folder(of: pid) : nil
        lock.lock()
        if let now { folder = now }
        let state = (bytes: totalBytesWritten, folder: folder, above: _above)
        let unchanged = saved.map { $0 == state } ?? false
        // An untouched terminal keeps its file: only the prompt of the new shell would be added.
        guard !unchanged, restored == nil || _used else { return lock.unlock() }
        saved = state
        let output = buffer
        let terminal = SavedTerminal(handle: handle, worktreeId: worktreeId, folder: folder, title: title, command: again, agent: agent,
                                     rows: Int(size.ws_row), cols: Int(size.ws_col), above: _above, savedAt: _lastActivityAt)
        lock.unlock()
        store.save(terminal, output: output)
    }

    private static func folder(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }

    public func getWindowSize() -> winsize {
        lock.lock()
        defer { lock.unlock() }
        return size
    }

    public func dataReceived(slice: ArraySlice<UInt8>) { appendOutput(Data(slice)) }

    public func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        lock.lock()
        _running = false
        _exitCode = exitCode ?? -1
        _lastActivityAt = Date()
        lock.unlock()
    }

    public var info: TerminalInfo {
        lock.lock()
        defer { lock.unlock() }
        return TerminalInfo(
            handle: handle,
            worktreeId: worktreeId,
            workDir: workDir,
            title: title,
            command: command,
            pid: pid,
            running: _running,
            exitCode: _exitCode,
            createdAt: createdAt,
            lastActivityAt: _lastActivityAt
        )
    }

    public func read(cursor: Int = 0, limit: Int = 65536) -> (text: String, nextCursor: Int, running: Bool) {
        lock.lock()
        let baseOffset = totalBytesWritten - buffer.count
        let clampedCursor = max(baseOffset, min(cursor, totalBytesWritten))
        let startIdx = clampedCursor - baseOffset
        let endIdx = min(buffer.count, startIdx + max(1, limit))
        let slice = startIdx < endIdx ? buffer[(buffer.startIndex + startIdx)..<(buffer.startIndex + endIdx)] : Data()
        let next = baseOffset + endIdx
        let isRunning = _running
        lock.unlock()
        return (String(decoding: slice, as: UTF8.self), next, isRunning)
    }

    public func fullText() -> String {
        lock.lock()
        let copy = buffer
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }

    @discardableResult
    public func subscribe(_ handler: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        subscribers[id] = handler
        lock.unlock()
        return id
    }

    public func unsubscribe(_ id: UUID) {
        lock.lock()
        subscribers[id] = nil
        lock.unlock()
    }

    public func write(_ text: String, enter: Bool = false) {
        let payload = enter ? (text + "\r") : text
        sendRaw(Data(payload.utf8))
    }

    public func interrupt() {
        sendRaw(Data([0x03]))
    }

    public func sendRaw(_ data: Data) {
        guard !data.isEmpty else { return }
        // Answers that the terminal sends by itself never contain a return.
        if data.contains(13) {
            lock.lock()
            _used = true
            lock.unlock()
        }
        process.send(data: Array(data)[...])
    }

    public func resize(rows: UInt16, cols: UInt16) {
        guard rows > 0, cols > 0 else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        lock.lock()
        size = ws
        screen?.resize(rows: rows, cols: cols)
        lock.unlock()
        _ = process.updateWindowSize(&ws)
    }

    public func wait(for condition: TerminalWaitCondition, timeoutSeconds: TimeInterval = 30, idleThreshold: TimeInterval = 0.8) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            let snapshot = info
            switch condition {
            case .exit:
                if !snapshot.running { return true }
            case .tuiIdle:
                if !snapshot.running { return true }
                if Date().timeIntervalSince(snapshot.lastActivityAt) >= idleThreshold { return true }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    public func close() {
        lock.lock()
        display = nil
        subscribers.removeAll()
        lock.unlock()
        guard let process, process.running else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.pid > 0, self.process.running, self.process.shellPid == self.pid else { return }
            kill(self.pid, SIGKILL)
        }
    }

    private func appendOutput(_ data: Data) {
        lock.lock()
        screen?.feed(data)
        buffer.append(data)
        totalBytesWritten += data.count
        if buffer.count > maxBufferBytes {
            buffer.removeFirst(buffer.count - maxBufferBytes)
        }
        _lastActivityAt = Date()
        if let display { DispatchQueue.main.async { display(data) } }
        let subs = Array(subscribers.values)
        lock.unlock()

        guard !subs.isEmpty else { return }
        let text = String(decoding: data, as: UTF8.self)
        for sub in subs {
            sub(text)
        }
    }

}

/// Manages active PTY terminal sessions across worktrees and discovers listening TCP ports.
public final class TerminalManager: @unchecked Sendable {
    public static let shared = TerminalManager()

    private let lock = NSLock()
    private var sessions: [String: TerminalSession] = [:]

    private let store: RestoreStore

    public init(store: RestoreStore = .shared) { self.store = store }

    /// For every terminal that comes back. Call now and then, and before the app quits.
    public func save() {
        guard RestoreStore.enabled else { return }
        lock.lock()
        let all = Array(sessions.values)
        lock.unlock()
        for session in all {
            session.save(to: store)
            // Closed while it was being written.
            if self.session(handle: session.handle) == nil { store.remove(session.handle) }
        }
    }

    /// The same tab after a restart: what was on it, then a new shell in the same folder. Nothing runs again by itself.
    public func restore(handle: String, in fallback: String, divider: (Date) -> String) throws -> TerminalSession? {
        if let session = session(handle: handle) { return session }
        guard let (old, output) = store.terminal(handle) else { return nil }
        var isFolder: ObjCBool = false
        let there = FileManager.default.fileExists(atPath: old.folder, isDirectory: &isFolder) && isFolder.boolValue
        var history = TerminalHistory.lines(output, rows: old.rows, cols: old.cols)
        if !history.isEmpty { history += Data("\u{1b}[2m\(divider(old.savedAt))\u{1b}[0m\r\n".utf8) }
        let session = try TerminalSession(handle: handle, worktreeId: old.worktreeId, workDir: there ? old.folder : fallback, title: old.title,
                                          keeps: true, again: old.command, agent: old.agent, restored: old, history: history)
        lock.lock()
        sessions[handle] = session
        lock.unlock()
        return session
    }

    @discardableResult
    public func createSession(
        worktreeId: String? = nil,
        workDir: String,
        title: String = "zsh",
        command: String? = nil,
        shell: String = "/bin/zsh",
        arguments: [String]? = nil,
        extraEnv: [String: String] = [:],
        keeps: Bool = false,
        again: String? = nil,
        agent: String? = nil
    ) throws -> TerminalSession {
        let session = try TerminalSession(worktreeId: worktreeId, workDir: workDir, title: title, command: command,
                                          shell: shell, arguments: arguments, extraEnv: extraEnv,
                                          keeps: keeps, again: again, agent: agent)
        lock.lock()
        sessions[session.handle] = session
        lock.unlock()
        return session
    }

    public func session(handle: String) -> TerminalSession? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[handle]
    }

    public func list(worktreeId: String? = nil) -> [TerminalInfo] {
        lock.lock()
        let all = Array(sessions.values)
        lock.unlock()
        return all
            .filter { worktreeId == nil || $0.worktreeId == worktreeId }
            .map(\.info)
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func closeSession(handle: String) {
        lock.lock()
        let s = sessions.removeValue(forKey: handle)
        lock.unlock()
        s?.close()
        store.remove(handle)
    }

    public func closeAll(worktreeId: String) {
        lock.lock()
        let matching = sessions.values.filter { $0.worktreeId == worktreeId }
        for s in matching { sessions.removeValue(forKey: s.handle) }
        lock.unlock()
        for s in matching {
            s.close()
            store.remove(s.handle)
        }
    }

    private struct OpenSocket {
        var pid: Int32
        var cmd: String
        var endpoint: String
        var cwd: String?
    }

    private static func openSockets() -> [OpenSocket] {
        guard let output = runCommand("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcn"]) else { return [] }
        var sockets: [OpenSocket] = []
        var curPID: Int32 = 0
        var curCmd = ""
        for line in output.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let val = String(line.dropFirst())
            switch tag {
            case "p":
                curPID = Int32(val) ?? 0
                curCmd = ""
            case "c":
                curCmd = val
            case "n":
                if curPID > 0 { sockets.append(OpenSocket(pid: curPID, cmd: curCmd, endpoint: val)) }
            default:
                break
            }
        }
        let cwds = processCWDs(pidsCSV: Set(sockets.map(\.pid)).map(String.init).joined(separator: ","))
        for index in sockets.indices { sockets[index].cwd = cwds[sockets[index].pid] }
        return sockets
    }

    /// Discovers listening TCP ports whose owning process is rooted in `worktreePath` or is a descendant of a terminal in `worktreeId`.
    public func detectListeningPorts(worktreeId: String? = nil, worktreePath: String? = nil) -> [ListeningPort] {
        let sockets = Self.openSockets()
        guard !sockets.isEmpty else { return [] }
        return ports(sockets, worktreeId: worktreeId) { cwd in
            guard let worktreePath else { return worktreeId == nil }
            return cwd.map { Self.contains(worktreePath, $0) } ?? false
        }
    }

    /// The same for many workspaces with a single look at the system. A folder inside another workspace belongs to the inner one.
    public func detectListeningPorts(in worktrees: [WorktreeRecord]) -> [String: [ListeningPort]] {
        let sockets = Self.openSockets()
        guard !sockets.isEmpty else { return [:] }
        var result: [String: [ListeningPort]] = [:]
        for tree in worktrees {
            let found = ports(sockets, worktreeId: tree.id) { cwd in
                guard let cwd, Self.contains(tree.path, cwd) else { return false }
                return !worktrees.contains { $0.path.count > tree.path.count && Self.contains($0.path, cwd) }
            }
            if !found.isEmpty { result[tree.id] = found }
        }
        return result
    }

    private static func contains(_ folder: String, _ path: String) -> Bool {
        let folder = URL(fileURLWithPath: folder).standardizedFileURL.path
        return path == folder || path.hasPrefix(folder + "/")
    }

    private func ports(_ sockets: [OpenSocket], worktreeId: String?, matches: (String?) -> Bool) -> [ListeningPort] {
        let terminalPIDs = Set(list(worktreeId: worktreeId).filter(\.running).map(\.pid))
        var result: [ListeningPort] = []
        var seen = Set<String>()
        for s in sockets {
            guard let (addr, port) = Self.parseHostPort(s.endpoint) else { continue }
            guard terminalPIDs.contains(s.pid) || matches(s.cwd) else { continue }
            guard seen.insert("\(s.pid):\(port)").inserted else { continue }
            result.append(ListeningPort(port: port, pid: s.pid, processName: s.cmd, address: addr, worktreeId: worktreeId))
        }
        return result.sorted { $0.port < $1.port }
    }

    private static func processCWDs(pidsCSV: String) -> [Int32: String] {
        guard !pidsCSV.isEmpty,
              let out = runCommand("/usr/sbin/lsof", ["-a", "-p", pidsCSV, "-d", "cwd", "-Fn"]) else { return [:] }
        var map: [Int32: String] = [:]
        var curPID: Int32 = 0
        for line in out.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let val = String(line.dropFirst())
            if tag == "p" { curPID = Int32(val) ?? 0 }
            else if tag == "n", curPID > 0 {
                map[curPID] = URL(fileURLWithPath: val).standardizedFileURL.path
            }
        }
        return map
    }

    private static func parseHostPort(_ endpoint: String) -> (String, Int)? {
        guard let colon = endpoint.lastIndex(of: ":") else { return nil }
        let addr = String(endpoint[..<colon])
        let portStr = String(endpoint[endpoint.index(after: colon)...])
        guard let port = Int(portStr) else { return nil }
        return (addr, port)
    }

    private static func runCommand(_ exe: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }
}
