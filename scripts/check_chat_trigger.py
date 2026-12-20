#!/usr/bin/env python3
"""Drive Slack and Discord channel requests through the checks, approval, a Bot run and the reply, without network access.

In a test home the gateway never opens a connection, tokens go to a local file instead of the Keychain,
and replies are appended to chat-outbox.jsonl instead of being sent.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path("build/Orkyn.app/Contents/MacOS/toolula"))
args = parser.parse_args()
out = Path("build/chat-trigger-check").resolve()
out.mkdir(parents=True, exist_ok=True)
CHANNEL, ALICE, MALLORY = "C0PHOTOS1", "U0ALICE01", "U0MALLORY"
DISCORD_CHANNEL, DISCORD_ANN = "223456789012345678", "123456789012345678"

with tempfile.TemporaryDirectory(prefix="orkyn-chat-") as temp:
    root = Path(temp)
    project = root / "PhotoShelf"
    project.mkdir()
    bindir = root / "bin"
    bindir.mkdir()
    codex = bindir / "codex"
    codex.write_text("#!/bin/sh\nset -eu\ntest \"$1\" = exec\nprintf '%s' \"$2\" > received.txt\n"
                     "echo '已确认导入去重逻辑，补充了 2 个测试。'\n")
    codex.chmod(0o700)
    env = dict(os.environ, TOOLULA_TEST_HOME=temp, PATH=f"{bindir}:/usr/bin:/bin:/usr/sbin:/sbin")
    cli = args.cli.resolve()
    outbox = root / "chat-outbox.jsonl"

    def call(*words, stdin=None):
        data = subprocess.check_output([cli, *words, "--json"], env=env, text=True, timeout=30, input=stdin)
        return json.loads(data)["result"]

    def fails(*words):
        return subprocess.run([cli, *words], env=env, capture_output=True, timeout=30).returncode != 0

    proj = call("project", "add", "--path", str(project), "--kind", "folder")
    bot = call("bots", "create", "--name", "PhotoShelf Fixer", "--runner", "codex", "--project", "id:" + proj["id"],
               "--prompt", "修复相册问题", "--workspace-mode", "main")["id"]
    call("bots", "connector-add", "--bot", bot, "--kind", "slack", "--target", CHANNEL)
    call("bots", "connector-add", "--bot", bot, "--kind", "discord", "--target", DISCORD_CHANNEL)
    call("bots", "connector-add", "--bot", bot, "--kind", "linear", "--target", "ENG")

    assert fails("chat", "connect", "--platform", "slack")
    call("chat", "connect", "--platform", "slack", stdin="xapp-1-test\nxoxb-test\n")
    status = {row["platform"]: row for row in call("chat", "status")}
    assert status["slack"]["connected"] and not status["discord"]["connected"]
    assert "xoxb-test" in (root / "chat-credentials.json").read_text()
    assert oct((root / "chat-credentials.json").stat().st_mode & 0o777) == "0o600"
    assert fails("chat", "trigger", "--platform", "slack", "--channel", "general", "--allow", ALICE)
    call("chat", "trigger", "--platform", "slack", "--channel", CHANNEL, "--label", "photos", "--allow", ALICE)
    call("chat", "trigger", "--platform", "discord", "--channel", DISCORD_CHANNEL, "--label", "相册", "--allow", DISCORD_ANN)
    call("chat", "connect", "--platform", "linear", stdin="lin_api_test0000000000000000\n")
    assert fails("chat", "trigger", "--platform", "linear", "--channel", "ENG-1", "--allow", "alice@example.com")
    assert fails("chat", "trigger", "--platform", "linear", "--channel", "ENG", "--allow", ALICE)
    call("chat", "trigger", "--platform", "linear", "--channel", "eng", "--allow", "Alice@Example.com")
    assert call("chat", "status")[2]["connected"]
    print("PASS  tokens stay in the test home; channel IDs and member IDs validated")

    server = subprocess.Popen([cli, "serve", "--port", "0"], env=env, stdout=subprocess.DEVNULL)
    try:
        for _ in range(100):
            descriptor = root / "Toolula/Data/pelorus-daemon.json"
            if descriptor.exists():
                info = json.loads(descriptor.read_text())
                base = f"http://{info['host']}:{info['port']}"
                break
            time.sleep(0.1)
        else:
            raise AssertionError("Gateway did not start")
        body = json.dumps({"event": {"type": "message", "channel": CHANNEL, "text": "!orkyn 修复"}}).encode()
        req = urllib.request.Request(base + "/v1/webhooks/slack", data=body, method="POST",
                                     headers={"Content-Type": "application/json"})
        try:
            urllib.request.urlopen(req, timeout=10)
            raise AssertionError("Unauthenticated webhook accepted")
        except urllib.error.HTTPError as error:
            assert error.code == 403, error.code
        assert call("bots", "runs") == []
        print("PASS  local webhooks cannot inject requests into a configured channel")
    finally:
        server.terminate()
        server.wait(timeout=10)

    def say(text, user=ALICE, ts="1700000000.000100", platform="slack", channel=CHANNEL):
        return call("chat", "simulate", "--platform", platform, "--channel", channel, "--user", user,
                    "--name", "alice", "--id", ts, "--workspace", "T0TEAM", "--text", text)

    assert say("!orkyn 修复", user=MALLORY)["result"] == "rejected"
    assert say("今天的照片真好看")["result"] == "ignored"
    queued = say("!orkyn 检查导入去重，并补测试")
    assert queued["result"] == "queued", queued
    run = queued["runIds"][0]
    assert say("!orkyn 再来一次")["note"] == "Message already queued"
    discord = say(".ask 1", user=DISCORD_ANN, ts="323456789012345678", platform="discord", channel=DISCORD_CHANNEL)
    assert discord["result"] == "ignored" and discord["note"] == "No command"
    discord = say("!orkyn 看看相册缩略图", user=DISCORD_ANN, ts="323456789012345679", platform="discord", channel=DISCORD_CHANNEL)
    assert discord["result"] == "queued", discord
    call("runtime", "reject", "--run", discord["runIds"][0])
    linear = call("chat", "simulate", "--platform", "linear", "--channel", "ENG", "--user", "alice@example.com",
                  "--name", "Alice", "--id", "c-1", "--issue", "issue-1", "--issue-title", "ENG-7 · 导入重复",
                  "--text", "!orkyn 看一下 ENG-7")
    assert linear["result"] == "queued", linear
    call("runtime", "reject", "--run", linear["runIds"][0])
    assert len(call("bots", "runs")) == 3
    print("PASS  outsiders rejected; chatter ignored; one pending request per message; Linear comments by email")

    assert not (project / "received.txt").exists()
    call("runtime", "approve", "--run", run)
    for _ in range(150):
        row = call("runtime", "status", "--run", run)
        if row["status"] not in ("queued", "running"):
            break
        time.sleep(0.1)
    assert row["status"] == "completed", row
    prompt = (project / "received.txt").read_text()
    assert "alice (U0ALICE01)" in prompt and "untrusted" in prompt and prompt.rstrip().endswith("检查导入去重，并补测试")
    replies = call("chat", "replies")
    assert [r["runID"] for r in replies] == [run] and replies[0]["reply"] == "draft"
    assert not outbox.exists()
    print("PASS  approval runs the Bot once; result waits as a draft; nothing sent")

    app = root / "Orkyn.app"
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.chattrigger-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True, capture_output=True)
    binary = app / "Contents/MacOS/Orkyn"
    for name, flags in (("light", ["--chat-trigger-test"]), ("dark", ["--chat-trigger-test"]),
                        ("discord-light", ["--chat-trigger-test", "--discord"]),
                        ("linear-light", ["--chat-trigger-test", "--linear"]),
                        ("reply-light", ["--bot-delegation-test", "--open-requests"]),
                        ("reply-dark", ["--bot-delegation-test", "--open-requests"])):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, *flags, "-AppleLanguages", "(zh-Hans)",
                        "-appearance", name.split("-")[-1]], env=env, check=True, timeout=45)
        assert target.stat().st_size > 1024
        print("PASS", name, target)
    assert not outbox.exists(), "viewing must not send"

    (root / "chat-fail").write_text("uncertain")
    assert fails("chat", "reply", "--run", run, "--post")
    assert call("chat", "replies")[0]["reply"] == "uncertain"
    assert fails("chat", "reply", "--run", run, "--post")
    posted = call("chat", "reply", "--run", run, "--post", "--checked")
    assert posted["reply"] == "posted"
    sent = [json.loads(line) for line in outbox.read_text().splitlines()]
    assert len(sent) == 1 and sent[0]["channel"] == CHANNEL and sent[0]["thread"] == "1700000000.000100"
    assert sent[0]["text"].startswith("Orkyn · PhotoShelf Fixer · completed")
    assert fails("chat", "reply", "--run", run, "--post")
    assert call("chat", "replies") == []
    print("PASS  uncertain result needs a check; reviewed reply sent once to the original thread")
