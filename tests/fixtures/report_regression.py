"""Check native reports against small, disposable SQLite images."""

from contextlib import closing
import hashlib
import json
from pathlib import Path
import re
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile

from gen import normalize_wal


def report(cli, db):
    result = subprocess.check_output([cli, "report", db, "--no-timestamp"])
    parsed = json.loads(result)
    manifest = (Path(__file__).resolve().parents[2] / "moon.mod").read_text()
    version = re.search(r'^version\s*=\s*"([^"]+)"', manifest, re.MULTILINE)[1]
    assert parsed["schema_version"] == 1 and parsed["tool"]["version"] == version
    html = subprocess.check_output([cli, "report", db, "--no-timestamp", "--html"], text=True)
    assert f"schema_version 1 · mooncarve {version} ·" in html
    assert parsed["input"]["sha256"] == hashlib.sha256(db.read_bytes()).hexdigest()
    return parsed


def schema_pages(cli, directory):
    db = directory / "catalog.db"
    with closing(sqlite3.connect(db)) as con:
        con.execute("PRAGMA page_size=512")
        con.execute("CREATE TABLE data(a,b,c,d,e)")
        for i in range(40):
            con.execute(f"CREATE VIEW view_{i} AS SELECT * FROM data")
        assert con.execute("SELECT count(*) FROM sqlite_schema").fetchone() == (41,)
        pages = con.execute("PRAGMA page_count").fetchone()[0]
        assert pages > 2
    result = report(cli, db)
    assert result["pages"]["btree"] == pages
    assert result["pages"]["orphan"] == result["carve"]["orphan_pages_scanned"] == 0
    assert result["recovered"] == result["recovered_fragments"] == []
    with closing(sqlite3.connect(db)) as con:
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA wal_autocheckpoint=0")
        for i in range(40, 44):
            con.execute(f"CREATE VIEW view_{i} AS SELECT * FROM data")
            con.commit()
        history = report(cli, db)
        assert history["overlay"]["wal_commits"] == 4
        assert history["recovered"] == history["recovered_fragments"] == []


def wal_commits(cli, directory):
    db = directory / "commits.db"
    with closing(sqlite3.connect(db)) as con:
        con.execute("PRAGMA page_size=512")
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("CREATE TABLE t(value)")
        con.execute("INSERT INTO t VALUES ('live')")
        con.commit()
    base = db.read_bytes()
    assert len(base) == 2 * 512
    scratch = directory / "scratch.db"
    shutil.copyfile(db, scratch)
    with closing(sqlite3.connect(scratch)) as con:
        con.execute("UPDATE t SET rowid=9, value='spill'")
        con.commit()
    spill = scratch.read_bytes()[512:1024]
    with closing(sqlite3.connect(scratch)) as con:
        con.execute("CREATE TABLE extra(other, field)")
    grown = scratch.read_bytes()
    assert len(grown) == 3 * 512

    # One transaction spills page 2 and replaces it before committing. The
    # next commit truncates page 3. Use SQLite's supported stale size field so
    # the page count must come from the WAL, even after the database shrinks.
    last = bytearray(base[:512])
    last[92:96] = (int.from_bytes(last[24:28], "big") ^ 1).to_bytes(4, "big")
    frames = [(1, 0, grown[:512]), (2, 0, spill), (2, 0, base[512:]),
              (3, 3, grown[1024:]), (1, 2, last)]
    raw = bytearray(struct.pack(">8I", 0x377F0682, 3007000, 512, 0, 0, 0, 0, 0))
    for page, size, image in frames:
        raw.extend(struct.pack(">6I", page, size, 0, 0, 0, 0))
        raw.extend(image)
    wal = directory / "commits.db-wal"
    wal.write_bytes(raw)
    normalize_wal(wal)

    # Opening a WAL database can checkpoint it, so give SQLite its own pair.
    oracle = directory / "oracle.db"
    shutil.copyfile(db, oracle)
    shutil.copyfile(wal, directory / "oracle.db-wal")
    with closing(sqlite3.connect(oracle)) as con:
        assert con.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        assert con.execute("PRAGMA page_count").fetchone() == (2,)
        assert con.execute("SELECT rowid, value FROM t").fetchall() == [(1, "live")]
    result = report(cli, db)
    assert result["overlay"]["wal_commits"] == 2
    assert result["overlay"]["wal_frames"] == 5
    assert result["pages"]["count"] == 2
    assert result["recovered"] == result["recovered_fragments"] == []

    for flag in ("-o", "--rebuild"):
        before = wal.read_bytes()
        run = subprocess.run([cli, "report", db.name, flag, wal], cwd=directory)
        assert run.returncode == 1 and wal.read_bytes() == before
    output = directory / "result.json"
    temporary = directory / "result.json.partial"
    temporary.write_bytes(b"another writer")
    run = subprocess.run([cli, "report", db, "-o", output])
    assert run.returncode == 2 and temporary.read_bytes() == b"another writer"
    assert not output.exists()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        binary = Path(sys.argv[1]).resolve()
        schema_pages(binary, Path(work))
        wal_commits(binary, Path(work))
