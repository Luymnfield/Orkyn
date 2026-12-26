import Foundation
import ToolulaCore

/// Personal display preferences, separate from the Bot's permissions and schedule.
struct BotOrganization: Codable, Equatable {
    var pins: [String] = []
    var folders: [String: String] = [:]

    mutating func togglePin(_ id: String) {
        if pins.contains(id) { pins.removeAll { $0 == id } }
        else { pins.insert(id, at: 0) }
    }

    mutating func move(_ id: String, to name: String) {
        let cleaned = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
        folders[id] = cleaned.isEmpty ? nil : cleaned
    }

    mutating func forget(_ id: String) {
        pins.removeAll { $0 == id }
        folders[id] = nil
    }

    func ordered(_ bots: [BotRecord], in folder: String?, matching query: String) -> [BotRecord] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = bots.filter { bot in
            (folder == nil || folder == (folders[bot.id] ?? "")) &&
            (text.isEmpty || [bot.name, bot.role, folders[bot.id] ?? ""].contains { $0.localizedCaseInsensitiveContains(text) })
        }
        let ranks = Set(pins)
        return pins.compactMap { id in visible.first { $0.id == id } } + visible.filter { !ranks.contains($0.id) }
    }
}
