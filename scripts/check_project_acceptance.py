#!/usr/bin/env python3
"""Exercise a functional PhotoShelf project through Orkyn and installed Claude Code.
The local model supplies deterministic edits. Real tools perform every read and write.
No credentials, remote Git operations or paid inference are used.
"""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import uuid
from http.server import ThreadingHTTPServer
from check_claude_trace import Model
from check_gallery_export import check_export

source = Path(__file__).parent / "fixtures/photoshelf"
out = Path("build/project-acceptance").resolve()
files = {1: "gallery.py", 2: "catalog.py", 3: "test_gallery.py"}
tasks = [
    dict(id=1, role="图库", task="实现 gallery.py，生成可搜索的 HTML 图库。", acceptance="文件名正确转义，图片懒加载。", dependsOn=[]),
    dict(id=2, role="索引", task="实现 catalog.py，使用 SQLite 索引图片。", acceptance="内容去重，支持按名称查询。", dependsOn=[]),
    dict(id=3, role="验收", task="增加 test_gallery.py，运行端到端和事务回滚测试。", acceptance="图片导入、去重、查询、回滚全部通过。", dependsOn=[1, 2]),
]


class ProjectModel(Model):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['content-length'])))
        if self.path.startswith('/v1/messages') and 'count_tokens' not in self.path:
            return self.agent(body)
        if self.path != '/v1/chat/completions':
            return self.send_error(404)
        system, user = [m["content"] for m in body["messages"]]
        if "dependsOn" in system:
            assert "图片管理系统" in user
            response = dict(title="PhotoShelf", tasks=tasks, suggestedTokens=20000)
        else:
            assert "Independently review" in system
            evidence = json.loads(user)
            diff, log = evidence["diff"], evidence["output"]
            changed = re.findall(r"^diff --git a/(.+?) b/", diff, re.M)
            assert len(changed) == 1 and changed[0] in files.values(), changed
            name = changed[0]
            required = {
                "gallery.py": ["escape(name)", 'loading="lazy"', "oninput"],
                "catalog.py": ["INSERT OR IGNORE", "PRIMARY KEY", "with db:", "db.close()"],
                "test_gallery.py": ["test_rollback", "test_gallery", "assertEqual"],
            }
            passed = all(value in diff for value in required[name]) and 'OK' in log and 'FAILED' not in log
            if name == "test_gallery.py":
                passed &= "Ran 4 tests" in log and "skipped" not in log
            self.server.reviewed.append([name, passed])
            response = dict(approved=passed, summary=name + " · " + ", ".join(required[name]) + (" OK" if passed else " failed"))
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        event = dict(choices=[dict(delta=dict(content=json.dumps(response, ensure_ascii=False)))])
        self.wfile.write(('data: ' + json.dumps(event) + '\n\ndata: [DONE]\n\n').encode())

    def agent(self, body):
        messages = body["messages"]
        text = json.dumps(messages, ensure_ascii=False)
        task = re.search(r"Assigned task #(\d+)", text)
        if not task or "Write" not in [t["name"] for t in body.get("tools", [])]:
            return self.respond(body, None, {})
        index = int(task[1])
        home = self.server.home
        with sqlite3.connect("file:" + str(home / "Toolula/Data/toolula-core.sqlite") + "?mode=ro", uri=True) as db:
            rows = db.execute("SELECT f.id,w.path FROM fleet_workers f JOIN worktrees w ON f.worktree_id=w.id").fetchall()
        folder, = [Path(path).resolve() for key, path in rows if key.endswith("_" + str(index))]
        assert folder.is_relative_to(home)
        path = folder / files[index]
        if index == 3:
            assert (folder / "gallery.py").exists() and (folder / "catalog.py").exists()
        repair = "approved integration test failed" in text
        if repair:
            assert index == 1 and "escape filename" in text
        # The CLI resumes the first session, whose earlier tool results must not count as repair actions.
        start = max(i for i, msg in enumerate(messages) if
                    ("approved integration test failed" if repair else "Assigned task #") in str(msg["content"]))
        results = [b for m in messages[start:] if isinstance(m["content"], list)
                   for b in m["content"] if b.get("type") == "tool_result"]
        assert not any(b.get("is_error") for b in results), str(results)[-400:]
        if not results:
            if not repair and index in (1, 2):
                self.server.barrier.wait(timeout=25)
            return self.respond(body, "Read", dict(file_path=str(path if repair else folder / "test_contract.py")))
        if len(results) == 1:
            content = (source / files[index]).read_text()
            if index == 1 and not repair:
                content = content.replace("escape(name)", "name")
            if repair:
                self.server.repairs += 1
            return self.respond(body, "Write", dict(file_path=str(path), content=content))
        assert path.is_file()
        return self.respond(body, None, {}, reply=files[index] + " ready for integration checks")


