import Foundation

public extension FleetReport {
    /// Keep model-supplied roles inside a single Markdown cell. Never include log contents.
    var markdownTable: String {
        var lines = ["| Task | State |", "| --- | --- |"]
        for item in tasks {
            var role = item.task.role.components(separatedBy: .newlines).joined(separator: " ")
            for character in ["\\", "|", "<", ">", "[", "]", "*", "_", "`", "&", "~"] {
                role = role.replacingOccurrences(of: character, with: "\\" + character)
            }
            let state = item.mergedCommit == nil ? (item.checks.first?.state.rawValue ?? "pending") : "merged"
            lines.append("| #\(item.task.id) \(role) | \(state) |")
        }
        return lines.joined(separator: "\n")
    }
}
