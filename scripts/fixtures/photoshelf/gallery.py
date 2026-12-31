"""Build a searchable static gallery from a directory of local images."""
import argparse
from html import escape
from pathlib import Path


def card(name, path):
    return f'<a href="{path.as_uri()}"><img loading="lazy" src="{path.as_uri()}" alt="{escape(name)}">{escape(name)}</a>'


def main():
    from catalog import catalog
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("--search", default="")
    args = parser.parse_args()
    files = sorted(p for p in args.folder.iterdir() if p.is_file() and p.suffix.lower() in {".png", ".jpg", ".jpeg"})
    rows = catalog("photos.sqlite", files, args.search)
    cards = "\n".join(card(name, Path(path)) for _, name, path in rows)
    page = """<!doctype html><meta charset="utf-8"><title>PhotoShelf</title>
<style>body{font:16px system-ui;margin:3rem}main{display:grid;grid-template-columns:repeat(auto-fill,minmax(180px,1fr));gap:20px}img{width:100%;display:block}input{margin:1rem 0;padding:.6rem}</style>
<h1>PhotoShelf</h1><input type="search" aria-label="Search" placeholder="Search photos">
<main>""" + cards + """</main>
<script>document.querySelector("input").oninput = e => {
  for (const a of document.querySelectorAll("main a")) a.hidden = !a.textContent.toLowerCase().includes(e.target.value.toLowerCase())
}</script>"""
    Path("gallery.html").write_text(page, encoding="utf-8")
    print(len(rows))


if __name__ == "__main__":
    main()
