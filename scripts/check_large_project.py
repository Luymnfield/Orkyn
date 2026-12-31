#!/usr/bin/env python3
"""Exercise real local model planning and coding in a disposable copy of the complete Orkyn repository."""

import argparse
import json
import re
import sqlite3
import subprocess
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path

import check_live_model as live
from check_project_acceptance import prepare

out = Path("build/large-project").resolve()
source = Path(__file__).parent / "fixtures/orkyn_report"
files = {
    1: "Sources/ToolulaCore/FleetProgressSummary.swift",
    2: "Sources/ToolulaCore/FleetMarkdown.swift",
    3: "Sources/toolula/main.swift",
}
marker = 'let report = try db.acceptanceReport(runId: args.requireOption("run"))'
live.out = out


class Project(live.LiveBridge):
    def do_POST(self):
        if self.path == "/v1/chat/completions":
            return super().do_POST()
        if not self.path.startswith("/v1/messages") or "count_tokens" in self.path:
            return self.send_error(404)
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        text = json.dumps(body["messages"], ensure_ascii=False)
        task = re.search(r"Assigned task #(\d+)", text)
        if not task:
            return self.send_error(400)
        index = int(task[1])
        home = self.server.home
        with sqlite3.connect(
            "file:" + str(home / "Toolula/Data/toolula-core.sqlite") + "?mode=ro", uri=True
        ) as db:
            rows = db.execute(
                "SELECT f.id,w.path FROM fleet_workers f JOIN worktrees w ON f.worktree_id=w.id"
            ).fetchall()
        (folder,) = [Path(path).resolve() for key, path in rows if key.endswith("_" + str(index))]
        assert folder.is_relative_to(home)
        path = folder / files[index]
        assert path.resolve() == path
        messages = body["messages"]
        start = max(
            i
            for i, msg in enumerate(messages)
            if (
                "approved integration test failed"
                if "approved integration test failed" in text
                else "Assigned task #"
            )
            in str(msg["content"])
        )
        results = [
            b
            for m in messages[start:]
            if isinstance(m["content"], list)
            for b in m["content"]
            if b.get("type") == "tool_result"
        ]
        main = (folder / files[3]).read_text()
        models = (
            (folder / "Sources/ToolulaCore/FleetVerifier.swift")
            .read_text()
            .split("public struct FleetReport:")[-1]
        )
        api = "public struct FleetReport:" + models[:1200]
        api += (
            "\n"
            + (folder / "Sources/ToolulaCore/FleetChecks.swift")
            .read_text()
            .split("public struct FleetCheck:")[1][:830]
        )
        repair = "approved integration test failed" in text
        if not results:
            if index == 3:
                return self.respond(
                    body,
                    "Read",
                    {"file_path": str(path), "offset": main[: main.index(marker)].count("\n") - 2, "limit": 22},
                )
            return self.respond(
                body,
                "Read",
                {
                    "file_path": str(path if repair else folder / "Sources/ToolulaCore/FleetVerifier.swift"),
                    "limit": 50,
                    "offset": 0
                    if repair
                    else max(
                        1, (folder / "Sources/ToolulaCore/FleetVerifier.swift").read_text().count("\n") - 19
                    ),
                },
            )
        if results[-1].get("is_error"):
            return self.send_error(400, "CLI tool failed")
        if len(results) >= 2:
            summary, usage = self.infer(
                f"summary-{index}",
                [
                    {
                        "role": "system",
                        "content": "Summarize this Swift change in one sentence. Do not claim test execution.",
                    },
                    {
                        "role": "user",
                        "content": path.read_text()
                        if index < 3
                        else main[main.index(marker) : main.index(marker) + 550],
                    },
                ],
            )
            return self.respond(
                body,
                None,
                {},
                reply=summary,
                input_tokens=usage["prompt_tokens"],
                output_tokens=usage["completion_tokens"],
            )
        instructions = f"""You implement assignment #{index} only in {files[index]}.
Output ONLY Swift source without explanations. No tests, file access or external calls. You can use Foundation.
The FleetReport types are in the same ToolulaCore module. FleetCheck.testExit is Int32?, and state is an enum.
For Swift tables initialize var lines with BOTH header and separator. Append each row to lines. Return lines joined with newline. Never use array concatenation. Omit unnecessary comments and avoid force unwraps.
There is NO pending enum case in FleetCheck.State. When no check exists use the literal string "pending" after optional chaining to rawValue. A queued check is different from no check.
The type of item.task has id: Int and role: String. Always use item.task.id and item.task.role.
"""
        if index == 3:
            assert all((folder / files[n]).is_file() for n in (1, 2))
            instructions += """Output ONLY a single early-return if block inserted right after the report is loaded.
The single if condition must check BOTH that args.isJSON is false AND that args.options["format"] equals "markdown".
If JSON is requested, do nothing: the existing JSON branch immediately follows your insert. Print report.progressSummary,
a blank line, then report.markdownTable for Markdown only. End that one block with return. No case label or else.
First output token: if. Last output token: }.
"""
            api = marker + "\n" + "\n".join((folder / files[n]).read_text() for n in (1, 2))
        context = str(messages[0]["content"])[:5000] + "\nReal Swift source:\n" + api
        if repair:
            context += "\nPrevious implementation:\n" + (path.read_text() if index < 3 else api)
            context += "\nRepair the following test failure:\n" + str(messages[start]["content"])[-5000:]
        query = [{"role": "system", "content": instructions}, {"role": "user", "content": context}]
        for attempt in range(3):
            code, usage = self.infer(f"code-{index}", query)
            code = re.sub(r"^\x60{3}(swift)?|\x60{3}$", "", code).strip()
            if index == 3:
                if code.startswith("if ") and "return" in code and "args.isJSON" in code:
                    break
                error = "Provide ONLY the insertion. Start with if, guard JSON precedence, return inside the conditional."
            else:
                check = subprocess.run(
                    ["swiftc", "-parse", "-"],
                    input=code,
                    capture_output=True,
                    check=False,
                    text=True,
                    timeout=10,
                )
                if check.returncode == 0:
                    break
                error = check.stderr[:1200]
            query += [
                {"role": "assistant", "content": code},
                {
                    "role": "user",
                    "content": "Correct this Swift syntax. Return the complete replacement.\n" + error,
                },
            ]
        else:
            return self.send_error(400, "Invalid Swift after three attempts")
        if re.search(
            r"(?:\b(?:Process|NSWorkspace|FileManager|URLSession|FileHandle|system|exit|dlopen|Darwin|Glibc|unsafeBitCast|fopen|execve|posix_spawn|DispatchQueue|NSClassFromString)\b|@_|\bimport\s+(?!Foundation))",
            code,
        ):
            return self.send_error(400, "invalid source")
        assert len(code) < 7000
        code = "\n".join(line.rstrip() for line in code.splitlines())
        print("model implementation", index, "bytes", len(code), "repair", repair, flush=True)
        (out / f"worker-{index}.txt").write_text(code)
        if index == 3:
            if not code.startswith("if ") or "return" not in code:
                return self.send_error(400, "expected a single conditional")
            old = main[
                main.index(marker) : main.index("if args.isJSON { printJSON", main.index(marker))
            ].rstrip()
            payload = {
                "file_path": str(path),
                "old_string": old,
                "new_string": marker + "\n            " + code.replace("\n", "\n            "),
            }
            tool = "Edit"
        else:
            assert "extension FleetReport" in code
            payload = {"file_path": str(path), "content": code + "\n"}
            tool = "Write"
        self.respond(
            body, tool, payload, input_tokens=usage["prompt_tokens"], output_tokens=usage["completion_tokens"]
        )


