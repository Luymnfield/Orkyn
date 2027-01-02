import Foundation

/// One stdio server per conversation, serving one turn at a time. Never retry a prompt on a different transport:
/// even a lost reply can follow an already-applied edit.
final class AgentRPC {
    private let provider: NativeAgent
    private let conversation: UUID
    private let channel: AgentPermissionChannel
    private var prompt: String?
    private(set) var session: UUID?
    /// The CLI's own name for the conversation, if that is not a UUID.
    private(set) var name: String?
    private var wire: String? { name ?? session.map(provider.wireID) }
    // initialize, open/load, then prompt/start for every turn.
    private var phase = 1
    /// Grok wants to be told which saved login to use before a conversation opens.
    private var opening: AgentJSON?
    private var request = 0
    /// The conversation is open and no prompt was sent yet.
    var ready: Bool { phase == 3 && prompt == nil }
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
    /// Model and effort by the category the agent gives its own options. Set before the first prompt.
    private var options: [(category: String, value: String)] = []
    private var offered: [AgentJSON] = []
    private var configuring: String?
    private var said = ""
    /// ACP agents say in the handshake whether they can see pictures.
    private var takesImages = false
    private var resumes = false
    /// Requests that added a message to the running turn.
    private var additions: [Int: UUID] = [:]
    private let model: String?
    private let effort: String?

