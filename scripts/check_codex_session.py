#!/usr/bin/env python3
"""Real Codex CLI, local Responses fixture, empty credentials and temporary checkout."""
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


class Model(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        if not self.path.startswith("/v1/responses"):
            self.send_error(404)
            return
        self.rfile.read(int(self.headers.get("content-length", "0")))
        msg = dict(type="message", role="assistant", id="msg_1", status="completed",
                   content=[dict(type="output_text", text="Local test passed", annotations=[])])
        events = [
            dict(type="response.created", response=dict(id="resp_1")),
            dict(type="response.output_item.added", output_index=0, item={**msg, "content": [], "status": "in_progress"}),
            dict(type="response.output_text.delta", item_id="msg_1", output_index=0, content_index=0, delta="Local test passed"),
            dict(type="response.output_item.done", output_index=0, item=msg),
            dict(type="response.completed", response=dict(id="resp_1", status="completed", output=[msg])),
        ]
        payload = "".join("event: " + e["type"] + "\ndata: " + json.dumps(e) + "\n\n" for e in events).encode()
        self.send_response(200)
        self.send_header("Content-type", "text/event-stream")
        self.send_header("Content-length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def run(home, port):
    checkout = home / "repo"
    config = home / "codex"
    config.mkdir()
    env = dict(HOME=str(home), CODEX_HOME=str(config), TOOLULA_TEST_HOME=str(home),
               PATH=str(codex.parent) + ":/usr/bin:/bin:/usr/sbin:/sbin", NO_PROXY="127.0.0.1",
               HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1")
    subprocess.run(["git", "init", "-q", checkout], check=True, env=env)
    (config / "config.toml").write_text(f'''model_provider = "fixture"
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

    def call(*cmd):
        data = subprocess.check_output([cli, *cmd, "--json"], env=env, cwd=checkout, text=True, timeout=15)
        return json.loads(data)["result"]

    call("project", "add", "--path", str(checkout), "--kind", "folder")
    sid = call("runtime", "agent-submit", "--provider", "codex", "--worktree", "path:" + str(checkout),
               "--prompt", "test", "--require-approval")["sessionId"]
    item, = call("runtime", "agent-requests")
    assert item["sessionId"] == sid
    call("runtime", "agent-approve", "--request", item["id"])
    for _ in range(150):
        session = call("runtime", "agent-status", "--session", sid)
        if not session["busy"]:
            break
        time.sleep(0.1)
    else:
        call("runtime", "agent-cancel", "--session", sid)
        raise AssertionError("Codex did not complete")
    assert session["entries"][-1]["text"] == "Local test passed", session
    remote = session["remoteID"].lower()
    raw = subprocess.check_output([codex, "exec", "resume", "--json", remote, "-"], input="again",
                                  cwd=checkout, env=env, text=True, timeout=20)
    events = [json.loads(line) for line in raw.splitlines()]
    assert any(e.get("thread_id") == remote for e in events)
    assert any(e.get("type") == "turn.completed" for e in events)
    print("PASS  Codex preflight, detached execution and CLI resume of the same thread")


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="pelorus-codex-") as tmp:
        run(Path(tmp), server.server_port)
    server.shutdown()
