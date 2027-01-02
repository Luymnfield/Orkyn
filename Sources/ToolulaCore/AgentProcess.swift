import Foundation
import Darwin

public enum AgentRunError: LocalizedError {
    case wrongSession, oversizedEvent, incomplete, exited(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .wrongSession: return String(localized: "会话 ID 不匹配，已停止以保护原会话。")
        case .oversizedEvent: return String(localized: "命令行返回的单条事件过大。")
        case .incomplete: return String(localized: "没有收到完整的会话信息，请检查 CLI 版本和登录状态。")
        case .exited(let status, let error): return "CLI · \(status)\n\(error)"
        }
    }
}

/// One CLI process. It serves a single turn, or several turns of one conversation when the caller keeps it.
/// stdin carries the prompt verbatim, never through a shell.
public final class AgentProcess: @unchecked Sendable {
    private let process = Process()
    // Install the exit observer before launch. Both the pipe reader and cancellation
    // can then wait for the same exit, even if a short-lived child has already exited.
    private let exited = DispatchGroup()
    private let input = Pipe(), output = Pipe()
    private var diagnostics: FileHandle?
    private var started = false
    // The protocol state below is confined to this queue: warm-up, then one turn after another.
    private let queue = DispatchQueue(label: "orkyn.agent-process", qos: .userInitiated)
    private var channel: AgentPermissionChannel?
    private var rpc: AgentRPC?
    /// Output that was read but not handled yet, and the start of an unfinished line.
    private var backlog = Data(), partial = Data()

    public init() {}

    fileprivate func pauseSignal(_ paused: Bool) -> Bool {
        guard process.isRunning else { return false }
        let pid = process.processIdentifier
        guard pid > 1 else { return false }
        return kill(getpgid(pid) == pid ? -pid : pid, paused ? SIGSTOP : SIGCONT) == 0
    }

