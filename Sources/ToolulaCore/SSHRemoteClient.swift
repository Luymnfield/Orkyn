import CryptoKit
import Darwin
import Foundation

public enum SSHRemoteError: LocalizedError, Equatable, Sendable {
    case invalidPath
    case invalidPortForward
    case missingSSH
    case binaryOrUnsupported
    case tooLarge
    case conflict
    case symlinkBlocked
    case timeout
    case failed(code: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath:
            return String(localized: "远端路径无效或超出工作区目录。")
        case .invalidPortForward:
            return String(localized: "端口转发格式无效（示例：3000:3000, 5173:5173；本机端口 1024–65535，且不能重复）。")
        case .missingSSH:
            return String(localized: "找不到系统 SSH 客户端。")
        case .binaryOrUnsupported:
            return String(localized: "暂不支持编辑二进制或非 UTF-8 文件。")
        case .tooLarge:
            return String(localized: "文件或差异过大，已停止读取。")
        case .conflict:
            return String(localized: "远端文件已被外部修改，已保留你的草稿。请刷新对比后再保存。")
        case .symlinkBlocked:
            return String(localized: "出于安全考虑，拒绝读写符号链接目标。")
        case .timeout:
            return String(localized: "SSH 操作超时，请检查网络连接。")
        case .failed(_, let message):
            return message.isEmpty ? String(localized: "远端操作失败。") : message
        }
    }
}

public struct RemoteHostInfo: Equatable, Sendable {
    public let system: String
    public let directory: String
    public let isGitRepo: Bool
    public let hasSHA256: Bool
}

public struct RemoteFile: Equatable, Sendable {
    public let path: String
    public let content: String
    public let sha256: String
    public let byteCount: Int
}

public struct RemoteGitStatus: Equatable, Sendable {
    public struct Entry: Equatable, Identifiable, Sendable {
        public var id: String { path }
        public let path: String
        public let index: String
        public let working: String
        public let conflict: Bool
        public var staged: Bool { !conflict && index != "." && index != "?" }
        public var unstaged: Bool { !conflict && working != "." }
        public var untracked: Bool { working == "?" }
    }
    public let branch: String?
    public let head: String?
    public let divergence: String?
    public let entries: [Entry]
    public var conflicts: [Entry] { entries.filter(\.conflict) }
    public var staged: [Entry] { entries.filter(\.staged) }
    public var unstaged: [Entry] { entries.filter(\.unstaged) }
}

public struct RemoteCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let truncated: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, truncated: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.truncated = truncated
    }
}

public struct SSHPortStatus: Equatable, Identifiable, Sendable {
    public var id: Int { local }
    public let local: Int
    public let remote: Int
    public let listening: Bool

    public init(local: Int, remote: Int, listening: Bool) {
        self.local = local
        self.remote = remote
        self.listening = listening
    }
}

/// Non-blocking IPv4 loopback health probes for SSH `-L` forwarded local ports.
public enum SSHPortHealth {
    public static func probePort(localPort: Int, timeout: TimeInterval = 0.25) -> Bool {
        guard (1...65535).contains(localPort) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(localPort).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let waitMs = Int32(max(50, min(timeout * 1000, 5000)))
        let polled = Darwin.poll(&descriptor, 1, waitMs)
        guard polled > 0 else { return false }

        var socketError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLen) == 0 else { return false }
        return socketError == 0
    }

    public static func probe(forwards: [SSHWorkspace.Forward], timeout: TimeInterval = 0.25) async -> [SSHPortStatus] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let statuses = forwards.map {
                    SSHPortStatus(local: $0.local, remote: $0.remote, listening: probePort(localPort: $0.local, timeout: timeout))
                }
                continuation.resume(returning: statuses)
            }
        }
    }
}

extension SSHWorkspace {
    /// Parses comma-separated `local:remote` loopback port pairs and rejects duplicates or out-of-range ports.
    public static func parseForwards(_ raw: String) throws -> [Forward] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        var seenLocal = Set<Int>()
        return try trimmed.split(separator: ",").map { piece in
            let parts = piece.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let local = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let remote = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                  let forward = try? Forward(local: local, remote: remote),
                  seenLocal.insert(local).inserted else {
                throw SSHRemoteError.invalidPortForward
            }
            return forward
        }
    }

    public func arguments(forwards: [Forward]) -> [String] {
        var result = ["-t", "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3", "-o", "ForwardAgent=no"]
        if let port { result += ["-p", String(port)] }
        if !forwards.isEmpty {
            result += ["-o", "ExitOnForwardFailure=yes"]
            for fwd in forwards {
                result += ["-L", "127.0.0.1:\(fwd.local):127.0.0.1:\(fwd.remote)"]
            }
        }
        result += ["--", destination]
        if !directory.isEmpty {
            let quoted = SSHRemoteClient.quote(directory)
            result.append("cd \(quoted) && exec \"$SHELL\" -l")
        }
        return result
    }
}

