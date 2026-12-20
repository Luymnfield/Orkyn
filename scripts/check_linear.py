#!/usr/bin/env python3
"""Exercise Linear with local GraphQL data and a disposable Orkyn home."""
import argparse
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/linear-check").resolve()
out.mkdir(parents=True, exist_ok=True)
issues = []
for number, title, state, owner in [
    (124, "为照片图库增加增量索引", "进行中", "Lin"),
    (123, "键盘切换相册时保留选中项", "待处理", "Lin"),
    (119, "降低大图预览时的内存峰值", "审查中", "Lin"),
    (115, "支持按拍摄日期筛选照片", "已完成", "Lin"),
]:
    issues.append(dict(id=str(uuid.uuid4()), identifier=f"PIC-{number}", title=title,
                       description="重新打开图库时，只更新新增、移动或删除的照片。保留用户整理好的相册关系。\n\n验收标准\n\n• 重复导入同一个目录后，照片总数保持不变。\n• 移动文件后，收藏和评分仍然保留。\n• 在一万张照片的图库上记录二次扫描耗时。",
                       team=dict(name="桌面端"), state=dict(name=state), project=dict(name="PhotoShelf"),
                       assignee=dict(name=owner), url=f"https://linear.app/example/issue/PIC-{number}"))
response = dict(data=dict(viewer=dict(name="Lin", assignedIssues=dict(
    nodes=issues, pageInfo=dict(hasNextPage=False, endCursor=None)))))
with tempfile.TemporaryDirectory(prefix="orkyn-linear-") as temp:
    root = Path(temp)
    app = root / "Orkyn.app"
    (root / "PhotoShelf").mkdir()
    (root / "linear.json").write_text(json.dumps(response))
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.linear-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name in ("light", "draft", "linked"):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--linear-test",
                        *(["--linear-draft"] if name == "draft" else []),
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "light" if name == "light" else "dark"],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=45)
        assert target.stat().st_size > 1024
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_turns").fetchone()[0] == 0
            sessions = db.execute("SELECT s.id,l.issue_id,l.identifier,s.provider,s.transcript FROM agent_sessions s LEFT JOIN linear_sessions l ON l.session_id=s.id").fetchall()
            if name == "light":
                assert sessions == []
            else:
                assert len(sessions) == 1
                sid, issue, ref, provider, transcript = sessions[0]
                assert (issue, ref, provider) == (issues[0]["id"].upper(), "PIC-124", "codex")
                assert not json.loads(transcript)["entries"]
                if name == "draft":
                    first_session = sid
                else:
                    assert first_session == sid
        print("PASS", name, target)
