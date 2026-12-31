#!/usr/bin/env python3
"""End-to-end check for headless `toolula serve --execute-schedules` autonomy loop:
1. Kill Switch via CLI & HTTP GET/POST /v1/autonomy (and cross-origin CSRF rejection).
2. Resuming autonomy wakes post-merge health checks even with NO open PRs and NO issue wake.
3. Daemon reverts a failing post-merge commit in a detached worktree, pushes, opens a revert PR,
   cleans up temporary worktrees, and leaves uncommitted WIP untouched.
Fully isolated under a temp TOOLULA_TEST_HOME with local bare Git remote and fake gh.
"""
from pathlib import Path
import argparse
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


def run_git(cwd: Path, env: dict, *args: str) -> str:
    return subprocess.check_output(
        ["git", "-c", "user.name=Demo", "-c", "user.email=demo@example.invalid",
         "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", *args],
        cwd=cwd, env=env, text=True, stderr=subprocess.PIPE
    ).strip()


def http_json(url: str, method: str = "GET", payload: dict | None = None, origin: str | None = None):
    data = json.dumps(payload).encode() if payload is not None else None
    headers = {}
    if data is not None:
        headers["Content-Type"] = "application/json"
    if origin is not None:
        headers["Origin"] = origin
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode())
    except urllib.error.HTTPError as err:
        return err.code, err.read().decode(errors="replace")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", type=Path, default=Path("build/selftest/Orkyn.app/Contents/MacOS/toolula"))
    args = parser.parse_args()
    cli = args.bin.resolve()
    if not cli.exists():
        print(f"Missing toolula binary: {cli}", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory(prefix="orkyn-daemon-e2e-") as tmp:
        root = Path(tmp).resolve()
        bare = root / "origin.git"
        repo = root / "repo"
        bare.mkdir()
        repo.mkdir()
        env = dict(
            os.environ,
            TOOLULA_TEST_HOME=str(root),
            GIT_CONFIG_GLOBAL="/dev/null",
            GIT_CONFIG_NOSYSTEM="1",
            HOME=str(root),
        )
        for k in ("GITHUB_TOKEN", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"):
            env.pop(k, None)

        run_git(bare, env, "init", "--bare", "-q", "-b", "main")
        run_git(repo, env, "init", "-q", "-b", "main")
        (repo / "guide.md").write_text("hello\n", encoding="utf-8")
        run_git(repo, env, "add", "guide.md")
        run_git(repo, env, "commit", "-q", "-m", "initial")
        run_git(repo, env, "remote", "add", "origin", str(bare))
        run_git(repo, env, "remote", "add", "github", "https://github.com/demo/photos.git")
        run_git(repo, env, "push", "-q", "-u", "origin", "main")

        # Create a broken post-merge commit on main and leave local WIP untouched.
        (repo / "guide.md").write_text("broken\n", encoding="utf-8")
        run_git(repo, env, "add", "guide.md")
        run_git(repo, env, "commit", "-q", "-m", "feat: doc update (#42)")
        run_git(repo, env, "push", "-q", "origin", "main")
        merge_sha = run_git(repo, env, "rev-parse", "HEAD")
        short_sha = merge_sha[:8]
        (repo / "wip.txt").write_text("keep my draft\n", encoding="utf-8")

        calls_log = root / "gh_calls.log"
        opened_pr = root / "opened_pr.json"
        fake_gh = root / "fixture-gh"
        fake_gh.write_text(f"""#!/bin/sh
set -eu
method=""
endpoint=""
body=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--method" ]; then method="$arg"; fi
  if [ "$prev" = "--input" ]; then body="$(cat "$arg")"; fi
  if [ "$prev" = "--hostname" ]; then :; fi
  prev="$arg"
done
for arg in "$@"; do
  case "$arg" in
    repos/*|graphql) endpoint="$arg" ;;
  esac
done
printf '%s %s\\n' "$method" "$endpoint" >> "{calls_log}"
clean_ep="${{endpoint%%\\?*}}"
case "$clean_ep" in
  repos/demo/photos/issues/42)
    printf '%s\\n' '{{"id":9,"number":42,"title":"Update guide","state":"closed","pull_request":{{"url":"https://api.github.com/repos/demo/photos/pulls/42"}},"user":{{"login":"bot"}}}}'
    exit 0 ;;
  repos/demo/photos/pulls/42)
    printf '%s\\n' '{{"id":9,"number":42,"title":"Update guide","state":"closed","merged":true,"merge_commit_sha":"{merge_sha}","base":{{"ref":"main","sha":"{merge_sha}"}},"head":{{"ref":"orkyn/update","sha":"{merge_sha}"}},"updated_at":"2026-12-26T12:00:00Z","user":{{"login":"bot"}}}}'
    exit 0 ;;
  repos/demo/photos/commits/{merge_sha}/check-runs)
    printf '%s\\n' '{{"check_runs":[{{"id":1,"name":"Unit tests","status":"completed","conclusion":"failure"}}]}}'
    exit 0 ;;
  graphql)
    cat > /dev/null
    printf '%s\\n' '{{"data":{{"repository":{{"nameWithOwner":"demo/photos","defaultBranchRef":{{"name":"main"}},"b0":{{"nodes":[]}}}}}}}}'
    exit 0 ;;
  repos/demo/photos/branches/*)
    rev="$(git --git-dir="{bare}" rev-parse "refs/heads/orkyn/revert-pr-42-{short_sha}")"
    printf '%s\\n' "{{\\"commit\\":{{\\"sha\\":\\"$rev\\"}}}}"
    exit 0 ;;
  repos/demo/photos/pulls)
    if [ "$method" = "POST" ]; then
      printf '%s\\n' "$body" > "{opened_pr}"
      rev="$(git --git-dir="{bare}" rev-parse "refs/heads/orkyn/revert-pr-42-{short_sha}")"
      printf '%s\\n' "{{\\"id\\":100,\\"number\\":43,\\"title\\":\\"Revert: PR #42\\",\\"state\\":\\"open\\",\\"draft\\":false,\\"head\\":{{\\"ref\\":\\"orkyn/revert-pr-42-{short_sha}\\",\\"sha\\":\\"$rev\\"}},\\"base\\":{{\\"ref\\":\\"main\\",\\"sha\\":\\"{merge_sha}\\"}},\\"updated_at\\":\\"2026-12-26T12:01:00Z\\"}}"
      exit 0
    fi ;;
esac
echo "Unexpected gh call: $method $endpoint" >&2
exit 44
""", encoding="utf-8")
        fake_gh.chmod(0o700)

        # Register project & worktree via the real CLI so schema migration is exercised directly.
        add_res = subprocess.check_output([str(cli), "project", "add", "--path", str(repo), "--kind", "git", "--json"], env=env, text=True)
        add_json = json.loads(add_res)
        assert add_json["ok"], add_json
        proj_id = add_json["result"]["id"]
        wt_res = subprocess.check_output([str(cli), "worktree", "list", "--project", proj_id, "--json"], env=env, text=True)
        wt_id = json.loads(wt_res)["result"][0]["id"]

        candidates = [root / "Orkyn Beta/Data/toolula-core.sqlite", root / "Toolula/Data/toolula-core.sqlite"]
        db_path = next((p for p in candidates if p.exists()), candidates[1])
        assert db_path.exists(), f"Missing DB in {candidates}"
        pos_id = "pos-e2e-revert"
        now = time.time()
        pos_json = json.dumps({
            "id": pos_id,
            "name": "Doc Maintainer",
            "mission": "Maintain docs safely",
            "metric": "docs",
            "repository": "demo/photos",
            "analytics": "",
            "projectPath": str(repo),
            "worktreeId": wt_id,
            "codeTree": wt_id,
            "minute": 9 * 60,
            "weekdays": [2, 3, 4, 5, 6],
            "web": False,
            "publishing": False,
            "media": False,
            "coding": True,
            "tests": "",
            "testing": False,
            "asksFirst": False,
            "supporting": False,
            "codeAutonomyRaw": "autoMergeLowRisk",
            "riskPolicyData": {
                "allowedPaths": ["guide.md"],
                "maxChangedFiles": 4,
                "maxChangedLines": 100,
                "maxAutoMergesPerDay": 2,
                "autoRevert": True,
            },
            "wakePolicyData": {
                "enabled": False,
                "onCIFailure": False,
                "onReviewComment": False,
                "onLabeledIssue": False,
                "cooldownMinutes": 30,
                "maxWakeShiftsPerDay": 4,
            },
            "autonomous": False,
            "postsPerDay": 1,
            "links": "",
            "active": True,
            "shiftUSD": 1.0,
            "monthUSD": 10.0,
            "createdAt": now - 978307200.0,
        })
        with sqlite3.connect(db_path) as con:
            con.execute("INSERT INTO positions(id, data, created_at) VALUES (?, ?, ?)", (pos_id, pos_json, now))
            con.execute(
                "INSERT INTO position_events(position_id, event_key, kind, summary, status, detail, created_at, handled_at) "
                "VALUES (?, ?, 'auto_merge', 'Merged #42', 'merged', 'low risk', ?, ?)",
                (pos_id, f"automerge:42:{merge_sha}", now - 60, now - 60),
            )
            con.commit()

        # Pause BEFORE launching daemon so we prove startup honors Kill Switch immediately.
        pause_out = json.loads(subprocess.check_output([str(cli), "autonomy", "pause", "--json"], env=env, text=True))
        assert pause_out["ok"] and pause_out["result"]["paused"] is True, pause_out

        daemon = subprocess.Popen(
            [str(cli), "serve", "--execute-schedules", "--port", "0"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            # Wait for daemon status file via CLI.
            port = None
            for _ in range(50):
                st = subprocess.run([str(cli), "daemon", "status", "--json"], env=env, capture_output=True, text=True)
                if st.returncode == 0:
                    info = json.loads(st.stdout)
                    if info.get("ok") and info["result"].get("port"):
                        port = info["result"]["port"]
                        break
                time.sleep(0.1)
            assert port is not None, f"Daemon did not report listening port; stderr={daemon.stderr.read() if daemon.poll() is not None else ''}"
            base_url = f"http://127.0.0.1:{port}"

            code, body = http_json(f"{base_url}/v1/autonomy")
            assert code == 200 and body["ok"] is True and body["result"]["paused"] is True and body["result"]["activePositions"] == 1, (code, body)

            # Cross-origin POST must be rejected without unpausing.
            csrf_code, csrf_body = http_json(
                f"{base_url}/v1/autonomy", method="POST", payload={"paused": False}, origin="https://evil.example"
            )
            assert csrf_code in (401, 403), (csrf_code, csrf_body)
            code, body = http_json(f"{base_url}/v1/autonomy")
            assert code == 200 and body["result"]["paused"] is True, (code, body)

            # While paused, wait briefly and confirm zero GitHub calls and zero revert branches.
            time.sleep(3)
            assert not calls_log.exists(), f"Unexpected gh calls while paused: {calls_log.read_text()}"
            assert not opened_pr.exists()

            # Resume via legitimate same-origin loopback POST.
            code, body = http_json(
                f"{base_url}/v1/autonomy", method="POST", payload={"paused": False}, origin=base_url
            )
            assert code == 200 and body["ok"] is True and body["result"]["paused"] is False, (code, body)

            # Wait up to 45s for the next 30s ticker to run post-merge health check and open the revert PR.
            status = None
            deadline = time.time() + 45
            while time.time() < deadline:
                with sqlite3.connect(db_path) as con:
                    row = con.execute(
                        "SELECT status, detail FROM position_events WHERE position_id=? AND event_key=?",
                        (pos_id, f"health:42:{merge_sha}"),
                    ).fetchone()
                if row and row[0] in ("revert_opened", "failed", "healthy", "blocked"):
                    status = row
                    break
                time.sleep(0.5)

            stderr_out = ""
            if status is None or status[0] != "revert_opened":
                daemon.terminate()
                try:
                    _, stderr_out = daemon.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    _, stderr_out = daemon.communicate(timeout=3)
            assert status is not None and status[0] == "revert_opened", (
                f"Expected revert_opened, got {status}; calls={calls_log.read_text() if calls_log.exists() else 'NONE'}; stderr={stderr_out}"
            )
            revert_branch = f"orkyn/revert-pr-42-{short_sha}"
            reverted_content = run_git(bare, env, "show", f"{revert_branch}:guide.md")
            assert reverted_content == "hello", f"Unexpected reverted guide.md: {reverted_content!r}"
            assert opened_pr.exists(), "Expected revert PR payload"
            pr_payload = json.loads(opened_pr.read_text())
            assert pr_payload["head"] == revert_branch and pr_payload["base"] == "main", pr_payload
            # Ensure zero leaked worktrees and untouched WIP.
            worktrees = run_git(repo, env, "worktree", "list").splitlines()
            assert len(worktrees) == 1, f"Leaked worktree: {worktrees}"
            assert (repo / "wip.txt").read_text(encoding="utf-8") == "keep my draft\n"

            print("PASS autonomy daemon E2E:", f"port={port}", f"branch={revert_branch}", f"status={status[0]}")
            return 0
        finally:
            daemon.terminate()
            try:
                daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait(timeout=5)


if __name__ == "__main__":
    raise SystemExit(main())
