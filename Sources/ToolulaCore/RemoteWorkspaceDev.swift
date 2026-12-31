import CryptoKit
import Darwin
import Foundation

extension RemoteWorkspace {
    public struct MobileFile: Encodable, Sendable {
        public let path: String
        public let content: String
        public let sha256: String
        public let editable: Bool
    }

    public struct MobileGitEntry: Encodable, Sendable {
        public let path: String
        public let index: String
        public let working: String
        public let staged: Bool
        public let unstaged: Bool
        public let untracked: Bool
        public let conflict: Bool
    }

    public struct MobileGitSummary: Encodable, Sendable {
        public let branch: String?
        public let head: String?
        public let divergence: String?
        public let conflicts: Int
        public let stagedCount: Int
        public let entries: [MobileGitEntry]
    }

    static let mobileMaxFileBytes = 256 * 1024
    static let mobileMaxDiffBytes = 128 * 1024
    static let mobileMaxFiles = 300
    static let mobileMaxGitEntries = 100

    private static let writeProtectedPrefixes = [
        ".github/workflows", ".github/actions", ".husky", ".githooks", ".claude", ".vscode"
    ]

    static func isSensitivePath(_ rel: String) -> Bool {
        let lower = rel.lowercased()
        let parts = lower.split(separator: "/")
        if parts.contains(".git") { return true }
        guard let name = parts.last else { return true }
        if name == ".env" || name.hasPrefix(".env.") { return true }
        for ext in [".pem", ".key", ".p12", ".pfx"] {
            if name.hasSuffix(ext) { return true }
        }
        return false
    }

    static func isWriteProtected(_ rel: String) -> Bool {
        let lower = rel.lowercased()
        return writeProtectedPrefixes.contains { lower == $0 || lower.hasPrefix($0 + "/") }
    }

