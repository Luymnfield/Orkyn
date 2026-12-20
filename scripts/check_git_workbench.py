#!/usr/bin/env python3
"""Render real Git changes in a disposable repository and check for read-only inspection."""
from pathlib import Path
import argparse
import json
import os
import sqlite3
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/git-check").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="orkyn-git-") as temp:
    root = Path(temp)
    app = root / "Orkyn.app"
    repo = root / "PhotoShelf"
    (repo / "Sources").mkdir(parents=True)
    env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", TOOLULA_TEST_HOME=temp)

    def git(*args):
        return subprocess.check_output(["git", "-c", "user.name=Demo", "-c", "user.email=demo@example.invalid",
                                        *args], cwd=repo, env=env)

    git("init", "-b", "feature/photo-index")
    source = repo / "Sources/PhotoIndex.swift"
    source.write_text("""import Foundation

struct PhotoIndex {
    let photos: [Photo]

    func search(_ query: String) -> [Photo] {
        photos.filter { $0.title.contains(query) }
    }

    var favorites: [Photo] {
        photos.filter { $0.isFavorite }
    }
}
""")
    git("add", ".")
    git("commit", "-m", "Index photos")
    source.write_text(source.read_text().replace("photos.filter { $0.title.contains(query) }",
        """let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return photos }
        return photos.filter { photo in
            photo.title.localizedCaseInsensitiveContains(term)
        }"""))
    (repo / "README.md").write_text("# PhotoShelf\n")
    git("add", "README.md")
    (repo / "Sources/Photo.swift").write_text("struct Photo {}\n")
    def snapshot():
        return (git("rev-parse", "HEAD"), git("status", "--porcelain"), git("diff", "--cached"),
                git("diff"), (repo / "Sources/Photo.swift").read_bytes())

    before = snapshot()
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.git-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name in ("light", "dark"):
        target = out / (name + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--git-test",
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "dark" if name == "dark" else "light"],
                       env=env, check=True, timeout=45)
        assert target.stat().st_size > 1024
        assert snapshot() == before
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert db.execute("SELECT COUNT(*) FROM agent_turns").fetchone()[0] == 0
            assert db.execute("SELECT branch FROM worktrees").fetchone() == ("feature/photo-index",)
            leaf = json.loads(db.execute("SELECT layout_json FROM workspace_layouts").fetchone()[0])["leaf"]
            active = next(tab for tab in leaf["tabs"] if tab["id"] == leaf["activeTabId"])
            assert active["kind"]["diff"] == {"path": "Sources/PhotoIndex.swift", "staged": False}
        print("PASS", name, target)
