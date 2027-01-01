import Foundation
import ToolulaCore

/// Local draft suggestions. No repository text, model output or external calls enter the proposed prompt.
enum AgentFollowUp: Equatable {
    case conflicts, verify, review, diagnose

    static func next(_ session: AgentSession, conflicts: Bool, changed: Bool) -> Self? {
        guard !session.busy, session.planning != true, session.entries.last?.kind == .assistant,
              let index = session.entries.lastIndex(where: { $0.kind == .user }) else { return nil }
        let request = session.entries[index]
        let words = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isSteered, !words.isEmpty, !words.hasPrefix("/"), !words.hasPrefix(Orchestration.mark) else { return nil }
        let suggestion: Self
        if conflicts { suggestion = .conflicts }
        else if session.entries[index...].contains(where: { $0.kind == .tool && $0.succeeded == false }) { suggestion = .diagnose }
        else if changed { suggestion = words == Self.verify.prompt ? .review : .verify }
        else { return nil }
        return words == suggestion.prompt ? nil : suggestion
    }

    /// After a turn with several steps that went well. A turn that used or saved a skill already has one.
    static func savesSkill(_ session: AgentSession) -> Bool {
        guard !session.busy, session.duty == nil, session.planning != true, let last = session.entries.last, last.kind == .assistant, !last.text.isEmpty,
              let start = session.entries.lastIndex(where: { $0.kind == .user && !$0.isSteered }),
              !session.entries[start].text.hasPrefix(Orchestration.mark) else { return false }
        let steps = session.entries[start...].filter { $0.kind == .tool && $0.text != AgentEntry.compacted && $0.text != AgentEntry.restored }
        return steps.count >= 5 && !steps.contains { $0.text.contains("use_skill") }
    }

    static var skillPrompt: String {
        String(localized: "把刚才完成这个任务的做法总结成一个以后可以反复使用的技能，用 Orkyn 的 use_skill 工具保存，同时给 name、description 和 instructions。步骤写得通用一些，具体的文件名和数字换成「用户指定的…」这类说法。不要改动任何文件。")
    }

    var title: String {
        switch self {
        case .conflicts: return String(localized: "分析冲突")
        case .diagnose: return String(localized: "检查失败原因")
        case .verify: return String(localized: "验证当前改动")
        case .review: return String(localized: "审查当前改动")
        }
    }

    var prompt: String {
        switch self {
        case .conflicts: return String(localized: "检查当前 Git 冲突，说明双方的修改和建议的解决方案。先不要改文件。")
        case .diagnose: return String(localized: "检查上一轮失败的操作，区分已解决和仍存在的问题，并给出下一步验证方法。")
        case .verify: return String(localized: "为本次改动运行相关测试，列出结果和未覆盖的风险。不要提交或推送。")
        case .review: return String(localized: "审查当前改动，按严重程度列出可能的回归、文件位置和缺少的测试。先不要改文件。")
        }
    }
}