    public func cancel() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
            if process.isRunning { kill(target, SIGKILL) }
        }
    }

    /// Keep the checkout reserved until a cancelled CLI has actually stopped.
    func cancelAndWait() async {
        cancel()
        await withCheckedContinuation { completion in
            exited.notify(queue: .global()) { completion.resume() }
        }
    }

    public static var environment: [String: String] {
        ["PATH": CLIAgentDiscovery.defaultSearchPaths().joined(separator: ":")]
    }

    private func start(_ launch: AgentLaunch, interactive: Bool) throws {
        // An unlinked fd prevents stderr backpressure and never mixes diagnostics into JSON.
        guard let file = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(file) }
        let fd = dup(fileno(file))
        guard fd >= 0 else { throw POSIXError(.EIO) }
        diagnostics = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        process.standardError = diagnostics
        process.standardInput = input
        process.standardOutput = output
        process.currentDirectoryURL = URL(fileURLWithPath: launch.directory, isDirectory: true)
        process.executableURL = URL(fileURLWithPath: launch.executable)
        let provider = launch.provider
        var env = ProcessInfo.processInfo.environment.merging(Self.environment) { _, rhs in rhs }
        if provider == .claude && !launch.claudeEnvironment.isEmpty { ClaudeAccounts.merge(launch.claudeEnvironment, into: &env) }
        if provider == .codex, let home = launch.codexHome { env = BotProfiles.environment(for: home, inheriting: env) }
        if provider == .gemini, let home = launch.geminiHome { env = GeminiProfiles.environment(for: home, inheriting: env) }
        process.arguments = provider.arguments(resuming: launch.remoteID, interactive: interactive,
                                               model: launch.model, effort: launch.effort)
        if provider == .claude, interactive, launch.duty == nil {
            process.arguments! += ClaudeBranch.arguments(launch)
            // Lets the user take back what Claude edits from here on.
            env[ClaudeControl.checkpoints] = "1"
        }
        if let duty = launch.duty {
            // Never start a shift without its limits.
            guard provider == .claude, interactive, let tools = AgentTools.command(launch.session) else {
                throw BotRuntime.Failure("A shift needs Claude Code and a running Orkyn with agent tools switched on.")
            }
            process.arguments! += duty.arguments(tools: tools)
        } else if interactive, let tools = AgentTools.command(launch.session) {
            process.arguments! += AgentTools.arguments(provider, tools)
        }
        if provider == .gemini && interactive { env["NO_BROWSER"] = "true" }
        provider.prepare(&env)
        process.environment = env
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do {
            try process.run()
            started = true
        } catch {
            process.terminationHandler = nil
            exited.leave()
            throw error
        }
    }

    /// Starts the CLI and opens the conversation before there is a prompt.
    func warm(_ launch: AgentLaunch, session: AgentSession, database: SQLiteDB) throws {
        try start(launch, interactive: true)
        queue.async { [self] in
            let channel = AgentPermissionChannel(sql: database, turn: "", directory: launch.directory, writer: input.fileHandleForWriting)
            channel.unattended = launch.duty != nil
            self.channel = channel
            guard launch.provider != .claude else { return }
            do {
                let rpc = try AgentRPC(session: session, prompt: nil, channel: channel)
                let ended = try read(until: { rpc.ready }, wait: { try rpc.awaitHandshake($0) }) { _ = try rpc.receive($0) }
                if ended { throw AgentRunError.incomplete }
                self.rpc = rpc
            } catch { cancel() }
        }
    }

    /// Consumes what an idle CLI printed. Anything that belongs to a turn it started by itself makes it unusable:
    /// its output could be mistaken for the next answer.
    func isReusable() -> Bool {
        queue.sync {
            guard process.isRunning, let channel, !channel.hasBackgroundTasks else { return false }
            let reader = output.fileHandleForReading
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            backlog = partial + backlog
            partial = Data()
            while poll(&fd, 1, 0) > 0 {
                let chunk = reader.availableData
                if chunk.isEmpty { return false }
                backlog.append(chunk)
            }
            guard let end = backlog.lastIndex(of: 10) else { return true }
            let lines = backlog[...end].split(separator: 10)
            backlog = Data(backlog[backlog.index(after: end)...])
            return !lines.contains { line in
                guard let frame = try? JSONSerialization.jsonObject(with: Data(line)) as? AgentJSON else { return false }
                if rpc != nil { return frame["id"] != nil && frame["method"] != nil }
                return ["assistant", "user", "stream_event", "result", "control_request"].contains(frame["type"] as? String ?? "")
            }
        }
    }

    /// Returns `true` at the end of the output, or `false` once `done` holds after a line.
    private func read(until done: () -> Bool, wait: (FileHandle) throws -> Void, _ handle: (Data) throws -> Void) throws -> Bool {
        let limit = 16 * 1024 * 1024
        let reader = output.fileHandleForReading
        while true {
            var chunk = backlog
            backlog = Data()
            if chunk.isEmpty {
                try wait(reader)
                chunk = reader.availableData
            }
            if chunk.isEmpty {
                let last = partial
                partial = Data()
                if !last.isEmpty { try handle(last) }
                return true
            }
            var start = chunk.startIndex
            for i in chunk.indices where chunk[i] == 10 {
                partial.append(chunk[start..<i])
                if partial.count > limit { throw AgentRunError.oversizedEvent }
                let line = partial
                partial = Data()
                start = i + 1
                try handle(line)
                if done() {
                    backlog = Data(chunk[start...])
                    return false
                }
            }
            partial.append(chunk[start...])
            if partial.count > limit { throw AgentRunError.oversizedEvent }
        }
    }

    /// `message` identifies the prompt in the CLI's own records. Claude Code ignores one that it has seen before.
    /// With `keep`, a finished turn leaves the CLI running for the next one. Check `isReusable` before using it again.
    public func run(executable: String, session: AgentSession, directory: String,
                    prompt: String, database: SQLiteDB? = nil, turn: String? = nil,
                    claudeEnvironment: [String: String] = [:], codexHome: String? = nil,
                    geminiHome: String? = nil, keep: Bool = false, message: UUID? = nil) throws -> AsyncThrowingStream<AgentEvent, Error> {
        let provider = session.provider
        let interactive = database != nil && turn != nil
        let managed = provider == .claude && !claudeEnvironment.isEmpty
        let keep = keep && interactive && !managed
        if !started {
            var launch = AgentLaunch(session, executable: executable, directory: directory)
            launch.claudeEnvironment = claudeEnvironment
            launch.codexHome = codexHome
            launch.geminiHome = geminiHome
            try start(launch, interactive: interactive)
        }
        let writer = input.fileHandleForWriting
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { self?.cancel() }
            }
            queue.async { [self] in
                var kept = false
                defer { if !kept { try? writer.close() } }
                do {
                    if let database, let turn {
                        let channel = channel ?? AgentPermissionChannel(sql: database, turn: turn, directory: directory, writer: writer)
                        channel.attach(turn: turn, keepsWriter: keep)
                        // Also without a warm start. A question that nobody sees would hold the shift up forever.
                        channel.unattended = session.duty != nil
                        self.channel = channel
                        channel.records = AgentHandoff.records(in: session.entries.filter { $0.kind == .user }.map(\.text) + [prompt])
                        // A managed key may have to repeat the turn with another key, so its turns take no additions.
                        channel.steer = managed ? nil : provider == .claude ? { [unowned channel] id, text in
                            guard channel.begun else { return false }
                            try channel.send(AgentPermissionChannel.claudeAddition(id, text))
                            return true
                        } : provider == .codex ? { [weak self] id, text in try self?.rpc?.steer(id, text) ?? false } : nil
                    }
                    if let channel, provider != .claude {
                        if let rpc {
                            guard let id = rpc.session else { throw AgentRunError.incomplete }
                            continuation.yield(.session(id, name: rpc.name))
                            try rpc.begin(prompt)
                        } else {
                            rpc = try AgentRPC(session: session, prompt: prompt, channel: channel)
                        }
                    } else {
                        let data = provider == .claude ? try AgentPermissionChannel.claudeMessage(prompt, id: message) : Data(AgentAttachments.wire(prompt, attached: false, in: AgentAttachments.folder).text.utf8)
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer { if !interactive { try? writer.close() } }
                            try? writer.write(contentsOf: data)
                        }
                    }
                    var billing = ClaudeBilling(previousUSD: session.remoteID == nil ? 0 : session.claudeThreadUSD ?? 0)
                    let ended = try read(until: { [channel] in keep && channel?.closed == true && channel?.hasBackgroundTasks == false }, wait: { reader in
                        try rpc?.awaitHandshake(reader)
                        try channel?.waitForOutput(reader)
                    }) { line in
                        if managed {
                            billing.inspect(line)
                            if billing.synthetic { return }
                        }
                        if let rpc {
                            for event in try rpc.receive(line) { continuation.yield(event) }
                        } else {
                            let open = channel?.closed == false
                            let goesOn = try channel?.receiveClaude(line) { continuation.yield($0) } ?? false
                            // Keep late child telemetry, without treating another result as the main answer.
                            for event in provider.events(line: line) where !goesOn || event != .done {
                                if keep && !open {
                                    guard channel?.hasBackgroundTasks == true else { continue }
                                    switch event {
                                    case .childStatus, .child, .tool(_, _, _, _, .some): break
                                    default: continue
                                    }
                                }
                                continuation.yield(event)
                            }
                        }
                        if keep, let channel, channel.closed, channel.hasBackgroundTasks { try? writer.close() }
                    }
                    if !ended {
                        kept = true
                        continuation.finish()
                        return
                    }
                    exited.wait()
                    if billing.retryable { throw ClaudeAccounts.Failure.balance }
                    if managed && billing.drained { throw ClaudeAccounts.Failure.drained(session: billing.session) }
                    if process.terminationStatus != 0 {
                        if managed { throw AgentRunError.exited(process.terminationStatus, "Claude Code") }
                        guard let diagnostics else { throw AgentRunError.incomplete }
                        let size = try diagnostics.seekToEnd()
                        try diagnostics.seek(toOffset: size - min(size, 2048))
                        let data = try diagnostics.read(upToCount: 2048) ?? Data()
                        throw AgentRunError.exited(process.terminationStatus, String(decoding: data, as: UTF8.self))
                    }
                    continuation.finish()
                } catch {
                    cancel()
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

/// The host owns the Process, never a PID read from disk. A late poll cannot suspend a reused CLI.
final class AgentPause: @unchecked Sendable {
    private let lock = NSLock()
    private let process: AgentProcess
    private var suspended = false
    private var finished = false

    init(process: AgentProcess) { self.process = process }

    func apply(_ value: Bool) {
        lock.withLock {
            if !finished, suspended != value, process.pauseSignal(value) { suspended = value }
        }
    }

    func finish() {
        lock.withLock {
            if suspended { _ = process.pauseSignal(false); suspended = false }
            finished = true
        }
    }
}
