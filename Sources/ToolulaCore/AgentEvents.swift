import Foundation

/// Only user-visible fields are forwarded. In particular, never persist raw CLI events or reasoning blocks.
public enum AgentEvent: Sendable, Equatable {
    case session(UUID)
    case usage(FleetUsage, threadTotal: Bool = false)
    case delta(String)
    case message(String)
    case tool(id: String, label: String, detail: String, succeeded: Bool?)
    /// The agent has read a message that the user added to the running turn.
    case steered(UUID, String)
    case done
    case error(String)
}

typealias AgentJSON = [String: Any]

extension NativeAgent {
    public func events(line: Data) -> [AgentEvent] {
        guard let json = try? JSONSerialization.jsonObject(with: line) as? AgentJSON,
              let type = json["type"] as? String else { return [] }
        let events: [AgentEvent]
        switch self {
        case .claude: events = claudeEvents(type, json)
        case .codex: events = codexEvents(type, json)
        case .gemini, .antigravity, .kimi, .deepseek: events = geminiEvents(type, json)
        }
        if type == (self == .codex ? "turn.completed" : "result"),
           let fields = json[self == .gemini ? "stats" : "usage"] as? AgentJSON,
           let usage = FleetUsage.parse(fields, cost: json["total_cost_usd"] as? Double) {
            return [.usage(usage)] + events
        }
        return events
    }

    private func geminiEvents(_ type: String, _ json: AgentJSON) -> [AgentEvent] {
        let error = (json["error"] as? AgentJSON)?["message"] as? String
        switch type {
        case "init":
            guard let id = (json["session_id"] as? String).flatMap(UUID.init(uuidString:)) else { return [] }
            return [.session(id)]
        case "message":
            guard json["role"] as? String == "assistant", let text = json["content"] as? String else { return [] }
            return json["delta"] as? Bool == true ? [.delta(text)] : [.message(text)]
        case "tool_use":
            guard let id = json["tool_id"] as? String, let name = json["tool_name"] as? String else { return [] }
            let params = json["parameters"] as? AgentJSON ?? [:]
            let detail = ["command", "file_path", "path", "pattern"].compactMap { params[$0] as? String }.first
            return [.tool(id: id, label: name, detail: detail ?? "", succeeded: nil)]
        case "tool_result":
            guard let id = json["tool_id"] as? String else { return [] }
            return [.tool(id: id, label: "", detail: error ?? json["output"] as? String ?? "",
                          succeeded: json["status"] as? String == "success")]
        case "error" where json["severity"] as? String == "error":
            return [.error(json["message"] as? String ?? "Gemini CLI error")]
        case "result":
            return json["status"] as? String == "success" ? [.done] : [.error(error ?? "Gemini CLI error")]
        default: return []
        }
    }

    private func claudeEvents(_ type: String, _ json: AgentJSON) -> [AgentEvent] {
        switch type {
        case "system" where json["subtype"] as? String == "init":
            guard let id = (json["session_id"] as? String).flatMap(UUID.init(uuidString:)) else { return [] }
            return [.session(id)]
        case "stream_event":
            guard let event = json["event"] as? AgentJSON, let delta = event["delta"] as? AgentJSON,
                  delta["type"] as? String == "text_delta", let text = delta["text"] as? String else { return [] }
            return [.delta(text)]
        case "assistant", "user":
            guard let message = json["message"] as? AgentJSON,
                  let blocks = message["content"] as? [AgentJSON] else { return [] }
            return blocks.compactMap { block in
                switch block["type"] as? String {
                case "text" where type == "assistant":
                    return (block["text"] as? String).map(AgentEvent.message)
                case "tool_use" where type == "assistant":
                    guard let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
                    let input = block["input"] as? AgentJSON ?? [:]
                    let own = "mcp__\(AgentTools.server)__"
                    let ours = name.hasPrefix(own)
                    let keys = ours ? ["action", "prompt", "app", "name", "url", "script", "keys", "text"] : ["command", "file_path", "pattern", "path"]
                    let detail = keys.compactMap { input[$0] as? String }.first
                    return .tool(id: id, label: ours ? "Orkyn · " + name.dropFirst(own.count) : name, detail: detail ?? "", succeeded: nil)
                case "tool_result" where type == "user":
                    guard let id = block["tool_use_id"] as? String else { return nil }
                    let content = block["content"] as? String ?? (block["content"] as? [AgentJSON])?
                        .compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
                    return .tool(id: id, label: "", detail: content, succeeded: block["is_error"] as? Bool != true)
                default: return nil
                }
            }
        case "result":
            let text = json["result"] as? String ?? (json["errors"] as? [String])?.joined(separator: "\n") ?? ""
            if json["is_error"] as? Bool == true { return [.error(text.isEmpty ? "Claude Code error" : text)] }
            return (text.isEmpty ? [] : [.message(text)]) + [.done]
        default: return []
        }
    }

