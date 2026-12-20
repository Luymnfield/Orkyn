import Foundation

/// One stdio server per native turn. Never retry a prompt on a different transport:
/// even a lost reply can follow an already-applied edit.
final class AgentRPC {
    private let provider: NativeAgent
    private let channel: AgentPermissionChannel
    private let prompt: String
    private var session: UUID?
    // Client request IDs correspond to initialize, open/load, and prompt/start.
    private var phase = 1
    private let startupDeadline = ProcessInfo.processInfo.systemUptime + 60

    func awaitHandshake(_ reader: FileHandle) throws {
        guard phase < 3, !channel.closed else { return }
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while ProcessInfo.processInfo.systemUptime < startupDeadline {
            let count = poll(&fd, 1, 500)
            if count > 0 { return }
            if count < 0 && errno != EINTR { throw AgentRunError.incomplete }
        }
        throw AgentRunError.incomplete
    }

    private var turn: String?
    private var changes: [String: String] = [:]
    private var acpRequests: [String: String] = [:]
    private var acpCalls: [String: AgentJSON] = [:]

    init(session: AgentSession, prompt: String, channel: AgentPermissionChannel) throws {
        self.provider = session.provider
        self.session = session.remoteID
        self.prompt = prompt
        self.channel = channel
        let info = ["name": "orkyn", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"]
        if provider == .codex {
            try send("initialize", ["clientInfo": info])
        } else {
            try send("initialize", ["protocolVersion": 1, "clientCapabilities": AgentJSON(), "clientInfo": info])
        }
    }

    private func send(_ method: String, _ params: AgentJSON) throws {
        var frame: AgentJSON = ["method": method, "id": phase, "params": params]
        if provider == .gemini { frame["jsonrpc"] = "2.0" }
        try channel.send(frame)
    }

    private func complete(_ event: AgentEvent) throws -> [AgentEvent] {
        try channel.finish()
        return [event]
    }

    private func response(_ frame: AgentJSON) throws -> [AgentEvent] {
        guard frame["id"] as? Int == phase else { return [] }
        if let error = frame["error"] as? AgentJSON {
            return try complete(.error(error["message"] as? String ?? "RPC error"))
        }
        guard let result = frame["result"] as? AgentJSON else { throw AgentRunError.incomplete }
        switch phase {
        case 1:
            phase = 2
            var params: AgentJSON = ["cwd": channel.directory]
            if provider == .codex {
                try channel.send(["method": "initialized"])
                params["approvalsReviewer"] = "user"
                params["threadId"] = session?.uuidString.lowercased()
                try send(session == nil ? "thread/start" : "thread/resume", params)
            } else {
                guard result["protocolVersion"] as? Int == 1 else { throw AgentRunError.incomplete }
                params["mcpServers"] = [AgentJSON]()
                params["sessionId"] = session?.uuidString.lowercased()
                try send(session == nil ? "session/new" : "session/load", params)
            }
        case 2:
            let returned: String?
            if provider == .codex {
                returned = (result["thread"] as? AgentJSON)?["id"] as? String
            } else {
                // ACP load returns capabilities and replays history before this response.
                returned = result["sessionId"] as? String ?? session?.uuidString
            }
            guard let id = returned.flatMap(UUID.init(uuidString:)), session == nil || session == id else {
                throw AgentRunError.wrongSession
            }
            session = id
            phase = 3
            let text = [["type": "text", "text": prompt]]
            if provider == .codex {
                try send("turn/start", ["threadId": id.uuidString.lowercased(), "input": text])
            } else {
                try send("session/prompt", ["sessionId": id.uuidString.lowercased(), "prompt": text])
            }
            return [.session(id)]
        case 3:
            if provider == .gemini {
                let reason = result["stopReason"] as? String
                let usage = (result["usage"] as? AgentJSON).flatMap { FleetUsage.parse($0) }
                let events = try complete(reason == "end_turn" ? .done : .error(reason ?? "Gemini CLI error"))
                return usage.map { [.usage($0)] + events } ?? events
            }
            guard let id = (result["turn"] as? AgentJSON)?["id"] as? String, !id.isEmpty else {
                throw AgentRunError.incomplete
            }
            turn = id
            phase = 4
        default: break
        }
        return []
    }

    func receive(_ line: Data) throws -> [AgentEvent] {
        guard !channel.closed else { return [] }
        guard let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON else {
            if let text = String(data: line, encoding: .utf8), text.contains("https://accounts.google.com/") {
                return try complete(.error("Sign in to Gemini CLI in Terminal first."))
            }
            return []
        }
        guard let method = frame["method"] as? String else { return try response(frame) }
        let params = frame["params"] as? AgentJSON ?? [:]
        let sessionKey = provider == .codex ? "threadId" : "sessionId"
        let target = (params[sessionKey] as? String).flatMap(UUID.init(uuidString:))
        let active = phase >= 3 && session != nil && target == session
        if let id = frame["id"] {
            guard active else { try decline(id); return [] }
            if provider == .gemini {
                guard method == "session/request_permission" else { try decline(id); return [] }
                try geminiPermission(id, params)
            } else {
                guard let turn, params["turnId"] as? String == turn else { try decline(id); return [] }
                try codexPermission(id, method, params)
            }
            return []
        }
        if method == "$/cancelRequest", let id = params["id"] {
            try channel.withdraw(key(id))
            return []
        }
        guard active else { return [] }
        if provider == .gemini {
            guard method == "session/update", let update = params["update"] as? AgentJSON else { return [] }
            return try geminiUpdate(update)
        }
        if method == "serverRequest/resolved", let id = params["requestId"] {
            try channel.withdraw(key(id))
            return []
        }
        guard let turn else { return [] }
        if method == "turn/completed", let info = params["turn"] as? AgentJSON, info["id"] as? String == turn {
            let error = (info["error"] as? AgentJSON)?["message"] as? String
            return try complete(info["status"] as? String == "completed" ? .done : .error(error ?? "Codex turn interrupted"))
        }
        guard params["turnId"] as? String == turn else { return [] }
        if method == "thread/tokenUsage/updated", let fields = params["tokenUsage"] as? AgentJSON,
           let total = fields["total"] as? AgentJSON, let usage = FleetUsage.parse(total) {
            return [.usage(usage, threadTotal: true)]
        }
        if method == "item/agentMessage/delta", let text = params["delta"] as? String { return [.delta(text)] }
        guard method == "item/started" || method == "item/completed", let item = params["item"] as? AgentJSON,
              let id = item["id"] as? String, let type = item["type"] as? String else { return [] }
        let done = method == "item/completed"
        let ok = item["status"] as? String == "completed" && (item["exitCode"] as? Int ?? 0) == 0
        let label: String
        let detail: String
        switch type {
        case "agentMessage":
            guard done, let text = item["text"] as? String else { return [] }
            return [.message(text)]
        case "commandExecution":
            label = item["command"] as? String ?? "Shell"
            detail = item["aggregatedOutput"] as? String ?? ""
        case "fileChange":
            label = "Diff"
            detail = Self.fileDetail(item["changes"] as? [AgentJSON] ?? [])
            if !done && !detail.isEmpty { changes[id] = detail }
        case "mcpToolCall":
            label = item["tool"] as? String ?? "MCP"
            detail = item["server"] as? String ?? ""
        case "webSearch":
            label = "Search"
            detail = item["query"] as? String ?? ""
        default: return []
        }
        return [.tool(id: id, label: label, detail: detail, succeeded: done ? ok : nil)]
    }

    private func key(_ id: Any) throws -> String {
        if let string = id as? String, !string.isEmpty { return "s:" + string }
        if let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let integer = id as? Int {
            return "n:\(integer)"
        }
        throw AgentRunError.incomplete
    }

    private func decline(_ id: Any) throws {
        var reply: AgentJSON = ["id": id, "error": ["code": -32601, "message": "Unsupported or inactive request"] as AgentJSON]
        if provider == .gemini { reply["jsonrpc"] = "2.0" }
        try channel.send(reply)
    }
}

// Adapted from stablyai/orca 7bdb4c9, codex-file-change-approval-detail.ts,
// codex-server-request-disposition.ts and acp-permission-requests.ts.
// Copyright (c) 2026 Lovecast Inc. MIT license, see NOTICE.
extension AgentRPC {
    static func fileDetail(_ changes: [AgentJSON]) -> String {
        var summary: [String] = [], patches: [String] = []
        for change in changes {
            guard let path = change["path"] as? String, !path.isEmpty else { return "" }
            let kind = change["kind"] as? AgentJSON
            let type = kind?["type"] as? String
            let moved = (kind?["move_path"] ?? kind?["movePath"]) as? String
            summary.append((type.map { $0 + " " } ?? "") + path + (moved.map { " -> " + $0 } ?? ""))
            if var diff = change["diff"] as? String, !diff.isEmpty {
                if let moved {
                    let note = "\n\nMoved to: " + moved
                    if diff.hasSuffix(note) { diff.removeLast(note.count) }
                }
                patches.append(changes.count == 1 ? diff : path + "\n" + diff)
            }
        }
        // List every affected path before the first patch.
        return ([summary.joined(separator: "\n")] + patches).joined(separator: "\n\n")
    }

