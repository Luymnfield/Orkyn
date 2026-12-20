#!/usr/bin/env python3
"""Exercise the browser picker and unsent agent handoff in an isolated WebKit fixture."""
import argparse
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/design-check").resolve()
out.mkdir(parents=True, exist_ok=True)
for name in ("preview", "draft"):
    with tempfile.TemporaryDirectory(prefix="orkyn-design-") as temp:
        root = Path(temp)
        app = root / "Orkyn.app"
        (root / "PhotoShelf").mkdir()
        subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.design-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        binary = app / "Contents/MacOS/Orkyn"
        if args.bin:
            subprocess.run(["ditto", args.bin, binary], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--design-test",
                        *(["--design-draft"] if name == "draft" else []),
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "light" if name == "preview" else "dark"],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=45)
        assert target.stat().st_size > 1024
        draft = (root / "design.txt").read_text()
        assert "button:nth-child" in draft and "border-radius: 10px" in draft, draft
        assert "选择文件夹" not in draft and "example.invalid" not in draft
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_turns").fetchone()[0] == 0
            sessions = db.execute("SELECT provider FROM agent_sessions").fetchall()
            assert sessions == ([("codex",)] if name == "draft" else [])
        print("PASS", name, target)
