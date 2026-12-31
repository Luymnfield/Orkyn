#!/usr/bin/env python3
"""Exercise the same tab relocation used by drops and verify a second native window appears and closes."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid

with tempfile.TemporaryDirectory(prefix="orkyn-panes-") as temp:
    root = Path(temp).resolve()
    app = root / "Orkyn.app"
    subprocess.run(["ditto", os.getenv("ORKYN_SELFTEST_APP", "build/selftest/Orkyn.app"), app], check=True)
    # macOS never starts a drag whose type the bundle does not declare, and says nothing about it.
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    types = {item["UTTypeIdentifier"] for item in info.get("UTExportedTypeDeclarations", [])}
    assert "com.toolula.workspace-tab" in types, types
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", "com.toolula.panes." + uuid.uuid4().hex,
                    app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    repo = root / "PhotoShelf"
    repo.mkdir()
    for name, body in {"Catalog": "struct Photo { let name: String }",
                       "Gallery": "func results(_ photos: [Photo], matching query: String) -> [Photo] {\n"
                                  "    photos.filter { $0.name.contains(query) }\n}",
                       "Tests": "import XCTest\n\nfinal class GalleryTests: XCTestCase {\n"
                                "    func testEmpty() {\n        XCTAssertTrue(results([], matching: \"\").isEmpty)\n    }\n}"}.items():
        (repo / (name + ".swift")).write_text(body + "\n")
    target = Path("build/task-hub-check/pane-transfer.png").resolve()
    target.parent.mkdir(parents=True, exist_ok=True)
    flags = Path(str(target) + ".flags")
    flags.unlink(missing_ok=True)
    subprocess.run([app / "Contents/MacOS/Orkyn", "--snapshot", target, "--pane-transfer-test",
                    "-AppleLanguages", "(zh-Hans)", "-appearance", "light"],
                   env=dict(os.environ, TOOLULA_TEST_HOME=str(root)), check=True, timeout=60)
    values = json.loads(flags.read_text())
    assert len(values) == 10 and all(values), values
    print("PASS  detached window opened, split across windows, restored focus and grouping, docked, closed")
