#!/usr/bin/env python3
"""Run real local inference through Fleet and the installed Claude Code in a disposable repo."""
import argparse
import ast
import json
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from urllib.request import build_opener, ProxyHandler, Request, HTTPRedirectHandler

from check_claude_trace import Model
from check_project_acceptance import prepare
from check_live_export import check_export

source = Path(__file__).parent / "fixtures/live_photos"
out = Path("build/live-model-acceptance").resolve()
files = {1: "photo_search.py", 2: "photo_groups.py"}


class LocalOnly(HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError("model endpoint must stay on loopback")


def check_code(content):
    """Only permit small pure Python functions before Fleet executes unittest."""
    tree = ast.parse(content)
    if len(content) > 8000 or not tree.body or not all(isinstance(n, ast.FunctionDef) for n in tree.body):
        raise ValueError("expected functions only")
    for node in ast.walk(tree):
        if isinstance(node, (ast.Import, ast.ImportFrom, ast.ClassDef, ast.While, ast.Global, ast.Nonlocal,
                             ast.With, ast.Try, ast.Lambda, ast.Delete, ast.Raise)):
            raise ValueError(type(node).__name__)
        if isinstance(node, ast.FunctionDef):
            defaults = node.args.defaults + node.args.kw_defaults
            if (node.decorator_list or node.returns or any(not isinstance(d, ast.Constant) for d in defaults)
                    or any(isinstance(a, ast.arg) and a.annotation for a in ast.walk(node.args))):
                raise ValueError("unexpected signature")
        if isinstance(node, ast.Attribute) and node.attr not in (
                "endswith", "casefold", "lower", "append", "setdefault", "get", "values", "items", "keys"):
            raise ValueError(node.attr)
        if isinstance(node, ast.Call) and not isinstance(node.func, ast.Attribute):
            if not isinstance(node.func, ast.Name) or node.func.id not in ("len", "list", "dict", "tuple", "enumerate"):
                raise ValueError("unexpected call")


class LiveBridge(Model):
    """Translate a constrained model action into a real CLI tool call. No canned model replies."""
    def infer(self, kind, messages):
        start = time.monotonic()
        data = dict(model=self.server.model, messages=messages, temperature=0, max_tokens=1700)
        request = Request("http://127.0.0.1:1234/v1/chat/completions", json.dumps(data).encode(),
                          {"Content-Type": "application/json"})
        with build_opener(ProxyHandler({}), LocalOnly()).open(request, timeout=100) as response:
            result = json.load(response)
        choice, usage = result["choices"][0], result["usage"]
        assert choice["finish_reason"] == "stop" and usage["completion_tokens"] > 0
        record = dict(kind=kind, model=result["model"], tokens=usage["total_tokens"],
                      seconds=round(time.monotonic() - start, 2))
        self.server.calls.append(record)
        print(record, flush=True)
        return choice["message"]["content"].strip(), usage

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['content-length'])))
        if self.path == "/v1/chat/completions":
            messages = body["messages"]
            kind = "plan" if "dependsOn" in messages[0]["content"] else "review"
            content, usage = self.infer(kind, messages)
            (out / (kind + "-response.txt")).write_text(content)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            event = dict(choices=[dict(delta=dict(content=content), finish_reason="stop")], usage=usage)
            self.wfile.write(('data: ' + json.dumps(event) + '\n\ndata: [DONE]\n\n').encode())
            return
        if not self.path.startswith("/v1/messages") or "count_tokens" in self.path:
            return self.send_error(404)
        messages = body["messages"]
        match = re.search(r"Assigned task #(\d+)", json.dumps(messages))
        if not match or "Write" not in [t["name"] for t in body.get("tools", [])]:
            return self.send_error(404)
        index = int(match[1])
        name = files[index]
        home = self.server.home
        with sqlite3.connect("file:" + str(home / "Toolula/Data/toolula-core.sqlite") + "?mode=ro", uri=True) as db:
            rows = db.execute("SELECT f.id,w.path FROM fleet_workers f JOIN worktrees w ON f.worktree_id=w.id").fetchall()
        folder, = [Path(path).resolve() for key, path in rows if key.endswith("_" + str(index))]
        assert folder.is_relative_to(home)
        instructions = f"""You are the coding worker for assignment #{index} only. The CLI conversation follows as JSON.
Choose your next action. Output only ONE JSON object without markdown.
Read the tests first using {{"action":"Read","file":"test_contract.py"}}.
Then implement ONLY {name} via {{"action":"Write","file":"{name}","content":"complete source with escaped newlines"}}.
Write plain Python function definitions only. No imports, no module docs, no annotations.
Available methods: endswith, casefold, append, setdefault, get, values, items. Builtins: len, list, dict.
After a successful Write tool result finish with {{"action":"Finish","content":"short summary"}}.
If a later integration test failed, read {name} before replacing it to repair the failure.
Use only basenames for file, no directories. The failure message contains the legacy API contract.
Never claim you executed tests. The harness executes them separately."""
        answer, usage = self.infer(f"worker-{index}", [dict(role="system", content=instructions),
            dict(role="user", content=json.dumps(messages, ensure_ascii=False))])
        step = json.loads(re.sub(r"^\x60{3}(?:json)?|\x60{3}$", "", answer))
        action, content = step["action"], step.get("content", "")
        args = {}
        if action != "Finish":
            path = folder / step["file"]
            if action not in ("Read", "Write") or path.name not in (name, "test_contract.py", "test_compat.py"):
                return self.send_error(400, "out of scope")
            if path.is_symlink() or path.resolve().parent != folder or path.parent.resolve() != folder:
                raise ValueError("unexpected path")
            args["file_path"] = str(folder / path.name)
            if action == "Write":
                if path.name != name:
                    raise ValueError("tests are immutable")
                check_code(content)
                args["content"] = content
        print(index, action, flush=True)
        self.respond(body, None if action == "Finish" else action, args, reply=content,
                     input_tokens=usage["prompt_tokens"], output_tokens=usage["completion_tokens"])


