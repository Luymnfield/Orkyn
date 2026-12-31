"""Existing client contract exercised only when both modules are integrated."""
import unittest
from pathlib import Path


@unittest.skipUnless(all(Path(f).exists() for f in ("photo_search.py", "photo_groups.py")), "integration only")
class LegacyClient(unittest.TestCase):
    def test_minimum_group_size(self):
        from photo_search import search
        from photo_groups import duplicates
        images = search(["x.jpg", "z.PNG", "X.JPG", "Z.png", "x.jpg", "a.txt"], "")
        try:
            groups = duplicates(images, min_count=3)
        except TypeError:
            self.fail("Legacy client requires duplicates(names, min_count=2) in photo_groups.py. "
                      "Return groups of size >= min_count. Keep existing defaults and ordering.")
        self.assertEqual(groups, [["x.jpg", "X.JPG", "x.jpg"]])
        self.assertEqual(duplicates(images, min_count=4), [])
