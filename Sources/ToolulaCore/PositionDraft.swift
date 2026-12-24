import Foundation

/// Turns one sentence into a complete position for the user to check. The AI only fills in a form: it has no tools,
/// and it cannot let the position publish on its own, start the timetable or raise the budget.
public struct PositionDraft: Sendable {
    public let position: Position
    /// What the wish asks for and a position cannot do.
    public let gaps: String

    static let instructions = """
        You turn a wish into the description of a job that an AI agent holds. It works in short shifts at fixed times, remembers its tasks, numbers and lessons between shifts, and reports to the owner. Fill in the form.

        What the agent can always do: think, write files in its own folder, keep a task board, record numbers with their source, hand finished texts and decisions to the owner.
        What can be switched on: reading one local project, changing its code on a branch of its own with tests and a pull request that the owner merges, answering users in the project's GitHub issues after the owner agrees, searching and reading the web, preparing posts and replies for social channels, making pictures and short videos.
        What it can never do: pay, sign contracts, change passwords, delete data, merge or release code, run other programs, send e-mail or private messages, log in to accounts.

        Rules for the form:
        - Write name, mission, metric and gaps in the language of the wish.
        - name: the short name of the job, as on a business card.
        - mission: 3 to 7 short lines. What it is responsible for, how it chooses its work in a shift, what a good result looks like, and what to avoid. Concrete and only from the wish. Do not invent facts about the owner's product.
        - Switch on only what the job needs. publish only if it writes for the public.
        - code only if it must change the project's code. Then the mission says which problems it solves and how careful it must be.
        - support only if it answers users of the project or looks after their questions.
        - metric: one number that shows success and that the agent can really find out, or empty. target and days only if the wish names them, otherwise 0.
        - weekdays: 1 is Sunday, 7 is Saturday. Choose as many days as the job needs, not more. Use the times in the wish.
        - gaps: if the wish asks for something it can never do, say in one or two sentences what the owner still has to do. Otherwise empty.
        """

    static let form: AgentJSON = {
        let text = ["type": "string"], flag = ["type": "boolean"], whole = ["type": "integer"], number = ["type": "number"]
        let fields: AgentJSON = ["name": text, "mission": text, "metric": text, "target": number, "days": whole, "hour": whole, "minute": whole,
                                 "weekdays": ["type": "array", "items": whole] as AgentJSON,
                                 "read_project": flag, "web": flag, "publish": flag, "media": flag, "code": flag, "support": flag, "gaps": text]
        return ["type": "object", "properties": fields, "required": fields.keys.sorted(), "additionalProperties": false]
    }()

    /// Blocks until Claude Code has answered. The project is only named, so that the wish can refer to it.
    public static func make(_ wish: String, project: (name: String, path: String)?, executable: String? = nil) throws -> PositionDraft {
        let wish = wish.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wish.isEmpty, wish.count <= 4000 else { throw Positions.Failure("Describe the job in at most 4000 characters.") }
        let input = (project.map { "Open project: \($0.name)\n\n" } ?? "") + "Wish:\n\(wish)"
        let filled = try ClaudeForm.fill(form, instructions: instructions, input: input, executable: executable)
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
        position.projectPath = flag("read_project") || flag("code") || flag("support") ? path : nil
        if flag("code"), let path, FileManager.default.fileExists(atPath: path + "/.git") {
            position.codes = true
            position.testCommand = Position.testCommand(in: path)
            (position.shiftUSD, position.monthUSD) = (5, 100)
        }
        if flag("support"), let path, FileManager.default.fileExists(atPath: path + "/.git") { position.answers = true }
        position.web = flag("web")
        position.publishes = flag("publish")
        position.makesMedia = flag("media")
        return PositionDraft(position: position, gaps: text("gaps", 600))
    }
}
