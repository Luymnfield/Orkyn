import Foundation

/// One question to Claude Code that comes back as a filled form. It has no tools, no settings and no memory.
enum ClaudeForm {
    /// Blocks until Claude Code has answered.
    static func fill(_ form: AgentJSON, instructions: String, input text: String, executable: String? = nil) throws -> AgentJSON {
        guard let binary = executable ?? NativeAgent.claude.executable else { throw Positions.Failure("Claude Code is not installed.") }
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: form, options: .sortedKeys), as: UTF8.self)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--print", "--output-format", "json", "--tools", "", "--setting-sources", "", "--strict-mcp-config", "--no-session-persistence",
                             "--model", "sonnet", "--max-budget-usd", "0.50", "--json-schema", schema, "--system-prompt", instructions]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = ProcessInfo.processInfo.environment.merging(AgentProcess.environment) { _, new in new }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { if process.isRunning { process.terminate() } }
        // The program may end before it has read everything; that must not end Orkyn.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? AgentJSON ?? [:]
        guard let filled = reply["structured_output"] as? AgentJSON else {
            let reason = (reply["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw Positions.Failure(reason.isEmpty ? "Claude did not return a draft. Try again." : String(reason.prefix(400)))
        }
        return filled
    }
}
