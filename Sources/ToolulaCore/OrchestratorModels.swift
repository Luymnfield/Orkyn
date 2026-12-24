import Foundation

/// Execution harness powering an orchestrated worker inside an isolated worktree.
public enum AgentRunnerKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case pelorusLocal = "pelorus"
    case claudeCode = "claude"
    case codex = "codex"
    case gemini = "gemini"
    case aider = "aider"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pelorusLocal: return "Orkyn AI"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex CLI"
        case .gemini: return "Gemini CLI"
        case .aider: return "Aider"
        case .custom: return "Custom CLI"
        }
    }

    public var executableName: String? {
        switch self {
        case .pelorusLocal, .custom: return nil
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .gemini: return "gemini"
        case .aider: return "aider"
        }
    }
}

/// Discovered external CLI coding agent binary on this Mac (BYOS).
public struct CLIAgentBinary: Codable, Sendable, Identifiable, Hashable {
    public var kind: AgentRunnerKind
    public var path: String?
    public var installed: Bool { path != nil }
    public var id: String { kind.rawValue }

    public init(kind: AgentRunnerKind, path: String?) {
        self.kind = kind
        self.path = path
    }
}

/// Orchestration dispatch strategy across worktrees.
public enum FleetStrategy: String, Codable, Sendable, CaseIterable {
    /// Same prompt sent to N isolated worktrees/runners to compare diffs and adopt the best solution.
    case raceBranches = "race"
    /// Distinct tasks/sub-slices fanned out across N child worktrees in parallel.
    case parallelTasks = "parallel"
}

public enum FleetRunStatus: String, Codable, Sendable, CaseIterable {
    case running
    case needsReview = "needs-review"
    case completed
    case archived
}

public enum FleetWorkerStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case running
    case needsUser = "needs-user"
    case inReview = "in-review"
    case merged
    case discarded
    case failed
}

/// A multi-agent orchestration run anchored on a project and parent worktree.
public struct FleetRunRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var prompt: String
    public var projectId: String
    public var parentWorktreeId: String
    public var strategy: FleetStrategy
    public var status: FleetRunStatus
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = "fleet_" + UUID().uuidString.prefix(8).lowercased(),
        title: String,
        prompt: String,
        projectId: String,
        parentWorktreeId: String,
        strategy: FleetStrategy = .raceBranches,
        status: FleetRunStatus = .running,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.projectId = projectId
        self.parentWorktreeId = parentWorktreeId
        self.strategy = strategy
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// A single worker executing inside an isolated Child Worktree during a Fleet run.
public struct FleetWorkerRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var runId: String
    public var name: String
    public var role: String
    public var runner: AgentRunnerKind
    public var modelId: String
    public var worktreeId: String
    public var branch: String?
    public var terminalHandle: String?
    public var conversationId: UUID?
    public var status: FleetWorkerStatus
    public var summary: String
    public var changedFileCount: Int
    public var additions: Int
    public var deletions: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = "wrk_" + UUID().uuidString.prefix(8).lowercased(),
        runId: String,
        name: String,
        role: String,
        runner: AgentRunnerKind,
        modelId: String = "",
        worktreeId: String,
        branch: String? = nil,
        terminalHandle: String? = nil,
        conversationId: UUID? = nil,
        status: FleetWorkerStatus = .queued,
        summary: String = "",
        changedFileCount: Int = 0,
        additions: Int = 0,
        deletions: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.runId = runId
        self.name = name
        self.role = role
        self.runner = runner
        self.modelId = modelId
        self.worktreeId = worktreeId
        self.branch = branch
        self.terminalHandle = terminalHandle
        self.conversationId = conversationId
        self.status = status
        self.summary = summary
        self.changedFileCount = changedFileCount
        self.additions = additions
        self.deletions = deletions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum MailboxKind: String, Codable, Sendable, CaseIterable {
    case needsYou = "needs-you"
    case approval
    case handoff
    case status
    case result
}

