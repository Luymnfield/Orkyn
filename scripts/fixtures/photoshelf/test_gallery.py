import base64
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from catalog import catalog


class PhotoShelfTests(unittest.TestCase):
    def test_gallery(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            image = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
            (root / "A&B.png").write_bytes(image)
            (root / "copy.png").write_bytes(image)
            for query, count in [("", 1), ("a&b", 1), ("missing", 0), ("", 1)]:
                result = subprocess.check_output([sys.executable, Path(__file__).with_name("gallery.py"),
                                                  root, "--search", query], cwd=root, text=True)
                self.assertEqual(int(result), count)
                html = (root / "gallery.html").read_text()
                self.assertEqual(html.count("<img "), count)
                self.assertEqual("A&amp;B.png" in html, bool(count))

    def test_rollback(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            file = root / "good.png"
            file.write_bytes(b"good")
            with self.assertRaises(FileNotFoundError):
                catalog(root / "db", [file, root / "missing.png"])
            self.assertEqual(catalog(root / "db", []), [])
