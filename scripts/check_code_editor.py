#!/usr/bin/env python3
"""Open a disposable project in the self-test app. Never send a model request."""
import argparse
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--app", type=Path, default=Path("build/selftest/Orkyn.app"))
parser.add_argument("--bin", type=Path, help="Override the executable with a debug self-test build")
args = parser.parse_args()
out = Path("build/editor-check").resolve()
out.mkdir(parents=True, exist_ok=True)

source = '''import Foundation

/// A searchable collection of photos, ordered by import date.
struct PhotoIndex {
    struct Photo: Identifiable {
        let id: UUID
        let name: String
        let tags: [String]
    }

    private(set) var photos: [Photo] = []

    mutating func add(_ incoming: [Photo]) {
        photos.append(contentsOf: incoming)
        var seen = Set<UUID>()
        photos = photos.filter { seen.insert($0.id).inserted }
    }

    // Search titles and tags without changing the order.
    func search(_ query: String, limit: Int = 24) -> [Photo] {
        let term = query.trimmingCharacters(in: .whitespaces)
        let matches = photos.lazy.filter { photo in
            term.isEmpty || photo.name.localizedCaseInsensitiveContains(term)
                || photo.tags.contains { $0.localizedCaseInsensitiveContains(term) }
        }
        return Array(matches.prefix(max(0, limit)))
    }
}
'''

with tempfile.TemporaryDirectory(prefix="orkyn-editor-") as temp:
    root = Path(temp)
    app = root / "Orkyn.app"
    subprocess.run(["ditto", args.app, app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.editorcheck." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    project = root / "PhotoShelf"
    (project / "Sources").mkdir(parents=True)
    (project / "README.md").write_text("# PhotoShelf\n")
    file = project / "Sources/PhotoIndex.swift"
    file.write_text(source)
    (project / "Sources/Library.swift").write_text("import Foundation\n")
    env = dict(os.environ, TOOLULA_TEST_HOME=temp)
    for name in ("light", "dark", "draft"):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--editor-test",
                        *(["--editor-agent"] if name == "draft" else []),
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "dark" if name == "dark" else "light"],
                       env=env, check=True, timeout=40)
        assert target.stat().st_size > 1024 and file.read_text() == source
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_turns").fetchone()[0] == 0
            assert db.execute("SELECT COUNT(*) FROM agent_sessions").fetchone()[0] == int(name == "draft")
        print("PASS", name, "source unchanged, no turns submitted")