    static func validateMobilePath(_ raw: String, forWrite: Bool) throws -> String {
        guard !raw.isEmpty, raw.utf8.count <= 1024, !raw.hasPrefix("/"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !raw.utf8.contains(0) else {
            throw URLError(.badURL)
        }
        let segments = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw URLError(.badURL)
        }
        guard !isSensitivePath(raw) else { throw URLError(.noPermissionsToReadFile) }
        if forWrite && isWriteProtected(raw) { throw URLError(.noPermissionsToReadFile) }
        return raw
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func mobileFilePaths(rootPath: String) -> [String] {
        let root = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath()
        let fm = FileManager.default
        var collected: [String] = []
        if fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
            if let data = try? GitWorkbench(root: root.path).git(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], limit: 2 * 1024 * 1024) {
                for raw in data.split(separator: 0) {
                    let path = String(decoding: raw, as: UTF8.self)
                    guard (try? Self.validateMobilePath(path, forWrite: false)) != nil else { continue }
                    var info = stat()
                    guard lstat(root.appendingPathComponent(path).path, &info) == 0,
                          info.st_mode & S_IFMT == S_IFREG else { continue }
                    collected.append(path)
                }
            }
        } else if let enumerator = fm.enumerator(atPath: root.path) {
            while let path = enumerator.nextObject() as? String {
                let name = (path as NSString).lastPathComponent
                let type = enumerator.fileAttributes?[.type] as? FileAttributeType
                if type == .typeDirectory {
                    if name == ".git" || name == "node_modules" || name == ".build" { enumerator.skipDescendants() }
                } else if type == .typeRegular, (try? Self.validateMobilePath(path, forWrite: false)) != nil {
                    collected.append(path)
                }
                if collected.count >= Self.mobileMaxFiles * 2 { break }
            }
        }
        return Array(Set(collected).sorted().prefix(Self.mobileMaxFiles))
    }

    func readMobileFile(rootPath: String, rawPath: String) throws -> MobileFile {
        let rel = try Self.validateMobilePath(rawPath, forWrite: false)
        let root = URL(fileURLWithPath: rootPath)
        let bytes = try WorktreeFiles.readBytes(root: root, path: rel, limit: Self.mobileMaxFileBytes)
        guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
            throw URLError(.cannotDecodeContentData)
        }
        return MobileFile(
            path: rel,
            content: text,
            sha256: Self.sha256Hex(bytes),
            editable: !Self.isWriteProtected(rel)
        )
    }

    /// Saves UTF-8 content atomically using `openat` + `O_NOFOLLOW` traversal and mandatory SHA-256 verification.
    /// Never overwrites external modifications or follows symlinks inside the workspace.
    func saveMobileFile(rootPath: String, rawPath: String, content: String, expectedSHA256: String) throws -> String {
        let rel = try Self.validateMobilePath(rawPath, forWrite: true)
        let expected = expectedSHA256.lowercased()
        guard expected.utf8.count == 64, expected.allSatisfy(\.isHexDigit) else {
            throw URLError(.cannotWriteToFile)
        }
        let payload = Data(content.utf8)
        guard payload.count <= Self.mobileMaxFileBytes, !payload.contains(0) else {
            throw URLError(.dataLengthExceedsMaximum)
        }

        let parts = rel.split(separator: "/").map(String.init)
        guard let filename = parts.last, !filename.isEmpty else { throw URLError(.badURL) }
        var parentFD = open(rootPath, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard parentFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(parentFD) }

        for folder in parts.dropLast() {
            let nextFD = openat(parentFD, folder, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard nextFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            close(parentFD)
            parentFD = nextFD
        }

        let readFD = openat(parentFD, filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard readFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let mode: mode_t
        let currentData: Data
        do {
            let handle = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(readFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw URLError(.noPermissionsToReadFile)
            }
            guard info.st_size <= Self.mobileMaxFileBytes else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            mode = (info.st_mode & 0o777) == 0 ? 0o644 : (info.st_mode & 0o777)
            currentData = try handle.read(upToCount: Self.mobileMaxFileBytes + 1) ?? Data()
        }
        guard currentData.count <= Self.mobileMaxFileBytes,
              Self.sha256Hex(currentData) == expected else {
            throw URLError(.cannotWriteToFile)
        }

        let tmpName = ".orkyn-mob-\(UUID().uuidString)"
        let outFD = openat(parentFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard outFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var renamed = false
        defer {
            if !renamed { _ = unlinkat(parentFD, tmpName, 0) }
        }
        do {
            let outHandle = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
            defer { try? outHandle.close() }
            try outHandle.write(contentsOf: payload)
            _ = fsync(outFD)
        }
        guard renameat(parentFD, tmpName, parentFD, filename) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
        return Self.sha256Hex(payload)
    }

    func mobileGitStatus(rootPath: String) -> MobileGitSummary? {
        guard FileManager.default.fileExists(atPath: (rootPath as NSString).appendingPathComponent(".git")),
              let snap = try? GitWorkbench(root: rootPath).snapshot() else { return nil }
        let entries = snap.changes.prefix(Self.mobileMaxGitEntries).map {
            MobileGitEntry(
                path: $0.path,
                index: $0.index,
                working: $0.working,
                staged: $0.staged,
                unstaged: $0.unstaged,
                untracked: $0.untracked,
                conflict: $0.conflict
            )
        }
        return MobileGitSummary(
            branch: snap.branch,
            head: snap.head.map { String($0.prefix(8)) },
            divergence: snap.divergence,
            conflicts: snap.conflicts.count,
            stagedCount: snap.staged.count,
            entries: entries
        )
    }

    func mobileGitDiff(rootPath: String, rawPath: String?, staged: Bool) throws -> String {
        var args = ["-c", "core.hooksPath=/dev/null", "diff", "--no-color"]
        if staged { args.append("--cached") }
        if let rawPath, !rawPath.isEmpty {
            let rel = try Self.validateMobilePath(rawPath, forWrite: false)
            args += ["--", rel]
        }
        let data = try GitWorkbench(root: rootPath).git(args, limit: Self.mobileMaxDiffBytes)
        return String(decoding: data, as: UTF8.self)
    }

    func mobileGitStage(rootPath: String, rawPath: String) throws {
        let rel = try Self.validateMobilePath(rawPath, forWrite: true)
        _ = try GitWorkbench(root: rootPath).git(["-c", "core.hooksPath=/dev/null", "add", "--", rel])
    }

    func mobileGitUnstage(rootPath: String, rawPath: String) throws {
        let rel = try Self.validateMobilePath(rawPath, forWrite: true)
        let bench = GitWorkbench(root: rootPath)
        let snap = try bench.snapshot()
        if snap.head == nil {
            _ = try bench.git(["-c", "core.hooksPath=/dev/null", "rm", "--cached", "--", rel])
        } else {
            _ = try bench.git(["-c", "core.hooksPath=/dev/null", "reset", "HEAD", "--", rel])
        }
    }

    func mobileGitCommit(rootPath: String, message: String) throws -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4000, !trimmed.utf8.contains(0) else {
            throw GitIssue.invalidMessage
        }
        let bench = GitWorkbench(root: rootPath)
        let snap = try bench.snapshot()
        guard snap.conflicts.isEmpty else { throw GitIssue.unresolved }
        guard !snap.staged.isEmpty else { throw GitIssue.invalidMessage }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-pager", "-c", "core.hooksPath=/dev/null", "commit", "-F", "-"]
        process.currentDirectoryURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_OBJECT_DIRECTORY"] {
            env[key] = nil
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_EDITOR"] = "true"
        process.environment = env

        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data((trimmed + "\n").utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw GitIssue.invalidMessage }
        return String(decoding: try bench.git(["rev-parse", "HEAD"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
