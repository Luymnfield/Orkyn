import SwiftUI
import ToolulaCore

/// What an agent did, in plain words. The CLIs name their tools for programmers, each in its own way.
struct AgentToolLabel: Equatable {
    var icon: String
    /// `nil`: an unknown tool, only `target` is shown.
    var title: String?
    var target: String

    /// The stored entry stays as the CLI reported it; only the display is translated.
    init(_ entry: AgentEntry) {
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = entry.detail.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        // The bare name of a tool of ours or of a connected server: "Orkyn · open_app", "mcp__orkyn__open_app".
        let ours = text.hasPrefix("Orkyn · ")
        let name = ours ? String(text.dropFirst("Orkyn · ".count)) : text
        if let command = Self.unwrap(text) {
            self.init(icon: "terminal", title: String(localized: "执行命令"), target: command)
            return
        }
        switch name.lowercased() {
        case "bash", "shell", "command", "execute", "exec_command", "run_shell_command":
            self.init(icon: "terminal", title: String(localized: "执行命令"), target: first)
        case "read", "read_file", "notebookread":
            self.init(icon: "doc.text", title: String(localized: "读取文件"), target: Self.file(first))
        case "edit", "multiedit", "notebookedit", "apply_patch", "replace", "filechange":
            self.init(icon: "pencil", title: String(localized: "修改文件"), target: Self.file(first))
        case "diff":   // Codex lists the files, or shows the patch itself.
            self.init(icon: "pencil", title: String(localized: "修改文件"), target: Self.file(first))
        case "write", "write_file":
            self.init(icon: "square.and.pencil", title: String(localized: "写入文件"), target: Self.file(first))
        case "grep", "glob", "search_file_content":
            self.init(icon: "magnifyingglass", title: String(localized: "搜索文件"), target: first)
        case "ls", "list", "list_directory":
            self.init(icon: "folder", title: String(localized: "查看文件夹"), target: Self.file(first))
        case "search", "websearch", "web_search", "google_web_search":
            self.init(icon: "globe", title: String(localized: "上网搜索"), target: first)
        case "webfetch", "web_fetch", "fetch":
            self.init(icon: "globe", title: String(localized: "读取网页"), target: first)
        case "task", "agent":
            self.init(icon: "person.2", title: String(localized: "交给子助手"), target: first)
        case "todowrite", "todoread", "update_plan", "taskcreate", "taskupdate", "tasklist":
            self.init(icon: "list.bullet.clipboard", title: String(localized: "更新计划"), target: "")
        case "enterplanmode", "exitplanmode":
            self.init(icon: "list.bullet.clipboard", title: String(localized: "计划"), target: "")
        case "askuserquestion":
            self.init(icon: "questionmark.bubble", title: String(localized: "向你提问"), target: "")
        case "skill":
            self.init(icon: "sparkles", title: String(localized: "使用技能"), target: "")
        case "computer" where ours, "computer_batch" where ours, "app_read" where ours, "app_click" where ours, "app_key" where ours:
            self.init(icon: "cursorarrow", title: String(localized: "操作电脑"), target: "")
        case "open_app" where ours: self.init(icon: "app", title: String(localized: "打开 App"), target: "")
        case "ego_open" where ours: self.init(icon: "globe", title: "Ego Lite", target: "")
        case "chrome_open" where ours, "browser_open" where ours: self.init(icon: "globe", title: String(localized: "打开网页"), target: "")
        case "ego_click" where ours, "chrome_click" where ours, "browser_click" where ours:
            self.init(icon: "globe", title: String(localized: "点击网页元素"), target: "")
        case "generate_image" where ours: self.init(icon: "photo", title: String(localized: "生成图片"), target: "")
        case "generate_video" where ours: self.init(icon: "film", title: String(localized: "生成视频"), target: "")
        case "generate_music" where ours: self.init(icon: "music.note", title: String(localized: "生成音乐"), target: "")
        case "photo_edit" where ours: self.init(icon: "photo", title: String(localized: "AI 修图"), target: "")
        case "memory_save" where ours: self.init(icon: "bookmark", title: String(localized: "记住"), target: "")
        case let tool where ours && OfficeTools.names.contains(tool):
            self.init(icon: tool.hasPrefix("mail") ? "envelope" : "calendar", title: OfficeTools.title(tool), target: "")
        case "use_skill" where ours: self.init(icon: "sparkles", title: String(localized: "使用技能"), target: "")
        default:
            let parts = text.components(separatedBy: "__")
            let shown = parts.count >= 3 && parts[0] == "mcp" ? parts[1] + " · " + parts[2...].joined(separator: "__").replacingOccurrences(of: "_", with: " ") : text
            self.init(icon: "wrench.and.screwdriver", title: nil, target: shown.isEmpty ? String(localized: "工具输出") : shown)
        }
    }

    private init(icon: String, title: String?, target: String) {
        self.icon = icon
        self.title = title
        self.target = target
    }

    /// Codex runs everything through a login shell. Only the command inside is of interest.
    static func unwrap(_ text: String) -> String? {
        for shell in ["/bin/zsh", "/bin/bash", "/bin/sh", "zsh", "bash", "sh"] {
            for flag in [" -lc ", " -c "] where text.hasPrefix(shell + flag) {
                let inner = text.dropFirst(shell.count + flag.count).trimmingCharacters(in: .whitespaces)
                guard let quote = inner.first, quote == "'" || quote == "\"", inner.count > 2, inner.last == quote else { return inner }
                return String(inner.dropFirst().dropLast())
            }
        }
        return nil
    }

    /// The file's own name; the full path is in the opened row.
    static func file(_ line: String) -> String {
        var path = line
        // Codex's patch index: #1  UPDATE  "old" → "new"
        if line.hasPrefix("#"), line.hasSuffix("\""), let open = line.dropLast().lastIndex(of: "\"") {
            path = String(line[line.index(after: open)...].dropLast())
        }
        guard path.contains("/") else { return path }
        return (path as NSString).lastPathComponent
    }
}
