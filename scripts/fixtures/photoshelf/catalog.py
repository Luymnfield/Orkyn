"""Small persistent image catalog, keyed by file contents."""
import hashlib
from pathlib import Path
import sqlite3


def catalog(database, files, query=""):
    db = sqlite3.connect(database)
    try:
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS photos(digest TEXT PRIMARY KEY, name TEXT, path TEXT)")
            db.execute("CREATE INDEX IF NOT EXISTS by_name ON photos(name)")
            for file in files:
                path = Path(file).resolve()
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                db.execute("INSERT OR IGNORE INTO photos VALUES (?,?,?)", (digest, path.name, str(path)))
            return db.execute("SELECT digest, name, path FROM photos WHERE instr(lower(name), lower(?)) > 0 "
                              "ORDER BY name, digest", (query,)).fetchall()
    finally:
        db.close()
