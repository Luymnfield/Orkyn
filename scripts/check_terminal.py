#!/usr/bin/env python3
"""Render an isolated PTY and Claude account form. No network or Keychain access."""
from pathlib import Path
import argparse
import os
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/terminal-check").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="orkyn-pty-") as temp:
    root = Path(temp)
    app = root / "Orkyn.app"
    (root / "PhotoShelf").mkdir()
    (root / "PhotoShelf/README.md").write_text("# PhotoShelf\n")
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.pty-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name in ("light", "dark", "accounts"):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--terminal-test",
                        *(["--accounts-test"] if name == "accounts" else []),
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "dark" if name == "dark" else "light"],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=45)
        assert target.stat().st_size > 1024
        print("PASS", name, target)
