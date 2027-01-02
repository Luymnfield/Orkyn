import Foundation

/// A model the installed CLI offers the signed-in account.
public struct AgentModel: Codable, Identifiable, Hashable, Sendable {
    /// Passed to the CLI as is. Empty selects the CLI's own default.
    public let id: String
    public let name: String
    public let summary: String
    public let efforts: [String]
    public let defaultEffort: String?
    /// The full model name behind an alias.
    public let resolved: String?

    public init(id: String, name: String, summary: String = "", efforts: [String] = [], defaultEffort: String? = nil,
                resolved: String? = nil) {
        self.id = id
        self.name = name
        self.summary = summary
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.resolved = resolved
    }
}

/// Asks the CLI itself, so the list matches its own model menu. No prompt is sent and no session is saved.
public enum AgentCatalog {
    public static func fetch(_ provider: NativeAgent, executable: String? = nil, codexHome: String? = nil) throws -> [AgentModel] {
        guard let binary = executable ?? provider.executable else { return [] }
        switch provider {
        case .claude:
            let request: AgentJSON = ["type": "control_request", "request_id": "models", "request": ["subtype": "initialize"]]
            let arguments = ["--print", "--output-format", "stream-json", "--verbose", "--input-format", "stream-json",
                             "--no-session-persistence", "--strict-mcp-config", "--settings", "{\"disableAllHooks\":true}"]
            return try ask(binary, arguments, [:], [request]) { frame in
                guard frame["type"] as? String == "control_response" else { return nil }
                return claude(((frame["response"] as? AgentJSON)?["response"] as? AgentJSON) ?? [:])
            }
        case .codex:
            let info = ["name": "orkyn", "version": "1"]
            var env: [String: String] = [:]
            if let codexHome { env = BotProfiles.environment(for: codexHome, inheriting: ProcessInfo.processInfo.environment) }
            return try ask(binary, ["app-server", "--listen", "stdio://"], env,
                           [["id": 1, "method": "initialize", "params": ["clientInfo": info]], ["method": "initialized"],
                            ["id": 2, "method": "model/list", "params": AgentJSON()]]) { frame in
                guard frame["id"] as? Int == 2 else { return nil }
                return codex(frame["result"] as? AgentJSON ?? [:])
            }
        case .gemini:
            return [AgentModel(id: "pro", name: "Gemini Pro"), AgentModel(id: "flash", name: "Gemini Flash")]
        case .antigravity:
            // Opening a protocol session would leave an empty conversation in the user's history.
            return antigravity(try text(binary, ["models"]))
        case .kimi:
            return kimi(try text(binary, ["provider", "list", "--json"]))
        case .opencode:
            return opencode(try text(binary, ["models", "--verbose"]))
        case .grok:
            return try ask(binary, NativeAgent.grok.arguments(resuming: nil), [:], [hello]) { frame in
                guard frame["id"] as? Int == 1 else { return nil }
                return grok(((frame["result"] as? AgentJSON)?["_meta"] as? AgentJSON)?["modelState"] as? AgentJSON ?? [:])
            }
        case .copilot:
            // Only a conversation knows the models of the user's plan. It must not stay in Copilot's history.
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-models-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var opened: String?
            defer {
                if let opened { forgetCopilot(opened, folder: folder.lastPathComponent) }
                try? FileManager.default.removeItem(at: folder)
            }
            return try ask(binary, NativeAgent.copilot.arguments(resuming: nil), [:], [hello, start(in: folder.path)], wait: true) { frame in
                guard frame["id"] as? Int == 2 else { return nil }
                let result = frame["result"] as? AgentJSON ?? [:]
                opened = result["sessionId"] as? String
                return options(result["configOptions"] as? [AgentJSON] ?? [])
            }
        case .muse:
            // Without a log, the conversation that the list needs leaves nothing behind.
            return try ask(binary, NativeAgent.muse.arguments(resuming: nil) + ["--no-session-log"], [:],
                           [hello, start(in: FileManager.default.temporaryDirectory.path)]) { frame in
                guard frame["id"] as? Int == 2 else { return nil }
                return options((frame["result"] as? AgentJSON)?["configOptions"] as? [AgentJSON] ?? [])
            }
        case .deepseek:
            // It has no list command, so this leaves one empty conversation for the temporary folder in its history.
            let folder = FileManager.default.temporaryDirectory.path
            return try ask(binary, ["acp"], [:], [hello, start(in: folder)]) { frame in
                guard frame["id"] as? Int == 2 else { return nil }
                return options((frame["result"] as? AgentJSON)?["configOptions"] as? [AgentJSON] ?? [])
            }
        }
    }

