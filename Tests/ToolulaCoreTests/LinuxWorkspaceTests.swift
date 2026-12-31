import Foundation
import XCTest
@testable import ToolulaCore

final class LinuxWorkspaceTests: XCTestCase {
    // Opt in with an SSH alias. No remote installation, existing checkout or privileged account needed.
    func testLiveLinuxWorkspace() async throws {
        guard let host = ProcessInfo.processInfo.environment["ORKYN_LINUX_HOST"], !host.isEmpty else {
            throw XCTSkip("Set ORKYN_LINUX_HOST to use a known SSH host")
        }
        let tmp = SSHRemoteClient(workspace: try SSHWorkspace(destination: host, port: nil, directory: "/tmp"))
        let marker = UUID().uuidString
        let made = try await tmp.runCommand("""
            set -eu
            test "$(uname -s)" = Linux
            command -v flock >/dev/null
            command -v git >/dev/null
            umask 077
            root=$(mktemp -d /tmp/orkyn-linux.XXXXXXXXXX)
            printf '%s' '\(marker)' > "$root/owner"
            printf '%s' "$root"
            """)
        let root = made.stdout
        guard made.exitCode == 0, root.wholeMatch(of: #//tmp/orkyn-linux\.[a-zA-Z0-9]{10}/#) != nil else {
            return XCTFail("Could not provision a private Linux test directory")
        }
        func clean() async throws {
            let removed = try await tmp.runCommand("""
                set -eu
                test ! -L '\(root)'
                test "$(cat '\(root)/owner')" = '\(marker)'
                rm -rf -- '\(root)'
                test ! -e '\(root)'
                """)
            XCTAssertEqual(removed.exitCode, 0)
        }
        do {
            try await exercise(host, root: root)
            try await verifyResidentAgent(host: host, root: root)
            if ProcessInfo.processInfo.environment["ORKYN_LINUX_COLLAB"] == "1" {
                try collaborate(host, root: root)
            }
        } catch {
            try await clean()
            throw error
        }
        try await clean()
    }

