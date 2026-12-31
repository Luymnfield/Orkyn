import Foundation

extension AgentPermissionChannel {
    static func claudeMessage(_ prompt: String, id: UUID? = nil) throws -> Data {
        var frame: AgentJSON = ["type": "user", "message": ["role": "user", "content": AgentAttachments.claude(prompt)] as AgentJSON]
        if let id { frame["uuid"] = id.uuidString.lowercased() }
        return try JSONSerialization.data(withJSONObject: frame) + Data([10])
    }

    static func claudeAddition(_ id: UUID, _ text: String) -> AgentJSON {
        ["type": "user", "uuid": id.uuidString.lowercased(), "message": ["role": "user", "content": AgentAttachments.claude(text)] as AgentJSON]
    }

    /// True when the frame ends an answer although the CLI goes on with a message that arrived at the last moment.
    @discardableResult
    func receiveClaude(_ line: Data, confirmed: (AgentEvent) -> Void = { _ in }) throws -> Bool {
        guard let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON,
              let type = frame["type"] as? String else { return false }
        begun = true
        if type == "result" {
            if !unread.isEmpty { return true }
            try finish()
            return false
        }
        // The CLI repeats a message when the model gets to see it.
        if type == "user", frame["isReplay"] as? Bool == true, let id = (frame["uuid"] as? String).flatMap(UUID.init(uuidString:)),
           let text = unread.removeValue(forKey: id) {
            confirmed(.steered(id, text))
            return false
        }
        if type == "system", frame["subtype"] as? String == "background_tasks_changed" {
            hasBackgroundTasks = !(frame["tasks"] as? [Any] ?? []).isEmpty
        }
        guard type == "control_request" || type == "control_cancel_request" else { return false }
        guard let key = frame["request_id"] as? String, !key.isEmpty, !key.utf8.contains(0) else {
            throw AgentRunError.incomplete
        }
        if type == "control_cancel_request" {
            try withdraw(key)
            return false
        }
        func response(_ reply: AgentJSON) -> AgentJSON {
            let payload: AgentJSON = ["subtype": "success", "request_id": key, "response": reply]
            return ["type": "control_response", "response": payload]
        }
        guard let request = frame["request"] as? AgentJSON, request["subtype"] as? String == "can_use_tool",
              let name = request["tool_name"] as? String, ClaudePermissionPresentation.text(name) == name,
              let input = request["input"] as? AgentJSON else {
            try send(response(["behavior": "deny", "message": "Unsupported permission request."]))
            return false
        }
        guard !unattended else {
            try send(response(["behavior": "deny", "message": "Not allowed in a shift. Use job_propose if the owner should do it."]))
            return false
        }
        if let path = input[["Read": "file_path", "Grep": "path"][name] ?? ""] as? String, records.contains(path) {
            try send(response(["behavior": "allow", "updatedInput": input]))
            return false
        }
        let presentation = ClaudePermissionPresentation(tool: name, request: request)
        if ClaudeDialog.tools.contains(name), name != ClaudeDialog.question || AgentQuestion.parse(input) != nil {
            try self.request(key, tool: name, detail: Self.pretty(input), context: "") { allow, answer in
                response(ClaudeDialog.reply(name, input: input, allow: allow, answer: answer))
            }
            return false
        }
        guard !presentation.personOnly else {
            try send(response(["behavior": "deny", "message": "Requires an interactive answer. Continue in Terminal."]))
            return false
        }
        try self.request(key, tool: name, detail: Self.pretty(input), context: presentation.context,
                         allow: response(["behavior": "allow", "updatedInput": input]),
                         deny: response(["behavior": "deny", "message": "Denied by user."]))
        return false
    }
}