    init(session: AgentSession, prompt: String?, channel: AgentPermissionChannel) throws {
        self.provider = session.provider
        conversation = session.id
        self.session = session.remoteID
        name = session.remoteID == nil ? nil : session.remoteName
        self.prompt = prompt
        self.channel = channel
        model = session.model
        effort = session.effort
        if provider.takesOptions {
            options = [("model", session.model), ("thought_level", session.effort)].compactMap { id, value in value.map { (id, $0) } }
            // Copilot can be set up to approve everything itself. Approvals belong to the user here.
            if provider == .copilot { options.insert(("permissions", "off"), at: 0) }
            // Muse would otherwise decide itself which actions need approval.
            if provider == .muse { options.insert(("mode", "promptUnmatched"), at: 0) }
        }
        let info = ["name": "orkyn", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"]
        if provider == .codex {
            try send("initialize", ["clientInfo": info])
        } else {
            try send("initialize", ["protocolVersion": 1, "clientCapabilities": AgentJSON(), "clientInfo": info])
        }
    }

    private func send(_ method: String, _ params: AgentJSON) throws {
        request += 1
        var frame: AgentJSON = ["method": method, "id": request, "params": params]
        if provider.acp { frame["jsonrpc"] = "2.0" }
        try channel.send(frame)
    }

    /// Sends the next prompt on an open conversation. A turn never sees the previous one's IDs.
    func begin(_ prompt: String) throws {
        guard phase >= 3, session != nil else { throw AgentRunError.incomplete }
        phase = 3
        turn = nil
        changes = [:]
        acpRequests = [:]
        acpCalls = [:]
        additions = [:]
        self.prompt = prompt
        try start()
    }

    /// Codex takes a message while it works, but only for the turn that is running.
    func steer(_ id: UUID, _ text: String) throws -> Bool {
        guard provider == .codex, phase == 4, let turn, let thread = wire else { return false }
        try send("turn/steer", ["threadId": thread, "expectedTurnId": turn, "input": AgentAttachments.codex(text)])
        additions[request] = id
        return true
    }

    private func start() throws {
        guard let prompt, let id = wire else { return }
        said = ""
        if provider == .codex {
            var turn: AgentJSON = ["threadId": id, "input": AgentAttachments.codex(prompt)]
            if let model { turn["model"] = model }
            if let effort { turn["effort"] = effort }
            try send("turn/start", turn)
        } else {
            try send("session/prompt", ["sessionId": id, "prompt": AgentAttachments.acp(prompt, images: takesImages)])
        }
    }

    private func configure() throws -> [AgentEvent] {
        while let id = wire, !options.isEmpty {
            let option = options.removeFirst()
            guard let known = offered.first(where: { $0["category"] as? String == option.category }), let name = known["id"] as? String else {
                // A conversation must not silently run with another model.
                if option.category == "model" { return try complete(.error("\(provider.name): \(option.value) is not available.")) }
                continue
            }
            // Copilot names a current model it may not have applied yet.
            if known["currentValue"] as? String == option.value, provider != .copilot || option.category != "model" { continue }
            configuring = option.category
            try send("session/set_config_option", ["sessionId": id, "configId": name, "value": option.value])
            return []
        }
        phase = 3
        try start()
        return []
    }

    private func open(_ params: AgentJSON) throws {
        try send(session == nil ? "session/new" : resumes ? "session/resume" : "session/load", params)
    }

    /// In the user's words where the reason is known. Some agents hide it behind "Internal error".
    private func message(_ error: AgentJSON) -> String {
        if error["code"] as? Int == -32000, let command = provider.signInCommand {
            return String(format: String(localized: "%@ 还没有登录。在终端里运行 “%@”，然后重新发送。"), provider.name, command)
        }
        let text = error["message"] as? String ?? "RPC error"
        guard let detail = (error["data"] as? AgentJSON)?["message"] as? String, !detail.isEmpty, !text.contains(detail) else { return text }
        return text == "Internal error" ? detail : text + "\n" + detail
    }

    private func complete(_ event: AgentEvent) throws -> [AgentEvent] {
        try channel.finish()
        return [event]
    }

    private func response(_ frame: AgentJSON) throws -> [AgentEvent] {
        if let number = frame["id"] as? Int, let id = additions.removeValue(forKey: number) {
            // Refused, for example because the turn is just ending: the next turn takes it.
            guard frame["error"] == nil, let text = channel.unread.removeValue(forKey: id) else { try channel.unsteer(id, giveUp: true); return [] }
            return [.steered(id, text)]
        }
        guard frame["id"] as? Int == request else { return [] }
        if let option = configuring {
            configuring = nil
            // An effort this model does not offer keeps the model's own. A wrong model must not run silently.
            if let error = frame["error"] as? AgentJSON, option != "thought_level" { return try complete(.error(error["message"] as? String ?? "RPC error")) }
            if let changed = (frame["result"] as? AgentJSON)?["configOptions"] as? [AgentJSON] { offered = changed }
            return try configure()
        }
        if let error = frame["error"] as? AgentJSON {
            return try complete(.error(message(error)))
        }
        guard let result = frame["result"] as? AgentJSON else { throw AgentRunError.incomplete }
        if let params = opening {
            opening = nil
            try open(params)
            return []
        }
        switch phase {
        case 1:
            phase = 2
            var params: AgentJSON = ["cwd": channel.directory]
            if provider == .codex {
                try channel.send(["method": "initialized"])
                params["approvalsReviewer"] = "user"
                params["threadId"] = session?.uuidString.lowercased()
                if let model { params["model"] = model }
                try send(session == nil ? "thread/start" : "thread/resume", params)
            } else {
                guard result["protocolVersion"] as? Int == 1 else { throw AgentRunError.incomplete }
                params["mcpServers"] = AgentTools.acp(AgentTools.command(conversation))
                params["sessionId"] = wire
                // Loading replays the history, resuming does not. An agent may offer only one of them.
                let abilities = result["agentCapabilities"] as? AgentJSON ?? [:]
                takesImages = (abilities["promptCapabilities"] as? AgentJSON)?["image"] as? Bool == true
                resumes = abilities["loadSession"] as? Bool != true && (abilities["sessionCapabilities"] as? AgentJSON)?["resume"] != nil
                if let login = provider.login(offered: result["authMethods"] as? [AgentJSON] ?? [], ProcessInfo.processInfo.environment) {
                    opening = params
                    try send("authenticate", ["methodId": login])
                } else { try open(params) }
            }
        case 2:
            let returned: String?
            if provider == .codex {
                returned = (result["thread"] as? AgentJSON)?["id"] as? String
            } else {
                // ACP load returns capabilities and replays history before this response.
                returned = result["sessionId"] as? String ?? wire
            }
            guard let id = provider.sessionID(returned), session == nil || session == id else {
                throw AgentRunError.wrongSession
            }
            session = id
            name = returned.flatMap { UUID(uuidString: $0) == nil && provider == .opencode ? $0 : nil }
            offered = result["configOptions"] as? [AgentJSON] ?? []
            return [.session(id, name: name)] + (try configure())
        case 3:
            if provider.acp {
                let reason = result["stopReason"] as? String
                let usage = (result["usage"] as? AgentJSON).flatMap { FleetUsage.parse($0) }
                // Antigravity reports used-up quota as an ordinary answer.
                let notice = said.trimmingCharacters(in: .whitespacesAndNewlines)
                if provider == .antigravity, notice.hasPrefix("⚠"), AgentRelay.geminiExhausted(notice) { return try complete(.error(notice)) }
                let events = try complete(reason == "end_turn" ? .done : .error(reason ?? provider.name + " error"))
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
        let scope = params[provider == .codex ? "threadId" : "sessionId"] as? String
        let matches = provider.sessionID(scope).map { $0 == session && phase >= 3 } ?? false

        // JSON-RPC requests always need a response, even if a different session owns them.
        if let requestID = frame["id"] {
            switch (matches, provider, method) {
            case (true, _, "session/request_permission") where provider.acp:
                try geminiPermission(requestID, params)
            case (true, .codex, _) where turn != nil && (params["turnId"] as? String) == turn:
                try codexPermission(requestID, method, params)
            default:
                try decline(requestID)
            }
            return []
        }
        // Cancellation is also valid without a session in the ACP transport.
        if method == "$/cancelRequest", scope == nil || matches, let cancelled = params["id"] {
            try channel.withdraw(key(cancelled))
            return []
        }
        guard matches else { return [] }
        switch provider {
        case .claude: return []
        case .codex:
            if method == "serverRequest/resolved", let resolved = params["requestId"] {
                try channel.withdraw(key(resolved))
                return []
            }
        default:
            guard method == "session/update", let delta = params["update"] as? AgentJSON else { return [] }
            return try geminiUpdate(delta)
        }
        guard let turn else { return [] }
        if method == "turn/completed", let info = params["turn"] as? AgentJSON, info["id"] as? String == turn {
            let error = (info["error"] as? AgentJSON)?["message"] as? String
            return try complete(info["status"] as? String == "completed" ? .done : .error(error ?? "Codex turn interrupted"))
        }
        guard params["turnId"] as? String == turn else { return [] }
        if method == "thread/tokenUsage/updated", let fields = params["tokenUsage"] as? AgentJSON,
           let total = fields["total"] as? AgentJSON, let usage = FleetUsage.parse(total) {
            let last = (fields["last"] as? AgentJSON)?["totalTokens"] as? Int
            let limit = fields["modelContextWindow"] as? Int
            return [.usage(usage, threadTotal: true)] + (last == nil ? [] : [.context(used: last, limits: limit.map { ["": $0] } ?? [:])])
        }
        if method == "turn/plan/updated" { return AgentStep.list(params["plan"]).map { [.steps($0)] } ?? [] }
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
            detail = PatchReview.render(item["changes"])
            changes[id] = done || detail.isEmpty ? nil : detail
        case "mcpToolCall":
            let tool = item["tool"] as? String ?? "MCP", server = item["server"] as? String ?? ""
            label = server == AgentTools.server ? "Orkyn · " + tool : tool
            let output = ((item["result"] as? AgentJSON)?["content"] as? [AgentJSON])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
            detail = server == AgentTools.server ? output ?? "" : server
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
        if provider.acp { reply["jsonrpc"] = "2.0" }
        try channel.send(reply)
    }
}

private extension AgentRPC {
    func codexPermission(_ id: Any, _ method: String, _ params: AgentJSON) throws {
        func packet(_ value: AgentJSON) -> AgentJSON { ["id": id, "result": value] }
        guard let item = params["itemId"] as? String, !item.isEmpty,
              let review = try CodexReview.prepare(method, params, patch: changes[item]) else {
            return try decline(id)
        }
        guard let body = review.body else { return try channel.send(packet(review.no)) }
        let notes = ["cwd", "reason", "grantRoot"].compactMap { params[$0] as? String }
        try channel.request(key(id), tool: review.name, detail: body,
                            context: PromptText.clean(notes.joined(separator: "\n")),
                            allow: packet(review.yes), deny: packet(review.no))
    }

    func geminiUpdate(_ update: AgentJSON) throws -> [AgentEvent] {
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            guard let block = update["content"] as? AgentJSON, block["type"] as? String == "text",
                  let delta = block["text"] as? String else { return [] }
            if said.count < 400 { said += delta }
            return [.delta(delta)]
        case "tool_call_update", "tool_call":
            guard let ref = update["toolCallId"] as? String else { return [] }
            acpCalls[ref, default: [:]].merge(update, uniquingKeysWith: { $1 })
            let state = acpCalls[ref] ?? [:]
            let result = ["completed": true, "failed": false, "cancelled": false][state["status"] as? String ?? ""]
            if result != nil {
                if let pending = acpRequests.removeValue(forKey: ref) { try channel.withdraw(pending) }
                acpCalls[ref] = nil
            }
            let blocks = update["content"] as? [AgentJSON] ?? []
            let output = blocks.compactMap { ($0["content"] as? AgentJSON)?["text"] as? String }
            let name = state["title"] as? String ?? state["kind"] as? String ?? "Tool"
            return [.tool(id: ref, label: PromptText.clean(name), detail: output.joined(separator: "\n"), succeeded: result)]
        case "plan": return AgentStep.list(update["entries"]).map { [.steps($0)] } ?? []
        case "usage_update":
            guard let used = update["used"] as? Int, let size = update["size"] as? Int, size > 0 else { return [] }
            return [.context(used: used, limits: ["": size])]
        default: return []
        }
    }

    func geminiPermission(_ id: Any, _ params: AgentJSON) throws {
        func packet(_ option: String? = nil) -> AgentJSON {
            var value = ["outcome": "cancelled"]
            if let option { value = ["optionId": option, "outcome": "selected"] }
            return ["id": id, "jsonrpc": "2.0", "result": ["outcome": value]]
        }
        guard let delta = params["toolCall"] as? AgentJSON,
              let ref = delta["toolCallId"] as? String, !ref.isEmpty else { return try channel.send(packet()) }
        if let prior = acpRequests.removeValue(forKey: ref) { try channel.withdraw(prior) }
        var snapshot = acpCalls[ref] ?? [:]
        for (field, value) in delta { snapshot[field] = value }
        guard let options = ACPChoice(params["options"]), ClaudePermissionPresentation.text(snapshot["title"]) != nil
        else { return try channel.send(packet()) }
        let token = try key(id)
        let fields = snapshot.filter { ["title", "locations", "rawInput", "content"].contains($0.key) }
        let tool = ClaudePermissionPresentation.text(snapshot["kind"]) ?? "Tool"
        try channel.request(token, tool: tool, detail: AgentPermissionChannel.pretty(fields), context: "",
                            allow: packet(options.permit), deny: packet(options.reject))
        acpRequests[ref] = token
    }
}

extension NativeAgent {
    /// The login to name before the first conversation. Only what the CLI already has, never a browser window.
    func login(offered: [AgentJSON], _ environment: [String: String]) -> String? {
        guard self == .grok else { return nil }
        if environment["XAI_API_KEY"]?.trimmingCharacters(in: .whitespaces).isEmpty == false { return "xai.api_key" }
        return offered.contains { $0["id"] as? String == "cached_token" } ? "cached_token" : nil
    }
}
