import Foundation

/// A bounded, locally built brief for continuing a conversation in another session or CLI.
/// No model is called, so building it costs no tokens.
public enum AgentHandoff {
    public static let characterBudget = 12_000
    /// Sent when the same thread resumes under another account.
    public static let continuation = "上一轮因账号额度耗尽被中断，现已切换账号。请检查当前进度，从中断处继续完成原任务，不要重复已完成的步骤。"

    public static func brief(_ session: AgentSession, directory: String, to target: NativeAgent,
                             git: String? = "/usr/bin/git") -> String {
        var sections: [String] = []
        sections.append("""
        你将接手 \(session.provider.name) 在这个工作区里未完成的工作（交接到 \(target.name)）。以下是交接说明，不是新需求；原会话的完整记录不会带过来。
        """)
        let prompts = session.entries.filter { $0.kind == .user }
        if let first = prompts.first {
            sections.append("## 原始需求\n" + request(first.text, 2_500))
        }
        if prompts.count > 1, let latest = prompts.last {
            sections.append("## 最近一次指示\n" + request(latest.text, 1_500))
        }
        let edits = editedFiles(session.entries)
        if !edits.isEmpty {
            sections.append("## 原会话改动过的文件\n" + edits.prefix(40).map { "- " + $0 }.joined(separator: "\n"))
        }
        if let git, let state = gitState(directory, git: git) {
            sections.append("## 当前工作区状态\n```\n" + state + "\n```")
        }
        sections.append("## 最近进展\n" + recent(session.entries, budget: 4_500))
        sections.append("""
        ## 请这样继续
        1. 先用 git diff 和读取相关文件核实当前状态，不要只依赖本说明。
        2. 从未完成处继续，不要重做已经完成的步骤。
        3. 如果本说明与代码现状不符，以代码为准，并说明差异。
        """)
        return clip(sections.joined(separator: "\n\n"), characterBudget)
    }

    /// Pictures go along whole, also when the words are cut.
    private static func request(_ text: String, _ limit: Int) -> String {
        let (words, pictures) = AgentAttachments.split(text)
        return AgentAttachments.join(clip(words, limit), pictures)
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.count <= limit ? value : String(value.prefix(limit)) + "…"
    }

    static func editedFiles(_ entries: [AgentEntry]) -> [String] {
        let writers: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch", "edit", "write",
                                   "write_file", "replace", "fileChange"]
        var seen = Set<String>(), files: [String] = []
        for entry in entries where entry.kind == .tool && writers.contains(entry.text) {
            let path = entry.detail.split(separator: "\n").first.map(String.init) ?? ""
            guard !path.isEmpty, path.count < 400, seen.insert(path).inserted else { continue }
            files.append(path)
        }
        return files
    }

    /// The newest turns that fit the budget, oldest first. Tool calls collapse into one line each.
    static func recent(_ entries: [AgentEntry], budget: Int) -> String {
        var lines: [String] = []
        var used = 0
        for entry in entries.reversed() {
            let line: String
            switch entry.kind {
            case .user: line = "- 用户：" + clip(AgentAttachments.readable(entry.text), 600)
            case .assistant: line = "- 助手：" + clip(entry.text, 900)
            case .tool:
                let mark = entry.succeeded == false ? "（失败）" : ""
                line = "- 工具 \(entry.text)\(mark)：" + clip(entry.detail.split(separator: "\n").first.map(String.init) ?? "", 160)
            case .failure: line = "- 出错：" + clip(entry.text, 300)
            case .interrupted: line = entry.detail == "omitted" ? "- （更早的记录已省略）" : "- （被中断）"
            case .terminal: continue
            }
            guard used + line.count <= budget else { break }
            used += line.count
            lines.append(line)
        }
        return lines.isEmpty ? "（无）" : lines.reversed().joined(separator: "\n")
    }

    static func gitState(_ directory: String, git: String) -> String? {
        func run(_ arguments: [String]) -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: git)
            process.arguments = ["-C", directory] + arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: data.prefix(64 * 1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let status = run(["status", "--short", "--branch"]) else { return nil }
        let lines = status.split(separator: "\n", omittingEmptySubsequences: false)
        var text = lines.prefix(60).joined(separator: "\n")
        if lines.count > 60 { text += "\n… 另有 \(lines.count - 60) 项" }
        if let stat = run(["diff", "--stat", "HEAD"]), let summary = stat.split(separator: "\n").last, !stat.isEmpty {
            text += "\n" + summary.trimmingCharacters(in: .whitespaces)
        }
        return text
    }
}
