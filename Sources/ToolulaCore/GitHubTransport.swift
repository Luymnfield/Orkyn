import Foundation
import Darwin

public struct GitHubRepository: Hashable, Identifiable, Sendable {
    public let name: String
    public var id: String { name.lowercased() }
    public var url: URL { URL(string: "https://github.com/" + name)! }

    public init?(remote: String) {
        let path: String
        if remote.hasPrefix("git@github.com:") {
            path = String(remote.dropFirst("git@github.com:".count))
        } else {
            guard let parts = URLComponents(string: remote), parts.host?.lowercased() == "github.com",
                  parts.port == nil, parts.query == nil, parts.fragment == nil,
                  parts.scheme == "https" || (parts.scheme == "ssh" && parts.user == "git"),
                  parts.percentEncodedPath.hasPrefix("/") else { return nil }
            path = String(parts.percentEncodedPath.dropFirst())
        }
        var slug = path
        if slug.hasSuffix("/") { slug.removeLast() }
        if slug.hasSuffix(".git") { slug.removeLast(4) }
        guard slug.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/[a-zA-Z0-9._-]{1,100}\z"#,
                         options: .regularExpression) != nil,
              !slug.hasSuffix("/."), !slug.hasSuffix("/..") else { return nil }
        name = slug
    }
}

extension GitWorkbench {
    /// The account whose avatar represents this project. A fork shows its `upstream` owner unless the fork was renamed.
    public func githubOwner() throws -> String? {
        func parts(_ remote: String) -> [Substring]? {
            guard let bytes = try? git(["remote", "get-url", remote]) else { return nil }
            let url = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
            return GitHubRepository(remote: url)?.id.split(separator: "/")
        }
        guard let own = try githubRepositories().first?.id.split(separator: "/") else { return nil }
        let upstream = parts("upstream").flatMap { $0.last == own.last ? $0 : nil }
        return (upstream ?? own).first.map(String.init)
    }

    public func githubRepositories() throws -> [GitHubRepository] {
        let names = String(decoding: try git(["remote"]), as: UTF8.self).split(separator: "\n").map(String.init)
        var seen = Set<String>()
        return try (["origin"] + names.filter { $0 != "origin" }).compactMap { name in
            guard names.contains(name), !name.hasPrefix("-") else { return nil }
            let bytes = try git(["remote", "get-url", name])
            let remote = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard let repo = GitHubRepository(remote: remote), seen.insert(repo.id).inserted else { return nil }
            return repo
        }
    }
}

public enum GitHubIssue: LocalizedError {
    case missingCLI, auth, limited, inaccessible, invalid, timeout, failed, stale, notPushed, uncertain, rejected
    public var errorDescription: String? {
        switch self {
        case .missingCLI: return String(localized: "请安装 GitHub CLI 并运行 gh auth login。")
        case .auth: return String(localized: "请在终端运行 gh auth login 登录 GitHub.com。")
        case .limited: return String(localized: "GitHub 请求过于频繁，请稍后刷新。")
        case .inaccessible: return String(localized: "找不到资源或账号没有访问权限。")
        case .invalid: return String(localized: "无法读取 GitHub 数据。")
        case .timeout: return String(localized: "连接 GitHub 超时，请刷新。")
        case .failed: return String(localized: "GitHub 请求失败，请检查网络及账号权限。")
        case .stale: return String(localized: "仓库或提交已变更，请刷新后重试。")
        case .notPushed: return String(localized: "请先将当前提交推送到所选仓库的同名分支。")
        case .uncertain: return String(localized: "无法确认发布结果，请先到 GitHub 核对，避免重复发布。")
        case .rejected: return String(localized: "GitHub 拒绝了这次操作。请核对检查、审批、冲突，以及是否已有同一分支的 PR。")
        }
    }
}

/// gh owns authentication. Never pass a repository URL, token or user text as a command.
struct GitHubCLI: Sendable {
    let binary: String?
    init(binary: String? = nil) {
        self.binary = binary ?? CLIAgentDiscovery.findExecutable("gh", in: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] +
            CLIAgentDiscovery.defaultSearchPaths().filter { $0.hasPrefix("/") })
    }

    func request(_ endpoint: String, _ body: Data?, method: String = "POST") async throws -> Data {
        guard let binary else { throw GitHubIssue.missingCLI }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try Self.run(binary, endpoint, body, method: method) })
            }
        }
    }

    static func run(_ binary: String, _ endpoint: String, _ body: Data?, method: String = "POST") throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.arguments = ["api", "--hostname", "github.com", "--method", body == nil ? "GET" : method,
                             "-H", "Accept: application/vnd.github+json", endpoint] + (body == nil ? [] : ["--input", "-"])
        var env = ProcessInfo.processInfo.environment
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        env["GH_DEBUG"] = nil
        env["GH_REPO"] = nil
        env["GH_HOST"] = "github.com"
        process.environment = env
        // Unlinked files keep both output streams draining even for large PRs.
        func scratch() throws -> FileHandle {
            guard let tmp = tmpfile() else { throw GitHubIssue.failed }
            defer { fclose(tmp) }
            let fd = dup(fileno(tmp))
            guard fd >= 0 else { throw GitHubIssue.failed }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let input = try scratch(), output = try scratch(), diagnostic = try scratch()
        if let body { try input.write(contentsOf: body); try input.seek(toOffset: 0) }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostic
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { throw GitHubIssue.missingCLI }
        if finished.wait(timeout: .now() + 30) != .success {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) != .success, process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw body == nil ? GitHubIssue.timeout : GitHubIssue.uncertain
        }
        if process.terminationStatus != 0 {
            try diagnostic.seek(toOffset: 0)
            let message = String(decoding: try diagnostic.read(upToCount: 8192) ?? Data(), as: UTF8.self).lowercased()
            if message.contains("auth login") || message.contains("http 401") { throw GitHubIssue.auth }
            if message.contains("rate limit") || message.contains("http 429") { throw GitHubIssue.limited }
            if message.contains("http 403") || message.contains("http 404") { throw GitHubIssue.inaccessible }
            if body != nil, message.contains("http 409") { throw GitHubIssue.stale }
            if body != nil, message.contains("http 405") || message.contains("http 422") { throw GitHubIssue.rejected }
            // GraphQL answers a refusal without an HTTP error, and has changed nothing then.
            if body != nil, endpoint == "graphql", message.hasPrefix("gh: ") { throw GitHubIssue.rejected }
            throw body == nil ? GitHubIssue.failed : GitHubIssue.uncertain
        }
        guard try output.seekToEnd() <= 12 * 1024 * 1024 else { throw GitHubIssue.invalid }
        try output.seek(toOffset: 0)
        return try output.readToEnd() ?? Data()
    }
}
