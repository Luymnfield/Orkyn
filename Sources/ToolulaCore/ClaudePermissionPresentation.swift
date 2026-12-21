import Foundation

/// ECMA-48 display filtering. Keep the tool's actual JSON separate from this lossy view.
enum PromptText {
    private enum State {
        case plain, escape, sequence
        case payload(bell: Bool, escaped: Bool)
    }

    static func clean(_ raw: String) -> String {
        var visible = String.UnicodeScalarView()
        var state = State.plain
        for scalar in raw.unicodeScalars {
            let code = scalar.value
            if case let .payload(bell, escaped) = state {
                if code == 0x9c || (bell && code == 7) || (escaped && code == 92) {
                    state = .plain
                } else {
                    state = .payload(bell: bell, escaped: code == 27)
                }
                continue
            }
            switch code {
            case 27: state = .escape
            case 0x9b: state = .sequence
            case 0x90, 0x98, 0x9d...0x9f: state = .payload(bell: code == 0x9d, escaped: false)
            default:
                switch state {
                case .escape:
                    switch scalar {
                    case "[": state = .sequence
                    case "]", "P", "X", "^", "_": state = .payload(bell: scalar == "]", escaped: false)
                    default: if code >= 48 { state = .plain }
                    }
                case .sequence: if code >= 64 { state = .plain }
                case .plain:
                    if [9, 10, 13].contains(code) || (!scalar.properties.isBidiControl && !CharacterSet.controlCharacters.contains(scalar)) {
                        visible.append(scalar)
                    }
                case .payload: break
                }
            }
        }
        return String(visible)
    }
}

/// Read the optional, human-facing fields of a can_use_tool request.
struct ClaudePermissionPresentation {
    let personOnly: Bool
    let context: String

    static func text(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let plain = PromptText.clean(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? nil : plain
    }

    init(tool: String, request: AgentJSON) {
        let flags = ["requiresUserInteraction", "requires_user_interaction"]
        personOnly = tool == "ExitPlanMode" || tool == "AskUserQuestion" ||
            flags.contains { request[$0].map { ($0 as? Bool) != false } ?? false }
        let keys = [["title", "display_name", "displayName"], ["description"],
                    ["decision_reason", "decisionReason"], ["blocked_path", "blockedPath"]]
        var lines: [String] = []
        for alternatives in keys {
            if let value = alternatives.compactMap({ Self.text(request[$0]) }).first, !lines.contains(value) {
                lines.append(value)
            }
        }
        for field in ["matched_ask_rule", "matchedAskRule"] {
            guard let rule = request[field] as? AgentJSON else { continue }
            let parts = ["source", "tool_name", "toolName", "rule_content", "ruleContent"]
                .compactMap { Self.text(rule[$0]) }
            if !parts.isEmpty { lines.append(parts.joined(separator: " · ")) }
            break
        }
        context = lines.joined(separator: "\n")
    }
}