    private func codexEvents(_ type: String, _ json: AgentJSON) -> [AgentEvent] {
        switch type {
        case "thread.started":
            guard let id = (json["thread_id"] as? String).flatMap(UUID.init(uuidString:)) else { return [] }
            return [.session(id)]
        case "item.started", "item.completed":
            guard let item = json["item"] as? AgentJSON, let kind = item["type"] as? String else { return [] }
            let finished = type == "item.completed"
            if kind == "agent_message", finished, let text = item["text"] as? String { return [.message(text)] }
            guard let id = item["id"] as? String else { return [] }
            let label: String
            let detail: String
            switch kind {
            case "command_execution":
                label = item["command"] as? String ?? "Shell"
                detail = item["aggregated_output"] as? String ?? ""
            case "file_change":
                label = "Diff"
                detail = (item["changes"] as? [AgentJSON] ?? []).compactMap { $0["path"] as? String }.joined(separator: "\n")
            case "mcp_tool_call":
                let tool = item["tool"] as? String ?? "MCP", server = item["server"] as? String ?? ""
                label = server == AgentTools.server ? "Orkyn · " + tool : tool
                let output = ((item["result"] as? AgentJSON)?["content"] as? [AgentJSON])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
                detail = server == AgentTools.server ? output ?? "" : server
            case "web_search":
                label = "Search"
                detail = item["query"] as? String ?? ""
            default: return []
            }
            let ok = (item["exit_code"] as? Int ?? 0) == 0 && item["status"] as? String != "failed"
            return [.tool(id: id, label: label, detail: detail, succeeded: finished ? ok : nil)]
        case "turn.completed": return [.done]
        case "turn.failed", "error":
            let error = json["error"] as? AgentJSON ?? json
            return [.error(error["message"] as? String ?? "Codex error")]
        default: return []
        }
    }
}

/// A turn owns a single streaming bubble and a map of tool IDs. IDs may repeat on the next CLI invocation.
public struct AgentTurn {
    private var streaming = false
    public private(set) var usage: FleetUsage?
    private var threadBase: Int?
    private var tools: [String: Int] = [:]
    public private(set) var finished = false
    public private(set) var receivedID = false
    public private(set) var failure: String?

    public init() {}

    public mutating func apply(_ event: AgentEvent, to session: inout AgentSession) throws {
        switch event {
        case .usage(let value, let cumulative):
            if cumulative {
                // Codex sends repeated thread totals, including earlier resumed turns.
                let base = threadBase ?? session.codexThreadTokens ?? 0
                threadBase = base
                guard value.tokens > (session.codexThreadTokens ?? 0) else { return }
                session.codexThreadTokens = value.tokens
                usage = FleetUsage(tokens: value.tokens - base, bytes: 0)
            } else if session.provider == .claude, let total = value.reportedUSD {
                // Claude reports cumulative cost across --resume, but turn-local tokens.
                let previous = session.claudeThreadUSD ?? 0
                session.claudeThreadUSD = total
                // A message that arrives at the very end makes the CLI report twice in one turn.
                usage = FleetUsage(tokens: value.tokens + (usage?.tokens ?? 0), bytes: 0,
                                   reportedUSD: (total >= previous ? total - previous : total) + (usage?.reportedUSD ?? 0))
            } else { usage = value }
        case .session(let id):
            guard session.remoteID == nil || session.remoteID == id else { throw AgentRunError.wrongSession }
            session.remoteID = id
            receivedID = true
        case .delta(let text):
            if !streaming { session.entries.append(AgentEntry(.assistant)) }
            session.entries[session.entries.count - 1].text += text
            streaming = true
        case .message(let text):
            if streaming {
                session.entries[session.entries.count - 1].text = text
            } else if session.entries.last?.kind != .assistant || session.entries.last?.text != text {
                session.entries.append(AgentEntry(.assistant, text))
            }
            streaming = false
        case let .tool(id, label, detail, success):
            streaming = false
            if let index = tools[id] {
                if !detail.isEmpty && session.entries[index].detail != detail {
                    let prefix = session.entries[index].detail.isEmpty ? "" : "\n"
                    session.entries[index].detail += prefix + String(detail.prefix(4096))
                }
                session.entries[index].succeeded = success
            } else {
                tools[id] = session.entries.count
                session.entries.append(AgentEntry(.tool, String(label.prefix(512)), detail: String(detail.prefix(4096)), succeeded: success))
            }
        case .steered(_, let text):
            streaming = false
            session.entries.append(AgentEntry(.user, text, detail: AgentEntry.steered))
        case .done:
            finished = true
            failure = nil
        case .error(let message):
            failure = message
        }
    }
}
