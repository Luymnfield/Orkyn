#!/usr/bin/env python3
"""Exercise the actual helper and, optionally, restart a private copy of the self-test app."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path(".build/debug/toolula"))
parser.add_argument("--app", type=Path, help="Self-test Orkyn.app to restart")
parser.add_argument("--output", type=Path, default=Path("build/runtime-check"))
args = parser.parse_args()


def until(check):
    for _ in range(120):
        value = check()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError("Timed out waiting for " + check.__name__)


def run(home):
    binary = home / "bin"
    folder = home / "RuntimeDemo"
    binary.mkdir()
    folder.mkdir()
    mock = binary / "codex"
    remote = str(uuid.uuid4())
    mock.write_text('''#!/bin/sh
set -eu
if [ "$1" != "app-server" ]; then
    echo started >> bot-launches
    for i in $(seq 1 300); do
        if test -f end-bot; then break; fi
        sleep 0.1
    done
    test -f end-bot
    echo 'Bot completed'
    exit 0
fi
read -r init
echo '{"id":1,"result":{}}'
read -r initialized
read -r start
echo '{"id":2,"result":{"thread":{"id":"REMOTE_ID"}}}'
read -r prompt
echo "$prompt" >> prompts
echo started >> launches
echo '{"id":3,"result":{"turn":{"id":"turn-1"}}}'
echo '{"method":"item/completed","params":{"threadId":"REMOTE_ID","turnId":"turn-1","item":{"id":"msg","type":"agentMessage","text":"已检查图片索引结构，正在验证迁移。"}}}'
for i in $(seq 1 300); do
    if test -f advance; then break; fi
    sleep 0.1
done
test -f advance
echo '{"method":"item/completed","params":{"threadId":"REMOTE_ID","turnId":"turn-1","item":{"id":"msg","type":"agentMessage","text":"迁移检查完成，正在执行回归测试。"}}}'
for i in $(seq 1 300); do
    if test -f finish; then break; fi
    sleep 0.1
done
test -f finish
echo '{"method":"item/completed","params":{"threadId":"REMOTE_ID","turnId":"turn-1","item":{"id":"msg","type":"agentMessage","text":"回归测试完成。"}}}'
echo '{"method":"turn/completed","params":{"threadId":"REMOTE_ID","turn":{"id":"turn-1","status":"completed"}}}'
'''.replace("REMOTE_ID", remote))
    mock.chmod(0o700)
    env = dict(os.environ, TOOLULA_TEST_HOME=str(home), PATH=str(binary) + ":/usr/bin:/bin:/usr/sbin:/sbin")
    cli = args.cli.resolve()
    if args.app:
        app = home / "Orkyn.app"
        subprocess.run(["ditto", args.app, app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.runtimecheck." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
        cli = app / "Contents/MacOS/toolula"

    def call(*cmd, prompt=None):
        data = subprocess.check_output([cli, *cmd, "--json"], env=env, input=prompt, text=True, timeout=15)
        return json.loads(data)["result"]

    def snapshot(name, *extra):
        args.output.mkdir(parents=True, exist_ok=True)
        output = args.output.resolve() / (name + ".png")
        output.unlink(missing_ok=True)
        subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", output,
                        *extra, "-AppleLanguages", "(zh-Hans)", "-appearance", "light"],
                       env=env, timeout=40, check=True)
        assert output.stat().st_size > 1024

    def submit(checkout=folder):
        return call("runtime", "agent-submit", "--provider", "codex", "--worktree", "path:" + str(checkout),
                    prompt="Check the migration")["sessionId"]

    if args.app:
        snapshot("1-running", "--agent-runtime-test")
        jobs = call("runtime", "agent-status")
        assert len(jobs) == 1, jobs
        sid = jobs[0]["id"]
    else:
        call("project", "add", "--path", str(folder), "--kind", "folder")
        sid = submit()

    def status():
        return call("runtime", "agent-status", "--session", sid)

    until(lambda: len(status()["entries"]) >= 2)
    assert status()["busy"]
    progress = call("runtime", "agent-progress", "--session", sid)
    assert len(progress) == 1 and progress[0]["state"] == "running" and "图片索引" in progress[0]["lastResponse"], progress
    # No submitting process is alive during this checkpoint.
    (folder / "advance").touch()
    until(lambda: len(status()["entries"]) == 3)
    assert status()["busy"]
    if args.app:
        snapshot("2-reconnected", "--section", "workspace")
    (folder / "finish").touch()
    until(lambda: not status()["busy"])
    completed = status()
    final_progress = call("runtime", "agent-progress", "--session", sid)
    assert len(final_progress) == 1 and final_progress[0]["id"] == progress[0]["id"]
    assert final_progress[0]["state"] == "returned" and final_progress[0]["lastResponse"] == "回归测试完成。"
    assert completed["remoteID"].lower() == remote
    assert [entry["kind"] for entry in completed["entries"]] == ["user", "assistant", "assistant", "assistant"]
    assert (folder / "launches").read_text().splitlines() == ["started"]
    if args.app:
        snapshot("3-complete", "--section", "workspace")
    print("PASS  detached execution, live checkpoint, restore, one CLI launch")
    (folder / "advance").unlink()
    (folder / "finish").unlink()
    sid = submit()
    until(lambda: len(status()["entries"]) == 2)
    queued = submit()
    jobs = call("runtime", "agent-status")
    assert [job["state"] for job in jobs] == ["running", "queued"], jobs
    for target in (queued, sid):
        call("runtime", "agent-cancel", "--session", target)
    until(lambda: not call("runtime", "agent-status"))
    for target in (queued, sid):
        final = call("runtime", "agent-status", "--session", target)
        assert not final["busy"] and final["entries"][-1]["kind"] == "interrupted"
    assert len((folder / "launches").read_text().splitlines()) == 2
    print("PASS  serialized checkout, queued cancellation, running cancellation")

    memory = ("project", "memory", "--worktree", "path:" + str(folder))
    assert call(*memory)["revision"] == 0
    assert call(*memory, "--save", "--revision", "0", prompt="project-specific-answer")["revision"] == 1
    assert call(*memory)["text"] == "project-specific-answer"
    stale = subprocess.run([cli, *memory, "--save", "--revision", "0", "--json"], env=env, input="stale",
                           capture_output=True, text=True, timeout=15)
    assert stale.returncode != 0 and not json.loads(stale.stdout)["ok"]
    # Saturate the actual scheduler in this disposable home before submitting one more turn.
    database, = home.glob("*/Data/toolula-core.sqlite")
    with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
        capacity, = db.execute("SELECT capacity FROM agent_limits WHERE id=1").fetchone()
    db.close()
    assert 2 <= capacity <= 12, capacity
    checkouts = [home / f"Checkout{i}" for i in range(capacity + 1)]
    sessions = []
    for path in checkouts:
        path.mkdir()
        call("project", "add", "--path", str(path), "--kind", "folder")
        sessions.append(submit(path))
        if len(sessions) <= capacity:
            until(lambda: (path / "launches").exists())
    states = {job["id"]: job["state"] for job in call("runtime", "agent-status")}
    assert [states[key] for key in sessions] == ["running"] * capacity + ["queued"], states
    assert not (checkouts[-1] / "launches").exists()
    (checkouts[0] / "advance").touch()
    (checkouts[0] / "finish").touch()
    until(lambda: (checkouts[-1] / "launches").exists())
    for path in checkouts[1:]:
        (path / "advance").touch()
        (path / "finish").touch()
    until(lambda: not call("runtime", "agent-status"))
    for path, key in zip(checkouts, sessions):
        assert (path / "launches").read_text().splitlines() == ["started"]
        assert "project-specific-answer" not in (path / "prompts").read_text()
        assert call("runtime", "agent-status", "--session", key)["entries"][-1]["kind"] == "assistant"
    print(f"PASS  {capacity} worktrees in parallel, automatic pickup of the waiting turn")
    # Verify both directions with the GUI and scheduling daemon absent.
    call("bots", "create", "--name", "Reviewer", "--runner", "codex", "--project", "RuntimeDemo",
         "--workspace-mode", "main", "--prompt", "test")
    sid = submit()
    until(lambda: len(status()["entries"]) >= 2)
    bot = call("runtime", "submit", "--bot", "Reviewer")["runId"]
    time.sleep(0.5)
    assert call("runtime", "status", "--run", bot)["status"] == "queued"
    assert not (folder / "bot-launches").exists()
    (folder / "advance").touch()
    (folder / "finish").touch()
    until(lambda: (folder / "bot-launches").exists())
    assert not status()["busy"]
    sid = submit()
    time.sleep(0.5)
    assert call("runtime", "agent-status")[0]["state"] == "queued"
    assert len(status()["entries"]) == 1
    (folder / "end-bot").touch()
    until(lambda: not status()["busy"])
    assert call("runtime", "status", "--run", bot)["status"] == "completed"
    assert status()["entries"][-1]["kind"] == "assistant"
    assert (folder / "bot-launches").read_text().splitlines() == ["started"]
    assert "project-specific-answer" in (folder / "prompts").read_text().splitlines()[-1]
    # Several agents publish against the same base. Exactly one revision may win.
    def publish(text):
        result = subprocess.run([cli, *memory, "--save", "--revision", "1", "--json"], env=env,
                                input=text, capture_output=True, text=True, timeout=15)
        assert json.loads(result.stdout)["ok"] == (result.returncode == 0)
        return text if result.returncode == 0 else None

    with ThreadPoolExecutor(max_workers=6) as pool:
        winner, = [value for value in pool.map(publish, [f"writer-{i}" for i in range(6)]) if value]
    published = call(*memory)
    assert published["revision"] == 2 and published["text"] == winner
    assert call(*memory, "--clear", "--revision", "2")["text"] == ""
    assert publish("stale-after-clear") is None
    with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
        rows = db.execute("SELECT revision,body FROM project_memory WHERE project_id=?", (published["projectId"],)).fetchall()
        assert rows == [(3, "")], rows
    print("PASS  six project memory writers, one winner, clear removes old versions")
    print("PASS  automatic progress across processes, project memory, stale write and isolation")
    print("PASS  native turn -> Bot -> native turn in one checkout with no GUI")
    if args.app:
        snapshot("4-requests", "--needs-you-test")

    # The login watcher can launch an authorized schedule, while a preflight
    # request remains pending and holds no checkout or worker slot.
    (folder / "end-bot").unlink()
    call("bots", "create", "--name", "Scheduled", "--runner", "codex", "--project", "RuntimeDemo",
         "--workspace-mode", "main", "--prompt", "test", "--schedule", "cron", "--cron", "* * * * *", "--auto-approve")
    sid = call("runtime", "agent-submit", "--provider", "codex", "--worktree", "path:" + str(folder),
               "--require-approval", prompt="wait for approval")["sessionId"]
    watcher = subprocess.Popen([cli, "runtime", "watch"], env=env, stdin=subprocess.DEVNULL)
    try:
        until(lambda: len((folder / "bot-launches").read_text().splitlines()) == 2)
        assert call("runtime", "agent-status")[0]["state"] == "awaitingApproval"
        assert len(status()["entries"]) == 1
        scheduled, = [job for job in call("runtime", "status") if job["triggerReason"] == "cron"]
    finally:
        watcher.terminate()
        watcher.wait(timeout=5)
        (folder / "end-bot").touch()
        call("runtime", "agent-cancel", "--session", sid)
    until(lambda: call("runtime", "status", "--run", scheduled["id"])["status"] == "completed")
    print("PASS  independent scheduler, pending preflight, worker survives watcher shutdown")


with tempfile.TemporaryDirectory(prefix="pelorus-runtime-") as tmp:
    run(Path(tmp).resolve())
