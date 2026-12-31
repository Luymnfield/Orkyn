"""Run Swift acceptance tests against the actual exported Orkyn tree and compiled Core."""

import json
import subprocess
import tempfile
import unittest
from pathlib import Path


class FleetReportContract(unittest.TestCase):
    def test_export(self):
        location, compiler, sdk, repair = json.loads(Path("compiler-path.txt").read_text())
        debug = Path(location)
        module = Path("Sources/ToolulaCore")
        summary = module / "FleetProgressSummary.swift"
        table = module / "FleetMarkdown.swift"
        cli = Path("Sources/toolula/main.swift").read_text()
        self.assertTrue(summary.exists() or table.exists())
        report = json.loads(Path("sample.json").read_text())
        argv = [compiler, "-sdk", sdk, "-I", debug, debug / "ToolulaCore.o", debug / "SwiftTerm.o", "-lsqlite3"]
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            for path in (summary, table):
                if path.exists():
                    dest = root / path.name
                    dest.write_text("import ToolulaCore\n" + path.read_text())
                    argv.append(dest)
            swift = """import Foundation
import ToolulaCore
let decoder = JSONDecoder()
decoder.dateDecodingStrategy = .iso8601
let report = try decoder.decode(FleetReport.self, from: FileHandle.standardInput.readDataToEndOfFile())
"""
            if summary.exists():
                swift += "print(report.progressSummary)\n"
            if table.exists():
                swift += "print(report.markdownTable)\n"
            marker = 'let report = try db.acceptanceReport(runId: args.requireOption("run"))'
            logic = cli.split(marker, 1)[1].split("if args.isJSON { printJSON", 1)[0].strip()
            if logic:
                self.assertTrue(summary.exists() and table.exists())
                swift = (
                    swift.split("let report =")[0]
                    + """
struct Args { let options = ["format":"markdown"]; let isJSON: Bool }
func render(_ report: FleetReport, _ args: Args) throws {
"""
                    + logic
                    + """
print("original")
}
let report = try decoder.decode(FleetReport.self, from: FileHandle.standardInput.readDataToEndOfFile())
try render(report, Args(isJSON: false))
try render(report, Args(isJSON: true))
"""
                )
            main = root / "main.swift"
            main.write_text(swift)
            exe = root / "verify"
            compiled = subprocess.run(
                argv + [main, "-o", exe], text=True, capture_output=True, check=False, timeout=60
            )
            self.assertEqual(compiled.returncode, 0, compiled.stderr[-1600:])
            for case in range(3):
                if case == 1:
                    a, b = report["tasks"]
                    a.pop("mergedCommit", None)
                    a["checks"] = []
                    a["task"]["role"] = "A|B\nC"
                    b["checks"][0]["state"] = "failed"
                if case == 2:
                    report["tasks"] = []
                top = ["Merged 2/2 | Recovered 1", "Merged 1/2 | Recovered 0", "Merged 0/0 | Recovered 0"][case]
                rows = [
                    "| #1 Core | merged |\n| #2 Core | merged |",
                    "| #1 A\\|B C | pending |\n| #2 Core | merged |",
                    "",
                ][case]
                html = repair and case == 1 and summary.exists() and table.exists()
                if html:
                    a["task"]["role"] += "<Dev>"
                    rows = rows.replace(" C |", r" C\<Dev\> |")
                md = "| Task | State |\n| --- | --- |" + ("\n" + rows if rows else "")
                want = (
                    (top + "\n" if summary.exists() else "")
                    + ("\n" if logic else "")
                    + (md + "\n" if table.exists() else "")
                )
                if logic:
                    want += "original\n"
                actual = subprocess.check_output([exe], input=json.dumps(report).encode(), timeout=6).decode()
                if html:
                    self.assertEqual(
                        actual,
                        want,
                        "HTML compatibility: Markdown roles must also escape each < and > with a single backslash. Preserve pipe and newline handling.",
                    )
                else:
                    self.assertEqual(actual, want)
            print(
                "Swift compiled and passed merged, recovered, pending, escaped role and empty report cases",
                flush=True,
            )
