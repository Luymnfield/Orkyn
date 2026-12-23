import Foundation

/// The MCP side of `Orchestration`. A coordinator and a worker see different tools.
extension Orchestration {
    private static let coordinator: Set<String> = ["agents_list", "worker_start", "worker_status", "worker_wait", "worker_send", "worker_result", "worker_stop", "worker_approve", "handoff"]
    private static let subordinate: Set<String> = ["ask_coordinator", "report_result"]
    public static let toolNames = coordinator.union(subordinate)

    public func tools(for session: UUID) throws -> [[String: Any]] {
        let settings = try settings(), me = try worker(session: session)
        var out: [[String: Any]] = []
        func add(_ name: String, _ text: String, _ properties: [String: Any] = [:], _ required: [String] = []) {
            out.append(["name": name, "description": text, "inputSchema": ["type": "object", "properties": properties, "required": required] as [String: Any]])
        }
        func text(_ about: String) -> [String: Any] { ["type": "string", "description": about] }
        let working = me != nil && me?.state != .handedOff
        // A worker that already runs can finish even after the feature was switched off.
        if working {
            add("ask_coordinator", "Ask the agent that gave you this task about something essential you cannot find out yourself. Then end your turn: the answer arrives as your next message.",
                ["question": text("One self-contained question, with the options you see")], ["question"])
            add("report_result", "Give your coordinator the final result of your task. Call it once, right before you end your turn.",
                ["result": text("Outcome, changed files, how it was checked, what is still open")], ["result"])
        }
        guard settings.enabled else { return out }
        let agents = NativeAgent.allCases.filter { !settings.excluded.contains($0) }.map(\.rawValue)
        guard !agents.isEmpty else { return out }
        let agent: [String: Any] = ["type": "string", "enum": agents]
        let model = text("Only if the user asked for one or agents_list names a better fit. Leave out for the agent's own default.")
        let effort = text("Reasoning effort, if the model has levels")
        if (me?.depth ?? 0) < settings.depth {
            add("agents_list", "List the coding agents installed on this Mac that can work for you, with their models, and the workspaces of this project.")
            add("worker_start", """
                Give a self-contained part of the task to another agent, which works in its own conversation in Orkyn. Use it when the user asks for other agents, parallel work or a second opinion. Each worker uses the user's quota, so do small things yourself.
                Returns at once. When you have started all workers, end your turn: Orkyn starts your next turn when a worker asks something or all of them are finished. Do not poll.
                Workers in the same workspace run one after another, and only after your turn ends. For parallel changes give each worker workspace "new".
                """, ["agent": agent, "title": text("A few words the user sees"),
                      "task": text("Everything the worker needs: goal, files, constraints, how to check the result. It cannot see this conversation."),
                      "workspace": text("\"new\" for a separate Git worktree from the last commit (default in Git projects), \"current\", or the name of an existing workspace of this project"),
                      "model": model, "effort": effort,
                      "context_from": ["type": "array", "items": ["type": "string"], "description": "IDs of finished workers whose results are added to the task"]] as [String: Any],
                ["agent", "title", "task"])
        }
        if try !workers(of: session).isEmpty || (me?.depth ?? 0) < settings.depth {
            add("worker_status", "Show your workers, what they are doing, their open questions and permission requests.")
            add("worker_wait", "Wait inside this turn until a worker asks something or all are finished. Prefer to end your turn instead. Not possible for workers in your own workspace.",
                ["any": ["type": "boolean", "description": "Return as soon as one worker is finished"], "minutes": ["type": "number", "description": "At most 30, default 5"]])
            add("worker_send", "Answer a worker's question, add information or give a finished worker a follow-up task in the same conversation. A busy worker reads it after its current turn.",
                ["worker": text("Worker ID"), "message": text("The message")], ["worker", "message"])
            add("worker_result", "Return the complete result of a finished worker, with its workspace and branch.", ["worker": text("Worker ID")], ["worker"])
            add("worker_stop", "Stop a worker and everything it started. Its workspace stays.", ["worker": text("Worker ID")], ["worker"])
            if settings.coordinatorApproves {
                add("worker_approve", "Answer a permission request of one of your workers. Allow only what the user's own task clearly needs. When in doubt leave it to the user, who sees the same request.",
                    ["request": text("Request ID"), "allow": ["type": "boolean"], "reason": text("Shown to the user")] as [String: Any], ["request", "allow", "reason"])
            }
        }
        if !working {
            add("handoff", "Give the whole current task to another agent or workspace, with a summary of this conversation. You get nothing back. End your turn afterwards and do not continue the task. Use it only when the user asks for it.",
                ["agent": agent, "instructions": text("What is done, what is next, what to watch out for"),
                 "workspace": text("\"current\" (default; starts after your turn ends), \"new\", or the name of an existing workspace of this project"), "model": model, "effort": effort],
                ["agent", "instructions"])
        }
        return out
    }

