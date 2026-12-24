#!/usr/bin/env python3
"""Exercise all GitHub tabs with a local-only, read-only gh fixture."""
from pathlib import Path
import argparse
import json
import os
import sqlite3
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/github-check").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="orkyn-github-") as temp:
    root = Path(temp)
    app = root / "Orkyn.app"
    repo = root / "PhotoShelf"
    (repo / "Sources").mkdir(parents=True)
    env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", TOOLULA_TEST_HOME=temp)
    for k in ("GITHUB_TOKEN", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"):
        env.pop(k, None)

    def git(*args):
        return subprocess.check_output(["git", "-c", "user.name=Demo", "-c", "user.email=demo@example.invalid",
                                        *args], cwd=repo, env=env, text=True).strip()

    git("init", "-b", "feature/photo-index")
    source = repo / "Sources/PhotoIndex.swift"
    source.write_text("struct PhotoIndex {\n    var identifiers: Set<String> = []\n}\n")
    git("add", ".")
    git("commit", "-m", "Index photos")
    git("remote", "add", "origin", "git@github.com:PhotoShelf/desktop.git")
    sha = git("rev-parse", "HEAD")
    time = "2026-12-19T13:00:00Z"
    branch = dict(ref="feature/photo-index", sha=sha)
    pulls = [dict(id=n, number=n, title=title, user=dict(login=author), updated_at=time, state="open", draft=n == 40,
                  head=branch, base=dict(ref="main", sha="d"*40),
                  body="导入照片时按内容去重，保留原始相册关系。重复导入同一个目录时只更新发生变化的照片。")
             for n, title, author in [(42, "为照片图库增加增量索引", "lin"), (41, "修复大图预览时的内存峰值", "noa"),
                                      (40, "调整相册侧栏的键盘导航", "mira")]]
    issue = dict(id=204, number=37, title="重复导入同一张照片时出现两个缩略图", user=dict(login="mira"), state="open",
                 updated_at=time, body="复现步骤\n\n1. 导入包含 120 张照片的目录。\n2. 再次导入同一目录。\n3. 按拍摄日期排序，查看重复的缩略图。\n\n预期只保留一份原图。")
    checks = [dict(id=n, name=title, status="completed", conclusion="failure" if n == 1 else "success",
                   steps=[dict(name="PhotoIndexTests.testDuplicateImport", conclusion="failure")] if n == 1 else [])
              for n, title in enumerate(["Build · macOS", "Unit tests · Swift", "Lint"])]
    runs = [dict(id=600+n, run_number=n, name="macOS", display_title=title, head_branch=branch["ref"], head_sha=sha,
                 status="completed", conclusion="failure" if n == 153 else "success", updated_at=time)
            for n, title in [(153, "照片索引 · 回归测试"), (152, "更新预览缓存"), (151, "批量导入性能基准")]]
    fixtures = {
        "pulls": pulls, "pulls/42": pulls[0], "issues/42/comments": [],
        "pulls/42/reviews": [dict(id=7, state="CHANGES_REQUESTED", user=dict(login="mira"), submitted_at=time,
                                  body="请覆盖连续导入两次的情况，确认照片总数保持不变。")],
        "pulls/42/comments": [dict(id=8, user=dict(login="noa"), created_at=time, path="Sources/PhotoIndex.swift",
                                   line=2, side="RIGHT", commit_id=sha, body="这里能否复用现有的内容哈希？"),
                              dict(id=9, in_reply_to_id=8, user=dict(login="lin"), created_at=time, path="Sources/PhotoIndex.swift",
                                   line=2, side="RIGHT", commit_id=sha, body="可以，下一次提交会改。"),
                              dict(id=10, user=dict(login="mira"), created_at=time, path="Sources/PhotoIndex.swift",
                                   line=1, side="RIGHT", commit_id=sha, body="建议加一句说明。")],
        "pulls/42/files": [dict(filename="Sources/PhotoIndex.swift", additions=38, deletions=11, status="modified",
                               patch="@@ -1 +1,2 @@\n struct PhotoIndex {\n+    var identifiers: Set<String> = []")],
        f"commits/{sha}/check-runs": dict(check_runs=checks),
        "graphql": dict(data=dict(repository=dict(pullRequest=dict(reviewThreads=dict(nodes=[
            dict(id="T1", isResolved=False, isOutdated=True, comments=dict(nodes=[dict(databaseId=8)])),
            dict(id="T2", isResolved=True, isOutdated=False, comments=dict(nodes=[dict(databaseId=10)]))]))))),
        "search/issues": dict(items=[issue]), "issues/37": issue, "issues/37/comments": [],
        "actions/runs": dict(workflow_runs=runs), "actions/runs/753": runs[0], "actions/runs/753/jobs": dict(jobs=checks)
    }
    fake = root / "fixture-gh"
    fake.write_text("""#!/bin/sh
set -eu
[ "$1" = api ] && [ "$3" = github.com ] || exit 23
if [ "$5" != GET ]; then [ "$8" = graphql ] && ! grep -q mutation || exit 23; fi
printf '%s\\n' "$8" >> "$TOOLULA_TEST_HOME/calls"
case "${8%%\\?*}" in
""" + "".join(f'  {"" if k == "graphql" or k.startswith("search/") else "repos/PhotoShelf/desktop/"}{k}) cat "$TOOLULA_TEST_HOME/{i}" ;;\n'
              for i, k in enumerate(fixtures)) + "  *) exit 44 ;;\nesac\n")
    fake.chmod(0o700)
    for i, value in enumerate(fixtures.values()):
        (root / str(i)).write_text(json.dumps(value))
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.github-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name, section, expected in [("light", "PR", "check-runs"), ("dark", "PR", "check-runs"),
                                    ("issues", "Issues", "37/comments"), ("ci", "CI", "753/jobs")]:
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        (root / "calls").write_text("")
        subprocess.run([binary, "--snapshot", target, "--github-test", "-AppleLanguages", "(zh-Hans)",
                        "-appearance", "dark" if name in ("dark", "ci") else "light"],
                       env=dict(env, ORKYN_TEST_SECTION=section), check=True, timeout=45)
        calls = (root / "calls").read_text()
        assert expected in calls, calls
        assert target.stat().st_size > 1024 and git("rev-parse", "HEAD") == sha and not git("status", "--porcelain")
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_turns").fetchone()[0] == 0
            assert db.execute("SELECT COUNT(*) FROM agent_sessions").fetchone()[0] == 0
            leaf = json.loads(db.execute("SELECT layout_json FROM workspace_layouts").fetchone()[0])["leaf"]
            assert any("github" in tab["kind"] for tab in leaf["tabs"])
        print("PASS", name, target)
