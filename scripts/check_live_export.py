"""Additional behavior checks for the two generated PhotoShelf modules in our test export."""
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import zipfile


def check_export(archive, repair):
    with tempfile.TemporaryDirectory(prefix="orkyn-export-") as directory:
        with zipfile.ZipFile(archive) as project:
            for name in ("photo_search.py", "photo_groups.py"):
                Path(directory, name).write_bytes(project.read(name))
        # Load the generated modules in a separate interpreter. No test fixture or repository on sys.path.
        subprocess.run(["/usr/bin/python3", "-I", Path(__file__).resolve(), "--worker", str(int(repair))],
                       cwd=directory, check=True, timeout=15)


def exercise(repair):
    sys.path.insert(0, str(Path.cwd()))
    from photo_groups import duplicates
    from photo_search import search

    rng = random.Random(7381)
    roots = ["Straße", "strasse", "İ", "i", "Σ", "ς", "東京", "猫", "café", "a.b", "", "🚀", "a\nb"]
    endings = [".jpg", ".jpeg", ".png", ".txt", ".jpg.bak", ".gif", "", "png"]
    for _ in range(1000):
        names = [rng.choice(roots) + rng.choice(endings) for _ in range(rng.randrange(45))]
        names += [s.swapcase() for s in names[::3]]
        rng.shuffle(names)
        before = names[:]
        query = rng.choice(roots + endings)
        expected = [s for s in names if "." in s and s.rsplit(".", 1)[1].casefold() in {"jpg", "jpeg", "png"}
                    and query.casefold() in s.casefold()]
        assert search(names, query) == expected
        assert names == before
        keys = dict.fromkeys(s.casefold() for s in names)
        groups = [[s for s in names if s.casefold() == key] for key in keys]
        assert duplicates(names) == [group for group in groups if len(group) >= 2]
        if repair:
            count = rng.randint(2, 6)
            assert duplicates(names, min_count=count) == [group for group in groups if len(group) >= count]
        assert names == before
    print("PASS  1,000 randomized filename lists, Unicode matching, stable grouping and input preservation")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--worker":
        exercise(bool(int(sys.argv[2])))
    else:
        for mode in ("acceptance", "repair"):
            check_export(Path("build/live-model-" + mode) / "PhotoShelf.zip", mode == "repair")