    /// `models` holds the lists the app has already read from each CLI.
    public func call(_ name: String, _ arguments: [String: Any], session: UUID, models: [NativeAgent: [AgentModel]] = [:]) async throws -> String {
        guard try tools(for: session).contains(where: { $0["name"] as? String == name }) else { throw Failure("This tool is not available to this conversation: \(name)") }
        func string(_ key: String) -> String { (arguments[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func optional(_ key: String) -> String? { string(key).isEmpty ? nil : string(key) }
        func agent() throws -> NativeAgent {
            guard let agent = NativeAgent(rawValue: string("agent").lowercased()) else { throw Failure("Unknown agent. Use agents_list.") }
            guard agent.executable != nil else { throw Failure("\(agent.name) is not installed on this Mac.") }
            return agent
        }
        func workspace(_ standard: Place) -> Place {
            switch string("workspace") {
            case "": return standard
            case "current": return .current
            case "new": return .new
            case let name: return .existing(name)
            }
        }
        switch name {
        case "agents_list": return try listing(session, models: models)
        case "worker_start":
            guard let source = try self.session(session.uuidString), let tree = try store.worktree(id: source.worktreeId) else { throw AgentRunError.wrongSession }
            let git = try store.project(id: tree.projectId)?.kind == .git
            let made = try start(from: session, provider: agent(), model: optional("model"), effort: optional("effort"),
                                 place: workspace(git ? .new : .current), title: string("title"), task: string("task"),
                                 context: arguments["context_from"] as? [String] ?? [])
            let shared = try self.worker(session: made.session)?.worktreeId == source.worktreeId
            return (["Worker \(made.id) started in \(made.workspace)."] + made.notes
                + [shared ? "It shares your workspace, so it begins when your turn ends." : "End your turn when you have nothing else to do. You will be told when it asks or finishes."]).joined(separator: "\n")
        case "handoff":
            let made = try handOff(from: session, provider: agent(), model: optional("model"), effort: optional("effort"),
                                   place: workspace(.current), instructions: string("instructions"))
            return (["The task now belongs to the new conversation in \(made.workspace). Tell the user and end your turn. Do not change anything any more."] + made.notes).joined(separator: "\n")
        case "worker_status": return try status(session)
        case "worker_wait":
            return try await wait(session, any: arguments["any"] as? Bool ?? false,
                                  seconds: min(max((arguments["minutes"] as? NSNumber)?.doubleValue ?? 5, 0.05), 30) * 60)
        case "worker_send":
            try send(string("worker"), string("message"), from: session)
            return "Sent. End your turn if you have nothing else to do."
        case "worker_result":
            let row = try own(string("worker"), of: session)
            guard row.string("state") != "active" else { throw Failure("This worker has not finished. End your turn; you will be told.") }
            var place = "Workspace: \(row.string("workspace") ?? "")"
            if let tree = try self.session(row.string("session_id") ?? "").flatMap({ try store.worktree(id: $0.worktreeId) }), !row.bool("removed") {
                place += "\nPath: \(tree.path)" + (tree.branch.map { "\nBranch: \($0)" } ?? "") + (row.string("base").map { "\nStarted from commit: \($0)" } ?? "")
            }
            return place + "\n" + Self.quote(row, kind: row.string("state") ?? "", body: row.string("result") ?? "")
        case "worker_stop":
            try stop(string("worker"), of: session)
            return "Stopped. Its workspace and changes were kept."
        case "worker_approve":
            guard let allow = arguments["allow"] as? Bool else { throw Failure("allow is missing.") }
            try approve(string("request"), allow: allow, reason: string("reason"), from: session)
            return allow ? "Allowed." : "Denied."
        case "ask_coordinator":
            try ask(string("question"), from: session)
            return "Asked. End your turn now. The answer arrives as your next message."
        case "report_result":
            try report(string("result"), from: session)
            return "Saved. Your coordinator gets it when your turn ends."
        default: throw Failure("Unknown tool: \(name)")
        }
    }

    private func listing(_ session: UUID, models: [NativeAgent: [AgentModel]]) throws -> String {
        let excluded = try settings().excluded
        var lines = NativeAgent.allCases.filter { !excluded.contains($0) }.map { agent -> String in
            guard agent.executable != nil else { return "- \(agent.rawValue) (\(agent.name)): not installed" }
            var known = (models[agent] ?? []).filter { !$0.id.isEmpty }.map { $0.id + ($0.efforts.isEmpty ? "" : " [effort: \($0.efforts.joined(separator: ", "))]") }
            if known.isEmpty, let tiers = agent.modelTiers { known = ["\(tiers.economy) (economical)", "\(tiers.strong) (strong)"] }
            return "- \(agent.rawValue) (\(agent.name))" + (known.isEmpty ? ": its default model" : ": " + known.prefix(20).joined(separator: "; "))
        }
        if let tree = try self.session(session.uuidString).flatMap({ try store.worktree(id: $0.worktreeId) }) {
            lines.append("Workspaces of this project:")
            lines += try store.listWorktrees(projectId: tree.projectId).prefix(30).map {
                "- \($0.displayName ?? $0.name)" + ($0.branch.map { " (branch \($0))" } ?? "") + ($0.id == tree.id ? " - current" : "") + ": \($0.path)"
            }
        }
        return lines.joined(separator: "\n")
    }

    private func status(_ session: UUID) throws -> String {
        let mine = try workers(of: session)
        guard !mine.isEmpty else { return "You have started no workers." }
        let approves = try settings().coordinatorApproves
        let requests = try runtime.reviews()
        return try mine.map { worker in
            var line = "\(worker.id) \"\(worker.title)\" (\(worker.provider.name)\(worker.model.map { ", " + $0 } ?? "")) in \(worker.workspace): \(worker.state.rawValue)"
            if let question = worker.question { line += "\n  Question: \(question)" }
            if worker.state == .running, let last = try self.session(worker.session.uuidString)?.entries.last {
                line += "\n  Now: \(Self.line(last.text, 160))"
            }
            for item in requests where item.sessionId == worker.session {
                line += "\n  Waits for permission: \(item.tool)" + (approves ? " (request \(item.id.uuidString))\n  \(Self.line(item.detail, 600))" : ". The user answers it.")
            }
            return line
        }.joined(separator: "\n")
    }

    /// Holds the turn open. Returns early when waiting cannot help, because the workers need what this turn occupies.
    func wait(_ session: UUID, any: Bool, seconds: Double, patience: Double = 12) async throws -> String {
        let signal = AgentSignal(session, every: .seconds(1))
        var ticks = signal.ticks.makeAsyncIterator()
        let started = Date()
        while true {
            try Task.checkCancellation()
            try runtime.recover()
            if let news = try sql.transaction({ try take(session.uuidString, all: any) }) { return news }
            let open = try workers(of: session).filter(\.state.active)
            if open.isEmpty { return "None of your workers is running. worker_status shows them." }
            if open.allSatisfy({ $0.state == .asking }) { return "Your workers wait for your answers. Use worker_send, or ask the user." }
            let passed = Date().timeIntervalSince(started)
            let stuck = open.allSatisfy { [.queued, .waitingForWorkspace, .asking].contains($0.state) }
            if stuck, passed > patience { return "Your workers are queued behind this turn. End your turn now, so that they can start. You will be told when they finish." }
            if passed > seconds { return "Still running. End your turn. You will be told when a worker asks or all are finished." }
            await ticks.next()
        }
    }
}
