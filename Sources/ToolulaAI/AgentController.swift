import SwiftUI
import ToolulaCore

/// Shared between panes and retained across tab switches, so there is only one writer per conversation.
@MainActor
final class AgentController: ObservableObject {
    @Published private(set) var session: AgentSession
    @Published private(set) var terminal: TerminalSession?
    @Published private(set) var stopping = false
    @Published var warning: String?
    @Published var draft = ""
    private let database: ToolulaDatabase
    private let directory: String
    private var observation: Task<Void, Never>?
    private let injectedExecutable: String?
    @Published private(set) var queued = false
    @Published private(set) var waitingCredit = false
    @Published private(set) var awaitingApproval = false
    var requireApproval: Bool {
        get { session.requireApproval == true }
        set {
            guard !session.busy else { return }
            do { session = try AgentRuntime(store: database).setConfirmation(newValue, for: session) }
            catch { warning = error.localizedDescription }
        }
    }
    private let executable: String?

    init(session: AgentSession, database: ToolulaDatabase, directory: String, executable: String? = nil) {
        self.session = session
        self.database = database
        self.directory = directory
        self.injectedExecutable = executable
        self.executable = executable ?? session.provider.executable
        if session.busy { observeTurn() }
    }

    var installed: Bool { executable != nil }

    func setModel(_ model: String?) {
        guard !session.busy, terminal == nil else { return }
        do { session = try AgentRuntime(store: database).setModel(model, for: session) }
        catch { warning = error.localizedDescription }
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            try database.saveAgentSession(session)
            return true
        } catch {
            warning = error.localizedDescription
            return false
        }
    }

    func send() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, installed, !session.busy, observation == nil, terminal == nil else { return }
        warning = nil
        let runtime = AgentRuntime(store: database)
        do {
            if let injectedExecutable {
                // In-process fixture for tests with a private database and a scripted CLI.
                session = try runtime.submit(session, prompt: prompt, requireApproval: requireApproval, launch: {})
                Task {
                    do { try await runtime.drain(executable: injectedExecutable) }
                    catch { warning = error.localizedDescription }
                }
            } else {
                session = try runtime.submit(session, prompt: prompt, requireApproval: requireApproval)
            }
            draft = ""
            queued = !requireApproval
            waitingCredit = false
            awaitingApproval = requireApproval
            observeTurn()
        } catch {
            warning = error.localizedDescription
        }
    }

    private func observeTurn() {
        let id = session.id
        let tree = session.worktreeId
        let db = database
        let runtime = AgentRuntime(store: db)
        observation = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let (current, status) = try await Task.detached(priority: .userInitiated) {
                        try runtime.recover()
                        let status = try runtime.active().first { $0.id == id }?.state
                        return (try db.agentSession(id: id, worktreeId: tree), status)
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    guard let current else {
                        self.warning = String(localized: "无法在当前工作区中找到此会话。")
                        self.session.interrupt()
                        self.observation = nil
                        self.stopping = false
                        return
                    }
                    self.session = current
                    self.waitingCredit = status == .waitingCredit
                    self.queued = status == .queued
                    self.awaitingApproval = status == .awaitingApproval
                    if status == .stopping { self.stopping = true }
                    if !current.busy {
                        self.stopping = false
                        self.observation = nil
                        return
                    }
                } catch {
                    self?.warning = error.localizedDescription
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func detach() {
        observation?.cancel()
        observation = nil
        if terminal != nil { stop() }
    }

    func stop() {
        if observation != nil {
            do {
                try AgentRuntime(store: database).cancel(session.id)
                stopping = true
            } catch {
                warning = error.localizedDescription
            }
        }
        if let terminal {
            stopping = true
            TerminalManager.shared.closeSession(handle: terminal.handle)
        }
    }

    func openTerminal() {
        guard let id = session.remoteID, let executable, !session.busy, terminal == nil, observation == nil else { return }
        warning = nil
        do {
            var environment = AgentProcess.environment
            if session.provider == .claude {
                environment.merge(try ClaudeAccounts(database).terminalEnvironment()) { _, value in value }
            }
            if session.provider == .gemini, let profile = session.geminiProfile,
               let home = try GeminiProfiles(layout: CoreBridge.shared.layout).home(for: profile) {
                environment.merge(GeminiProfiles.environment(for: home.path, inheriting: [:])) { _, value in value }
            }
            // A thread moved to another Codex identity lives in that identity's home.
            if session.provider == .codex, let profile = session.codexProfile, profile != "default" {
                let home = try BotProfiles(layout: CoreBridge.shared.layout).home(for: profile)
                environment.merge(BotProfiles.environment(for: home.path, inheriting: [:])) { _, value in value }
            }
            session = try AgentRuntime(store: database).reserveTerminal(session)
            let tty = try TerminalManager.shared.createSession(
                worktreeId: session.worktreeId, workDir: directory, title: session.provider.name,
                shell: executable, arguments: session.provider.terminalArguments(resuming: id, model: session.model),
                extraEnv: environment
            )
            terminal = tty
            Task {
                while tty.info.running { try? await Task.sleep(for: .milliseconds(150)) }
                let code = tty.info.exitCode ?? -1
                let failed = code != 0 && !stopping
                if failed {
                    let diagnostic = tty.screenText?.split(separator: "\n").suffix(6).joined(separator: "\n") ?? ""
                    if !diagnostic.isEmpty { warning = String(diagnostic.suffix(900)) }
                }
                session.entries.append(AgentEntry(.terminal, failed ? "CLI · \(code)" : "", succeeded: !failed))
                TerminalManager.shared.closeSession(handle: tty.handle)
                terminal = nil
                stopping = false
                session.releaseTerminal()
                persist()
            }
        } catch {
            if session.terminalOwner == getpid() {
                session.releaseTerminal()
                persist()
            }
            warning = error.localizedDescription
        }
    }

    func refreshExternalTurn() {
        guard terminal == nil, observation == nil else { return }
        do {
            if let latest = try database.agentSession(id: session.id, worktreeId: session.worktreeId) {
                session = latest
                if session.busy { observeTurn() }
            }
        } catch { warning = error.localizedDescription }
    }
}

@MainActor
final class AgentWorkspace {
    static let shared = AgentWorkspace()
    private var controllers: [UUID: AgentController] = [:]
    private var pendingClose: [UUID: Task<Void, Never>] = [:]

    private var observedVersions: [UUID: Double] = [:]
    var openSessionIDs: [UUID] { Array(controllers.keys) }

    func refreshExternalTurns(_ versions: [UUID: Double]) {
        for (id, version) in versions where version != observedVersions[id] {
            controllers[id]?.refreshExternalTurn()
        }
        observedVersions = versions
    }

    func controller(id: UUID, worktree: WorktreeRecord) throws -> AgentController? {
        if let cached = controllers[id] {
            guard cached.session.worktreeId == worktree.id else { return nil }
            pendingClose.removeValue(forKey: id)?.cancel()
            return cached
        }
        guard let db = CoreBridge.shared.database,
              let session = try db.agentSession(id: id, worktreeId: worktree.id) else { return nil }
        let controller = AgentController(session: session, database: db, directory: worktree.path)
        controllers[id] = controller
        return controller
    }

    func close(_ id: UUID) {
        guard let controller = controllers[id] else { return }
        controller.detach()
        if controller.terminal != nil {
            pendingClose[id]?.cancel()
            pendingClose[id] = Task {
                while controller.session.busy && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled else { return }
                if controllers[id] === controller { controllers[id] = nil }
                pendingClose[id] = nil
            }
        } else {
            controllers[id] = nil
        }
    }

    func detachAll() {
        for controller in controllers.values { controller.detach() }
    }
}
