#!/usr/bin/env python3
"""Drive signed GitHub comments through the gateway, approval, a Bot run and the reply, without network access."""
import argparse
import hashlib
import hmac
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--cli", type=Path, default=Path("build/Orkyn.app/Contents/MacOS/toolula"))
args = parser.parse_args()
out = Path("build/github-trigger-check").resolve()
out.mkdir(parents=True, exist_ok=True)
REPO = "octo/photoshelf"

with tempfile.TemporaryDirectory(prefix="orkyn-github-") as temp:
    root = Path(temp)
    project = root / "PhotoShelf"
    project.mkdir()
    bindir = root / "bin"
    bindir.mkdir()
    codex = bindir / "codex"
    codex.write_text("#!/bin/sh\nset -eu\ntest \"$1\" = exec\nprintf '%s' \"$2\" > received.txt\n"
                     "echo '已确认导入去重逻辑，补充了 2 个测试。'\n")
    # The only gh any process may use in a test home. Records the request instead of contacting GitHub.
    gh = root / "fixture-gh"
    gh.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> {root}/gh-args\ncat > {root}/gh-body.json\n"
                  "echo '{\"html_url\":\"https://github.com/octo/photoshelf/issues/7#issuecomment-1\"}'\n")
    for tool in (codex, gh):
        tool.chmod(0o700)
    env = dict(os.environ, TOOLULA_TEST_HOME=temp, PATH=f"{bindir}:/usr/bin:/bin:/usr/sbin:/sbin")
    cli = args.cli.resolve()

    def call(*words):
        data = subprocess.check_output([cli, *words, "--json"], env=env, text=True, timeout=30)
        return json.loads(data)["result"]

    proj = call("project", "add", "--path", str(project), "--kind", "folder")
    bot = call("bots", "create", "--name", "PhotoShelf Fixer", "--runner", "codex", "--project", "id:" + proj["id"],
               "--prompt", "修复相册问题", "--workspace-mode", "main")["id"]
    call("bots", "connector-add", "--bot", bot, "--kind", "github", "--target", REPO)
    secret = call("github", "trigger", "--repo", REPO, "--allow", "alice")["secret"]
    assert len(secret) == 64
    assert "secret" not in json.dumps(call("github", "triggers"))

    server = subprocess.Popen([cli, "serve", "--port", "0"], env=env, stdout=subprocess.DEVNULL)
    try:
        for _ in range(100):
            descriptor = root / "Toolula/Data/pelorus-daemon.json"
            if descriptor.exists():
                info = json.loads(descriptor.read_text())
                base = f"http://{info['host']}:{info['port']}"
                break
            time.sleep(0.1)
        else:
            raise AssertionError("Gateway did not start")

        def post(text, login="alice", comment=1, delivery=None, key=secret, sign=True):
            body = json.dumps({
                "action": "created", "repository": {"full_name": REPO}, "sender": {"login": login},
                "issue": {"number": 7, "title": "导入后出现重复照片"},
                "comment": {"id": comment, "body": text, "html_url": f"https://github.com/{REPO}/issues/7#issuecomment-{comment}"},
            }).encode()
            headers = {"Content-Type": "application/json", "X-GitHub-Event": "issue_comment",
                       "X-GitHub-Delivery": delivery or str(uuid.uuid4())}
            if sign:
                headers["X-Hub-Signature-256"] = "sha256=" + hmac.new(key.encode(), body, hashlib.sha256).hexdigest()
            req = urllib.request.Request(base + "/v1/webhooks/github", data=body, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=10) as response:
                    return response.status, json.loads(response.read())
            except urllib.error.HTTPError as error:
                return error.code, None

        assert post("/orkyn 修复", sign=False)[0] == 401
        assert post("/orkyn 修复", key="forged")[0] == 401
        assert post("/orkyn 修复", login="mallory")[0] == 403
        assert call("bots", "runs") == []
        status, body = post("/orkyn 检查导入去重，并补测试", delivery="d-1")
        assert status == 200, status
        run = body["result"]["triggeredRunIds"][0]
        assert post("/orkyn 检查导入去重，并补测试", delivery="d-1")[1]["result"]["note"] == "Duplicate delivery"
        assert len(call("bots", "runs")) == 1
        print("PASS  unsigned, forged and unlisted comments rejected; replay ignored; one pending request")
    finally:
        server.terminate()
        server.wait(timeout=10)

    assert not (project / "received.txt").exists()
    call("runtime", "approve", "--run", run)
    for _ in range(150):
        row = call("runtime", "status", "--run", run)
        if row["status"] not in ("queued", "running"):
            break
        time.sleep(0.1)
    assert row["status"] == "completed", row
    prompt = (project / "received.txt").read_text()
    assert "@alice" in prompt and "untrusted" in prompt and prompt.rstrip().endswith("检查导入去重，并补测试")
    replies = call("github", "replies")
    assert [r["runID"] for r in replies] == [run] and replies[0]["reply"] == "draft"
    assert not (root / "gh-args").exists()
    print("PASS  approval runs the Bot once; result waits as a draft; nothing published")

    app = root / "Orkyn.app"
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.githubtrigger-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True, capture_output=True)
    binary = app / "Contents/MacOS/Orkyn"
    for name, flags in (("light", ["--github-trigger-test"]), ("dark", ["--github-trigger-test"]),
                        ("reply-light", ["--bot-delegation-test", "--open-requests"]),
                        ("reply-dark", ["--bot-delegation-test", "--open-requests"])):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, *flags, "-AppleLanguages", "(zh-Hans)",
                        "-appearance", name.split("-")[-1]], env=env, check=True, timeout=45)
        assert target.stat().st_size > 1024
        print("PASS", name, target)
    assert not (root / "gh-args").exists(), "viewing must not publish"

    posted = call("github", "reply", "--run", run, "--post")
    assert posted["reply"] == "posted" and posted["url"].endswith("issuecomment-1")
    assert "repos/octo/photoshelf/issues/7/comments" in (root / "gh-args").read_text()
    assert json.loads((root / "gh-body.json").read_text())["body"].startswith("**Orkyn · PhotoShelf Fixer** · completed")
    assert subprocess.run([cli, "github", "reply", "--run", run, "--post"], env=env, capture_output=True).returncode != 0
    assert call("github", "replies") == []
    print("PASS  reviewed reply published once to the original thread")
