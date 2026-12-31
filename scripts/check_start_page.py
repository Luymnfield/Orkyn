#!/usr/bin/env python3
"""Open the page for a new conversation in light, dark and German, and check what happens to the message."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import uuid

source = Path(sys.argv[1] if len(sys.argv) > 1 else "build/selftest/Orkyn.app").resolve()
out = Path("build/start-page-check").resolve()
out.mkdir(parents=True, exist_ok=True)


def check(case):
    name, appearance, language = case
    with tempfile.TemporaryDirectory(prefix="orkyn-start-") as temp:
        app = Path(temp) / "Orkyn.app"
        subprocess.run(["ditto", source, app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                        "com.toolula.start-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", app], check=True, capture_output=True)
        target, report = out / f"{name}.png", out / f"{name}.start.txt"
        report.unlink(missing_ok=True)
        subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", target, "--start-test",
                        "-AppleLanguages", f"({language})", "-appearance", appearance],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=90, capture_output=True)
        return name, report.read_text()


failed = False
with ThreadPoolExecutor(3) as pool:
    for name, report in pool.map(check, [("light", "light", "zh-Hans"), ("dark", "dark", "zh-Hans"), ("german", "light", "de")]):
        print(name, report, sep="\n")
        failed |= "FAILED" in report or "history now" not in report
sys.exit(failed)