def run(server):
    repo, git, snapshot, fleet = prepare(server.home, server, source, out, live=True, repair=server.repair)
    ran = "Ran 5 tests" if server.repair else "Ran 4 tests"
    skipped = "skipped=3" if server.repair else "skipped=2"
    snapshot("plan", "--generate-plan")
    plan = fleet("plan", "--worktree", "path:" + str(repo))
    tasks = plan["proposal"]["tasks"]
    assert len(tasks) == 2 and not fleet("workers") and all(not t["dependsOn"] for t in tasks), tasks
    assert all(files[t["id"]] in json.dumps(t) for t in tasks), tasks
    snapshot("parallel", "--launch-plan")
    report = fleet("report", "--run", plan["id"])
    (out / "latest.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
    assert len({w["worktreeId"] for w in fleet("workers")}) == 2
    for task in report["tasks"]:
        check = task["checks"][0]
        assert check["state"] == "passed" and check["testExit"] == 0 and check["review"], str(check)[-900:]
        assert skipped in check["log"] and ran in check["log"]
    assert sum(c["kind"] == "review" for c in server.calls) >= 2
    fleet("adopt", "--worker", report["tasks"][0]["worker"]["id"])
    # The first merge invalidates the other worker's previous integration evidence.
    snapshot("integrated")
    pending = fleet("report", "--run", plan["id"])["tasks"][1]
    check = pending["checks"][0]
    assert check["state"] == "passed" and check["testExit"] == 0 and check["review"], str(check)[-900:]
    assert ran in check["log"] and "skipped" not in check["log"]
    assert sum(c["kind"] == "review" for c in server.calls) >= 3
    if server.repair:
        assert any(c.get("testExit") == 1 and "Legacy client" in c["log"] for c in pending["checks"])
        assert len(pending["progress"]) == 2
        assert {row["session"] for row in pending["progress"]} == {pending["worker"]["conversationId"]}
    fleet("adopt", "--worker", pending["worker"]["id"])
    report = fleet("report", "--run", plan["id"])
    assert report["completed"] and all(t["mergedCommit"] for t in report["tasks"])
    assert git("rev-list", "--count", "--first-parent", "--merges", "HEAD") == "2"
    assert git("status", "--porcelain") == "" and git("branch", "--show-current") == "main"
    assert set(git("diff", "--name-only", "HEAD~2", "HEAD").splitlines()) == set(files.values())
    subprocess.run(["git", "archive", "--format=zip", "-o", out / "PhotoShelf.zip", "HEAD"], cwd=repo, check=True)
    exported = server.home / "export"
    shutil.unpack_archive(out / "PhotoShelf.zip", exported)
    for folder in (repo, exported):
        log = subprocess.check_output(["/usr/bin/python3", "-m", "unittest", "discover", "-v"],
                                      cwd=folder, stderr=subprocess.STDOUT, text=True, timeout=15)
        assert ran in log and "skipped" not in log and log.strip().endswith("OK"), log
    check_export(out / "PhotoShelf.zip", server.repair)
    (out / "report.json").write_text(json.dumps(dict(fleet=report, inference=server.calls, exportTests=log),
                                                  ensure_ascii=False, indent=2))
    print("PASS  local planning, two independent workers, tests, model reviews, two merges, exported project")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True, help="already loaded LM Studio identifier on loopback port 1234")
    parser.add_argument("--repair", action="store_true", help="add a hidden legacy client integration contract")
    args = parser.parse_args()
    if args.repair:
        out = out.with_name("live-model-repair")
    with tempfile.TemporaryDirectory(prefix="orkyn-live-") as temp, ThreadingHTTPServer(("127.0.0.1", 0), LiveBridge) as server:
        server.home = Path(temp).resolve()
        server.model = args.model
        server.calls = []
        server.repair = args.repair
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(server)
        finally:
            server.shutdown()
