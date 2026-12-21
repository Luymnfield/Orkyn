import Foundation
import CryptoKit

public enum ResourceFailure: LocalizedError {
    case address, revision, archive, oversized, changed, exists
    public var errorDescription: String? {
        switch self {
        case .address: return String(localized: "请输入公开的 GitHub 仓库地址或 owner/repo。")
        case .revision: return String(localized: "无法解析版本，请检查分支、标签或提交号。")
        case .archive: return String(localized: "压缩包不完整或提交号不匹配，未保存。")
        case .oversized: return String(localized: "资源超过大小上限，请前往 GitHub 查看。")
        case .changed: return String(localized: "文件已更改或缺失，请重新下载并核对。")
        case .exists: return String(localized: "已保存此版本，可在本地资源中查看。")
        }
    }
}

public struct ResourceRevision: Codable, Sendable, Identifiable {
    public let repository, revision, commit, summary, readme: String
    public let markers: [String]
    public let license: ResourceLicense
    public var id: String { repository.lowercased() + "@" + commit }
    public var source: URL? { URL(string: "https://github.com/\(repository)/tree/\(commit)") }
    public var licenseURL: URL? {
        guard let path = license.paths.first else { return source }
        return URL(string: "https://github.com/\(repository)/blob/\(commit)")?.appendingPathComponent(path)
    }
}

public struct SavedResource: Codable, Sendable, Identifiable {
    public let resource: ResourceRevision
    public let savedAt: Date
    public let sha256: String
    public let size: Int
    public var id: String { resource.id }
}

/// Only anonymous public GitHub endpoints. Never use the user's git config, keychain or browser cookies.
public struct GitHubResources: Sendable {
    typealias Fetch = @Sendable (URL, Int) async throws -> Data
    private let fetch: Fetch
    public init() { fetch = { try await PublicDownload.get($0, limit: $1) } }
    init(fetch: @escaping Fetch) { self.fetch = fetch }

    static func repository(_ input: String) throws -> GitHubRepository {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = raw.hasPrefix("https://") ? raw : "https://github.com/" + raw
        guard let c = URLComponents(string: url), c.user == nil, c.password == nil,
              let name = GitHubRepository(remote: url) else { throw ResourceFailure.address }
        return name
    }

    private struct Commit: Decodable {
        let sha: String
        let commit: Detail
        struct Detail: Decodable { let tree: Tree; let message: String }
        struct Tree: Decodable { let sha: String }
    }

    private struct Listing: Decodable {
        struct Item: Decodable { let path, type, sha: String; let size: Int? }
        let tree: [Item]
        let truncated: Bool
    }

    private struct Blob: Decodable {
        let content, encoding, sha: String
        func value(_ expected: String) throws -> String {
            guard sha == expected, encoding == "base64",
                  let data = Data(base64Encoded: content, options: .ignoreUnknownCharacters),
                  let value = String(data: data, encoding: .utf8) else { throw GitHubIssue.invalid }
            return value
        }
    }

    private struct Detection: Decodable {
        struct Terms: Decodable { let spdx_id: String? }
        let sha: String
        let license: Terms?
    }

    static func objectID(_ sha: String) -> Bool { sha.wholeMatch(of: #/[a-f0-9]{40}/#) != nil }

    public func inspect(_ input: String, revision: String = "") async throws -> ResourceRevision {
        let repo = try Self.repository(input)
        let ref = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ref.isEmpty || (ref.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_./+-]{0,199}/#) != nil
              && !ref.contains("..")) else { throw ResourceFailure.revision }
        let base = "https://api.github.com/repos/" + repo.name
        func load<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
            guard let url = URL(string: base + path) else { throw ResourceFailure.address }
            return try JSONDecoder().decode(type, from: await fetch(url, 2 << 20))
        }
        let query = ref.isEmpty ? "" : "&sha=" + ref.replacingOccurrences(of: "+", with: "%2B")
        let page = try await load("/commits?per_page=1" + query, as: [Commit].self)
        guard let head = page.first, Self.objectID(head.sha), Self.objectID(head.commit.tree.sha)
        else { throw ResourceFailure.revision }
        let listing = try await load("/git/trees/" + head.commit.tree.sha, as: Listing.self)
        guard !listing.truncated else { throw GitHubIssue.invalid }
        let files = listing.tree.map(\.path)
        let candidates = ResourceLicense.assess(repo: repo.id, files: files, spdx: nil, text: "").paths
        func read(_ item: Listing.Item) async throws -> String {
            guard item.type == "blob", Self.objectID(item.sha), (item.size ?? 0) <= 512 * 1024 else { return "" }
            return try await load("/git/blobs/" + item.sha, as: Blob.self).value(item.sha)
        }
        var licenseText = "", code: String?
        if let item = listing.tree.first(where: { $0.path == candidates.first }) {
            licenseText = try await read(item)
            // GitHub may identify the default branch. Trust its label only for identical bytes.
            if let detection = try? await load("/license?ref=" + head.sha, as: Detection.self),
               detection.sha == item.sha {
                code = detection.license?.spdx_id
            }
        }
        var readme = ""
        if let file = listing.tree.first(where: { ["readme.md","readme","readme.rst"].contains($0.path.lowercased()) }) {
            readme = String((try? await read(file))?.prefix(12000) ?? "")
        }
        try Task.checkCancellation()
        let types = ["package.json": "Node.js", "Package.swift": "Swift", "pyproject.toml": "Python",
                     "requirements.txt": "Python", "Cargo.toml": "Rust", "go.mod": "Go", "SKILL.md": "Skill",
                     "orkyn-plugin.json": "Orkyn", "Dockerfile": "Docker", "CMakeLists.txt": "CMake"]
        let tags = Set(files.compactMap { types[$0] }).sorted()
        let license = ResourceLicense.assess(repo: repo.id, files: files, spdx: code, text: licenseText)
        return ResourceRevision(repository: repo.name, revision: ref, commit: head.sha,
                                summary: String(head.commit.message.prefix(240)), readme: readme, markers: tags, license: license)
    }

