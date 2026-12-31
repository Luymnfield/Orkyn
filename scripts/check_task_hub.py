#!/usr/bin/env python3
"""Render light/dark snapshots of Task Hub, Timeline, and Memory Candidates, confirming state is untouched."""
from pathlib import Path
import os
import sqlite3
import subprocess
import tempfile
import uuid

out = Path("build/task-hub-check").resolve()
out.mkdir(parents=True, exist_ok=True)
cases = [
    ("task-hub-light", "light", []),
    ("task-hub-dark", "dark", []),
    ("task-hub-timeline-dark", "dark", ["--task-hub-timeline"]),
    ("memory-candidates-light", "light", ["--memory-candidates"]),
]
for name, appearance, extra in cases:
    with tempfile.TemporaryDirectory(prefix="orkyn-hub-") as temp:
        root = Path(temp)
        app = root / "Orkyn.app"
        (root / "PhotoShelf").mkdir()
        subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.hub-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
        target = out / f"{name}.png"
        target.unlink(missing_ok=True)
        subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", target, "--task-hub-test", *extra,
                        "-AppleLanguages", "(zh-Hans)", "-appearance", appearance],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=45)
        assert target.stat().st_size > 1024
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_reviews WHERE decision IS NULL").fetchone()[0] == 1
            assert db.execute("SELECT COUNT(*) FROM agent_turns WHERE waiting_credit=1").fetchone()[0] == 1
            assert db.execute("SELECT COUNT(*) FROM fleet_workers").fetchone()[0] == 2
            assert db.execute("SELECT COUNT(*) FROM fleet_recoveries").fetchone()[0] == 2
            assert db.execute("SELECT COUNT(*) FROM project_memory").fetchone()[0] == 0
        print(f"ok: {target}")
