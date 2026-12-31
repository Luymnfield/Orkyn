import unittest
from pathlib import Path


@unittest.skipUnless(Path("photo_search.py").exists(), "independent search assignment")
class Search(unittest.TestCase):
    def test_extensions(self):
        from photo_search import search
        names = ["a.JPG", "b.jpg.tmp", "c.Jpeg", "d.gif", "e.png", "a.JPG"]
        self.assertEqual(search(names, ""), ["a.JPG", "c.Jpeg", "e.png", "a.JPG"])

    def test_query(self):
        from photo_search import search
        names = ["a.png", "Straße.JPG", "STRASSE.txt", "Straße.JPG"]
        self.assertEqual(search(names, "strASSE"), ["Straße.JPG", "Straße.JPG"])
        self.assertEqual(names, ["a.png", "Straße.JPG", "STRASSE.txt", "Straße.JPG"])


@unittest.skipUnless(Path("photo_groups.py").exists(), "independent groups assignment")
class Groups(unittest.TestCase):
    def test_order(self):
        from photo_groups import duplicates
        names = ["A", "B", "b", "c", "a", "B"]
        self.assertEqual(duplicates(names), [["A", "a"], ["B", "b", "B"]])
        self.assertEqual(names, ["A", "B", "b", "c", "a", "B"])

    def test_unicode(self):
        from photo_groups import duplicates
        self.assertEqual(duplicates(["Straße", "STRASSE"]), [["Straße", "STRASSE"]])
        self.assertEqual(duplicates([]), [])
