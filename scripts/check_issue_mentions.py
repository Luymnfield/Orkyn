#!/usr/bin/env python3
"""Type # on the page for a new conversation. The issues come from a read-only, local gh fixture."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import uuid

source = Path(sys.argv[1] if len(sys.argv) > 1 else "build/selftest/Orkyn.app").resolve()
out = Path("build/issue-mention-check").resolve()
out.mkdir(parents=True, exist_ok=True)
time = "2026-12-19T13:00:00Z"
issues = [dict(id=200 + n, number=n, title=title, state="open", updated_at=time) for n, title in
          [(37, "Importing a photo twice shows two thumbnails"), (35, "Remember the album order after a restart"),
           (31, "Read the rotation of HEIC files"), (12_1, "Export stops at the first damaged file")]]
hidden = dict(id=1, number=36, title="An open pull request", state="open", updated_at=time, pull_request={})
branch = dict(ref="main", sha="d" * 40)
pull = dict(id=2, number=12, title="Decode thumbnails off the main thread", state="closed", merged=True, updated_at=time,
            head=branch, base=branch)
gh = """#!/bin/sh
[ "$1" = api ] && [ "$3" = github.com ] && [ "$5" = GET ] || exit 23
case "$8" in
  "repos/PhotoShelf/desktop/issues?"*) cat "$(dirname "$0")/issues.json" ;;
  repos/PhotoShelf/desktop/issues/12) cat "$(dirname "$0")/pull.json" ;;
  repos/PhotoShelf/desktop/pulls/12) cat "$(dirname "$0")/pull.json" ;;
  *) echo "HTTP 404" >&2; exit 1 ;;
esac
"""


def check(case):
    name, appearance, language = case
    with tempfile.TemporaryDirectory(prefix="orkyn-issues-") as temp:
        root = Path(temp)
        (root / "Plain").mkdir()
        (root / "PhotoShelf").mkdir()
        for args in (["init", "-q", "-b", "main"], ["remote", "add", "origin", "git@github.com:PhotoShelf/desktop.git"],
                     ["-c", "user.name=Demo", "-c", "user.email=demo@example.invalid", "commit", "-q", "--allow-empty", "-m", "Start"]):
            subprocess.run(["git", *args], cwd=root / "PhotoShelf", check=True, env=dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null"))
        (root / "issues.json").write_text(json.dumps([hidden, *issues]))
        (root / "pull.json").write_text(json.dumps(dict(pull, pull_request={})))
        (root / "fixture-gh").write_text(gh)
        (root / "fixture-gh").chmod(0o755)
        app = root / "Orkyn.app"
        subprocess.run(["ditto", source, app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.issue-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True, capture_output=True)
        report = out / f"{name}.issues.txt"
        report.unlink(missing_ok=True)
        subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", out / f"{name}.png", "--issue-mention-test",
                        "-AppleLanguages", f"({language})", "-appearance", appearance],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=90, capture_output=True)
        return name, report.read_text()


failed = False
with ThreadPoolExecutor(2) as pool:
    for name, report in pool.map(check, [("light", "light", "zh-Hans"), ("german", "dark", "de")]):
        print(name, report, sep="\n")
        failed |= "FAILED" in report or "without GitHub" not in report
sys.exit(failed)
