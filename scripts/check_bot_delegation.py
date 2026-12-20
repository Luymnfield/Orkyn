#!/usr/bin/env python3
"""Exercise delegation with local processes and no provider or network."""
import argparse
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path("build/Orkyn.app/Contents/MacOS/toolula"))
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/bot-delegation-check").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="orkyn-delegation-") as temp:
    root = Path(temp)
    project = root / "PhotoShelf"
    project.mkdir()
    fake = root / "bin/codex"
    fake.parent.mkdir()
    env = dict(os.environ, TOOLULA_TEST_HOME=temp, PATH=str(fake.parent) + ":/usr/bin:/bin:/usr/sbin:/sbin")
    cli = args.cli.resolve()

    def call(*words, stdin=None):
        data = subprocess.check_output([cli, *words, "--json"], env=env, input=stdin, text=True, timeout=15)
        return json.loads(data)["result"]

    proj = call("project", "add", "--path", str(project), "--kind", "folder")
    def create(name, prompt):
        return call("bots", "create", "--name", name, "--runner", "codex",
                    "--project", "id:" + proj["id"], "--prompt", prompt, "--workspace-mode", "main")["id"]

    lead = create("PhotoShelf", "主管专用指令")
    audit = create("Import QA", "检查导入")
    ux = create("Gallery UI", "检查布局")
    team = ["bots", "team", "--bot", lead]
    call(*team, "--allow", audit)
    assert set(call(*team, "--allow", ux)) == {audit, ux}
    fake.write_text(f"""#!/bin/sh
set -eu
test "$1" = exec
case "$2" in
    "Bot: PhotoShelf "*)
        case "$2" in *{audit}*{ux}*|*{ux}*{audit}*) ;; *) exit 2 ;; esac
        echo '已拆分为导入检查和界面审查两项任务。'
        echo 'ORKYN_DELEGATE {{"bot":"{ux}","task":"检查相册网格在窄窗口下的间距和空状态提示。"}}'
        echo 'ORKYN_DELEGATE {{"bot":"{audit}","task":"连续导入同一相册两次，确认照片不会重复。"}}'
        ;;
    "Bot: Import QA "*)
        printf '%s' "$2" > received.txt
        echo '两次导入均为 36 张，未发现重复照片。'
        ;;
    *) exit 3 ;;
esac
""")
    fake.chmod(0o700)

    def wait(rid):
        for _ in range(100):
            row = call("runtime", "status", "--run", rid)
            if row["status"] not in ("queued", "running"):
                assert row["status"] == "completed", row
                return
            time.sleep(0.1)
        raise AssertionError("Worker timeout")

    parent = call("runtime", "submit", "--bot", lead)["runId"]
    wait(parent)
    report = ["bots", "report", "--run", parent]
    rows = call(*report)["assignments"]
    assert len(rows) == 2 and all(r["awaitingApproval"] for r in rows)
    ids = {r["run"]["botId"]: r["run"]["id"] for r in rows}
    assert not (project / "received.txt").exists()
    call("runtime", "approve", "--run", ids[audit])
    wait(ids[audit])
    text = (project / "received.txt").read_text()
    assert "检查导入" in text and "连续导入" in text and "主管专用指令" not in text
    assert call(*report)["completed"] == 1 and not call(*report)["readyForReview"]
    print("PASS  supervisor, two proposals, independent approval and private worker context")
    app = root / "Orkyn.app"
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.botdelegation-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name in ("light", "dark"):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--bot-delegation-test",
                        "-AppleLanguages", "(zh-Hans)", "-appearance", name], env=env, check=True, timeout=45)
        assert target.stat().st_size > 1024
        assert call(*report)["completed"] == 1 and not call(*report)["readyForReview"]
        print("PASS", name, target)

    call("runtime", "reject", "--run", ids[ux])
    final = call(*report)
    assert final["readyForReview"] and final["completed"] == 1 and final["total"] == 2
    with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
        assert db.execute("SELECT COUNT(*) FROM bot_runs").fetchone()[0] == 3
        assert db.execute("SELECT COUNT(*) FROM agent_mailbox WHERE run_id=? AND to_name='PhotoShelf'", (parent,)).fetchone()[0] == 2
    print("PASS  restart, rejection, terminal results returned to supervisor exactly once")