/// Non-interactive SSH transport for unified remote file, Git and command operations.
/// Every remote argument is strictly POSIX single-quoted; writes enforce SHA-256 optimistic concurrency.
public struct SSHRemoteClient: Sendable {
    public let workspace: SSHWorkspace
    public let sshBinary: String
    public let timeout: TimeInterval

    public init(workspace: SSHWorkspace, sshBinary: String = "/usr/bin/ssh", timeout: TimeInterval = 20) {
        self.workspace = workspace
        self.sshBinary = sshBinary
        self.timeout = timeout
    }

    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func validateRelativePath(_ raw: String) throws -> String {
        guard !raw.isEmpty, raw.utf8.count <= 1024, !raw.hasPrefix("/"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !raw.utf8.contains(0) else {
            throw SSHRemoteError.invalidPath
        }
        let segments = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw SSHRemoteError.invalidPath
        }
        return raw
    }

    func requireDirectory() throws -> String {
        guard !workspace.directory.isEmpty, workspace.directory.hasPrefix("/"),
              workspace.directory.rangeOfCharacter(from: .controlCharacters) == nil,
              !workspace.directory.utf8.contains(0) else {
            throw SSHRemoteError.invalidPath
        }
        return workspace.directory
    }

    private static let hashPrelude = """
        if command -v sha256sum >/dev/null 2>&1; then
          HASH_CMD="sha256sum"
        elif command -v shasum >/dev/null 2>&1; then
          HASH_CMD="shasum -a 256"
        else
          HASH_CMD=""
        fi
        """

