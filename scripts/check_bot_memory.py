#!/usr/bin/env python3
"""Round-trip both documents with separate CLI processes, then inspect an isolated app."""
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
out = Path("build/bot-memory-check").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="orkyn-memory-") as temp:
    root = Path(temp)
    project = root / "PhotoShelf"
    project.mkdir()
    fake = root / "bin/codex"
    fake.parent.mkdir()
    fake.write_text("""#!/bin/sh
set -eu
test "$1" = exec
printf '%s' "$2" > received.txt
echo 'Finished local import review'
""")
    fake.chmod(0o700)
    env = dict(os.environ, TOOLULA_TEST_HOME=temp, PATH=str(fake.parent) + ":/usr/bin:/bin:/usr/sbin:/sbin")
    cli = args.cli.resolve()

    def call(*words, stdin=None):
        data = subprocess.check_output([cli, *words, "--json"], env=env, input=stdin, text=True, timeout=15)
        return json.loads(data)["result"]

    proj = call("project", "add", "--path", str(project), "--kind", "folder")
    bot = call("bots", "create", "--name", "PhotoShelf Scout", "--runner", "codex",
               "--project", "id:" + proj["id"], "--prompt", "检查图库导入流程", "--workspace-mode", "main")
    command = ["bots", "memory", "--bot", bot["id"]]
    docs = {
        "SOUL.md": "负责图库质量巡检。先核对测试结果，再给出修改建议。\n",
        "MEMORY.md": "# PhotoShelf · 图库约定\n\n## 导入\n- 以内容哈希去重，保留原始文件。\n- 移动文件后保留收藏、评分和相册关系。\n\n## 发布前检查\n- 使用测试图库，连续导入同一目录两次。\n- 记录第二次扫描的耗时和照片总数。\n"
    }
    folder = Path(call(*command)["directory"])
    assert folder.is_relative_to(root / "Toolula/Data/Bots")
    for filename, body in docs.items():
        assert (folder / filename).read_bytes() == b""
        assert call(*command, "--file", filename, "--write", stdin=body)["saved"] == filename
        assert call(*command, "--file", filename)["text"] == body
    print("PASS  CLI document creation, write and restart")
    app = root / "Orkyn.app"
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.botmemory-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name in ("light", "dark"):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--bot-memory-test",
                        "-AppleLanguages", "(zh-Hans)", "-appearance", name], env=env, check=True, timeout=45)
        assert target.stat().st_size > 1024
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM bot_runs").fetchone()[0] == 0
        assert all((folder / f).read_text() == body for f, body in docs.items())
        print("PASS", name, target)
    # The app has quit. The actual detached helper should use the current documents on each new run.
    def run_bot():
        rid = call("runtime", "submit", "--bot", bot["id"], "--prompt", "offline review")["runId"]
        for _ in range(100):
            row = call("runtime", "status", "--run", rid)
            if row["status"] not in ("queued", "running"):
                assert row["status"] == "completed", row
                return (project / "received.txt").read_text()
            time.sleep(0.1)
        raise AssertionError("Worker timeout")

    first = run_bot()
    assert all(value.strip() in first for value in docs.values())
    (folder / "MEMORY.md").write_text("New project convention")
    second = run_bot()
    assert "New project convention" in second and "Finished local import review" in second
    assert "以内容哈希去重" not in second
    print("PASS  detached jobs load edited Markdown and the previous journal without the app")
