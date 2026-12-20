import Foundation

// Swift port of stablyai/orca 7bdb4c9, claude-permission-presentation.ts,
// claude-structured-inbound-control.ts and ansi-escape-sequences.ts.
// Copyright (c) 2026 Lovecast Inc. MIT license, see NOTICE.
struct ClaudePermissionPresentation: Codable, Equatable, Sendable {
    struct AskRule: Codable, Equatable, Sendable {
        let source: String
        let toolName: String
        let ruleContent: String?
    }

    let title: String?
    let displayName: String?
    let description: String?
    let decisionReason: String?
    let blockedPath: String?
    let matchedAskRule: AskRule?
    let personOnly: Bool

    init(tool: String, request: AgentJSON) {
        title = Self.text(request["title"])
        displayName = Self.text(request["displayName"] ?? request["display_name"])
        description = Self.text(request["description"])
        decisionReason = Self.text(request["decisionReason"] ?? request["decision_reason"])
        blockedPath = Self.text(request["blockedPath"] ?? request["blocked_path"])
        if let rule = (request["matchedAskRule"] ?? request["matched_ask_rule"]) as? AgentJSON,
           let source = Self.text(rule["source"]),
           let name = Self.text(rule["toolName"] ?? rule["tool_name"]) {
            matchedAskRule = AskRule(source: source, toolName: name,
                                     ruleContent: Self.text(rule["ruleContent"] ?? rule["rule_content"]))
        } else { matchedAskRule = nil }
        personOnly = ["AskUserQuestion", "ExitPlanMode"].contains(tool) ||
            request["requiresUserInteraction"] as? Bool == true || request["requires_user_interaction"] as? Bool == true
    }

    static func text(_ value: Any?) -> String? {
        guard var raw = value as? String else { return nil }
        // Strip control strings before their introducers. Never apply this to the actual tool input.
        for pattern in [
            #"(?:\x1b\]|\x9d)[\s\S]*?(?:\x07|\x9c|\x1b\\|\z)"#,
            #"(?:\x1b[P_^X]|[\x90\x98\x9e\x9f])[\s\S]*?(?:\x9c|\x1b\\|\z)"#,
            #"(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]"#, #"\x1b[ -/]*[0-~]"#,
            #"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]"#
        ] {
            raw = raw.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var context: String {
        var fields = [title ?? displayName, description, decisionReason, blockedPath].compactMap { $0 }
        if let rule = matchedAskRule {
            fields.append([rule.source, rule.toolName, rule.ruleContent].compactMap { $0 }.joined(separator: " · "))
        }
        var seen = Set<String>()
        return fields.filter { seen.insert($0).inserted }.joined(separator: "\n")
    }
}
