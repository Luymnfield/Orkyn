import Foundation

/// Something the owner had to say when sending work back. Nothing is remembered until the owner agrees.
public struct MemberLesson: Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let task: String
}

extension WorkflowStore {
    /// Newest first. `known` is what the member already remembers, `dismissed` holds the IDs the owner turned down.
    public func lessons(for member: String, known: String, dismissed: Set<String>, limit: Int = 5) throws -> [MemberLesson] {
        var seen = dismissed, found: [MemberLesson] = []
        for step in try list().flatMap(\.steps) where step.member == member {
            for text in (step.corrections ?? []).reversed() {
                let id = ProjectMemoryCandidate.fingerprint(text)
                guard !known.contains(text), !ProjectMemoryCandidate.containsSecret(text), seen.insert(id).inserted else { continue }
                found.append(MemberLesson(id: id, text: text, task: step.task))
                if found.count == limit { return found }
            }
        }
        return found
    }
}

extension BotMemory {
    /// Adds one line to MEMORY.md. Throws when the file is full or was changed elsewhere, instead of cutting anything.
    public func remember(_ text: String) throws {
        let old = try read(.memory), line = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !old.text.contains(line) else { return }
        let end = old.text.contains("\r\n") ? "\r\n" : "\n"
        try save(.memory, text: old.text + (old.text.isEmpty || old.text.hasSuffix("\n") ? "" : end) + "- " + line + end, replacing: old)
    }
}
