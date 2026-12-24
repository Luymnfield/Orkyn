import Foundation

/// Everything that decides whether a running CLI can serve a turn. A mismatch starts a new one.
struct AgentLaunch: Equatable {
    let session: UUID
    let provider: NativeAgent
    let executable: String
    let directory: String
    var remoteID: UUID?
    let model: String?
    let effort: String?
    let duty: AgentDuty?
    var planning: Bool
    var fork: String?
    var claudeEnvironment: [String: String] = [:]
    var codexHome: String?
    var geminiHome: String?

    init(_ session: AgentSession, executable: String, directory: String) {
        self.session = session.id
        provider = session.provider
        remoteID = session.remoteID
        model = session.model
        effort = session.effort
        duty = session.duty
        planning = session.planning == true
        fork = session.fork
        self.executable = executable
        self.directory = directory
    }
}

/// Keeps one conversation's CLI running between turns, as an interactive CLI does.
/// It holds no turn, checkout or capacity. A CLI that does not match the next turn exactly is never used.
final class AgentStandby {
    private var process: AgentProcess?
    private var launch: AgentLaunch?
    private var lastEntry: UUID?
    private var served = false
    private var rejected: AgentLaunch?

    var usable: Bool { process?.isReusable() ?? false }

    func take(_ wanted: AgentLaunch, after entry: UUID?) async -> AgentProcess? {
        guard let process else { return nil }
        if launch == wanted, lastEntry == entry, process.isReusable() {
            self.process = nil
            return process
        }
        await retire()
        return nil
    }

    func keep(_ process: AgentProcess, launch: AgentLaunch, session: AgentSession) {
        self.process = process
        self.launch = launch
        self.launch?.remoteID = session.remoteID
        // The user may have agreed to the plan in this turn, and a branch is an ordinary conversation from now on.
        self.launch?.planning = session.planning == true
        self.launch?.fork = session.fork
        lastEntry = session.entries.last?.id
        served = true
        rejected = nil
    }

    func prepare(_ wanted: AgentLaunch?, session: AgentSession, database: SQLiteDB) async {
        if process != nil, let launch, !usable, !served { rejected = launch }
        if let wanted, launch == wanted, lastEntry == session.entries.last?.id, usable { return }
        await retire()
        // Do not keep restarting a CLI that exits on its own, for example when it is signed out.
        guard let wanted, wanted != rejected else { return }
        let next = AgentProcess()
        guard (try? next.warm(wanted, session: session, database: database)) != nil else {
            rejected = wanted
            return
        }
        process = next
        launch = wanted
        lastEntry = session.entries.last?.id
        served = false
    }

    func retire() async {
        guard let old = process else { return }
        process = nil
        launch = nil
        await old.cancelAndWait()
    }
}
