import Foundation
import Darwin

/// Only a user-selected, fixed test command is eligible. The planner and
/// worker cannot supply command strings or flags.
public enum FleetTest: String, Codable, CaseIterable, Sendable {
    case swift, node, python, pytest, rust, go

    var arguments: [String] {
        switch self {
        case .swift: return ["swift", "test"]
        case .node: return ["npm", "test"]
        case .python: return ["python3", "-m", "unittest", "discover"]
        case .pytest: return ["python3", "-m", "pytest", "-q"]
        case .rust: return ["cargo", "test"]
        case .go: return ["go", "test", "./..."]
        }
    }

    public var command: String { arguments.joined(separator: " ") }

    public static func detect(in path: String) -> [FleetTest] {
        let root = URL(fileURLWithPath: path)
        func has(_ file: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path) }
        var result: [Self] = []
        if has("Package.swift") { result.append(.swift) }
        if has("package.json"), let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let script = (json["scripts"] as? [String: Any])?["test"] as? String, !script.isEmpty { result.append(.node) }
        if has("Cargo.toml") { result.append(.rust) }
        if has("go.mod") { result.append(.go) }
        if ["pyproject.toml", "pytest.ini", "setup.py", "requirements.txt"].contains(where: has) {
            result += [.pytest, .python]
        } else if has("tests") { result.append(.python) }
        return result
    }
}

struct FleetOutput {
    let code: Int32
    let text: String
    let truncated: Bool

    /// A file keeps both pipes from filling. Only a bounded excerpt reaches SQLite or a model.
    static func run(_ executable: String, _ arguments: [String], cwd: String, env: [String:String],
                    limit: Int = 8192, timeout: TimeInterval = 90, tail: Bool = false) throws -> Self {
        guard let file = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(file) }
        let output = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.environment = env
        task.currentDirectoryURL = URL(fileURLWithPath: cwd)
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        try task.run()
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            let pid = task.processIdentifier
            let target = getpgid(pid) == pid ? -pid : pid
            if task.isRunning { kill(target, SIGTERM) }
            if finished.wait(timeout: .now() + 1) == .timedOut, task.isRunning { kill(target, SIGKILL) }
            task.waitUntilExit()
            throw WorkspaceError.invalidArgument(String(localized: "检查超时，已停止进程。"))
        }
        let size = try output.seekToEnd()
        let count = min(Int(size), limit)
        try output.seek(toOffset: tail ? size - UInt64(count) : 0)
        let bytes = try output.read(upToCount: count) ?? Data()
        return Self(code: task.terminationStatus, text: String(decoding: bytes, as: UTF8.self),
                    truncated: size > count)
    }
}

struct FleetSnapshot: Equatable, Codable, Sendable {
    let parent: String
    let source: String
    let tree: String
    let integrated: String
}

struct FleetSandbox {
    let source: String
    let parent: String
    let root: URL

    static func withTemporary<T>(source: String, parent: String, _ body: (Self) throws -> T) throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pelorus-verify-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        return try body(Self(source: source, parent: parent, root: root))
    }

    private func git(_ args: [String], in directory: String? = nil, index: String? = nil,
                     limit: Int = 8192, conflicts: Bool = false) throws -> FleetOutput {
        var env = ProcessInfo.processInfo.environment
        if let index { env["GIT_INDEX_FILE"] = root.appendingPathComponent(index).path }
        let flags = ["-c","core.hooksPath=/dev/null", "-c","user.name=Orkyn", "-c","user.email=check@localhost"]
        let out = try FleetOutput.run("/usr/bin/git", flags + args, cwd: directory ?? source, env: env, limit: limit)
        guard out.code == 0 || (conflicts && out.code == 1) else { throw WorkspaceError.gitFailed(out.text) }
        return out
    }

    private func object(_ args: [String], in directory: String? = nil, index: String? = nil) throws -> String {
        let text = try git(args, in: directory, index: index).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [40,64].contains(text.count), text.allSatisfy(\.isHexDigit) else { throw WorkspaceError.gitFailed(text) }
        return text
    }

    /// Keep the user's real index untouched, including partially staged files.
    func snapshot() throws -> FleetSnapshot {
        let base = try object(["rev-parse","HEAD"], in: parent)
        let head = try object(["rev-parse","HEAD"])
        guard try git(["ls-files","-u"]).text.isEmpty else { throw FleetCheckError.conflict("Unmerged index") }
        let index = UUID().uuidString
        let path = try git(["rev-parse","--path-format=absolute","--git-path","index"]).text
            .trimmingCharacters(in: .newlines)
        if FileManager.default.fileExists(atPath: path) {
            try FileManager.default.copyItem(atPath: path, toPath: root.appendingPathComponent(index).path)
        } else { _ = try git(["read-tree","HEAD"], index: index) }
        _ = try git(["add","-A","--","."], index: index)
        let tree = try object(["write-tree"], index: index)
        let prior = try object(["rev-parse","HEAD^{tree}"])
        let candidate = tree == prior ? head : try object(["commit-tree",tree,"-p",head,"-m","Fleet verification"])
        let preview = try git(["merge-tree","--write-tree","--name-only",base,candidate], conflicts: true)
        if preview.code == 1 { throw FleetCheckError.conflict(String(preview.text.drop(while: { $0 != "\n" }).dropFirst())) }
        let merged = preview.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [40,64].contains(merged.count), merged.allSatisfy(\.isHexDigit) else { throw WorkspaceError.gitFailed(merged) }
        return FleetSnapshot(parent: base, source: head, tree: tree, integrated: merged)
    }

    func diff(_ snap: FleetSnapshot) throws -> String {
        let result = try git(["diff","--no-ext-diff","--no-textconv","--no-color",snap.parent,snap.integrated],
                             limit: 48000)
        guard !result.truncated, !result.text.contains("Binary files ") else { throw FleetCheckError.largeDiff }
        return result.text
    }

    /// Run in a fresh export of the merged tree. Build products cannot be
    /// accidentally staged in either working copy.
    func test(_ command: FleetTest, snapshot: FleetSnapshot, timeout: TimeInterval = 600) throws -> FleetOutput {
        let checkout = root.appendingPathComponent("integration")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        _ = try git(["read-tree",snapshot.integrated], index: "merged")
        _ = try git(["checkout-index","-a","--prefix=" + checkout.path + "/"], index: "merged")
        var env = AgentProcess.environment
        for key in ["HOME","USER","TMPDIR","LANG","DEVELOPER_DIR"] { env[key] = ProcessInfo.processInfo.environment[key] }
        env["CI"] = "true"
        return try FleetOutput.run("/usr/bin/env", command.arguments, cwd: checkout.path, env: env,
                                   limit: 6000, timeout: timeout, tail: true)
    }
}
