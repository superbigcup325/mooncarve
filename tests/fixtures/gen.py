#!/usr/bin/env python3
"""Generate deterministic SQLite images and a sqlite3 query oracle for S1."""

import argparse
from contextlib import closing
import json
from pathlib import Path
import random
import shutil
import sqlite3
import struct
from tempfile import TemporaryDirectory


PAGE_SIZES = (512, 4096, 65536)
ENCODINGS = ("UTF-8", "UTF-16LE", "UTF-16BE")
SCENARIOS = ("single", "many", "overflow", "many_overflow")
TIMESTAMP = "2026-12-02T00:00:00Z"
SMALL_ROWIDS = (-(2**63), -2, 1, 2, 3, 2**63 - 1)
LENGTHS = (0, 1, 127, 128, 129)

SCHEMA = """
CREATE TABLE samples (
    id INTEGER PRIMARY KEY,
    missing TEXT,
    zero INTEGER,
    one INTEGER,
    int8 INTEGER,
    int16 INTEGER,
    int24 INTEGER,
    int32 INTEGER,
    int48 INTEGER,
    int64 INTEGER,
    integral_limit INTEGER,
    fractional REAL,
    label TEXT,
    data BLOB
);
CREATE TABLE metadata (generated_at TEXT, encoding_sample TEXT);
"""


def sample_rows(page_size, scenario, rng):
    rowids = list(SMALL_ROWIDS)
    if scenario.startswith("many"):
        rowids.extend(range(4, 1104))
    for index, rowid in enumerate(sorted(rowids)):
        if scenario == "single":
            length = index % 2
        else:
            length = LENGTHS[index] if index < len(LENGTHS) else 97
        if "overflow" in scenario and rowid == 2**63 - 1:
            text_length, blob_length = page_size + 37, 2 * page_size + 37
        else:
            text_length = blob_length = length
        char = chr(ord("a") + rng.randrange(26))
        yield (
            rowid, None, 0, 1, -100, -256, -65536, -16777216, -4294967296,
            -(2**63), 2**63 - 1, -0.25 - index, char * text_length,
            rng.randbytes(blob_length),
        )


def field(value):
    if value is None:
        return ["null"]
    if isinstance(value, int):
        return ["integer", str(value)]
    if isinstance(value, float):
        return ["real", struct.pack(">d", value).hex()]
    if isinstance(value, bytes):
        return ["blob", value.hex()]
    if isinstance(value, str):
        return ["text", value]
    raise TypeError(type(value))


def oracle(db, page_size, encoding, scenario):
    integrity = db.execute("PRAGMA integrity_check").fetchall()
    if integrity != [("ok",)]:
        raise ValueError(integrity)
    tables = {}
    for name, root, sql in db.execute(
        "SELECT name, rootpage, sql FROM sqlite_schema WHERE type='table' ORDER BY name"
    ):
        quoted = '"' + name.replace('"', '""') + '"'
        columns = [
            {"name": column, "declared_type": declared_type, "rowid_alias": name == "samples" and pk == 1}
            for _, column, declared_type, _, _, pk in db.execute(f"PRAGMA table_info({quoted})")
        ]
        rows = [
            {"rowid": str(rowid), "fields": [field(value) for value in values]}
            for rowid, *values in db.execute(f"SELECT rowid, * FROM {quoted} ORDER BY rowid")
        ]
        tables[name] = {"root": root, "sql": sql, "columns": columns, "row_count": len(rows), "rows": rows}
    return {
        "page_size": page_size,
        "encoding": encoding,
        "scenario": scenario,
        "page_count": db.execute("PRAGMA page_count").fetchone()[0],
        "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
        "tables": tables,
    }


def generate_one(path, page_size, encoding, scenario, rng):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(f"PRAGMA page_size={page_size}")
        db.execute(f"PRAGMA encoding='{encoding}'")
        db.execute("PRAGMA journal_mode=DELETE")
        db.executescript(SCHEMA)
        db.executemany(
            "INSERT INTO samples VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            sample_rows(page_size, scenario, rng),
        )
        db.execute("INSERT INTO metadata VALUES (?, ?)", (TIMESTAMP, "\ufeff中文é😀\x00끝"))
        db.commit()
        expected = oracle(db, page_size, encoding, scenario)
    root = expected["tables"]["samples"]["root"]
    with path.open("rb") as image:
        image.seek((root - 1) * page_size)
        root_type = image.read(1)
    if scenario == "single" and root_type != b"\x0d":
        raise ValueError(f"{path.name}: single-page table split")
    if scenario.startswith("many") and root_type != b"\x05":
        raise ValueError(f"{path.name}: many-row table has no interior root")
    return expected


def generate(out, seed):
    for name in ("ok", "corrupt", "expect", "deleted"):
        (out / name).mkdir(parents=True, exist_ok=True)
    rng = random.Random(seed)
    count = 0
    with TemporaryDirectory(dir=out) as temporary:
        temp = Path(temporary)
        for page_size in PAGE_SIZES:
            for encoding in ENCODINGS:
                for scenario in SCENARIOS:
                    name = f"{page_size}_{encoding.lower()}_{scenario}"
                    image = temp / f"{name}.db"
                    expected = generate_one(image, page_size, encoding, scenario, rng)
                    (out / "expect" / f"{name}.json").write_text(
                        json.dumps(expected, ensure_ascii=False, separators=(",", ":")) + "\n",
                        encoding="utf-8",
                    )

                    # Keep paired images with recoverable deletes for the S2 corpus.
                    deleted = temp / "deleted.db"
                    shutil.copyfile(image, deleted)
                    with closing(sqlite3.connect(deleted)) as db, db:
                        db.execute("PRAGMA secure_delete=OFF")
                        db.execute("DELETE FROM samples WHERE rowid % 3 = 0 OR rowid < 0")
                    deleted.replace(out / "deleted" / image.name)
                    image.replace(out / "ok" / image.name)
                    count += 1

    base = (out / "ok" / "512_utf-8_many_overflow.db").read_bytes()
    (out / "corrupt" / "truncated.db").write_bytes(base[:len(base) // 2])
    (out / "corrupt" / "bad_magic.db").write_bytes(b"!" + base[1:])
    (out / "corrupt" / "bad_page_size.db").write_bytes(base[:16] + b"\x03\xe8" + base[18:])
    print(f"generated {count} ok, 3 corrupt, {count} expectations, {count} deleted (seed {seed})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--seed", required=True, type=int)
    args = parser.parse_args()
    generate(args.out, args.seed)


if __name__ == "__main__":
    main()