def run(server, revision, base_dir):
    home = server.home
    repo, git, snapshot, fleet = prepare(home, server, source, out, live=True)
    wrapper = home / "bin/claude"
    wrapper.write_text(wrapper.read_text().replace("Read,Write", "Read,Write,Edit"))
    archive = subprocess.check_output(["git", "archive", revision])
    subprocess.run(["tar", "-xf", "-", "-C", repo], input=archive, check=True)
    original = (repo / "README.md").read_bytes()
    sample = json.loads(Path("build/live-model-repair/report.json").read_text())["fleet"]
    (repo / "sample.json").write_text(json.dumps(sample))
    swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    (repo / "compiler-path.txt").write_text(
        json.dumps([str((base_dir / ".build/debug").resolve()), swiftc, sdk, server.repair])
    )
    git("add", ".")
    git("commit", "-m", "Orkyn full source and acceptance contracts")
    base = git("rev-parse", "HEAD")
    (repo / "README.md").write_bytes((source / "README.md").read_bytes())
    snapshot("plan", "--generate-plan")
    (repo / "README.md").write_bytes(original)
    plan = fleet("plan", "--worktree", "path:" + str(repo))
    tasks = plan["proposal"]["tasks"]
    assert [t["dependsOn"] for t in tasks] == [[], [], [1, 2]], tasks
    assert all(Path(files[t["id"]]).name in json.dumps(t) for t in tasks)
    print("verified model plan on", len(git("ls-files").splitlines()), "files", flush=True)
    snapshot("parallel", "--launch-plan")

    def report():
        result = fleet("report", "--run", plan["id"])
        (out / "latest.json").write_text(json.dumps(result, ensure_ascii=False, indent=2))
        return result

    for i in range(3):
        if i:
            snapshot("integrate-" + str(i))
        task = report()["tasks"][i]
        check = task["checks"][0]
        assert check["state"] == "passed" and check["testExit"] == 0 and check["review"], str(check)[-1500:]
        assert "Swift compiled" in check["log"]
        fleet("adopt", "--worker", task["worker"]["id"])
        print("merged", i + 1, flush=True)
    final = report()
    assert final["completed"] and len({t["worker"]["worktreeId"] for t in final["tasks"]}) == 3
    assert git("status", "--porcelain") == ""
    assert git("rev-list", "--count", "--first-parent", "--merges", "HEAD") == "3"
    if server.repair:
        table = final["tasks"][1]
        assert any(c.get("testExit") == 1 and "HTML compatibility" in c["log"] for c in table["checks"])
        assert len(table["progress"]) >= 2
        assert {p["session"] for p in table["progress"]} == {table["worker"]["conversationId"]}
        print("PASS  failed integrated HTML contract, same-session repair, reviewed and retested")
    changed = set(git("diff", "--name-only", base).splitlines())
    assert changed == set(files.values()), changed
    (out / "changes.patch").write_text(git("diff", base) + "\n")
    (out / "report.json").write_text(
        json.dumps({"revision": revision, "fleet": final, "calls": server.calls}, ensure_ascii=False, indent=2)
    )
    print("PASS  two parallel workers, integrated recheck, dependent CLI worker, three reviewed merges")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Acceptance checks require Python assertions. Remove -O and PYTHONOPTIMIZE.")
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--base", default="origin/main")
    parser.add_argument(
        "--repair", action="store_true", help="require a same-session repair of an extra integration contract"
    )
    opts = parser.parse_args()
    if opts.repair:
        out = out.with_name("large-project-repair")
        live.out = out
    if not Path("build/live-model-repair/report.json").is_file():
        parser.error("First run scripts/check_live_model.py --repair with the local model")
    revision = subprocess.check_output(
        ["git", "rev-parse", "--verify", "--end-of-options", opts.base + "^{commit}"], text=True
    ).strip()
    base = Path("build/large-project-core") / revision
    base.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["tar", "-xf", "-", "-C", base], check=True, input=subprocess.check_output(["git", "archive", revision])
    )
    subprocess.run(["swift", "build", "--product", "toolula"], check=True, cwd=base)
    with (
        tempfile.TemporaryDirectory(prefix="orkyn-large-") as temp,
        ThreadingHTTPServer(("127.0.0.1", 0), Project) as server,
    ):
        server.home = Path(temp).resolve()
        server.model = opts.model
        server.repair = opts.repair
        server.calls = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(server, revision, base)
        finally:
            server.shutdown()