    func execRemote(_ script: String, stdin: Data? = nil, maxBytes: Int = 2 * 1024 * 1024,
                            truncateOutput: Bool = false,
                            overrideTimeout: TimeInterval? = nil) async throws -> (code: Int32, out: Data, err: Data, truncated: Bool) {
        guard FileManager.default.isExecutableFile(atPath: sshBinary) else {
            throw SSHRemoteError.missingSSH
        }
        let args = batchArguments(script: script)
        let binary = sshBinary
        let limit = overrideTimeout ?? timeout
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.runProcess(binary: binary, arguments: args, stdin: stdin,
                                        maxBytes: maxBytes, truncateOutput: truncateOutput, timeout: limit)
                })
            }
        }
    }

    func batchArguments(script: String) -> [String] {
        var args = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3"
        ]
        if let port = workspace.port { args += ["-p", String(port)] }
        args += ["--", workspace.destination, script]
        return args
    }

    private static func runProcess(binary: String, arguments: [String], stdin: Data?,
                                   maxBytes: Int, truncateOutput: Bool,
                                   timeout: TimeInterval) throws -> (code: Int32, out: Data, err: Data, truncated: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments

        func scratch() throws -> FileHandle {
            guard let tmp = tmpfile() else { throw SSHRemoteError.failed(code: -1, message: "tmpfile failed") }
            defer { fclose(tmp) }
            let fd = dup(fileno(tmp))
            guard fd >= 0 else { throw SSHRemoteError.failed(code: -1, message: "dup failed") }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        let input = try scratch(), output = try scratch(), diagnostic = try scratch()
        if let stdin {
            try input.write(contentsOf: stdin)
            try input.seek(toOffset: 0)
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostic

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { throw SSHRemoteError.missingSSH }

        if done.wait(timeout: .now() + timeout) != .success {
            if process.isRunning { process.terminate() }
            if done.wait(timeout: .now() + 1) != .success, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            throw SSHRemoteError.timeout
        }

        let outSize = try output.seekToEnd()
        let truncated: Bool
        if outSize > UInt64(maxBytes) {
            if truncateOutput {
                truncated = true
            } else {
                throw SSHRemoteError.tooLarge
            }
        } else {
            truncated = false
        }
        try output.seek(toOffset: 0)
        let outData = try (truncateOutput ? output.read(upToCount: maxBytes) : output.readToEnd()) ?? Data()

        let errSize = try diagnostic.seekToEnd()
        try diagnostic.seek(toOffset: 0)
        let errData = try diagnostic.read(upToCount: 65536) ?? Data()
        return (process.terminationStatus, outData, errData, truncated || errSize > 65536)
    }

    func throwOnFailure(_ code: Int32, err: Data) throws {
        guard code != 0 else { return }
        let msg = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if msg.contains("__ORKYN_ERR__:conflict") || msg.contains("__ORKYN_ERR__:exists") {
            throw SSHRemoteError.conflict
        }
        if msg.contains("__ORKYN_ERR__:symlink") {
            throw SSHRemoteError.symlinkBlocked
        }
        if msg.contains("__ORKYN_ERR__:escape") {
            throw SSHRemoteError.invalidPath
        }
        if msg.contains("__ORKYN_ERR__:too_large") {
            throw SSHRemoteError.tooLarge
        }
        throw SSHRemoteError.failed(code: code, message: msg)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Operations

    public func probe() async throws -> RemoteHostInfo {
        let dir = try requireDirectory()
        let script = """
            set -eu
            \(Self.hashPrelude)
            DIR=\(Self.quote(dir))
            cd -- "$DIR"
            REAL="$(pwd -P)"
            SYS="$(uname -srm)"
            GIT="0"
            if [ -e "$REAL/.git" ] || git rev-parse --git-dir >/dev/null 2>&1; then GIT="1"; fi
            SHA="0"
            if [ -n "$HASH_CMD" ]; then SHA="1"; fi
            printf '%s\\0%s\\0%s\\0%s' "$SYS" "$REAL" "$GIT" "$SHA"
            """
        let res = try await execRemote(script, maxBytes: 65536)
        try throwOnFailure(res.code, err: res.err)
        let parts = res.out.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard parts.count >= 4 else { throw SSHRemoteError.failed(code: -1, message: "Unexpected probe response.") }
        return RemoteHostInfo(system: parts[0], directory: parts[1], isGitRepo: parts[2] == "1", hasSHA256: parts[3] == "1")
    }

    public func listFiles(limit: Int = 2000) async throws -> [String] {
        let dir = try requireDirectory()
        let clamped = max(1, min(limit, 5000))
        let script = """
            set -eu
            cd -- \(Self.quote(dir))
            if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
              git ls-files -z --cached --others --exclude-standard
            else
              find . \\( -name .git -o -name node_modules \\) -prune -o -type f -print0 | sed 's|^./||'
            fi
            """
        let res = try await execRemote(script, maxBytes: 4 * 1024 * 1024)
        try throwOnFailure(res.code, err: res.err)
        var seen = Set<String>()
        var files: [String] = []
        for raw in res.out.split(separator: 0) {
            var name = String(decoding: raw, as: UTF8.self)
            while name.hasPrefix("./") { name.removeFirst(2) }
            guard !name.isEmpty, (try? Self.validateRelativePath(name)) != nil, seen.insert(name).inserted else { continue }
            files.append(name)
            if files.count >= clamped { break }
        }
        return files.sorted()
    }

    public func readFile(path: String, maxBytes: Int = 1_048_576) async throws -> RemoteFile {
        let dir = try requireDirectory()
        let rel = try Self.validateRelativePath(path)
        let cap = max(1, min(maxBytes, 8 * 1024 * 1024))
        let script = """
            set -eu
            cd -- \(Self.quote(dir))
            REAL_DIR="$(pwd -P)"
            TARGET="$REAL_DIR/"\(Self.quote(rel))
            PARENT="$(dirname -- "$TARGET")"
            REAL_PARENT="$(cd -- "$PARENT" && pwd -P)"
            case "$REAL_PARENT/" in "$REAL_DIR/"*) ;; *) echo "__ORKYN_ERR__:escape" >&2; exit 66 ;; esac
            if [ -L "$TARGET" ]; then echo "__ORKYN_ERR__:symlink" >&2; exit 67; fi
            [ -f "$TARGET" ] || { echo "File not found" >&2; exit 69; }
            SIZE="$(wc -c < "$TARGET" | tr -d ' ')"
            if [ "$SIZE" -gt \(cap) ]; then echo "__ORKYN_ERR__:too_large" >&2; exit 70; fi
            cat -- "$TARGET"
            """
        let res = try await execRemote(script, maxBytes: cap + 1024)
        try throwOnFailure(res.code, err: res.err)
        guard !res.out.contains(0), let text = String(data: res.out, encoding: .utf8) else {
            throw SSHRemoteError.binaryOrUnsupported
        }
        return RemoteFile(path: rel, content: text, sha256: Self.sha256Hex(res.out), byteCount: res.out.count)
    }

    /// Writes UTF-8 content atomically after verifying the remote file's SHA-256 still matches `expectedSHA256`.
    /// Passing `nil` only succeeds when creating a brand-new file.
    public func writeFile(path: String, content: String, expectedSHA256: String?) async throws -> String {
        let dir = try requireDirectory()
        let rel = try Self.validateRelativePath(path)
        if let expectedSHA256 {
            guard expectedSHA256.utf8.count == 64, expectedSHA256.allSatisfy(\.isHexDigit) else {
                throw SSHRemoteError.conflict
            }
        }
        let data = Data(content.utf8)
        guard data.count <= 1_048_576 else { throw SSHRemoteError.tooLarge }
        let script = """
            set -eu
            \(Self.hashPrelude)
            [ -n "$HASH_CMD" ] || { echo "Missing sha256sum/shasum" >&2; exit 65; }
            cd -- \(Self.quote(dir))
            REAL_DIR="$(pwd -P)"
            TARGET="$REAL_DIR/"\(Self.quote(rel))
            EXP=\(Self.quote(expectedSHA256?.lowercased() ?? ""))
            PARENT="$(dirname -- "$TARGET")"
            CHECK="$PARENT"
            while [ ! -e "$CHECK" ] && [ "$CHECK" != "/" ] && [ "$CHECK" != "$REAL_DIR" ]; do
              CHECK="$(dirname -- "$CHECK")"
            done
            REAL_CHECK="$(cd -- "$CHECK" && pwd -P)"
            case "$REAL_CHECK/" in "$REAL_DIR/"*) ;; *) echo "__ORKYN_ERR__:escape" >&2; exit 66 ;; esac
            mkdir -p -- "$PARENT"
            REAL_PARENT="$(cd -- "$PARENT" && pwd -P)"
            case "$REAL_PARENT/" in "$REAL_DIR/"*) ;; *) echo "__ORKYN_ERR__:escape" >&2; exit 66 ;; esac
            if [ -L "$TARGET" ]; then echo "__ORKYN_ERR__:symlink" >&2; exit 67; fi
            # Serialize the compare-and-replace across independent Linux SSH sessions.
            # A directory fd survives atomic file replacement and leaves no lock file.
            if [ "$(uname -s)" = Linux ] && command -v flock >/dev/null 2>&1; then
              exec 9< "$REAL_PARENT"
              flock -x -w 8 9
            fi
            if [ -n "$EXP" ]; then
              [ -f "$TARGET" ] || { echo "__ORKYN_ERR__:conflict" >&2; exit 68; }
              CUR="$($HASH_CMD < "$TARGET" | awk '{print $1}')"
              [ "$CUR" = "$EXP" ] || { echo "__ORKYN_ERR__:conflict" >&2; exit 68; }
            elif [ -e "$TARGET" ]; then
              echo "__ORKYN_ERR__:exists" >&2; exit 68
            fi
            TMP="$(mktemp "$REAL_PARENT/.orkyn-tmp.XXXXXX")"
            trap 'rm -f -- "$TMP"' EXIT
            cat > "$TMP"
            NEW_HASH="$($HASH_CMD < "$TMP" | awk '{print $1}')"
            if [ -f "$TARGET" ]; then
              chmod --reference="$TARGET" "$TMP" 2>/dev/null || chmod "$(stat -f '%Lp' "$TARGET" 2>/dev/null || echo 644)" "$TMP" 2>/dev/null || true
            fi
            mv -f -- "$TMP" "$TARGET"
            trap - EXIT
            printf '%s\\n' "$NEW_HASH"
            """
        let res = try await execRemote(script, stdin: data, maxBytes: 4096)
        try throwOnFailure(res.code, err: res.err)
        let hash = String(decoding: res.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit) else {
            throw SSHRemoteError.failed(code: -1, message: "Unexpected write hash response.")
        }
        return hash
    }

    public func gitStatus() async throws -> RemoteGitStatus {
        let dir = try requireDirectory()
        let script = """
            set -eu
            cd -- \(Self.quote(dir))
            git -c core.hooksPath=/dev/null status --porcelain=v2 -z --branch --untracked-files=all
            """
        let res = try await execRemote(script, maxBytes: 2 * 1024 * 1024)
        try throwOnFailure(res.code, err: res.err)
        return Self.parseGitStatus(res.out)
    }

    static func parseGitStatus(_ data: Data) -> RemoteGitStatus {
        var branch: String?
        var head: String?
        var divergence: String?
        var entries: [RemoteGitStatus.Entry] = []
        var iter = data.split(separator: 0).makeIterator()
        while let raw = iter.next() {
            let text = String(decoding: raw, as: UTF8.self)
            if text.hasPrefix("# ") {
                let parts = text.split(separator: " ", maxSplits: 2)
                guard parts.count == 3 else { continue }
                let value = String(parts[2])
                switch parts[1] {
                case "branch.head": branch = value == "(detached)" ? nil : value
                case "branch.oid": head = value == "(initial)" ? nil : value
                case "branch.ab": divergence = value
                default: break
                }
                continue
            }
            if text.hasPrefix("? ") {
                entries.append(.init(path: String(text.dropFirst(2)), index: "?", working: "?", conflict: false))
                continue
            }
            let count: Int
            switch text.first {
            case "1": count = 8
            case "2": count = 9
            case "u": count = 10
            default: continue
            }
            let parts = raw.split(separator: 32, maxSplits: count, omittingEmptySubsequences: false)
            guard parts.count == count + 1 else { continue }
            let xy = String(decoding: parts[1], as: UTF8.self)
            guard xy.count == 2 else { continue }
            if count == 9 { _ = iter.next() } // skip rename source
            let path = String(decoding: parts[count], as: UTF8.self)
            entries.append(.init(path: path, index: String(xy.prefix(1)), working: String(xy.suffix(1)), conflict: count == 10))
        }
        return RemoteGitStatus(branch: branch, head: head, divergence: divergence, entries: entries)
    }

    public func gitDiff(path: String? = nil, staged: Bool = false) async throws -> String {
        let dir = try requireDirectory()
        var args = "git -c core.hooksPath=/dev/null diff --no-color"
        if staged { args += " --cached" }
        if let path {
            let rel = try Self.validateRelativePath(path)
            args += " -- " + Self.quote(rel)
        }
        let script = "set -eu\ncd -- \(Self.quote(dir))\n\(args)"
        let res = try await execRemote(script, maxBytes: 512 * 1024)
        try throwOnFailure(res.code, err: res.err)
        return String(decoding: res.out, as: UTF8.self)
    }

    public func gitStage(_ paths: [String]) async throws {
        let dir = try requireDirectory()
        let valid = try paths.map(Self.validateRelativePath)
        guard !valid.isEmpty else { return }
        let quoted = valid.map(Self.quote).joined(separator: " ")
        let script = "set -eu\ncd -- \(Self.quote(dir))\ngit -c core.hooksPath=/dev/null add -- \(quoted)"
        let res = try await execRemote(script, maxBytes: 65536)
        try throwOnFailure(res.code, err: res.err)
    }

    public func gitUnstage(_ paths: [String]) async throws {
        let dir = try requireDirectory()
        let valid = try paths.map(Self.validateRelativePath)
        guard !valid.isEmpty else { return }
        let quoted = valid.map(Self.quote).joined(separator: " ")
        let script = "set -eu\ncd -- \(Self.quote(dir))\ngit -c core.hooksPath=/dev/null reset HEAD -- \(quoted)"
        let res = try await execRemote(script, maxBytes: 65536)
        try throwOnFailure(res.code, err: res.err)
    }

    public func gitCommit(message: String) async throws -> String {
        let dir = try requireDirectory()
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 16_000, !trimmed.utf8.contains(0) else {
            throw SSHRemoteError.failed(code: -1, message: String(localized: "请填写有效的提交说明。"))
        }
        let script = """
            set -eu
            cd -- \(Self.quote(dir))
            git -c core.hooksPath=/dev/null commit -F - >/dev/null
            git rev-parse HEAD
            """
        let res = try await execRemote(script, stdin: Data((trimmed + "\n").utf8), maxBytes: 4096)
        try throwOnFailure(res.code, err: res.err)
        return String(decoding: res.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs an explicit user-entered command inside the remote workspace directory.
    public func runCommand(_ command: String, timeout: TimeInterval = 30) async throws -> RemoteCommandResult {
        let dir = try requireDirectory()
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return RemoteCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let script = "cd -- \(Self.quote(dir)) || exit 72\n" + trimmed
        let res = try await execRemote(script, maxBytes: 1024 * 1024, truncateOutput: true, overrideTimeout: timeout)
        return RemoteCommandResult(
            exitCode: res.code,
            stdout: String(decoding: res.out, as: UTF8.self),
            stderr: String(decoding: res.err, as: UTF8.self),
            truncated: res.truncated
        )
    }
}

/// A single, explicitly launched job per Linux account and workspace. Its state is
/// independent of SSH connection lifetime. A missing exit record never means success.
public struct LinuxWorkspaceJob: Sendable, Equatable {
    public enum State: Equatable, Sendable {
        case running, interrupted, finished(Int32)
    }
    public let state: State
    public let output: String
    public let truncated: Bool
}

extension SSHRemoteClient {
    private func jobPrelude() throws -> String {
        let directory = try requireDirectory()
        let key = Self.sha256Hex(Data(directory.utf8))
        return """
            set -eu
            cd -- \(Self.quote(directory))
            test "$(uname -s)" = Linux
            umask 077
            uid=$(id -u)
            job="/tmp/orkyn-job-$uid-\(key)"
            """
    }

    /// The SSH process returns immediately. Keep draining output after the preview
    /// fills so a noisy command neither fills the disk nor gets a broken pipe.
    public func launchLinuxJob(_ command: String, timeout: Int = 120) async throws {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !command.utf8.contains(0), command.utf8.count <= 32768, (1...3600).contains(timeout)
        else { throw SSHRemoteError.invalidPath }
        let runner = """
            {
              timeout -k 5s "$2" sh -c "$3" 8<&- 2>&1
              printf '%s' "$?" > "$1/result"
            } | { head -c 65537 > "$1/log"; cat >/dev/null; }
            mv -- "$1/result" "$1/exit"
            """
        let script = """
            \(try jobPrelude())
            for tool in flock setsid timeout nohup head; do command -v "$tool" >/dev/null; done
            mkdir -m 700 -- "$job"
            exec 8< "$job"
            flock -x 8
            : > "$job/log"
            nohup setsid sh -c \(Self.quote(runner)) orkyn "$job" \(timeout)s \(Self.quote(command)) </dev/null >/dev/null 2>&1 &
            """
        let res = try await execRemote(script, maxBytes: 4096)
        try throwOnFailure(res.code, err: res.err)
    }

    public func linuxJob() async throws -> LinuxWorkspaceJob? {
        try await inspectLinuxJob(remove: false)
    }

    /// Remove only the three known job files, and only if the runner has released its lock.
    public func clearLinuxJob() async throws {
        _ = try await inspectLinuxJob(remove: true)
    }

    private func inspectLinuxJob(remove: Bool) async throws -> LinuxWorkspaceJob? {
        let script = """
            \(try jobPrelude())
            [ -d "$job" ] || exit 0
            [ ! -L "$job" ] && [ "$(stat -c '%u:%a' "$job")" = "$uid:700" ] || exit 73
            cd -- "$job"
            exec 8< .
            state=running
            if flock -xn 8; then
              state=interrupted
              if [ -f exit ] && [ ! -L exit ]; then state=$(cat exit); fi
              if [ \(remove ? "1" : "0") = 1 ]; then
                rm -f -- log result exit
                rmdir -- "$job"
                exit 0
              fi
            elif [ \(remove ? "1" : "0") = 1 ]; then exit 75
            fi
            printf '%s\\0' "$state"
            if [ -f log ] && [ ! -L log ]; then head -c 65537 log; fi
            """
        let res = try await execRemote(script, maxBytes: 65600)
        try throwOnFailure(res.code, err: res.err)
        guard !res.out.isEmpty else { return nil }
        guard let separator = res.out.firstIndex(of: 0) else { throw SSHRemoteError.binaryOrUnsupported }
        let value = String(decoding: res.out[..<separator], as: UTF8.self)
        let state: LinuxWorkspaceJob.State
        switch value {
        case "running": state = .running
        case "interrupted": state = .interrupted
        default:
            guard let code = Int32(value), (0...255).contains(code) else { throw SSHRemoteError.binaryOrUnsupported }
            state = .finished(code)
        }
        let output = res.out.dropFirst(separator + 1)
        return LinuxWorkspaceJob(state: state, output: String(decoding: output.prefix(65536), as: UTF8.self),
                                 truncated: output.count > 65536)
    }
}
