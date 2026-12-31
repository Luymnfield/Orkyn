import SwiftUI

/// What became of one tool call in a conversation.
struct ToolResult: Equatable {
    enum State: Equatable { case waiting, running, done, failed, refused, stopped }
    var state: State
    var text: String?

    /// Results by message and call. A model may use the same call id again, so a result only counts for the message right before it.
    static func all(_ conversation: Conversation, running: Bool, asking: Set<String> = []) -> [UUID: [String: ToolResult]] {
        var out: [UUID: [String: ToolResult]] = [:]
        var current: UUID?
        for message in conversation.messages {
            if message.role == "tool" {
                guard let current, let id = message.toolCallId, out[current]?[id] != nil else { continue }
                out[current]?[id] = ToolResult(state: state(message), text: message.text)
            } else if message.role == "assistant" {
                current = message.id
                if !message.toolCalls.isEmpty {
                    out[message.id] = Dictionary(message.toolCalls.map { ($0.id, ToolResult(state: .stopped)) }) { a, _ in a }
                }
            }
        }
        // Only the latest step can still be under way.
        if running, let current, let open = out[current] {
            for (id, result) in open where result.text == nil { out[current]?[id]?.state = asking.contains(id) ? .waiting : .running }
        }
        return out
    }

    private static func state(_ message: ChatMessage) -> State {
        if message.refused == true { return .refused }
        if message.text.hasPrefix(ToolResult.leftOff) { return .stopped }
        return failed(message.toolName ?? "", message.text) ? .failed : .done
    }

    static let leftOff = "（Orkyn 中途退出了"

    /// Looks at how the answer begins. The words of a file or a web page must not count.
    static func failed(_ tool: String, _ text: String) -> Bool {
        let first = String(text.prefix(300).split(separator: "\n", maxSplits: 1).first ?? "")
        // "Exit code 0", in the language of the app. Anything else did not end well.
        if tool == "run_shell" { return first.split(separator: " ").last != "0" }
        let own = ["错误：", "无法读取", "这个调用（", "（子助手没能完成）", String(localized: "无法读取")]
        if own.contains(where: first.hasPrefix) { return true }
        if tool == "read_file" { return false }
        return ["Error:", "Fehler:", "无法", "找不到", "没有找到", "没有编号", "没有允许", "写入失败", "截图失败", "脚本出错", "Chrome 出错", "图片生成失败", "视频生成失败",
                "Can’t ", "Can't ", "Couldn’t ", "Couldn't ", "Write failed", "Image generation failed", "Video generation failed",
                "Schreiben fehlgeschlagen", "Bilderzeugung fehlgeschlagen", "Videoerstellung fehlgeschlagen"].contains(where: first.hasPrefix)
    }
}

extension ToolResult.State {
    var icon: String {
        switch self {
        case .waiting: return "hand.raised.fill"
        case .running: return "hourglass"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .refused: return "xmark.circle"
        case .stopped: return "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .waiting: return PelorusTheme.amber
        case .done: return PelorusTheme.live
        case .failed: return PelorusTheme.danger
        case .running, .refused, .stopped: return PelorusTheme.subtle
        }
    }

    var name: String {
        switch self {
        case .waiting: return String(localized: "等你允许")
        case .running: return String(localized: "进行中")
        case .done: return String(localized: "已完成")
        case .failed: return String(localized: "没有成功")
        case .refused: return String(localized: "已拒绝")
        case .stopped: return String(localized: "没有完成")
        }
    }
}