/// Persistent coordination message or Needs-You approval gate item from a worker or subagent.
public struct MailboxMessage: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var runId: String
    public var workerId: String?
    public var worktreeId: String?
    public var fromName: String
    public var toName: String
    public var kind: MailboxKind
    public var title: String
    public var body: String
    public var resolved: Bool
    public var resolution: String?
    public var createdAt: Date

    public init(
        id: String = "mail_" + UUID().uuidString.prefix(8).lowercased(),
        runId: String,
        workerId: String? = nil,
        worktreeId: String? = nil,
        fromName: String,
        toName: String = "coordinator",
        kind: MailboxKind,
        title: String,
        body: String,
        resolved: Bool = false,
        resolution: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.runId = runId
        self.workerId = workerId
        self.worktreeId = worktreeId
        self.fromName = fromName
        self.toName = toName
        self.kind = kind
        self.title = title
        self.body = body
        self.resolved = resolved
        self.resolution = resolution
        self.createdAt = createdAt
    }
}

/// Line additions/deletions summary for a worktree vs HEAD.
public struct DiffStat: Codable, Sendable, Hashable {
    public var filesChanged: Int
    public var additions: Int
    public var deletions: Int

    public init(filesChanged: Int = 0, additions: Int = 0, deletions: Int = 0) {
        self.filesChanged = filesChanged
        self.additions = additions
        self.deletions = deletions
    }
}

/// Outcome of adopting/merging a child worktree branch into its parent target.
public struct MergeOutcome: Codable, Sendable, Hashable {
    public var sourceWorktreeId: String
    public var targetWorktreeId: String
    public var sourceBranch: String
    public var targetBranch: String
    public var output: String
    public var removedSource: Bool

    public init(
        sourceWorktreeId: String,
        targetWorktreeId: String,
        sourceBranch: String,
        targetBranch: String,
        output: String,
        removedSource: Bool
    ) {
        self.sourceWorktreeId = sourceWorktreeId
        self.targetWorktreeId = targetWorktreeId
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.output = output
        self.removedSource = removedSource
    }
}

/// Pure-Foundation discovery & invocation helper for local CLI coding agents (`claude`, `codex`, `gemini`, `aider`).
public enum CLIAgentDiscovery {
    public static func defaultSearchPaths(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let envPaths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let extra = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.bun/bin",
            "\(home)/.opencode/bin",
            "\(home)/.grok/bin",
            "/usr/bin",
            "/Applications/Codex.app/Contents/Resources",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin"
        ]
        var seen = Set<String>()
        return (envPaths + extra).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func findExecutable(_ name: String, in searchPaths: [String] = defaultSearchPaths()) -> String? {
        let fm = FileManager.default
        for dir in searchPaths {
            let full = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }

    public static func discoverInstalled(in searchPaths: [String] = defaultSearchPaths()) -> [CLIAgentBinary] {
        let cliKinds: [AgentRunnerKind] = [.claudeCode, .codex, .gemini, .aider]
        return cliKinds.map { kind in
            let bin = kind.executableName.flatMap { findExecutable($0, in: searchPaths) }
            return CLIAgentBinary(kind: kind, path: bin)
        }
    }

    public static func shellSingleQuoted(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    public static func launchCommand(
        kind: AgentRunnerKind,
        binaryPath: String?,
        prompt: String,
        customTemplate: String? = nil
    ) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotedPrompt = shellSingleQuoted(trimmed)
        switch kind {
        case .pelorusLocal:
            return ""
        case .claudeCode:
            let exe = shellSingleQuoted(binaryPath ?? "claude")
            return trimmed.isEmpty ? exe : "\(exe) -p \(quotedPrompt)"
        case .codex:
            let exe = shellSingleQuoted(binaryPath ?? "codex")
            return trimmed.isEmpty ? exe : "\(exe) exec \(quotedPrompt)"
        case .gemini:
            let exe = shellSingleQuoted(binaryPath ?? "gemini")
            return trimmed.isEmpty ? exe : "\(exe) -p \(quotedPrompt)"
        case .aider:
            let exe = shellSingleQuoted(binaryPath ?? "aider")
            return trimmed.isEmpty ? exe : "\(exe) --yes-always --message \(quotedPrompt)"
        case .custom:
            let base = (customTemplate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty { return "echo \(quotedPrompt)" }
            if base.contains("{prompt}") {
                return base.replacingOccurrences(of: "{prompt}", with: quotedPrompt)
            }
            return trimmed.isEmpty ? base : "\(base) \(quotedPrompt)"
        }
    }
}
