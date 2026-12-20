#!/usr/bin/env python3
"""Exercise Orkyn and the installed Claude CLI with two in-memory keys and a loopback model."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading

# Link the testable SwiftPM debug library. Keychain access is intentionally absent.
driver = r'''
import Foundation
@testable import ToolulaCore

final class Vault: ClaudeVault, @unchecked Sendable {
    private var values: [UUID: String] = [:]
    func add(_ value: String, id: UUID) { values[id] = value }
    func read(_ id: UUID) throws -> String { values[id]! }
    func remove(_ id: UUID) { values.removeValue(forKey: id) }
}

@main struct Check {
    static func main() async throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1])
        let layout = CorePathLayout(root: home.appendingPathComponent("Toolula"))
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout)
            .addProject(path: home.appendingPathComponent("demo").path, kind: .git)
        let tree = try db.listWorktrees(projectId: project.id).first!
        let vault = Vault()
        let accounts = ClaudeAccounts(db, vault: vault)
        for label in ["Primary", "Backup"] {
            try accounts.add(label: label, kind: .api, secret: "demo-" + label.lowercased())
        }
        var policy = ClaudeRouting()
        policy.managed = true
        policy.automatic = true
        try accounts.save(policy)
        let runtime = AgentRuntime(store: db, vault: vault)
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        for round in 1...3 {
            let previous = session.remoteID
            _ = try runtime.submit(session, prompt: "Reply ok", launch: {})
            try await runtime.drain(executable: home.appendingPathComponent("fixture").path)
            if round == 3 {
                guard try runtime.active().first?.state == .waitingCredit else { exit(2) }
                try await runtime.drain(executable: home.appendingPathComponent("fixture").path)
                try db.db.run("UPDATE claude_accounts SET retry_at=0 WHERE label='Backup'")
                let next = AgentRuntime(store: try ToolulaDatabase(layout: layout), vault: vault)
                try await next.drain(executable: home.appendingPathComponent("fixture").path)
            }
            session = try db.agentSession(id: session.id, worktreeId: tree.id)!
            guard !session.busy, session.entries.count == round * 2,
                  session.entries.last?.kind == .assistant, session.entries.last?.text == "ok",
                  session.claudeAccount == "Backup", session.remoteID != nil,
                  previous == nil || previous == session.remoteID,
                  try accounts.candidates().map(\.label) == ["Backup"] else {
                print("Unexpected turn", round, session.entries.map { $0.kind.rawValue })
                exit(1)
            }
        }
        let bot = BotRecord(name: "Index", role: "Test", preamble: "Reply ok", projectId: project.id,
                            runner: .claudeCode, workspaceMode: .isolatedChildWorktree)
        try db.upsertBot(bot)
        let paths = [home.path, "/usr/bin", "/bin"]
        let bots = BotRuntime(store: db, layout: layout, paths: paths, vault: vault)
        let job = try bots.enqueue(bot: bot.id)
        guard try bots.runNext()?.status == .queued, try !bots.hasQueuedWork(),
              try bots.runNext() == nil else { exit(3) }
        let before = try db.listWorktrees(projectId: project.id)
        guard before.count == 2, let child = before.first(where: { !$0.isMain }) else { exit(4) }
        try accounts.setDepleted(accounts.list()[1].id, false)
        let resume = BotRuntime(store: try ToolulaDatabase(layout: layout), layout: layout, paths: paths, vault: vault)
        guard let done = try resume.runNext(), done.status == .completed, done.id == job.id,
              done.worktreeId == child.id, done.summary == "ok",
              try db.listWorktrees(projectId: project.id).count == 2, try resume.runNext() == nil else { exit(5) }
    }
}
'''

attempts = []


class Model(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['content-length'])))
        key = self.headers.get("x-api-key")
        if key not in ("demo-primary", "demo-backup") or not self.path.startswith("/v1/messages"):
            self.send_error(403)
            return
        attempts.append(key)
        if key == "demo-primary" or len(attempts) in (4, 6):
            body = json.dumps(dict(type="error", error=dict(type="invalid_request_error",
                message="Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits."))).encode()
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
        else:
            msg = dict(id=f"msg_demo{len(attempts)}", type="message", role="assistant", content=[],
                       model=request["model"], stop_reason=None, stop_sequence=None,
                       usage={"input_tokens": 2, "output_tokens": 0})
            events = [
                dict(type="message_start", message=msg),
                dict(type="content_block_start", index=0, content_block=dict(type="text", text="")),
                dict(type="content_block_delta", index=0, delta=dict(type="text_delta", text="ok")),
                dict(type="content_block_stop", index=0),
                dict(type="message_delta", delta=dict(stop_reason="end_turn", stop_sequence=None), usage={"output_tokens": 1}),
                dict(type="message_stop"),
            ]
            body = "".join("event: " + e["type"] + "\ndata: " + json.dumps(e) + "\n\n" for e in events).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


with tempfile.TemporaryDirectory(prefix="orkyn-claude-") as temp, ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
    home = Path(temp)
    (home / "demo").mkdir()
    for command in (["init", "-q", "-b", "main"], ["commit", "--allow-empty", "-q", "-m", "Test"]):
        subprocess.run(["git", "-c", "user.name=Demo", "-c", "user.email=demo@example.invalid", *command],
                       cwd=home / "demo", env=dict(HOME=temp, PATH="/usr/bin:/bin", GIT_CONFIG_NOSYSTEM="1"), check=True)
    cli = shutil.which("claude")
    if not cli:
        raise SystemExit("Install Claude Code to run this optional test.")
    debug = Path(".build/debug").resolve()
    (home / "Check.swift").write_text(driver)
    subprocess.run(["swiftc", "-parse-as-library", "-I", debug, home / "Check.swift",
                    debug / "libToolulaCore.a", "-lsqlite3", "-o", home / "check"], check=True)
    wrapper = home / "fixture"
    wrapper.write_text(f'#!/bin/sh\nexport ANTHROPIC_BASE_URL=http://127.0.0.1:{server.server_port}\nexec "$TEST_CLAUDE" "$@"\n')
    wrapper.chmod(0o700)
    (home / "claude").symlink_to(wrapper)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    env = dict(HOME=temp, TOOLULA_TEST_HOME=temp, TEST_CLAUDE=cli, CLAUDE_CONFIG_DIR=temp + "/config",
               PATH="/usr/bin:/bin:/usr/sbin:/sbin", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
               HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1", NO_PROXY="127.0.0.1,localhost")
    subprocess.run([home / "check", home], cwd=home, env=env, timeout=40, check=True)
    assert attempts == ["demo-primary"] + ["demo-backup"] * 6
    print("PASS  low credit, one automatic fallback, same session after follow-up, exhaustion and restart")
    print("PASS  isolated Bot resumes in the original worktree with the same run ID")
