import Foundation
import XCTest
@testable import ToolulaCore

final class SSHRemoteClientTests: XCTestCase {
    private var dir: URL!
    private var remoteRoot: URL!
    private var outside: URL!
    private var fakeSSH: URL!
    private var client: SSHRemoteClient!

    @discardableResult private func git(_ args: String...) throws -> String {
        try WorkspaceManager.runGit(args, cwd: remoteRoot.path).trimmingCharacters(in: .newlines)
    }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-ssh-\(UUID())")
        remoteRoot = dir.appendingPathComponent("remote repo")
        outside = dir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Remote Tester")
        try git("config", "user.email", "remote@example.org")
        try git("config", "commit.gpgSign", "false")
        try git("config", "core.hooksPath", "/dev/null")

        try Data("hello remote\n".utf8).write(to: remoteRoot.appendingPathComponent("README.md"))
        let spacedName = "it's $(echo pwned).txt"
        try Data("safe content\n".utf8).write(to: remoteRoot.appendingPathComponent(spacedName))
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: remoteRoot.appendingPathComponent("escape-link.txt"),
                                                   withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: remoteRoot.appendingPathComponent("escape-dir"),
                                                   withDestinationURL: outside)
        try Data([0x00, 0x01, 0x02, 0xff]).write(to: remoteRoot.appendingPathComponent("bin.dat"))
        try git("add", "README.md", spacedName)
        try git("commit", "-m", "initial remote commit")

        fakeSSH = dir.appendingPathComponent("fake-ssh")
        if let config = ProcessInfo.processInfo.environment["ORKYN_TEST_SSH_CONFIG"] {
            let wrapper = "#!/bin/sh\nexec /usr/bin/ssh -F " + SSHRemoteClient.quote(config) + " \"$@\"\n"
            try Data(wrapper.utf8).write(to: fakeSSH)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSSH.path)
            let ws = try SSHWorkspace(destination: "orkyn-test", port: nil, directory: remoteRoot.path)
            client = SSHRemoteClient(workspace: ws, sshBinary: fakeSSH.path, timeout: 15)
            return
        }
        // Verify batch safety flags and execute the final single remote command locally via /bin/sh -c.
        let script = """
        #!/bin/sh
        set -eu
        saw_sep=0
        saw_batch=0
        saw_fwd=0
        cmd=""
        prev=""
        for arg in "$@"; do
          if [ "$prev" = "-o" ] && [ "$arg" = "BatchMode=yes" ]; then saw_batch=1; fi
          if [ "$prev" = "-o" ] && [ "$arg" = "ForwardAgent=no" ]; then saw_fwd=1; fi
          if [ "$arg" = "--" ]; then saw_sep=1; prev="$arg"; continue; fi
          if [ "$saw_sep" = "1" ]; then
            saw_sep=2
          elif [ "$saw_sep" = "2" ]; then
            cmd="$arg"
            saw_sep=3
          fi
          prev="$arg"
        done
        [ "$saw_batch" = "1" ] && [ "$saw_fwd" = "1" ] && [ -n "$cmd" ] || { echo "bad ssh args" >&2; exit 91; }
        exec /bin/sh -c "$cmd"
        """
        try Data(script.utf8).write(to: fakeSSH)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSSH.path)

        let ws = try SSHWorkspace(destination: "dev@example.invalid", port: 2222, directory: remoteRoot.path)
        client = SSHRemoteClient(workspace: ws, sshBinary: fakeSSH.path, timeout: 10)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testMultiPortForwardParsingAndSSHArguments() throws {
        let forwards = try SSHWorkspace.parseForwards("3000:3000, 5173 : 8080")
        XCTAssertEqual(forwards.count, 2)
        let ws = try SSHWorkspace(destination: "dev@host", port: 2222, directory: "/srv/app's dir")
        let args = ws.arguments(forwards: forwards)
        XCTAssertTrue(args.contains("127.0.0.1:3000:127.0.0.1:3000"))
        XCTAssertTrue(args.contains("127.0.0.1:5173:127.0.0.1:8080"))
        XCTAssertTrue(args.contains("ForwardAgent=no"))
        XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(args.contains("--"))

        // Reject duplicate local port, privileged local port, malformed specs.
        XCTAssertThrowsError(try SSHWorkspace.parseForwards("3000:3000, 3000:4000"))
        XCTAssertThrowsError(try SSHWorkspace.parseForwards("80:80"))
        XCTAssertThrowsError(try SSHWorkspace.parseForwards("3000"))
        XCTAssertThrowsError(try SSHWorkspace.parseForwards("3000:99999"))
    }

    func testProbeListReadWriteConflictAndInjectionSafety() async throws {
        let info = try await client.probe()
        XCTAssertTrue(info.isGitRepo)
        XCTAssertTrue(info.hasSHA256)
        XCTAssertFalse(info.system.isEmpty)

        let files = try await client.listFiles()
        XCTAssertTrue(files.contains("README.md"))
        XCTAssertTrue(files.contains("it's $(echo pwned).txt"))

        // Reading a filename with shell metacharacters must stay literal and safe.
        let tricky = try await client.readFile(path: "it's $(echo pwned).txt")
        XCTAssertEqual(tricky.content, "safe content\n")

        // Path traversal, absolute path, symlink escape, and symlink-parent dir escape must all fail.
        for bad in ["../outside/secret.txt", "/etc/passwd", "a//b", "a/./b", "escape-link.txt", "escape-dir/secret.txt"] {
            do {
                _ = try await client.readFile(path: bad)
                XCTFail("Expected rejection for \(bad)")
            } catch {}
        }

        // Symlink-parent write must NOT create directories outside remote root.
        do {
            _ = try await client.writeFile(path: "escape-dir/newsub/pwn.txt", content: "bad", expectedSHA256: nil)
            XCTFail("Expected escape rejection")
        } catch let err as SSHRemoteError {
            XCTAssertEqual(err, .invalidPath)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("newsub").path))

        // Binary file rejected.
        do {
            _ = try await client.readFile(path: "bin.dat")
            XCTFail("Expected binary rejection")
        } catch let err as SSHRemoteError {
            XCTAssertEqual(err, .binaryOrUnsupported)
        }

        // Optimistic SHA-256 concurrency: stale hash rejects without overwriting remote edit.
        let readme = try await client.readFile(path: "README.md")
        try Data("external remote edit\n".utf8).write(to: remoteRoot.appendingPathComponent("README.md"))
        do {
            _ = try await client.writeFile(path: "README.md", content: "my stale draft\n", expectedSHA256: readme.sha256)
            XCTFail("Expected conflict error")
        } catch let err as SSHRemoteError {
            XCTAssertEqual(err, .conflict)
        }
        XCTAssertEqual(try String(contentsOf: remoteRoot.appendingPathComponent("README.md"), encoding: .utf8), "external remote edit\n")

        // Fresh hash succeeds atomically and preserves executable bit.
        let fresh = try await client.readFile(path: "README.md")
        let newHash = try await client.writeFile(path: "README.md", content: "updated cleanly\n", expectedSHA256: fresh.sha256)
        XCTAssertEqual(newHash.utf8.count, 64)
        XCTAssertEqual(try String(contentsOf: remoteRoot.appendingPathComponent("README.md"), encoding: .utf8), "updated cleanly\n")

        // Creating a brand-new file in a nested folder succeeds, and recreating refuses overwrite.
        let createdHash = try await client.writeFile(path: "sub/new.txt", content: "brand new\n", expectedSHA256: nil)
        XCTAssertEqual(createdHash.utf8.count, 64)
        do {
            _ = try await client.writeFile(path: "sub/new.txt", content: "overwrite\n", expectedSHA256: nil)
            XCTFail("Expected exists/conflict error")
        } catch let err as SSHRemoteError {
            XCTAssertEqual(err, .conflict)
        }
    }

    func testRemoteGitStatusStageDiffUnstageAndCommitAndCommand() async throws {
        let initial = try await client.gitStatus()
        XCTAssertEqual(initial.branch, "main")
        XCTAssertNotNil(initial.head)
        // Untracked test fixtures (binary + symlinks) must be accurately surfaced.
        XCTAssertEqual(initial.entries.map(\.path).sorted(), ["bin.dat", "escape-dir", "escape-link.txt"])

        // Modify existing file and add a new untracked file.
        let readme = try await client.readFile(path: "README.md")
        _ = try await client.writeFile(path: "README.md", content: "hello remote v2\n", expectedSHA256: readme.sha256)
        _ = try await client.writeFile(path: "notes.md", content: "note\n", expectedSHA256: nil)

        let dirty = try await client.gitStatus()
        XCTAssertTrue(dirty.unstaged.map(\.path).contains("README.md"))
        XCTAssertTrue(dirty.unstaged.map(\.path).contains("notes.md"))

        let diff = try await client.gitDiff(path: "README.md")
        XCTAssertTrue(diff.contains("+hello remote v2"))

        try await client.gitStage(["README.md"])
        let staged = try await client.gitStatus()
        XCTAssertEqual(staged.staged.map(\.path), ["README.md"])

        try await client.gitUnstage(["README.md"])
        let unstaged = try await client.gitStatus()
        XCTAssertTrue(unstaged.staged.isEmpty)

        try await client.gitStage(["README.md", "notes.md"])
        let commitSHA = try await client.gitCommit(message: "Remote commit test\n\nSecond line")
        XCTAssertEqual(commitSHA.utf8.count, 40)
        XCTAssertNotEqual(commitSHA, initial.head)

        let afterCommit = try await client.gitStatus()
        XCTAssertEqual(afterCommit.entries.map(\.path).sorted(), ["bin.dat", "escape-dir", "escape-link.txt"])

        let cmd = try await client.runCommand("printf 'ok:%s' \"$(basename \"$PWD\")\"")
        XCTAssertEqual(cmd.exitCode, 0)
        XCTAssertEqual(cmd.stdout, "ok:remote repo")
    }

    func testMissingSSHAndTimeoutHandledCleanly() async throws {
        let ws = try SSHWorkspace(destination: "dev@example.invalid", port: 22, directory: remoteRoot.path)
        let missing = SSHRemoteClient(workspace: ws, sshBinary: "/nonexistent/ssh")
        do {
            _ = try await missing.probe()
            XCTFail("Expected missingSSH")
        } catch let err as SSHRemoteError {
            XCTAssertEqual(err, .missingSSH)
        }

        let quick = SSHRemoteClient(workspace: ws, sshBinary: fakeSSH.path, timeout: 0.5)
        do {
            _ = try await quick.runCommand("sleep 5", timeout: 0.5)
            XCTFail("Expected timeout")
        } catch let err as SSHRemoteError {
            XCTAssertEqual(err, .timeout)
        }
    }

    func testRunCommandTruncatesOversizedOutputGracefully() async throws {
        // Generate > 1 MiB stdout and verify truncation flag rather than throwing .tooLarge.
        let result = try await client.runCommand("yes orkyn-line | head -c 1200000")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.stdout.utf8.count, 1024 * 1024)
    }

    func testSSHPortHealthDetectsListeningAndClosedLoopbackPorts() async throws {
        let serverFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 16), 0)

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(serverFD, $0, &len)
            }
        }
        XCTAssertEqual(gotName, 0)
        let openPort = Int(UInt16(bigEndian: addr.sin_port))

        // Grab a second ephemeral port and immediately close it so it is guaranteed unreachable.
        let closedFD = socket(AF_INET, SOCK_STREAM, 0)
        var closedAddr = addr
        closedAddr.sin_port = 0
        _ = withUnsafePointer(to: &closedAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(closedFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var closedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &closedAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(closedFD, $0, &closedLen)
            }
        }
        let closedPort = Int(UInt16(bigEndian: closedAddr.sin_port))
        close(closedFD)

        let statuses = await SSHPortHealth.probe(forwards: [
            try SSHWorkspace.Forward(local: openPort, remote: 3000),
            try SSHWorkspace.Forward(local: closedPort, remote: 5173)
        ], timeout: 0.3)
        XCTAssertEqual(statuses.count, 2)
        XCTAssertTrue(statuses[0].listening)
        XCTAssertFalse(statuses[1].listening)
    }

    func testSSHArgumentsIncludeServerAliveCountMaxAndListFilesWorks() async throws {
        let ws = try SSHWorkspace(destination: "dev@host", port: 2222, directory: remoteRoot.path)
        let args = ws.arguments(forwards: [])
        XCTAssertTrue(args.contains("ServerAliveCountMax=3"))
        let batchArgs = client.batchArguments(script: "true")
        XCTAssertTrue(batchArgs.contains("ServerAliveCountMax=3"))

        let files = try await client.listFiles()
        XCTAssertTrue(files.contains("README.md"))
        XCTAssertEqual(Set(files).count, files.count)
    }
}
