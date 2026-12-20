#!/usr/bin/env python3
"""Check that global task search and Needs You leave approval and credit waits intact."""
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
out = Path("build/task-check").resolve()
out.mkdir(parents=True, exist_ok=True)
for name in ("search", "waiting", "jump"):
    with tempfile.TemporaryDirectory(prefix="orkyn-nav-") as temp:
        root = Path(temp)
        app = root / "Orkyn.app"
        (root / "PhotoShelf").mkdir()
        subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.nav-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        binary = app / "Contents/MacOS/Orkyn"
        if args.bin:
            subprocess.run(["ditto", args.bin, binary], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--task-search-test",
                        *(["--open-requests"] if name == "waiting" else []),
                        *(["--keys", "text:Codex|return"] if name == "jump" else []),
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "light" if name == "search" else "dark"],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=45)
        assert target.stat().st_size > 1024
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_sessions").fetchone()[0] == 3
            assert db.execute("SELECT COUNT(*) FROM agent_reviews WHERE decision IS NULL").fetchone()[0] == 1
            assert db.execute("SELECT waiting_credit,owner_pid FROM agent_turns").fetchall() == [(1, None)]
            if name == "jump":
                expected = db.execute("SELECT id FROM agent_sessions WHERE provider='codex'").fetchone()[0]
                leaf = json.loads(db.execute("SELECT layout_json FROM workspace_layouts").fetchone()[0])["leaf"]
                tab = next(item for item in leaf["tabs"] if item["id"] == leaf["activeTabId"])
                assert tab["kind"]["agent"]["sessionId"] == expected
        print("PASS", name, target)
