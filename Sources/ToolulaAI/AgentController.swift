import SwiftUI
import ToolulaCore

/// Shared between panes and retained across tab switches, so there is only one writer per conversation.
@MainActor
final class AgentController: ObservableObject {
    @Published private(set) var session: AgentSession
    @Published private(set) var terminal: TerminalSession?
    @Published private(set) var stopping = false
    @Published var warning: String?
    @Published var pendingTransfer: FleetTransfer?
    @Published var draft = "" {
        didSet {
            if oldValue.isEmpty, !draft.isEmpty { warmUp() }
            if oldValue != draft { UnsentText.save(draft, draftName) }
        }
    }
    /// The first message belongs to the start page: its conversation is a new one after every launch.
    private var draftName: String { session.prepared == true ? UnsentText.start : session.id.uuidString }
    /// Go along with the draft.
    @Published var pictures: [AgentAttachments.Picture] = [] {
        didSet { if oldValue.isEmpty, !pictures.isEmpty { warmUp() } }
    }
    /// Pictures that are still being copied. Sending waits for them.
    private var copying = 0
    private var afterCopying: (() -> Void)?
    private var host: Process?
    private let database: ToolulaDatabase
    private let directory: String
    var root: String { directory }
    private var observation: Task<Void, Never>?
    private let injectedExecutable: String?
    @Published private(set) var queued = false
    @Published private(set) var queueTitle: LocalizedStringKey = "排队中"
    @Published private(set) var waitingCredit = false
    @Published private(set) var awaitingApproval = false
    /// Written while the agent works.
    @Published private(set) var queue: [AgentRuntime.Queued] = []
    var requireApproval: Bool {
        get { session.requireApproval == true }
        set {
            guard !session.busy else { return }
            do {
                session = try AgentRuntime(store: database).setConfirmation(newValue, for: session)
                AgentSignal.post(session.id)
            }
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
        if session.prepared != true { draft = UnsentText.load(session.id.uuidString) }
        reloadQueue()
        if session.busy { observeTurn() }
    }

    var installed: Bool { executable != nil }

    func setModel(_ model: String?, effort: String? = nil) {
        guard !session.busy, terminal == nil else { return }
        do {
            session = try AgentRuntime(store: database).setModel(model, effort: effort, for: session)
            AgentSignal.post(session.id)
            warmUp()
        } catch { warning = error.localizedDescription }
    }

    func setPlanning(_ on: Bool) {
        guard !session.busy, terminal == nil, session.provider == .claude else { return }
        do {
            session = try AgentRuntime(store: database).setPlanning(on, for: session)
            AgentSignal.post(session.id)
            warmUp()
        } catch { warning = error.localizedDescription }
    }

    /// A conversation that goes on from before this message. With `plan`, Claude's edits since then are taken back first.
    func branch(before entry: AgentEntry, restoring plan: AgentRuntime.Rewind? = nil) async -> AgentSession? {
        guard !session.busy, terminal == nil else { return nil }
        warning = nil
        let session = session, runtime = AgentRuntime(store: database), root = directory
        if plan != nil {
            // An idle CLI would go on with what it remembers of the files.
            coolDown()
            for _ in 0..<150 where host?.isRunning == true { try? await Task.sleep(for: .milliseconds(20)) }
        }
        do {
            return try await Task.detached(priority: .userInitiated) {
                if let plan { try runtime.rewind(session, to: entry.id, expecting: plan) }
                return try runtime.branch(session, before: entry.id, restored: (plan?.files ?? []).map { AgentPath.short($0, root: root) })
            }.value
        } catch {
            warning = error.localizedDescription
            return nil
        }
    }

    func rewindPreview(_ entry: AgentEntry) async throws -> AgentRuntime.Rewind? {
        let session = session, runtime = AgentRuntime(store: database)
        return try await Task.detached(priority: .userInitiated) { try runtime.rewindPreview(session, to: entry.id) }.value
    }

    /// Starts the CLI while the user is still typing, so the first message does not wait for it.
    /// Failing is harmless: sending then starts the CLI as usual.
    func warmUp() {
        guard injectedExecutable == nil, installed, !session.busy, terminal == nil, !requireApproval,
              host?.isRunning != true else { return }
        host = try? AgentRuntime.launchHost(session)
        if host != nil { AgentWorkspace.shared.warmed(session.id) }
    }

    /// Ends the idle helper. A turn that is still running finishes first.
    func coolDown() {
        if let host, host.isRunning { host.terminate() }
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

    // MARK: Queue

    /// Only a turn that is under way can take a message.
    var canSteer: Bool { session.provider.steers && session.busy && terminal == nil && !queued && !waitingCredit && !stopping && !(awaitingApproval && requireApproval) }

    private func reloadQueue() {
        guard let latest = try? AgentRuntime(store: database).queue(session.id), latest != queue else { return }
        queue = latest
    }

    private func change(_ action: (AgentRuntime) throws -> Void) {
        do { try action(AgentRuntime(store: database)) } catch { warning = error.localizedDescription }
        reloadQueue()
    }

    func attach(_ copy: @escaping @Sendable (URL) throws -> ([AgentAttachments.Picture], [String])) {
        copying += 1
        Task {
            do {
                let (found, references) = try await Task.detached(priority: .userInitiated) { try copy(AgentAttachments.folder) }.value
                let room = max(0, AgentAttachments.limit - pictures.count)
                pictures += found.prefix(room)
                if found.count > room { warning = String(localized: "一条消息最多附 \(String(AgentAttachments.limit)) 张图片。") }
                if !references.isEmpty {
                    draft += (draft.isEmpty || draft.last?.isWhitespace == true ? "" : " ") + references.joined(separator: " ") + " "
                }
            } catch { warning = error.localizedDescription }
            copying -= 1
            if copying == 0, let next = afterCopying { afterCopying = nil; next() }
        }
    }

    /// With `now`, the agent reads it before its next step instead of after this turn.
    func enqueue(now: Bool = false) {
        if copying > 0 { return afterCopying = { [weak self] in self?.enqueue(now: now) } }
        guard session.busy, terminal == nil, !stopping, !message.isEmpty else { return }
        change { try $0.addToQueue(session.id, text: message, steer: now && canSteer); draft = ""; pictures = [] }
    }

    func steer(_ item: AgentRuntime.Queued) { change { try $0.steer(item.id) } }
    func discard(_ item: AgentRuntime.Queued) { change { _ = try $0.takeFromQueue(item.id) } }

    /// Back into the field. What is already written there stays.
    func edit(_ item: AgentRuntime.Queued) {
        change { if let text = try $0.takeFromQueue(item.id) { load(text) } }
    }

    func releaseQueue() {
        change { try $0.releaseQueue(session.id) }
        refreshExternalTurn()
    }

    /// Without `text`, what is in the field.
    func send(_ text: String? = nil) {
        if text == nil, copying > 0 { return afterCopying = { [weak self] in self?.send() } }
        if text == nil, session.busy { return enqueue() }
        let prompt = text ?? message
        guard !prompt.isEmpty, installed, !session.busy, observation == nil, terminal == nil else { return }
        warning = nil
        let runtime = AgentRuntime(store: database)
        let written = draftName
        do {
            if let injectedExecutable {
                // In-process fixture for tests with a private database and a scripted CLI.
                session = try runtime.submit(session, prompt: prompt, requireApproval: requireApproval, takingOver: pendingTransfer, launch: {})
                Task {
                    do { try await runtime.drain(executable: injectedExecutable) }
                    catch { warning = error.localizedDescription }
                }
            } else {
                // The warm helper claims the turn at once. Another helper follows in case it is gone.
                let warm = host?.isRunning == true
                session = try runtime.submit(session, prompt: prompt, requireApproval: requireApproval, takingOver: pendingTransfer, launch: {
                    guard warm else { return try AgentRuntime.launchDrain() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { try? AgentRuntime.launchDrain() }
                })
            }
            pendingTransfer = nil
            if session.duty == nil { MemoryStore.shared.offerSharing() }
            if text == nil { draft = ""; pictures = []; UnsentText.save("", written) }
            queued = !requireApproval
            queueTitle = "排队中"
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
        let signal = AgentSignal(id, every: .milliseconds(250))
        observation = Task { [weak self] in
            var ticks = signal.ticks.makeAsyncIterator()
            while !Task.isCancelled {
                do {
                    let (current, turn) = try await Task.detached(priority: .userInitiated) {
                        try runtime.recover()
                        let turn = try runtime.active().first { $0.id == id }
                        return (try db.agentSession(id: id, worktreeId: tree), turn)
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    guard let current else {
                        self.warning = String(localized: "无法在当前工作区中找到此会话。")
                        self.session.interrupt()
                        self.observation = nil
                        self.stopping = false
                        return
                    }
                    let status = turn?.state
                    self.session = current
                    self.reloadQueue()
                    if let turn, status == .queued, self.queueTitle != turn.displayTitle { self.queueTitle = turn.displayTitle }
                    self.waitingCredit = status == .waitingCredit
                    self.queued = status == .queued
                    self.awaitingApproval = status == .awaitingApproval
                    if status == .stopping { self.stopping = true }
                    if !current.busy {
                        self.stopping = false
                        self.observation = nil
                        self.warmUp()
                        return
                    }
                } catch {
                    self?.warning = error.localizedDescription
                }
                await ticks.next()
            }
        }
    }

    func detach() {
        observation?.cancel()
        observation = nil
        if terminal != nil { stop() }
        coolDown()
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

    private var fetchingKey = false

    func openTerminal() {
        guard let id = session.ownRemoteID, let executable, !session.busy, terminal == nil, observation == nil else { return }
        warning = nil
        if let host, host.isRunning {
            // Two CLIs must not hold the same conversation.
            coolDown()
            Task {
                for _ in 0..<150 where host.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                if host.isRunning { warning = String(localized: "上一个命令行进程还没有退出，请稍后再试。") } else { openTerminal() }
            }
            return
        }
        let accounts = ClaudeAccounts(database)
        guard session.provider == .claude, accounts.managesTerminal else { return openTerminal(id, executable, keys: [:]) }
        guard !fetchingKey else { return }
        fetchingKey = true
        Task {
            defer { fetchingKey = false }
            do {
                let keys = try await KeychainItems.load { try accounts.terminalEnvironment() }
                guard !session.busy, terminal == nil, observation == nil else { return }
                openTerminal(id, executable, keys: keys)
            } catch { warning = error.localizedDescription }
        }
    }

    private func openTerminal(_ id: UUID, _ executable: String, keys: [String: String]) {
        do {
            var environment = AgentProcess.environment
            environment.merge(keys) { _, value in value }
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
                shell: executable, arguments: session.provider.terminalArguments(resuming: id, named: session.remoteName, model: session.model, effort: session.effort),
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
        reloadQueue()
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

    private var warmOrder: [UUID] = []

    /// Each idle CLI uses a few hundred megabytes. Keep only the most recent ones.
    func warmed(_ id: UUID) {
        warmOrder.removeAll { $0 == id }
        warmOrder.append(id)
        while warmOrder.count > 3 { controllers[warmOrder.removeFirst()]?.coolDown() }
    }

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

    /// For a workspace that is gone.
    func close(in tree: String) { controllers.filter { $0.value.session.worktreeId == tree }.keys.forEach(close) }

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
