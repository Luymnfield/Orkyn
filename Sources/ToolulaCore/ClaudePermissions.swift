import Foundation

extension AgentPermissionChannel {
    static func claudeMessage(_ prompt: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "user", "message": ["role": "user", "content": prompt]]) + Data([10])
    }

    func receiveClaude(_ line: Data) throws {
        guard let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON,
              let type = frame["type"] as? String else { return }
        if type == "result" {
            try finish()
            return
        }
        if type == "system", frame["subtype"] as? String == "background_tasks_changed" {
            hasBackgroundTasks = !(frame["tasks"] as? [Any] ?? []).isEmpty
        }
        guard type == "control_request" || type == "control_cancel_request" else { return }
        guard let key = frame["request_id"] as? String, !key.isEmpty, !key.utf8.contains(0) else {
            throw AgentRunError.incomplete
        }
        if type == "control_cancel_request" {
            try withdraw(key)
            return
        }
        func response(_ reply: AgentJSON) -> AgentJSON {
            let payload: AgentJSON = ["subtype": "success", "request_id": key, "response": reply]
            return ["type": "control_response", "response": payload]
        }
        guard let request = frame["request"] as? AgentJSON, request["subtype"] as? String == "can_use_tool",
              let name = request["tool_name"] as? String, ClaudePermissionPresentation.text(name) == name,
              let input = request["input"] as? AgentJSON else {
            try send(response(["behavior": "deny", "message": "Unsupported permission request."]))
            return
        }
        guard !unattended else {
            try send(response(["behavior": "deny", "message": "Not allowed in a shift. Use job_propose if the owner should do it."]))
            return
        }
        let presentation = ClaudePermissionPresentation(tool: name, request: request)
        guard !presentation.personOnly else {
            try send(response(["behavior": "deny", "message": "Requires an interactive answer. Continue in Terminal."]))
            return
        }
        try self.request(key, tool: name, detail: Self.pretty(input), context: presentation.context,
                         allow: response(["behavior": "allow", "updatedInput": input]),
                         deny: response(["behavior": "deny", "message": "Denied by user."]))
    }
}
