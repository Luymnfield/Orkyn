#!/usr/bin/env python3
"""Exercise account and plugin integration in a disposable home, without credentials or network."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--app", type=Path, help="Check the CLI, resources and signature inside this local bundle")
args = parser.parse_args()
# Match integration points, not the whale species, source checkout path or historical docs.
retired = (b"stablyai/orca", b"stablyai.orca", b"orca-plugin.json", b"orca/worker",
           b"orca-plugin-tree-v1", b"orca-usage-readings.json", b"orca-stats.json",
           b"application support/orca/", b"lovecast inc.")

def check_files(paths):
    for path in paths:
        if path.is_file():
            data = path.read_bytes().lower()
            for marker in retired:
                if marker in data:
                    raise SystemExit(f"Legacy integration in {path.name}: {marker.decode()}")

for directory in ("Sources", "Resources", "Examples", "Widget"):
    check_files((root / directory).rglob("*"))
check_files([root / name for name in ("NOTICE", "Package.swift", "Package.resolved", "build_app.sh")])
print("PASS  no known legacy integrations in runtime sources or dependency manifests")
cli = root / ".build/debug/toolula"
if args.app:
    contents = args.app.resolve() / "Contents"
    cli = contents / "MacOS/toolula"
    check_files(contents.rglob("*"))
    print("PASS  bundle scan for retired imports, data paths and catalog URLs")
    for resource in ("LICENSE", "NOTICE"):
        assert (contents / "Resources" / resource).read_bytes() == (root / resource).read_bytes()
    subprocess.run(["codesign", "--verify", "--deep", "--strict", args.app], check=True)

with tempfile.TemporaryDirectory() as temp:
    home = Path(temp)
    # This fixture receives no real account data. Never fall through to an installed provider.
    fake = home / "codex"
    fake.write_text("""#!/bin/sh
set -eu
[ "$CODEX_HOME" = "$TOOLULA_TEST_HOME/Toolula/BotProfiles/studio" ]
[ "$1" = login ] || [ "$1" = logout ]
""")
    fake.chmod(0o700)
    env = {"HOME": temp, "TOOLULA_TEST_HOME": temp, "PATH": temp + ":" + os.environ["PATH"]}

    def run(*command, data=None):
        output = subprocess.run([cli, *command], input=data, text=True, cwd=home, env=env,
                                stdout=subprocess.PIPE, check=True, timeout=30)
        return output.stdout.strip()

    def profiles():
        return json.loads(run("account", "list", "--json"))["result"]

    assert profiles() == [{"profile": "default", "active": True}]
    run("account", "login", "studio")
    assert profiles()[0]["active"]
    run("account", "use", "studio")
    assert profiles()[1] == {"profile": "studio", "active": True}
    run("account", "use", "default")
    run("account", "logout", "studio")
    assert len(profiles()) == 1
    print("PASS  local profile selection and sign-out")

    window = {"used_percentage": 91, "resets_at": int(time.time()) + 3600}
    payload = {"rate_limits": {"five_hour": window}, "session_id": "unrelated-private-field"}
    run("account", "claude-status", data=json.dumps(payload))
    data = json.loads(run("plugin", "usage", "--json"))["result"]
    assert data["source"] == "native-scanner"
    assert data["snapshot"]["quotaReadings"][0]["usedPercent"] == 91
    cache = home / "Toolula/Cache/claude-status.json"
    assert "unrelated-private-field" not in cache.read_text()
    print("PASS  status-line input and native usage")

    run("plugin", "install", root / "Examples/Plugins/hello")
    for count in (1, 2):
        result = json.loads(run("plugin", "call", "studio.hello", "hello"))
        assert result == {"message": "Hello, Orkyn", "count": count}
    run("plugin", "disable", "studio.hello")
    run("plugin", "rm", "studio.hello")
    print("PASS  SDK worker activation, settings, persistent storage and removal")
