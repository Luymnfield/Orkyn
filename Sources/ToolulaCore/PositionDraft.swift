import Foundation

/// Turns one sentence into a complete position for the user to check. The AI only fills in a form: it has no tools,
/// and it cannot turn on publishing, start the timetable or raise the budget.
public struct PositionDraft: Sendable {
    public let position: Position
    /// What the wish asks for and a position cannot do.
    public let gaps: String

    static let instructions = """
        You turn a wish into the description of a job that an AI agent holds. It works in short shifts at fixed times, remembers its tasks, numbers and lessons between shifts, and reports to the owner. Fill in the form.

        What the agent can always do: think, write files in its own folder, keep a task board, record numbers with their source, hand finished texts and decisions to the owner.
        What can be switched on: reading one local project (read only), searching and reading the web, preparing posts and replies for social channels, making pictures and short videos.
        What it can never do: pay, sign contracts, change passwords, delete data, change the project, run programs, send e-mail or private messages, log in to accounts.

        Rules for the form:
        - Write name, mission, metric and gaps in the language of the wish.
        - name: the short name of the job, as on a business card.
        - mission: 3 to 7 short lines. What it is responsible for, how it chooses its work in a shift, what a good result looks like, and what to avoid. Concrete and only from the wish. Do not invent facts about the owner's product.
        - Switch on only what the job needs. publish only if it writes for the public.
        - metric: one number that shows success and that the agent can really find out, or empty. target and days only if the wish names them, otherwise 0.
        - weekdays: 1 is Sunday, 7 is Saturday. Choose as many days as the job needs, not more. Use the times in the wish.
        - gaps: if the wish asks for something it can never do, say in one or two sentences what the owner still has to do. Otherwise empty.
        """

    static let form: AgentJSON = {
        let text = ["type": "string"], flag = ["type": "boolean"], whole = ["type": "integer"], number = ["type": "number"]
        let fields: AgentJSON = ["name": text, "mission": text, "metric": text, "target": number, "days": whole, "hour": whole, "minute": whole,
                                 "weekdays": ["type": "array", "items": whole] as AgentJSON,
                                 "read_project": flag, "web": flag, "publish": flag, "media": flag, "gaps": text]
        return ["type": "object", "properties": fields, "required": fields.keys.sorted(), "additionalProperties": false]
    }()

    /// Blocks until Claude Code has answered. The project is only named, so that the wish can refer to it.
    public static func make(_ wish: String, project: (name: String, path: String)?, executable: String? = nil) throws -> PositionDraft {
        let wish = wish.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wish.isEmpty, wish.count <= 4000 else { throw Positions.Failure("Describe the job in at most 4000 characters.") }
        guard let binary = executable ?? NativeAgent.claude.executable else { throw Positions.Failure("Claude Code is not installed.") }
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: form, options: .sortedKeys), as: UTF8.self)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--print", "--output-format", "json", "--tools", "", "--setting-sources", "", "--strict-mcp-config", "--no-session-persistence",
                             "--model", "sonnet", "--max-budget-usd", "0.50", "--json-schema", schema, "--system-prompt", instructions]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = ProcessInfo.processInfo.environment.merging(AgentProcess.environment) { _, new in new }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // The program may end before it has read everything; that must not end Orkyn.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data((project.map { "Open project: \($0.name)\n\n" } ?? "").utf8) + Data("Wish:\n\(wish)".utf8))
        try? input.fileHandleForWriting.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { if process.isRunning { process.terminate() } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? AgentJSON ?? [:]
        guard let filled = reply["structured_output"] as? AgentJSON else {
            let reason = (reply["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw Positions.Failure(reason.isEmpty ? "Claude did not return a draft. Try again." : String(reason.prefix(400)))
        }
        return read(filled, path: project?.path)
    }

    /// Everything that costs money or reaches other people keeps its safe default.
    static func read(_ a: AgentJSON, path: String?) -> PositionDraft {
        func text(_ key: String, _ limit: Int) -> String { String((a[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)) }
        func whole(_ key: String) -> Int? { (a[key] as? NSNumber).flatMap { Int(exactly: $0.doubleValue.rounded()) } }
        func flag(_ key: String) -> Bool { a[key] as? Bool ?? false }
        var position = Position(name: text("name", 60), mission: text("mission", 4000))
        position.metric = text("metric", 100)
        if let target = (a["target"] as? NSNumber)?.doubleValue, target.isFinite, target > 0 { position.target = target }
        if let days = whole("days"), (1...3650).contains(days) { position.deadline = Calendar.current.date(byAdding: .day, value: days, to: Date()) }
        if let hour = whole("hour"), (0...23).contains(hour) { position.minute = hour * 60 + min(59, max(0, whole("minute") ?? 0)) }
        let days = Set((a["weekdays"] as? [NSNumber] ?? []).map(\.intValue)).intersection(1...7)
        if !days.isEmpty { position.weekdays = days }
        position.projectPath = flag("read_project") ? path : nil
        position.web = flag("web")
        position.publishes = flag("publish")
        position.makesMedia = flag("media")
        return PositionDraft(position: position, gaps: text("gaps", 600))
    }
}