    public func download(_ revision: ResourceRevision, into store: ResourceLibrary) async throws -> SavedResource {
        let repo = try Self.repository(revision.repository)
        guard repo.name == revision.repository, Self.objectID(revision.commit),
              let url = URL(string: "https://codeload.github.com/\(repo.name)/zip/\(revision.commit)") else {
            throw ResourceFailure.revision
        }
        let data = try await fetch(url, ResourceLibrary.limit)
        try Task.checkCancellation()
        return try await store.save(data, revision: revision)
    }
}

private final class PublicDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var exceeded = false
    init(limit: Int) { self.limit = limit }

    static func get(_ url: URL, limit: Int) async throws -> Data {
        guard url.scheme == "https", ["api.github.com", "codeload.github.com"].contains(url.host)
        else { throw ResourceFailure.address }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = limit > 2 << 20 ? 900 : 60
        config.httpAdditionalHeaders = ["User-Agent": "Orkyn-Resources", "Accept": "application/vnd.github+json"]
        let guardrail = PublicDownload(limit: limit)
        let session = URLSession(configuration: config, delegate: guardrail, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (file, response) = try await session.download(from: url)
            defer { try? FileManager.default.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse else { throw GitHubIssue.invalid }
            switch http.statusCode {
            case 200: break
            case 403, 429: throw GitHubIssue.limited
            case 404: throw GitHubIssue.inaccessible
            case 409, 422: throw ResourceFailure.revision
            default: throw GitHubIssue.failed
            }
            guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit
            else { throw ResourceFailure.oversized }
            return try Data(contentsOf: file, options: .mappedIfSafe)
        } catch {
            if guardrail.lock.withLock({ guardrail.exceeded }) { throw ResourceFailure.oversized }
            throw error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if max(totalBytesExpectedToWrite, totalBytesWritten) > limit {
            lock.withLock { exceeded = true }
            downloadTask.cancel()
        }
    }
}

/// A snapshot is an opaque ZIP plus a local record. No checkout, hooks, unpacking or package scripts.
public actor ResourceLibrary {
    static let limit = 512 << 20
    private let root: URL
    private let fm = FileManager.default
    public init(layout: CorePathLayout = .default) {
        root = layout.root.appendingPathComponent("GitHubResources", isDirectory: true)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ id: String) -> URL {
        root.appendingPathComponent(digest(Data(id.utf8)), isDirectory: true)
    }

    public func list() throws -> [SavedResource] {
        guard fm.fileExists(atPath: root.path) else { return [] }
        let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: .skipsHiddenFiles)
        return entries.compactMap { dir -> SavedResource? in
            let record = dir.appendingPathComponent("record.json")
            guard (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let bytes = try? Data(contentsOf: record), let item = try? JSONDecoder().decode(SavedResource.self, from: bytes),
                  let repo = try? GitHubResources.repository(item.resource.repository), repo.name == item.resource.repository,
                  GitHubResources.objectID(item.resource.commit), folder(item.id).lastPathComponent == dir.lastPathComponent else { return nil }
            return item
        }.sorted { $0.savedAt > $1.savedAt }
    }

    /// GitHub sets the ZIP end record comment to the requested commit ID.
    private func checkArchive(_ data: Data, commit: String) throws {
        guard data.count <= Self.limit else { throw ResourceFailure.oversized }
        let tail = Array(data.suffix(62))
        guard data.starts(with: [80,75,3,4]), tail.count == 62, tail.starts(with: [80,75,5,6]),
              tail[20] == 40, tail[21] == 0, tail.suffix(40).elementsEqual(commit.utf8) else {
            throw ResourceFailure.archive
        }
        let directory = (0..<4).reduce(0) { $0 | Int(tail[16 + $1]) << (8 * $1) }
        guard directory < data.count - 62, data.dropFirst(directory).starts(with: [80,75,1,2])
        else { throw ResourceFailure.archive }
    }

    func save(_ data: Data, revision: ResourceRevision) throws -> SavedResource {
        try checkArchive(data, commit: revision.commit)
        let target = folder(revision.id)
        guard !fm.fileExists(atPath: target.path) else { throw ResourceFailure.exists }
        let item = SavedResource(resource: revision, savedAt: Date(), sha256: digest(data), size: data.count)
        let staging = root.appendingPathComponent("." + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try data.write(to: staging.appendingPathComponent("source.zip"))
        try JSONEncoder().encode(item).write(to: staging.appendingPathComponent("record.json"))
        if !revision.license.text.isEmpty {
            try Data(revision.license.text.utf8).write(to: staging.appendingPathComponent("LICENSE.txt"))
        }
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: target)
        return item
    }

    public func verifiedFile(_ item: SavedResource) throws -> URL {
        let file = folder(item.id).appendingPathComponent("source.zip")
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == item.size, item.size <= Self.limit,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe), digest(data) == item.sha256
        else { throw ResourceFailure.changed }
        return file
    }

    public func remove(_ item: SavedResource) throws {
        // Leave any files the user placed alongside the archive untouched.
        let dir = folder(item.id)
        guard try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw ResourceFailure.changed }
        for name in ["source.zip", "LICENSE.txt", "record.json"] {
            let file = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) {
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw ResourceFailure.changed }
                try fm.removeItem(at: file)
            }
        }
        _ = rmdir(dir.path)
    }
}