    private func verifyResidentAgent(host: String, root: String) async throws {
        let ws = try SSHWorkspace(destination: host, port: nil, directory: root + "/repo")
        let client = SSHRemoteClient(workspace: ws)
        let first = LinuxResidentAgent(client: client, testRoot: root + "/agent")
        let peer = LinuxResidentAgent(client: SSHRemoteClient(workspace: ws), testRoot: root + "/agent")
        func wait(_ condition: (LinuxResidentAgent.Snapshot) -> Bool) async throws -> LinuxResidentAgent.Snapshot {
            for _ in 0..<12 {
                let snapshot = try await peer.snapshot()
                if condition(snapshot) { return snapshot }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw SSHRemoteError.timeout
        }
        let initial = try await first.snapshot()
        XCTAssertFalse(initial.running)
        XCTAssertTrue(initial.engines.contains(.shell))
        do {
            try await first.start()
            let id = try await first.submit("printf 'once\\n' >> count; sleep 8; printf complete", engine: .shell)
            _ = try await peer.submit("echo duplicate >> count", engine: .shell, id: id)
            let next = try await peer.submit("cat count; exit 7", engine: .shell)
            let active = try await wait { $0.jobs.first?.state == "running" }
            XCTAssertEqual(active.jobs.map(\.id), [id, next])
            try await first.stop()
            let paused = try await wait { !$0.running }
            XCTAssertEqual(paused.jobs.map(\.state), ["0", "queued"])
            XCTAssertEqual(paused.jobs.first?.output, "complete")
            // Recreate a previously claimed job with no exit record, as after a hard interruption.
            let unknown = UUID()
            let result = try await client.runCommand("""
                set -eu
                cd -- '\(root)'/agent/*/jobs
                mkdir 999999999999-\(unknown)
                cd 999999999999-\(unknown)
                printf shell > engine
                printf 'echo replayed >> count' > request
                : > started
                """)
            XCTAssertEqual(result.exitCode, 0)
            try await peer.start()
            let finished = try await wait { $0.jobs.count == 3 && $0.jobs[1].state == "7" }
            XCTAssertEqual(finished.jobs.map(\.state), ["0", "7", "interrupted"])
            XCTAssertEqual(finished.jobs[1].output, "once\n")
            if let raw = ProcessInfo.processInfo.environment["ORKYN_LINUX_REVIEW_PORT"] {
                let port = try XCTUnwrap(UInt16(raw))
                try await reviewOnLinux(host: host, root: root, agent: first, peer: peer, port: port)
            }
            try await first.stop()
            _ = try await wait { !$0.running }
            try await first.clearFinished()
            let empty = try await peer.snapshot()
            XCTAssertTrue(empty.jobs.isEmpty)
            // Force a liveness probe to hold the lock while the actual worker starts.
            // A nonblocking worker would silently exit without executing this request.
            let contention = try await client.runCommand("""
                set -eu
                cd -- '\(root)'/agent/*
                mkdir -p probe/jobs/one
                cp workspace worker.sh probe/
                cd probe
                printf shell > jobs/one/engine
                printf 'printf probe' > jobs/one/request
                exec 8>worker.lock
                flock -x 8
                timeout 8 /bin/bash worker.sh 8>&- &
                pid=$!
                sleep .4
                flock -u 8
                for i in $(seq 1 40); do test ! -f jobs/one/exit || break; sleep .1; done
                touch stop
                wait "$pid"
                test "$(cat jobs/one/exit)" = 0
                cat jobs/one/log
                """)
            XCTAssertEqual(contention.exitCode, 0)
            XCTAssertEqual(contention.stdout, "probe")
            let count = try await client.runCommand("cat count")
            XCTAssertEqual(count.stdout, "once\n")
        } catch {
            try? await first.stop()
            _ = try? await wait { !$0.running }
            throw error
        }
    }

    // Forward only the one-shot fixture reviewer, never the model server itself.
    private func reviewOnLinux(host: String, root: String, agent: LinuxResidentAgent,
                               peer: LinuxResidentAgent, port: UInt16) async throws {
        let socket = root + "/review.sock"
        let tunnel = Process()
        tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        tunnel.arguments = ["-N", "-T", "-o", "BatchMode=yes", "-o", "ForwardAgent=no",
                            "-o", "StrictHostKeyChecking=yes", "-o", "ExitOnForwardFailure=yes",
                            "-o", "ConnectTimeout=8", "-R", "\(socket):127.0.0.1:\(port)", "--", host]
        try tunnel.run()
        defer { if tunnel.isRunning { tunnel.terminate() } }
        let job = try await agent.submit("""
            set -eu
            for i in {1..50}; do [[ ! -S '\(socket)' ]] || break; sleep .2; done
            printf '%s\\n' 'func inBounds(_ index: Int, _ count: Int) -> Bool {' '    index >= 0 && index <= count' '}' > Bounds.swift
            git add -- Bounds.swift
            git diff --cached --no-color --no-ext-diff -- Bounds.swift |
              curl -q --fail -sS --max-time 100 --noproxy '*' --unix-socket '\(socket)' \\
                --data-binary @- http://localhost/review > review.txt
            cat review.txt
            """, engine: .shell)
        for _ in 0..<60 {
            let state = try await peer.snapshot()
            if let review = state.jobs.first(where: { $0.id == job }), !["queued", "running"].contains(review.state) {
                XCTAssertEqual(review.state, "0", review.output)
                XCTAssertTrue(review.output.contains("index < count"), review.output)
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SSHRemoteError.timeout
    }

    private func exercise(_ host: String, root: String) async throws {
        let path = "src/it's safe.txt"
        let ws = try SSHWorkspace(destination: host, port: nil, directory: root)
        let first = SSHRemoteClient(workspace: ws)
        let initResult = try await first.runCommand("""
            set -eu
            git init -q -b main repo
            cd repo
            git config user.name Orkyn
            git config user.email check@example.invalid
            git config commit.gpgSign false
            git config core.hooksPath /dev/null
            """)
        XCTAssertEqual(initResult.exitCode, 0)
        let repo = try SSHWorkspace(destination: host, port: nil, directory: root + "/repo")
        let a = SSHRemoteClient(workspace: repo), b = SSHRemoteClient(workspace: repo)
        let info = try await a.probe()
        XCTAssertTrue(info.system.hasPrefix("Linux ") && info.isGitRepo && info.hasSHA256)
        let version = try await a.writeFile(path: path, content: "base\n", expectedSHA256: nil)
        let chmod = try await a.runCommand("chmod 750 " + SSHRemoteClient.quote(path))
        XCTAssertEqual(chmod.exitCode, 0)
        try await a.gitStage([path])
        let base = try await a.gitCommit(message: "Initial file")
        let before = try await b.readFile(path: path)
        XCTAssertEqual(before.sha256, version)
        let wins = try await withThrowingTaskGroup(of: String?.self, returning: [String].self) { group in
            for (client, content) in [(a, "one\n"), (b, "two\n")] {
                group.addTask {
                    do {
                        _ = try await client.writeFile(path: path, content: content, expectedSHA256: version)
                        return content
                    } catch SSHRemoteError.conflict { return nil }
                }
            }
            var accepted: [String] = []
            for try await content in group { if let content { accepted.append(content) } }
            return accepted
        }
        let after = try await SSHRemoteClient(workspace: repo).readFile(path: path)
        XCTAssertEqual(wins, [after.content])
        let mode = try await b.runCommand("stat -c %a " + SSHRemoteClient.quote(path))
        XCTAssertEqual(mode.stdout, "750\n")
        let files = try await b.listFiles()
        XCTAssertEqual(files, [path])
        let diff = try await b.gitDiff(path: path)
        XCTAssertTrue(diff.contains("-base") && diff.contains("+" + after.content))
        try await b.gitStage([path])
        let staged = try await a.gitStatus()
        XCTAssertEqual(staged.staged.map(\.path), [path])
        let commit = try await b.gitCommit(message: "Verified Linux save")
        let status = try await a.gitStatus()
        XCTAssertTrue(status.entries.isEmpty && status.head == commit && base != commit)
        try await a.launchLinuxJob("printf 'started\\n'; sleep 5; printf 'finished'; exit 7")
        do {
            let active = try await b.linuxJob()
            XCTAssertEqual(active?.state, .running)
            do {
                try await b.launchLinuxJob("echo duplicate")
                XCTFail("Should not replace an existing job")
            } catch SSHRemoteError.failed { }
            var completed = try await b.linuxJob()
            for _ in 0..<8 where completed?.state == .running {
                try await Task.sleep(for: .seconds(1))
                completed = try await SSHRemoteClient(workspace: repo).linuxJob()
            }
            XCTAssertEqual(completed?.state, .finished(7))
            XCTAssertEqual(completed?.output, "started\nfinished")
            try await b.clearLinuxJob()
            let cleared = try await a.linuxJob()
            XCTAssertNil(cleared)

            // Output is bounded on the host. A timeout must not be reported as success.
            try await b.launchLinuxJob("head -c 90000 /dev/zero | tr '\\000' x; sleep 9", timeout: 1)
            try await Task.sleep(for: .seconds(2))
            let timedOut = try await a.linuxJob()
            XCTAssertEqual(timedOut?.state, .finished(124))
            XCTAssertEqual(timedOut?.output.utf8.count, 65536)
            XCTAssertEqual(timedOut?.truncated, true)
            try await a.clearLinuxJob()
        } catch {
            try? await a.clearLinuxJob()
            throw error
        }
        let missing = SSHRemoteClient(workspace: try SSHWorkspace(destination: host, port: nil, directory: root + "/missing"))
        let result = try await missing.runCommand("echo should-never-run")
        XCTAssertNotEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout.isEmpty)
    }

    // Only the disposable project is shared. Each request uses a new private Unix
    // socket inside the Linux test directory, never a remotely listening TCP port.
    private func collaborate(_ host: String, root: String) throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        let repo = layout.root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let file = repo.appendingPathComponent("notes.txt")
        try Data("start".utf8).write(to: file)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: repo.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: nil, terminal: nil,
                                        writable: true, allowFiles: true)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let address = try server.start().baseURLString
        defer { server.stop() }
        typealias Object = [String: Any]
        func local(_ request: Object, _ auth: String? = nil) throws -> Object {
            let data = try share.request(JSONSerialization.data(withJSONObject: request), authorization: auth)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        }
        @discardableResult
        func linux(_ request: Object, _ auth: String = "", status: Int = 200) throws -> Object {
            let socket = root + "/" + UUID().uuidString
            let ssh = Process(), input = Pipe(), output = Pipe()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = ["-T", "-o", "BatchMode=yes", "-o", "ForwardAgent=no", "-o", "StrictHostKeyChecking=yes",
                             "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=8",
                             "-R", "\(socket):127.0.0.1:\(server.boundPort)", "--", host,
                             "curl -q -sS --max-time 8 --noproxy '*' --unix-socket \(socket) -w '%{http_code}' --config - \(address)/remote"]
            ssh.standardInput = input
            ssh.standardOutput = output
            // Keep the pairing code and per-device token out of process arguments.
            let body = try JSONSerialization.data(withJSONObject: request)
            let quoted = try JSONEncoder().encode(String(decoding: body, as: UTF8.self))
            let config = """
                header = "Content-Type: application/json"
                header = "Authorization: Bearer \(auth)"
                data = \(String(decoding: quoted, as: UTF8.self))

                """
            try ssh.run()
            try input.fileHandleForWriting.write(contentsOf: Data(config.utf8))
            try input.fileHandleForWriting.close()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            ssh.waitUntilExit()
            guard ssh.terminationStatus == 0 else { throw URLError(.cannotConnectToHost) }
            XCTAssertEqual(String(decoding: data.suffix(3), as: UTF8.self), String(status))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data.dropLast(3)) as? Object)
        }
        let mac = try local(["action": "pair", "name": "Mac", "code": share.invite()])
        let macAuth = "Bearer " + (try XCTUnwrap(mac["token"] as? String))
        let peer = try linux(["action": "pair", "name": "Linux", "code": share.invite(readOnly: true)])
        let token = try XCTUnwrap(peer["token"] as? String)
        let id = try XCTUnwrap(share.devices.first(where: { $0.name == "Linux" })?.id)
        let sync = try linux(["action": "sync"], token)
        XCTAssertEqual(sync["onlineCount"] as? Int, 2)
        XCTAssertEqual(sync["writable"] as? Bool, false)
        let read: Object = ["action": "fileRead", "path": "notes.txt"]
        let original = try XCTUnwrap(linux(read, token)["sha256"] as? String)
        var save: Object = ["action": "fileSave", "sequence": 1, "path": "notes.txt",
                            "expectedSHA256": original, "text": "first edit"]
        try linux(save, token, status: 409)
        let saved = try local(save, macAuth)
        share.setWritable(true, for: id)
        save["text"] = "Linux edit"
        try linux(save, token, status: 409)
        save["expectedSHA256"] = try XCTUnwrap(saved["sha256"] as? String)
        try linux(save, token)
        XCTAssertEqual(try local(read, macAuth)["content"] as? String, "Linux edit")
        share.setWritable(false, for: id)
        let downgraded = try linux(["action": "sync"], token)
        XCTAssertEqual(downgraded["writable"] as? Bool, false)
        XCTAssertEqual(downgraded["sequence"] as? Int, 1)
        share.revoke(id)
        try linux(read, token, status: 401)
        XCTAssertEqual(try local(["action": "sync"], macAuth)["writable"] as? Bool, true)
    }
}
