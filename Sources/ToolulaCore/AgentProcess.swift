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

/// One CLI invocation per user turn. stdin carries the prompt verbatim, never through a shell.
public final class AgentProcess: Sendable {
    private let process = Process()
    // Install the exit observer before launch. Both the pipe reader and cancellation
    // can then wait for the same exit, even if a short-lived child has already exited.
    private let exited = DispatchGroup()

    public init() {}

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

    public func run(executable: String, session: AgentSession, directory: String,
                    prompt: String, database: SQLiteDB? = nil, turn: String? = nil,
                    claudeEnvironment: [String: String] = [:], codexHome: String? = nil,
                    geminiHome: String? = nil) throws -> AsyncThrowingStream<AgentEvent, Error> {
        let input = Pipe(), output = Pipe()
        // An unlinked fd prevents stderr backpressure and never mixes diagnostics into JSON.
        guard let file = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(file) }
        let fd = dup(fileno(file))
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let diagnostics = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        process.standardError = diagnostics
        process.standardInput = input
        process.standardOutput = output
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.executableURL = URL(fileURLWithPath: executable)
        let provider = session.provider
        let interactive = database != nil && turn != nil
        var env = ProcessInfo.processInfo.environment.merging(Self.environment) { _, rhs in rhs }
        let managed = provider == .claude && !claudeEnvironment.isEmpty
        if managed { ClaudeAccounts.merge(claudeEnvironment, into: &env) }
        if provider == .codex, let codexHome { env = BotProfiles.environment(for: codexHome, inheriting: env) }
        if provider == .gemini, let geminiHome { env = GeminiProfiles.environment(for: geminiHome, inheriting: env) }
        process.arguments = provider.arguments(resuming: session.remoteID, interactive: interactive, model: session.model)
        if provider == .gemini && interactive { env["NO_BROWSER"] = "true" }
        process.environment = env
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            exited.leave()
            throw error
        }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { self?.cancel() }
            }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { try? writer.close() }
                do {
                    let channel: AgentPermissionChannel?
                    if let database, let turn {
                        channel = AgentPermissionChannel(sql: database, turn: turn, directory: directory, writer: writer)
                    } else { channel = nil }
                    let rpc: AgentRPC?
                    if let channel, provider != .claude {
                        rpc = try AgentRPC(session: session, prompt: prompt, channel: channel)
                    } else {
                        rpc = nil
                        let data = provider == .claude ? try AgentPermissionChannel.claudeMessage(prompt) : Data(prompt.utf8)
                        DispatchQueue.global().async {
                            defer { if !interactive { try? writer.close() } }
                            try? writer.write(contentsOf: data)
                        }
                    }
                    var billing = ClaudeBilling(previousUSD: session.remoteID == nil ? 0 : session.claudeThreadUSD ?? 0)
                    func receive(_ line: Data) throws {
                        if managed {
                            billing.inspect(line)
                            if billing.synthetic { return }
                        }
                        if let rpc {
                            for event in try rpc.receive(line) { continuation.yield(event) }
                        } else {
                            try channel?.receiveClaude(line)
                            for event in provider.events(line: line) { continuation.yield(event) }
                        }
                    }
                    let reader = output.fileHandleForReading
                    var pending = Data()
                    while true {
                        try rpc?.awaitHandshake(reader)
                        try channel?.waitForOutput(reader)
                        let chunk = reader.availableData
                        var start = chunk.startIndex
                        for i in chunk.indices where chunk[i] == 10 {
                            pending.append(chunk[start..<i])
                            if pending.count > 16 * 1024 * 1024 { throw AgentRunError.oversizedEvent }
                            try receive(pending)
                            pending.removeAll(keepingCapacity: true)
                            start = i + 1
                        }
                        pending.append(chunk[start...])
                        if pending.count > 16 * 1024 * 1024 { throw AgentRunError.oversizedEvent }
                        if chunk.isEmpty { break }
                    }
                    if !pending.isEmpty { try receive(pending) }
                    exited.wait()
                    if billing.retryable { throw ClaudeAccounts.Failure.balance }
                    if managed && billing.drained { throw ClaudeAccounts.Failure.drained(session: billing.session) }
                    if process.terminationStatus != 0 {
                        if managed { throw AgentRunError.exited(process.terminationStatus, "Claude Code") }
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