def prepare(home, server, source, out, *, live=False, repair=False):
    out.mkdir(parents=True, exist_ok=True)
    app = home / "Orkyn.app"
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", "com.toolula.project." + uuid.uuid4().hex,
                    app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    repo = home / "PhotoShelf"
    repo.mkdir()
    shutil.copy(source / "test_contract.py", repo)
    (repo / ".gitignore").write_text("__pycache__/\n*.sqlite\ngallery.html\n")
    (repo / "README.md").write_text("# PhotoShelf\n\nRun `python3 gallery.py PATH [--search TEXT]` and open gallery.html.\n")
    if live:
        shutil.copy(source / "README.md", repo)
        if repair:
            shutil.copy(source / "test_compat.py", repo)

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=repo, text=True).strip()
    git("init", "-b", "main")
    git("config", "user.name", "Acceptance")
    git("config", "user.email", "acceptance@example.org")
    git("add", ".")
    git("commit", "-m", "Define PhotoShelf contracts")
    data = home / "Toolula/Data"
    data.mkdir(parents=True)
    url = f"http://127.0.0.1:{server.server_port}"
    (data / "providers.json").write_text(json.dumps([dict(id=str(uuid.uuid4()), name="Local test", baseURL=url + "/v1",
        needsKey=False, models=["planner"], enabledModels=["planner"], kind="openai")]))
    binary = home / "bin"
    binary.mkdir()
    claude = shutil.which("claude")
    assert claude, "Claude Code required"
    wrapper = binary / "claude"
    wrapper.write_text("#!/bin/sh\nexec " + shlex.join(["env", "-i", f"HOME={home}", "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        f"CLAUDE_CONFIG_DIR={home}/.claude", "ANTHROPIC_API_KEY=local-only", "ANTHROPIC_BASE_URL=" + url,
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1", "DISABLE_AUTOUPDATER=1", "NO_PROXY=127.0.0.1",
        claude, "--setting-sources", "project", "--strict-mcp-config", "--tools", "Read,Write", "--allowedTools",
        "Read,Write", "--max-turns", "6"]) + ' "$@"\n')
    wrapper.chmod(0o700)
    env = dict(os.environ, TOOLULA_TEST_HOME=str(home), PATH=str(binary) + ":/usr/bin:/bin:/usr/sbin:/sbin")
    tools = app / "Contents/MacOS"

    def snapshot(name, *args):
        subprocess.run([tools / "Orkyn", "--snapshot", out / (name + ".png"), "--fleet-plan-test",
                        "--project-acceptance", "--verify-plan", *(["--live-model-test"] if live else []), *args, "-AppleLanguages", "(zh-Hans)"],
                       env=env, check=True, timeout=320 if live else 70)

    def fleet(*args):
        return json.loads(subprocess.check_output([tools / "toolula", "fleet", *args, "--json"],
                                                  env=env, timeout=25))["result"]

    return repo, git, snapshot, fleet


def run(home, server):
    repo, git, snapshot, fleet = prepare(home, server, source, out)
    snapshot("plan", "--generate-plan")
    plan = fleet("plan", "--worktree", "path:" + str(repo))
    assert plan["proposal"]["tasks"] == tasks and not fleet("workers")
    print("PASS  plan and approval boundary")
    snapshot("parallel", "--launch-plan")
    for number in (1, 2, 3):
        for attempt in range(5):
            report = fleet("report", "--run", plan["id"])
            (out / "latest.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
            task = report["tasks"][number - 1]
            checks = task.get("checks", [])
            if checks and checks[0]["state"] == "passed":
                break
            if task.get("worker", {}).get("status") == "failed":
                raise RuntimeError(task["worker"])
            snapshot(f"review-{number}-{attempt}")
        else:
            raise RuntimeError(str(task)[-1100:])
        assert checks[0]["testExit"] == 0 and checks[0]["review"]
        if number <= 2:
            assert len(fleet("workers")) == 2
        fleet("adopt", "--worker", task["worker"]["id"])
        print("PASS  checked and merged", files[number])
    report = fleet("report", "--run", plan["id"])
    assert report["completed"] and len({w["worktreeId"] for w in fleet("workers")}) == 3
    gallery = report["tasks"][0]
    assert server.repairs == 1 and len(gallery["progress"]) == 2
    assert {row["session"] for row in gallery["progress"]} == {gallery["worker"]["conversationId"]}
    assert all(row["provider"] == "claude" for task in report["tasks"] for row in task["progress"])
    assert git("branch", "--show-current") == "main"
    assert git("rev-list", "--count", "--first-parent", "--merges", "HEAD") == "3"
    assert any(c.get("testExit") == 1 and "escape filename" in c["log"] for c in report["tasks"][0]["checks"])
    assert all(t["mergedCommit"] for t in report["tasks"])
    assert set(name for name, ok in server.reviewed if ok) == set(files.values())
    assert git("status", "--porcelain") == ""
    subprocess.run(["python3", "-m", "unittest", "discover", "-v"], cwd=repo, check=True)
    (out / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
    (out / "history.txt").write_text(git("log", "--oneline", "--graph", "--all") + "\n")
    subprocess.run(["git", "archive", "--format=zip", "--prefix=PhotoShelf/", "-o", out / "PhotoShelf.zip", "HEAD"],
                   cwd=repo, check=True)
    # Re-run in the exported tree so no untracked source or worker cache can mask a missing file.
    shutil.unpack_archive(out / "PhotoShelf.zip", home / "export")
    subprocess.run(["python3", "-m", "unittest", "discover", "-v"], cwd=home / "export/PhotoShelf", check=True)
    print("PASS  exported project is self-contained")
    check_export(out)
    print("PASS  installed Claude Code, concurrent worktrees, failed contract, same-session repair, review gates, dependent tests, clean main")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="orkyn-project-") as temp, ThreadingHTTPServer(("127.0.0.1", 0), ProjectModel) as server:
        server.home = Path(temp).resolve()
        server.barrier = threading.Barrier(2)
        server.repairs = 0
        server.reviewed = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(server.home, server)
        finally:
            server.shutdown()
