import importlib.util
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest


class Contracts(unittest.TestCase):
    @unittest.skipUnless(importlib.util.find_spec("gallery"), "gallery not dispatched yet")
    def test_literal_names(self):
        from gallery import card
        value = card('a<b>&".png', Path.cwd() / 'a.png')
        self.assertIn('a&lt;b&gt;&amp;&quot;.png', value, "escape filename")
        self.assertIn('loading="lazy"', value)

    @unittest.skipUnless(importlib.util.find_spec("catalog"), "catalog not dispatched yet")
    def test_import(self):
        from catalog import catalog
        with TemporaryDirectory() as root:
            a, b = Path(root) / "A.PNG", Path(root) / "copy.png"
            a.write_bytes(b"identical")
            b.write_bytes(a.read_bytes())
            db = Path(root) / "library.sqlite"
            self.assertEqual(len(catalog(db, [a, b])), 1)
            self.assertEqual(len(catalog(db, [a], "a.png")), 1)
            self.assertEqual(catalog(db, [], "none"), [])
