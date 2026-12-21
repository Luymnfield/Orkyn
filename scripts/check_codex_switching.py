#!/usr/bin/env python3
"""Real Codex CLI, two local Responses fixtures and two identities.

Identity `default` answers the first turn, then reports a usage limit. Orkyn must move the
thread to identity `b` and finish the same turn there, with the earlier history intact.
No account, credential or cloud quota is used.
"""
import argparse
import http.server
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path(".build/debug/toolula"))
cli = parser.parse_args().cli.resolve()
codex = Path(shutil.which("codex") or "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
if not codex.is_file():
    raise SystemExit("Install Codex to run this optional integration test.")


models = []


def fixture(name, limited_after):
    seen = []

    class Model(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("content-length", "0"))) or b"{}")
            texts = [c.get("text", "") for item in body.get("input", []) if isinstance(item.get("content"), list)
                     for c in item["content"] if isinstance(c, dict)]
            seen.append(texts)
            models.append(body.get("model"))
            if limited_after is not None and len(seen) > limited_after:
                payload = json.dumps({"error": {"type": "usage_limit_reached", "message": "You've hit your usage limit.",
                                                "plan_type": "plus", "resets_at": int(time.time()) + 3600}}).encode()
                self.send_response(429)
                self.send_header("Content-type", "application/json")
                self.send_header("Content-length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            text = f"{name} reply {len(seen)}"
            msg = dict(type="message", role="assistant", id="msg_1", status="completed",
                       content=[dict(type="output_text", text=text, annotations=[])])
            events = [dict(type="response.created", response=dict(id="r")),
                      dict(type="response.output_item.done", output_index=0, item=msg),
                      dict(type="response.completed", response=dict(id="r", status="completed", output=[msg]))]
            out = "".join("event: " + e["type"] + "\ndata: " + json.dumps(e) + "\n\n" for e in events).encode()
            self.send_response(200)
            self.send_header("Content-type", "text/event-stream")
            self.send_header("Content-length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, seen


def configure(home, port):
    home.mkdir(parents=True, exist_ok=True)
    (home / "config.toml").write_text(f'''model_provider = "fixture"
model = "gpt-5"
check_for_update_on_startup = false
[model_providers.fixture]
name = "Local fixture"
base_url = "http://127.0.0.1:{port}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
[analytics]
enabled = false
''')


def main(root, resume_limit):
    a, seen_a = fixture("A", limited_after=1)
    b, seen_b = fixture("B", limited_after=None)
    checkout = root / "repo"
    system = root / ".codex"
    profiles = root / "Toolula" / "BotProfiles"
    configure(system, a.server_port)
    configure(profiles / "b", b.server_port)
    (profiles / "b" / ".registered").write_bytes(b"")
    (profiles / "switching.json").write_text(json.dumps({"enabled": True, "sessionLimit": 90, "weeklyLimit": 98, "resumeLimit": resume_limit}))
    env = dict(HOME=str(root), CODEX_HOME=str(system), TOOLULA_TEST_HOME=str(root),
               PATH=str(codex.parent) + ":/usr/bin:/bin:/usr/sbin:/sbin", NO_PROXY="127.0.0.1",
               HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1")
    subprocess.run(["git", "init", "-q", checkout], check=True, env=env)

    def call(*cmd):
        data = subprocess.check_output([cli, *cmd, "--json"], env=env, cwd=checkout, text=True, timeout=30)
        return json.loads(data)["result"]

    def settle(sid):
        for _ in range(300):
            session = call("runtime", "agent-status", "--session", sid)
            if not session["busy"]:
                return session
            time.sleep(0.1)
        call("runtime", "agent-cancel", "--session", sid)
        raise AssertionError("Codex did not finish")

    call("project", "add", "--path", str(checkout), "--kind", "folder")
    sid = call("runtime", "agent-submit", "--provider", "codex", "--worktree", "path:" + str(checkout),
               "--prompt", "remember the word PELICAN")["sessionId"]
    first = settle(sid)
    assert first["entries"][-1]["text"] == "A reply 1", first
    thread = first["remoteID"]
    models.clear()
    call("runtime", "agent-submit", "--provider", "codex", "--worktree", "path:" + str(checkout),
         "--session", sid, "--prompt", "what was the word?", "--model", "gpt-economy")
    second = settle(sid)
    assert second["entries"][-1]["text"].startswith("B reply"), second["entries"][-3:]
    assert second.get("codexProfile") == "b", second.get("codexProfile")
    assert second.get("model") == "gpt-economy" and models and set(models) == {"gpt-economy"}, models
    assert any("PELICAN" in t for texts in seen_b for t in texts), "history reached the next identity"
    assert not any(e["kind"] == "failure" for e in second["entries"]), second["entries"]
    copies = [c for c in (profiles / "b" / "sessions").rglob("rollout-*.jsonl") if thread.lower() in c.name]
    if resume_limit >= 0:
        assert second["remoteID"] == thread, "the same thread continued"
        assert len(copies) == 1, copies
        print("PASS  usage limit mid-turn, thread cloned to the next identity, same turn finished with history")
    else:
        assert second["remoteID"] != thread, "a large thread starts over from a brief"
        assert not copies, "a large thread is not replayed"
        assert any("交接说明" in t for texts in seen_b for t in texts), "the brief reached the next identity"
        print("PASS  large thread continued on the next identity from a local brief, without replaying history")
    a.shutdown()
    b.shutdown()


for limit in (50000, -1):
    with tempfile.TemporaryDirectory(prefix="orkyn-codex-switch-") as tmp:
        main(Path(tmp), limit)
