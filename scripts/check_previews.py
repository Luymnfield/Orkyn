#!/usr/bin/env python3
"""Verify workspace previews using a disposable folder, the bundled icon and a generated PDF."""
import argparse
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path)
args = parser.parse_args()
out = Path("build/preview-check").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="orkyn-preview-") as temp:
    root = Path(temp)
    app = root / "Orkyn.app"
    project = root / "PhotoShelf"
    project.mkdir()
    (project / "Notes.md").write_text("""# PhotoShelf 照片图库

将照片整理到**本地图库**，保留原始文件、相册和评分。

## 导入检查

| 场景 | 预期结果 |
| --- | --- |
| 首次导入 | 建立索引 |
| 重复导入 | 跳过已存在的照片 |
| 移动文件 | 保留评分 |

## 增量扫描

```swift
let index = PhotoIndex()
let added = try await index.scan(folder)
```

> 在关闭应用之前，确认所有缩略图已经生成。
""")
    shutil.copyfile("Resources/pelorus_icon.png", project / "Icon.png")
    subprocess.run(["swift", "-", str(project / "Guide.pdf")], input="""
import Foundation
import AppKit
import PDFKit
var box = CGRect(x: 0, y: 0, width: 540, height: 680)
let pdf = CGContext(URL(fileURLWithPath: CommandLine.arguments.last!) as CFURL, mediaBox: &box, nil)!
for title in ["PhotoShelf", "Import summary"] {
    pdf.beginPDFPage(nil)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: pdf, flipped: false)
    (title as NSString).draw(at: CGPoint(x: 46,y: 570),withAttributes: [.font: NSFont.boldSystemFont(ofSize: 36)])
    ("Local library  /  Getting started" as NSString).draw(at: CGPoint(x: 46,y: 530),withAttributes: [.font: NSFont.systemFont(ofSize: 20),.foregroundColor: NSColor.systemTeal])
    pdf.endPDFPage()
}
pdf.closePDF()
""", text=True, check=True)
    originals = {p.name: p.read_bytes() for p in project.iterdir()}
    subprocess.run(["ditto", "build/selftest/Orkyn.app", app], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "com.toolula.preview-test." + uuid.uuid4().hex, app / "Contents/Info.plist"], check=True)
    binary = app / "Contents/MacOS/Orkyn"
    if args.bin:
        subprocess.run(["ditto", args.bin, binary], check=True)
    subprocess.run(["codesign", "--force", "-s", "-", app], check=True)
    for name in ("Notes.md","Guide.pdf","Icon.png"):
        target = out / (name.split(".")[-1] + ".png")
        target.unlink(missing_ok=True)
        subprocess.run([binary, "--snapshot", target, "--preview-test", name,
                        "-AppleLanguages", "(zh-Hans)", "-appearance", "dark" if name.endswith(".png") else "light"],
                       env=dict(os.environ, TOOLULA_TEST_HOME=temp), check=True, timeout=45)
        assert target.stat().st_size > 1024
        if name == "Guide.pdf":
            assert "preview: visible PDF fixture, pages=2" in target.with_suffix(".txt").read_text()
        with sqlite3.connect(root / "Toolula/Data/toolula-core.sqlite") as db:
            assert name in db.execute("SELECT layout_json FROM workspace_layouts").fetchone()[0]
        assert originals == {p.name: p.read_bytes() for p in project.iterdir()}
        print("PASS", name, target)