    private func codexPermission(_ id: Any, _ method: String, _ params: AgentJSON) throws {
        guard let item = params["itemId"] as? String, !item.isEmpty else { try decline(id); return }
        let context = ["cwd", "reason", "grantRoot"].compactMap { params[$0] as? String }.joined(separator: "\n")
        let detail: String
        let tool: String
        let allow: AgentJSON
        let deny: AgentJSON
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            let options = (params["availableDecisions"] as? [Any])?.compactMap { $0 as? String }
            deny = ["decision": options?.contains("decline") == false ? "cancel" : "decline"]
            allow = ["decision": "accept"]
            if options?.contains("accept") == false { try channel.send(["id": id, "result": deny]); return }
            if method == "item/commandExecution/requestApproval" {
                tool = "Shell"
                var input: AgentJSON = [:]
                for field in ["command", "networkApprovalContext", "environmentId"] {
                    if let value = params[field], !(value is NSNull) { input[field] = value }
                }
                guard input["command"] != nil || input["networkApprovalContext"] != nil else {
                    try channel.send(["id": id, "result": deny]); return
                }
                detail = try AgentPermissionChannel.pretty(input)
            } else {
                tool = "Diff"
                guard let patch = changes[item] else { try channel.send(["id": id, "result": deny]); return }
                detail = patch
            }
        case "item/permissions/requestApproval":
            tool = "Permissions"
            guard let rights = params["permissions"] as? AgentJSON, !rights.isEmpty else { try decline(id); return }
            detail = try AgentPermissionChannel.pretty(rights)
            allow = ["permissions": rights, "scope": "turn"]
            deny = ["permissions": AgentJSON(), "scope": "turn"]
        default:
            try decline(id)
            return
        }
        try channel.request(key(id), tool: tool, detail: detail, context: context,
                            allow: ["id": id, "result": allow], deny: ["id": id, "result": deny])
    }

