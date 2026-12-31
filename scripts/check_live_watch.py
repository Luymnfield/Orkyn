#!/usr/bin/env python3
"""Read a live failed PR twice across daemon restart. No checkout, approval or GitHub writes."""
import argparse
import json
import os
from pathlib import Path
import re
import sqlite3
import shutil
import sys
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument("repo", help="owner/repository")
parser.add_argument("number", type=int, help="an open PR whose CI is failing")
parser.add_argument("--bin", type=Path, default=Path(".build/debug/toolula"))
args = parser.parse_args()
if not re.fullmatch(r"[\w.-]+/[\w.-]+", args.repo) or args.number < 1:
    parser.error("Expected owner/repository and a positive PR number")
cli = args.bin.resolve()


def poll(db, env):
    last = db.execute("SELECT updated_at FROM github_watches").fetchone()[0]
    with subprocess.Popen([cli, "serve", "--execute-schedules", "--port", "0"], env=env) as daemon:
        try:
            for _ in range(120):
                if daemon.poll() is not None:
                    raise RuntimeError("Daemon exited before polling")
                time.sleep(0.5)
                ts, error, snapshot = db.execute(
                    "SELECT updated_at,last_error,snapshot_json FROM github_watches").fetchone()
                if ts > last:
                    if error:
                        raise RuntimeError(error)
                    break
            else:
                raise TimeoutError("No watch update")
            rows = db.execute("SELECT id,head_sha,status,child_worktree_id,session_id,failed_checks FROM github_repairs").fetchall()
            assert len(rows) == 1, "Use an open PR with failing CI"
            key, sha, status, tree, session, checks = rows[0]
            assert sha == json.loads(snapshot)["headRefOid"]
            assert (status, tree, session) == ("pending", None, None)
            assert db.execute("SELECT count(*) FROM agent_turns").fetchone()[0] == 0
            print(f"PASS {sha[:10]} pending, {len(json.loads(checks))} failed checks, no execution")
            return key, sha
        finally:
            daemon.terminate()
            try:
                daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon.kill()


with tempfile.TemporaryDirectory(prefix="orkyn-live-watch-") as home:
    env = dict(os.environ, TOOLULA_TEST_HOME=home, GH_PROMPT_DISABLED="1")
    subprocess.run([cli, "project", "list", "--json"], env=env, check=True, stdout=subprocess.DEVNULL)
    # Test homes only dispatch through fixture-gh. Restrict its transport to reads.
    gh = shutil.which("gh")
    if gh is None:
        parser.error("GitHub CLI is required")
    gateway = Path(home) / "fixture-gh"
    gateway.write_text(f"""#!{sys.executable}
import json, os, re, subprocess, sys
args = sys.argv[1:]
if args[:4] != ["api", "--hostname", "github.com", "--method"]:
    sys.exit(1)
data = None
if args[4] == "POST" and args[7:] == ["graphql", "--input", "-"]:
    data = sys.stdin.buffer.read()
    query = json.loads(data)["query"]
    if re.search("mutation", query, re.I):
        sys.exit(1)
elif args[4] != "GET" or len(args) != 8:
    sys.exit(1)
sys.exit(subprocess.run([{gh!r}, *args], input=data).returncode)
""")
    gateway.chmod(0o700)
    path, = Path(home).glob("*/Data/toolula-core.sqlite")
    with sqlite3.connect(path) as db:
        db.execute("INSERT INTO github_watches (id,repo,number,auto_fix,updated_at) VALUES (?,?,?,1,0)",
                   (f"{args.repo.lower()}#{args.number}", args.repo, args.number))
        db.commit()
        first = poll(db, env)
        assert poll(db, env) == first, "Repair changed or duplicated on restart"
        print("PASS restart retained one proposal")
