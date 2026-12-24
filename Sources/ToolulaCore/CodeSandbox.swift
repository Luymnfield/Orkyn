import Darwin
import Foundation

/// Runs the owner's test command on code that an agent wrote. The code may do anything, so the system limits it:
/// it writes only in its workspace, reads nothing personal, reaches no other program and, unless allowed, no network.
struct CodeSandbox {
    /// Real paths: the system compares after following links.
    let tree: String, scratch: String, gitFolder: String
    let online: Bool
    let home: String

    init(tree: String, scratch: URL, online: Bool, home: String = NSHomeDirectory()) throws {
        func real(_ path: String) throws -> String {
            guard let found = realpath(path, nil) else { throw POSIXError(.ENOENT) }
            defer { free(found) }
            return String(cString: found)
        }
        for name in ["home", "tmp"] { try FileManager.default.createDirectory(at: scratch.appendingPathComponent(name), withIntermediateDirectories: true) }
        self.tree = try real(tree)
        self.scratch = try real(scratch.path)
        self.home = try real(home)
        self.online = online
        gitFolder = try real(Self.gitFolder(tree))
        guard ![self.tree, self.scratch, self.home, gitFolder].contains(where: { $0.contains("\"") || $0.contains("\\") || $0.contains("\n") }), self.tree != self.home
        else { throw Positions.Failure("This folder cannot be used for tests: its path contains special characters.") }
    }

    /// The project's `.git`, which the workspace points to.
    static func gitFolder(_ tree: String) throws -> String {
        let link = try String(contentsOfFile: tree + "/.git", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.hasPrefix("gitdir: "), let end = link.range(of: "/.git/worktrees/", options: .backwards) else { throw GitIssue.unsupported }
        return String(link["gitdir: ".endIndex..<end.lowerBound]) + "/.git"
    }

    /// Compilers and package caches in the home folder that a build may read.
    private static let toolchains = [".cargo/bin", ".cargo/registry", ".rustup", ".nvm", ".pyenv", ".rbenv", ".asdf", ".volta", ".bun/bin", ".deno/bin", ".local/bin", ".local/share/mise",
                                     "go", "Library/Developer/Toolchains", "Library/Python"]

    var profile: String {
        let readable = ([tree, scratch, gitFolder] + Self.toolchains.map { home + "/" + $0 }).map { "(subpath \"\($0)\")" }.joined(separator: " ")
        // An address with a password in it must not reach the agent through a test.
        let config = (try? String(contentsOfFile: gitFolder + "/config", encoding: .utf8)) ?? "://x@"
        let hidden = config.range(of: #"://[^/\s]*@"#, options: .regularExpression) != nil || config.lowercased().contains("extraheader")
        let services = ["system.opendirectoryd.libinfo", "system.opendirectoryd.membership", "bsd.dirhelper", "system.logger", "logd", "system.notification_center", "trustd", "trustd.agent", "dyld.closured"]
            + (online ? ["SystemConfiguration.configd", "SystemConfiguration.DNSConfiguration", "dnssd.service"] : [])
        return """
            (version 1)
            (allow default)
            \(online ? "(deny network* (remote unix-socket))\n(allow network-outbound (literal \"/private/var/run/mDNSResponder\"))" : "(deny network*)\n(allow network* (local ip \"localhost:*\") (remote ip \"localhost:*\"))")
            (deny file-write*)
            (allow file-write* (subpath "\(tree)") (subpath "\(scratch)") (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/dtracehelper") (regex #"^/dev/fd/"))
            (deny file-write* (literal "\(tree)") (literal "\(tree)/.git") (literal "\(scratch)"))
            (deny file-read* (subpath "\(home)"))
            (allow file-read-metadata (subpath "\(home)"))
            (allow file-read* \(readable))
            (deny file-read-data (regex #"^/private/var/folders/[^/]+/[^/]+/T/."))
            (allow file-read* file-read-data file-write* (regex #"^/private/var/folders/[^/]+/[^/]+/T/(swbuild\\.tmp|TemporaryDirectory)\\."))
            (allow file-read* file-read-data file-write* (subpath "\(scratch)/tmp") (subpath "\(scratch)/home"))
            (allow file-read* file-read-data (subpath "\(tree)") (subpath "\(gitFolder)"))
            \(hidden ? "(deny file-read* file-read-data (literal \"\(gitFolder)/config\"))" : "")
            (deny mach-lookup)
            (allow mach-lookup \(services.map { "(global-name \"com.apple.\($0)\")" }.joined(separator: " ")))
            (deny appleevent-send)
            (deny job-creation)
            (deny lsopen)
            (deny signal)
            (allow signal (target same-sandbox))
            """
    }

    /// Nothing from Orkyn's own environment, which may hold keys. Tests get a home of their own.
    var environment: [String: String] {
        var env = ["PATH": (CLIAgentDiscovery.defaultSearchPaths().filter { $0.hasPrefix("/") } + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":"),
                   "HOME": scratch + "/home", "CFFIXED_USER_HOME": scratch + "/home", "TMPDIR": scratch + "/tmp/", "LANG": "en_US.UTF-8", "CI": "1", "TERM": "dumb",
                   "USER": NSUserName(), "GIT_TERMINAL_PROMPT": "0"]
        for (key, folder) in ["RUSTUP_HOME": ".rustup", "PYENV_ROOT": ".pyenv", "NVM_DIR": ".nvm", "VOLTA_HOME": ".volta"] where FileManager.default.fileExists(atPath: home + "/" + folder) {
            env[key] = home + "/" + folder
        }
        return env
    }

    struct Result { let code: Int32; var text: String }

    /// Blocks. `stopped` is asked every second, so that ending a shift also ends its tests.
    func run(_ command: String, limit: TimeInterval = 15 * 60, stopped: () -> Bool) throws -> Result {
        guard let file = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(file) }
        let output = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        let process = Process(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, "/bin/zsh", "-f", "-c", command]
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: tree)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let pid = process.processIdentifier, group = getpgid(pid) == pid ? -pid : pid
        // Also what the tests left running in the background.
        defer { kill(group, SIGKILL) }
        let end = Date().addingTimeInterval(limit)
        while done.wait(timeout: .now() + 1) == .timedOut {
            let late = Date() > end
            guard late || stopped() else { continue }
            kill(group, SIGKILL)
            process.waitUntilExit()
            throw Positions.Failure(late ? "The tests ran longer than \(Int(limit / 60)) minutes and were stopped." : "The shift was stopped.")
        }
        let size = try output.seekToEnd(), count = min(size, 12_000)
        try output.seek(toOffset: size - count)
        let text = String(decoding: try output.read(upToCount: Int(count)) ?? Data(), as: UTF8.self)
        return Result(code: process.terminationStatus, text: (size > count ? "…\n" : "") + PromptText.clean(text))
    }
}
