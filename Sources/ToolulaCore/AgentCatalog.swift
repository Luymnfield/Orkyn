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
        }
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
                            _ parse: (AgentJSON) -> [AgentModel]?) throws -> [AgentModel] {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = (env.isEmpty ? ProcessInfo.processInfo.environment : env).merging(AgentProcess.environment) { _, new in new }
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