    private static let hello: AgentJSON = ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
        "protocolVersion": 1, "clientCapabilities": AgentJSON(), "clientInfo": ["name": "orkyn", "version": "1"]] as AgentJSON]

    private static func start(in folder: String) -> AgentJSON {
        ["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": folder, "mcpServers": [AgentJSON]()] as AgentJSON]
    }

    /// Removes only a session whose own notes name the folder that was made for the list.
    static func forgetCopilot(_ id: String, folder: String, home: URL? = nil) {
        guard UUID(uuidString: id) != nil else { return }
        let base = home ?? ProcessInfo.processInfo.environment["COPILOT_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".copilot")
        let session = base.appendingPathComponent("session-state").appendingPathComponent(id)
        guard let notes = try? String(contentsOf: session.appendingPathComponent("workspace.yaml"), encoding: .utf8), notes.contains(folder) else { return }
        try? FileManager.default.removeItem(at: session)
    }

    /// Weakest first. Names this list does not know come last.
    static func sorted(_ efforts: [String]) -> [String] {
        let order = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        return efforts.sorted { (order.firstIndex(of: $0) ?? order.count, $0) < (order.firstIndex(of: $1) ?? order.count, $1) }
    }

    /// `opencode models --verbose` prints "provider/model" and then what it knows about it as JSON, over and over.
    static func opencode(_ text: String) -> [AgentModel] {
        var models: [AgentModel] = [], id: String?, body = ""
        func finish() {
            guard let id else { return }
            let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? AgentJSON
            models.append(AgentModel(id: id, name: json?["name"] as? String ?? id, summary: id.components(separatedBy: "/")[0],
                                     efforts: sorted(Array((json?["variants"] as? AgentJSON ?? [:]).keys))))
        }
        for line in text.split(separator: "\n") {
            if let first = line.first, first.isLetter || first.isNumber, line.contains("/"), !line.contains(" ") {
                finish()
                id = String(line)
                body = ""
            } else { body += line + "\n" }
        }
        finish()
        return models
    }

    /// Grok names its models and their efforts when it starts, without a conversation.
    static func grok(_ state: AgentJSON) -> [AgentModel] {
        (state["availableModels"] as? [AgentJSON] ?? []).compactMap { item in
            guard let id = item["modelId"] as? String else { return nil }
            let meta = item["_meta"] as? AgentJSON ?? [:]
            let efforts = meta["supportsReasoningEffort"] as? Bool == true ? meta["reasoningEfforts"] as? [AgentJSON] ?? [] : []
            func value(_ effort: AgentJSON) -> String? { effort["id"] as? String ?? effort["value"] as? String }
            return AgentModel(id: id, name: item["name"] as? String ?? id, summary: item["description"] as? String ?? "",
                              efforts: sorted(efforts.compactMap(value)),
                              defaultEffort: efforts.first { $0["default"] as? Bool == true }.flatMap(value))
        }
    }

    private static func text(_ binary: String, _ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = ProcessInfo.processInfo.environment.merging(AgentProcess.environment) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if process.isRunning { process.terminate() } }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    static func kimi(_ text: String) -> [AgentModel] {
        let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? AgentJSON
        return (json?["models"] as? [String: AgentJSON] ?? [:]).sorted { $0.key < $1.key }.map { id, item in
            AgentModel(id: id, name: item["displayName"] as? String ?? id, efforts: item["supportEfforts"] as? [String] ?? [], defaultEffort: item["defaultEffort"] as? String)
        }
    }

    /// Session options of the Agent Client Protocol. Models may come in groups.
    static func options(_ list: [AgentJSON]) -> [AgentModel] {
        func values(_ category: String) -> [AgentJSON] {
            (list.first { $0["category"] as? String == category }?["options"] as? [AgentJSON] ?? []).flatMap { item in
                (item["options"] as? [AgentJSON])?.map { $0.merging(["group": item["name"] ?? ""]) { $1 } } ?? [item]
            }
        }
        let efforts = values("thought_level").compactMap { $0["value"] as? String }
        return values("model").compactMap { item in
            guard let id = item["value"] as? String else { return nil }
            return AgentModel(id: id, name: item["name"] as? String ?? id, summary: item["description"] as? String ?? item["group"] as? String ?? "", efforts: efforts)
        }
    }

    /// `agy models` prints one line per model and effort: "gemini-x-high<tab>Gemini X (High)".
    static func antigravity(_ text: String) -> [AgentModel] {
        let order = ["none", "low", "medium", "high", "xhigh", "max"]
        var ids: [String] = [], names: [String: String] = [:], efforts: [String: [String]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].contains(" ") else { continue }
            let effort = parts[0].split(separator: "-").last.map(String.init).flatMap { order.contains($0) ? $0 : nil }
            let id = effort.map { String(parts[0].dropLast($0.count + 1)) } ?? parts[0]
            if names[id] == nil {
                ids.append(id)
                names[id] = effort == nil ? parts[1] : parts[1].replacingOccurrences(of: #"\s*\([^()]*\)$"#, with: "", options: .regularExpression)
            }
            if let effort { efforts[id, default: []].append(effort) }
        }
        return ids.map { id in AgentModel(id: id, name: names[id] ?? id, efforts: order.filter { efforts[id]?.contains($0) == true }) }
    }

    static func claude(_ reply: AgentJSON) -> [AgentModel] {
        (reply["models"] as? [AgentJSON] ?? []).compactMap { item in
            guard let value = item["value"] as? String, let name = item["displayName"] as? String else { return nil }
            return AgentModel(id: value == "default" ? "" : value, name: name, summary: item["description"] as? String ?? "",
                              efforts: item["supportedEffortLevels"] as? [String] ?? [],
                              resolved: value == "default" ? nil : item["resolvedModel"] as? String)
        }
    }

    static func codex(_ reply: AgentJSON) -> [AgentModel] {
        (reply["data"] as? [AgentJSON] ?? []).compactMap { item in
            guard item["hidden"] as? Bool != true, let slug = item["model"] as? String, !slug.isEmpty else { return nil }
            let efforts = (item["supportedReasoningEfforts"] as? [AgentJSON] ?? []).compactMap { $0["reasoningEffort"] as? String }
            return AgentModel(id: slug, name: item["displayName"] as? String ?? slug, summary: item["description"] as? String ?? "",
                              efforts: efforts, defaultEffort: item["defaultReasoningEffort"] as? String)
        }
    }

    private static func ask(_ binary: String, _ arguments: [String], _ env: [String: String], _ frames: [AgentJSON],
                            wait: Bool = false, _ parse: (AgentJSON) -> [AgentModel]?) throws -> [AgentModel] {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = (env.isEmpty ? ProcessInfo.processInfo.environment : env).merging(AgentProcess.environment) { _, new in new }
        if arguments == NativeAgent.copilot.arguments(resuming: nil) { NativeAgent.copilot.prepare(&environment) }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let deadline = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
        defer {
            deadline.cancel()
            process.terminate()
            if wait { process.waitUntilExit() }
        }
        for frame in frames {
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: frame) + Data([10]))
        }
        var pending = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw AgentRunError.incomplete }
            pending.append(chunk)
            while let end = pending.firstIndex(of: 10) {
                let line = Data(pending[pending.startIndex..<end])
                pending = Data(pending[pending.index(after: end)...])
                if let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON, let models = parse(frame) { return models }
            }
        }
    }
}
