#!/usr/bin/env python3
"""Real Codex/Gemini binaries. Only the model is simulated, on loopback in an isolated home."""
import argparse
import http.server
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path(".build/debug/toolula"))
parser.add_argument("--app", type=Path, help="Optional self-test app to restart during approval")
parser.add_argument("--provider", choices=("codex", "gemini"), required=True)
args = parser.parse_args()
cli = args.cli.resolve()
provider = args.provider
exe = shutil.which(provider)
if not exe and provider == "codex":
    exe = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
if not exe or not Path(exe).is_file():
    raise SystemExit(f"Install {provider} to run this optional integration test.")


class Fixture(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", "0")))
        command = "printf approved > approval-test.txt"
        if provider == "codex" and self.path.startswith("/v1/responses"):
            if self.server.ask:
                item = dict(type="function_call", id="fc_1", call_id="call_123", name="exec_command",
                            arguments=json.dumps(dict(cmd=command, sandbox_permissions="require_escalated",
                                                      justification="Write the test file?")))
                start = {**item, "arguments": ""}
            else:
                item = dict(type="message", role="assistant", id="msg_1", status="completed",
                            content=[dict(type="output_text", text="done", annotations=[])])
                start = {**item, "content": [], "status": "in_progress"}
            events = [
                dict(type="response.created", response=dict(id="resp_1")),
                dict(type="response.output_item.added", output_index=0, item=start),
                dict(type="response.output_item.done", output_index=0, item=item),
                dict(type="response.completed", response=dict(id="resp_1", status="completed", output=[item])),
            ]
            data = "".join("event: " + e["type"] + "\ndata: " + json.dumps(e) + "\n\n" for e in events)
        elif provider == "gemini" and "streamGenerateContent" in self.path:
            part = {"functionCall": {"name": "run_shell_command", "args": {"command": command}}} if self.server.ask else {"text": "done"}
            message = {"candidates": [{"content": {"role": "model", "parts": [part]}, "finishReason": "STOP", "index": 0}],
                       "usageMetadata": {"promptTokenCount": 50, "candidatesTokenCount": 10, "totalTokenCount": 60}}
            data = "data: " + json.dumps(message) + "\n\n"
        else:
            self.send_error(404)
            return
        self.server.ask = False
        self.send_response(200)
        self.send_header("Content-type", "text/event-stream")
        self.send_header("Content-length", str(len(data.encode())))
        self.end_headers()
        self.wfile.write(data.encode())


def run(home, server):
    work = home / "ReviewDemo"
    node = shutil.which("node")
    env = dict(HOME=str(home), TOOLULA_TEST_HOME=str(home), NO_PROXY="127.0.0.1,localhost",
               PATH=f"{Path(exe).parent}:{Path(node).parent if node else '/usr/bin'}:/usr/bin:/bin:/usr/sbin:/sbin",
               HTTPS_PROXY="http://127.0.0.1:1", HTTP_PROXY="http://127.0.0.1:1")
    subprocess.run(["git", "init", "-q", work], env=env, check=True)
    base = f"http://127.0.0.1:{server.server_port}"
    if provider == "gemini":
        env.update(GEMINI_CLI_HOME=str(home), GEMINI_MODEL="gemini-2.5-flash", GEMINI_API_KEY="test",
                   GOOGLE_GEMINI_BASE_URL=base, CI="true")
        (home / ".gemini").mkdir()
        (home / ".gemini/settings.json").write_text(json.dumps({
            "security": {"auth": {"selectedType": "gemini-api-key"}},
            "privacy": {"usageStatisticsEnabled": False}, "general": {"enableAutoUpdate": False}}))
    else:
        env.update(CODEX_HOME=str(home / "codex"))
        (home / "codex").mkdir()
        (home / "codex/config.toml").write_text(f'''model_provider = "fixture"
model = "gpt-5"
approval_policy = "on-request"
sandbox_mode = "read-only"
check_for_update_on_startup = false
[model_providers.fixture]
name = "Local fixture"
base_url = "{base}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
[analytics]
enabled = false
''')

    def call(*cmd):
        data = subprocess.check_output([cli, *cmd, "--json"], env=env, cwd=work, text=True, timeout=15)
        return json.loads(data)["result"]

    def snapshot(name):
        out = Path("build/runtime-check").resolve() / (name + ".png")
        out.parent.mkdir(parents=True, exist_ok=True)
        out.unlink(missing_ok=True)
        subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", out, "--open-requests",
                        "-AppleLanguages", "(zh-Hans)"], env=env, check=True, timeout=35)
        assert out.stat().st_size > 1024

    if args.app:
        app = home / "Orkyn.app"
        subprocess.run(["ditto", args.app, app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.rpc." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True)

    def status():
        return call("runtime", "agent-status", "--session", sid)

    def wait(check):
        for _ in range(160):
            if check():
                return
            if not status()["busy"] and not check():
                raise AssertionError(status())
            time.sleep(0.1)
        raise AssertionError(status())

    call("project", "add", "--path", str(work), "--kind", "folder")
    marker = work / "approval-test.txt"
    submit = ["runtime", "agent-submit", "--provider", provider, "--worktree", "path:" + str(work)]
    for action in ("reject", "approve", "cancel"):
        server.ask = True
        sid = call(*submit, "--prompt", "test")["sessionId"]
        try:
            wait(lambda: call("runtime", "agent-requests"))
            item, = call("runtime", "agent-requests")
            assert item["sessionId"] == sid and marker.name in item["detail"] and not marker.exists(), item
            assert call("runtime", "agent-status")[0]["state"] == "awaitingApproval"
            if args.app and action == "approve":
                snapshot(provider + "-pending")
                snapshot(provider + "-restored")
                assert call("runtime", "agent-requests") == [item]
            if action == "cancel":
                call("runtime", "agent-cancel", "--session", sid)
            else:
                call("runtime", "agent-" + action, "--request", item["id"])
            wait(lambda: not status()["busy"])
            assert not call("runtime", "agent-requests")
            assert marker.exists() == (action == "approve"), status()
            if action == "cancel":
                assert status()["entries"][-1]["kind"] == "interrupted"
            if action == "approve":
                assert marker.read_text() == "approved"
                marker.unlink()
                before = status()
                assert before["entries"][-1]["text"] == "done", before
                assert call(*submit, "--session", sid, "--prompt", "continue")["sessionId"] == sid
                wait(lambda: not status()["busy"])
                after = status()
                assert before["remoteID"] == after["remoteID"], after
                assert [e["kind"] for e in after["entries"][len(before["entries"]):]] == ["user", "assistant"], after
                assert after["entries"][-1]["text"] == "done"
                print("PASS", provider, "native resume without transcript replay")
            print("PASS", provider, action)
        finally:
            call("runtime", "agent-cancel", "--session", sid)


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="pelorus-rpc-") as tmp:
        run(Path(tmp), server)
    server.shutdown()
