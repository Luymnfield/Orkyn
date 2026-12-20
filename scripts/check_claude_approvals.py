#!/usr/bin/env python3
"""Exercise the installed Claude Code against an offline model fixture, with no user account."""
import argparse
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path(".build/debug/toolula"))
parser.add_argument("--app", type=Path, help="Optional self-test app to reopen while waiting")
args = parser.parse_args()
cli = args.cli.resolve()
claude = shutil.which("claude")
if not claude:
    raise SystemExit("Install Claude Code to run this optional integration test.")


class Model(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        if "/v1/messages" not in self.path:
            self.send_error(404)
            return
        data = json.loads(self.rfile.read(int(self.headers["content-length"])))
        first = "tool_result" not in json.dumps(data.get("messages", []))
        if first:
            block = dict(type="tool_use", id="toolu_TestRequest", name="Bash",
                         input={"command": "printf test > hello.txt"})
            delta = dict(type="input_json_delta", partial_json=json.dumps(block["input"]))
        else:
            block = dict(type="text", text="done")
            delta = dict(type="text_delta", text="done")
        msg = dict(id="msg_demo", type="message", role="assistant", content=[block], model=data.get("model"),
                   usage={"input_tokens": 10, "output_tokens": 5},
                   stop_reason="tool_use" if first else "end_turn", stop_sequence=None)
        if data.get("stream"):
            events = [
                dict(type="message_start", message={**msg, "content": [], "stop_reason": None}),
                dict(type="content_block_start", index=0, content_block={**block, **({"input": {}} if first else {"text": ""})}),
                dict(type="content_block_delta", index=0, delta=delta),
                dict(type="content_block_stop", index=0),
                dict(type="message_delta", delta={"stop_reason": msg["stop_reason"], "stop_sequence": None}, usage=msg["usage"]),
                dict(type="message_stop"),
            ]
            body = "".join("event: " + e["type"] + "\ndata: " + json.dumps(e) + "\n\n" for e in events).encode()
        else:
            body = json.dumps(msg).encode()
        self.send_response(200)
        self.send_header("Content-type", "text/event-stream" if data.get("stream") else "application/json")
        self.send_header("Content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def run(home, port):
    checkout = home / "PermissionDemo"
    checkout.mkdir()
    env = dict(HOME=str(home), TOOLULA_TEST_HOME=str(home), CLAUDE_CONFIG_DIR=str(home / "claude"),
               PATH=str(Path(claude).parent) + ":/usr/bin:/bin:/usr/sbin:/sbin",
               CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1", ANTHROPIC_API_KEY="test",
               ANTHROPIC_BASE_URL=f"http://127.0.0.1:{port}", NO_PROXY="127.0.0.1",
               HTTPS_PROXY="http://127.0.0.1:1", HTTP_PROXY="http://127.0.0.1:1")

    def call(*cmd):
        output = subprocess.check_output([cli, *cmd, "--json"], cwd=home, env=env, text=True, timeout=15)
        return json.loads(output)["result"]

    def wait(check):
        for _ in range(150):
            if check():
                return
            time.sleep(0.1)
        raise AssertionError(call("runtime", "agent-status", "--session", sid))

    call("project", "add", "--path", str(checkout), "--kind", "folder")
    marker = checkout / "hello.txt"
    for action in ("reject", "approve"):
        sid = call("runtime", "agent-submit", "--provider", "claude", "--worktree", "path:" + str(checkout),
                   "--prompt", "test", "--require-approval")["sessionId"]
        try:
            preflight, = call("runtime", "agent-requests")
            assert preflight["sessionId"] == sid and preflight["tool"] == ""
            call("runtime", "agent-approve", "--request", preflight["id"])
            wait(lambda: call("runtime", "agent-requests"))
            item, = call("runtime", "agent-requests")
            assert item["tool"] == "Bash" and "hello.txt" in item["detail"] and not marker.exists()
            assert call("runtime", "agent-status")[0]["state"] == "awaitingApproval"
            if args.app and action == "reject":
                app = home / "Orkyn.app"
                subprocess.run(["ditto", args.app, app], check=True)
                subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                                "com.toolula.reviewcheck." + sid, app / "Contents/Info.plist"], check=True)
                subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
                for name in ("5-permission", "6-restored"):
                    out = Path("build/runtime-check").resolve() / (name + ".png")
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.unlink(missing_ok=True)
                    subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", out, "--open-requests",
                                    "-AppleLanguages", "(zh-Hans)"], env=env, check=True, timeout=35)
                    assert out.stat().st_size > 1024
                    assert call("runtime", "agent-requests") == [item]
            call("runtime", "agent-" + action, "--request", item["id"])
            wait(lambda: not call("runtime", "agent-status"))
            assert not call("runtime", "agent-requests")
            session = call("runtime", "agent-status", "--session", sid)
            assert session["entries"][-1]["text"] == "done", session
            assert marker.exists() == (action == "approve")
            if marker.exists():
                assert marker.read_text() == "test"
                same = call("runtime", "agent-submit", "--provider", "claude", "--worktree", "path:" + str(checkout),
                            "--session", sid, "--prompt", "continue")
                assert same["sessionId"] == sid
                # A continuation inherits the preflight requirement from the original session.
                followup, = call("runtime", "agent-requests")
                assert not followup["tool"] and followup["detail"] == "continue"
                call("runtime", "agent-approve", "--request", followup["id"])
                wait(lambda: not call("runtime", "agent-status"))
                final = call("runtime", "agent-status", "--session", sid)
                assert final["remoteID"] == session["remoteID"]
                assert [e["kind"] for e in final["entries"][len(session["entries"]):]] == ["user", "assistant"], final
                print("PASS  Claude Code resumed the same session and preserved preflight")
            print("PASS  Claude Code tool permission", action)
        finally:
            call("runtime", "agent-cancel", "--session", sid)


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="pelorus-claude-") as tmp:
        run(Path(tmp), server.server_port)
    server.shutdown()