    private func geminiUpdate(_ update: AgentJSON) throws -> [AgentEvent] {
        let type = update["sessionUpdate"] as? String
        if type == "agent_message_chunk", let content = update["content"] as? AgentJSON,
           content["type"] as? String == "text", let text = content["text"] as? String {
            return [.delta(text)]
        }
        guard type == "tool_call" || type == "tool_call_update",
              let id = update["toolCallId"] as? String else { return [] }
        let call = (acpCalls[id] ?? [:]).merging(update) { _, rhs in rhs }
        acpCalls[id] = call
        let status = call["status"] as? String
        let done = status == "completed" || status == "failed" || status == "cancelled"
        if done, let request = acpRequests.removeValue(forKey: id) { try channel.withdraw(request) }
        let label = call["title"] as? String ?? call["kind"] as? String ?? "Tool"
        let chunks = update["content"] as? [AgentJSON] ?? []
        let text = chunks.compactMap { ($0["content"] as? AgentJSON)?["text"] as? String }
        return [.tool(id: id, label: label, detail: text.joined(separator: "\n"), succeeded: done ? status == "completed" : nil)]
    }

    private func geminiPermission(_ id: Any, _ params: AgentJSON) throws {
        func answer(_ selection: String?) -> AgentJSON {
            let outcome = selection.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
            return ["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]]
        }
        guard let change = params["toolCall"] as? AgentJSON,
              let callID = change["toolCallId"] as? String, !callID.isEmpty,
              let options = params["options"] as? [AgentJSON] else { try channel.send(answer(nil)); return }
        // Only use unique, explicitly offered one-shot IDs, never a translated button name.
        func option(_ kind: String) -> String? {
            let matches = options.filter { $0["kind"] as? String == kind }
            guard matches.count == 1, let value = matches[0]["optionId"] as? String, !value.isEmpty,
                  options.filter({ $0["optionId"] as? String == value }).count == 1 else { return nil }
            return value
        }
        let call = (acpCalls[callID] ?? [:]).merging(change) { _, rhs in rhs }
        guard let once = option("allow_once"), let title = call["title"] as? String, !title.isEmpty else {
            try channel.send(answer(nil)); return
        }
        var detail: AgentJSON = ["title": title]
        for field in ["rawInput", "content", "locations"] {
            if let value = call[field], !(value is NSNull), (value as? [Any])?.isEmpty != true { detail[field] = value }
        }
        let request = try key(id)
        if let old = acpRequests[callID] { try channel.withdraw(old) }
        acpRequests[callID] = request
        try channel.request(request, tool: call["kind"] as? String ?? "Tool",
                            detail: AgentPermissionChannel.pretty(detail), context: "",
                            allow: answer(once), deny: answer(option("reject_once")))
    }
}
