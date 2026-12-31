#!/usr/bin/env python3
"""Verify the ZIP produced by check_project_acceptance.py using synthetic one-pixel PNGs."""
import hashlib
from html.parser import HTMLParser
import json
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote, urlparse
import zlib


class Photos(HTMLParser):
    def __init__(self):
        super().__init__()
        self.images = []

    def handle_starttag(self, name, attrs):
        if name == "img":
            attrs = dict(attrs)
            assert attrs["loading"] == "lazy"
            assert Path(unquote(urlparse(attrs["src"]).path)).exists()
            self.images.append(attrs["alt"])


def chunk(name, data):
    return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))


def sample(index):
    header = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(index.to_bytes(4, "big"))) + chunk(b"IEND", b""))


def check_export(out):
    archive = out / "PhotoShelf.zip"
    summary = {"zip_sha256": hashlib.sha256(archive.read_bytes()).hexdigest(), "scenarios": []}
    with tempfile.TemporaryDirectory() as root:
        shutil.unpack_archive(archive, root)
        app = Path(root) / "PhotoShelf"
        photos = Path(root) / "input"
        photos.mkdir()
        for i in range(1000):
            (photos / f"Library & {i:04d}.PNG").write_bytes(sample(i))
        for i in range(200):
            (photos / f"copy-{i:04d}.png").write_bytes(sample(i))
        for query, count in [("", 1000), ("lIBraRy & 001", 10), ("none", 0), ("", 1000)]:
            start = time.monotonic()
            result = subprocess.check_output([sys.executable, "gallery.py", photos, "--search", query],
                                             text=True, cwd=app, timeout=30)
            duration = round(time.monotonic() - start, 3)
            html = Photos()
            html.feed((app / "gallery.html").read_text())
            assert len(set(html.images)) == len(html.images) == int(result) == count
            assert all(query.lower() in alt.lower() for alt in html.images)
            with sqlite3.connect(app / "photos.sqlite") as db:
                assert db.execute("SELECT COUNT(*) FROM photos").fetchone() == (1000,)
                assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            summary["scenarios"].append({"query": query, "rows": count, "seconds": duration})
    (out / "export-check.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("PASS  1,200 inputs, 1,000 unique images, search, empty results and repeated import")


if __name__ == "__main__":
    check_export(Path("build/project-acceptance"))
