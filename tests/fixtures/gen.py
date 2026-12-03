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


DELETE_PREDICATE = "rowid % 3 = 0 OR rowid < 0"

# Four images become the "the whole table was freed" scenario: it is out of the
# MVP's carve scope, and the metric table has to show that gap instead of hiding
# it behind a better-looking average.
FREELIST_IMAGES = (
    "512_utf-8_many",
    "4096_utf-16le_many",
    "65536_utf-8_many_overflow",
    "512_utf-16be_many_overflow",
)


# WAL images are produced for real: the delete is committed into a `-wal` that is
# never checkpointed. The salts are then rewritten to a fixed value (and the
# checksums recomputed) so two generator runs produce identical bytes.
WAL_IMAGES = ("4096_utf-8_many", "512_utf-8_many", "4096_utf-16le_many")

# Journal images are built from real page images: the journal holds the pages as
# they were before the delete, the database holds them as they are after it,
# which is what a crash between commit and journal unlink leaves behind.
JOURNAL_IMAGES = ("512_utf-8_many", "4096_utf-16be_many")

# A contiguous range of ids is the case that produces coalesced freeblocks: the
# freed cells sit next to each other, so one slot holds several records. Deleting
# every third row (the default scenario) never exercises that.
BULK_IMAGES = ("65536_utf-8_many", "4096_utf-8_many", "512_utf-8_many")
BULK_PREDICATE = "rowid BETWEEN 100 AND 260"

# Rows wide enough that a handful fill a page, so deleting a narrow run of ids
# leaves the page alive with one freeblock holding several cells. That is the
# shape a single-cell scan cannot read: the freeblock header overwrote the first
# freed cell's header, and each later cell is preceded by the four bytes of the
# freeblock that replaced its own header.
COALESCED_IMAGE = "coalesced"
COALESCED_ROWS = 6
COALESCED_PAD = 600
COALESCED_PREDICATE = "id BETWEEN 2 AND 4"


def wal_checksum(data, big_endian, s0=0, s1=0):
    for offset in range(0, len(data) - 7, 8):
        chunk = data[offset:offset + 8]
        order = ">I" if big_endian else "<I"
        x0 = struct.unpack(order, chunk[:4])[0]
        x1 = struct.unpack(order, chunk[4:])[0]
        s0 = (s0 + x0 + s1) & 0xFFFFFFFF
        s1 = (s1 + x1 + s0) & 0xFFFFFFFF
    return s0, s1


def normalize_wal(path, salt1=0x11111111, salt2=0x22222222):
    """Rewrite the volatile salts and recompute every checksum."""
    raw = bytearray(path.read_bytes())
    magic = struct.unpack(">I", raw[:4])[0]
    big_endian = magic == 0x377F0683
    page_size = struct.unpack(">I", raw[8:12])[0]
    raw[16:20] = salt1.to_bytes(4, "big")
    raw[20:24] = salt2.to_bytes(4, "big")
    s0, s1 = wal_checksum(bytes(raw[:24]), big_endian)
    raw[24:28] = s0.to_bytes(4, "big")
    raw[28:32] = s1.to_bytes(4, "big")
    offset = 32
    frame = 24 + page_size
    while offset + frame <= len(raw):
        raw[offset + 8:offset + 12] = salt1.to_bytes(4, "big")
        raw[offset + 12:offset + 16] = salt2.to_bytes(4, "big")
        c0, c1 = wal_checksum(bytes(raw[offset:offset + 8]), big_endian, s0, s1)
        d0, d1 = wal_checksum(bytes(raw[offset + 24:offset + frame]), big_endian, c0, c1)
        raw[offset + 16:offset + 20] = d0.to_bytes(4, "big")
        raw[offset + 20:offset + 24] = d1.to_bytes(4, "big")
        s0, s1 = d0, d1
        offset += frame
    path.write_bytes(bytes(raw))


def write_wal_truth(image, directory, stem):
    """Delete rows while they live in a WAL that is never checkpointed."""
    work = directory / f"{stem}.work.db"
    target = directory / f"{stem}.db"
    shutil.copyfile(image, work)
    with closing(sqlite3.connect(work)) as db:
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("PRAGMA wal_autocheckpoint=0")
        if db.execute("PRAGMA journal_mode=WAL").fetchone()[0].lower() != "wal":
            raise ValueError(f"{stem}: could not enter WAL mode")
        before = table_rows(db, "samples")
        doomed = [
            row for row in before if int(row["rowid"]) % 3 == 0 or int(row["rowid"]) < 0
        ]
        db.execute(f'DELETE FROM "samples" WHERE {DELETE_PREDICATE}')
        db.commit()
        live = table_rows(db, "samples")
        page_count = db.execute("PRAGMA page_count").fetchone()[0]
        # Copy both files while the connection still owns the WAL: closing it
        # would checkpoint the delete into the database and leave nothing stale.
        shutil.copyfile(work, target)
        shutil.copyfile(f"{work}-wal", directory / f"{stem}.db-wal")
    work.unlink(missing_ok=True)
    Path(f"{work}-wal").unlink(missing_ok=True)
    normalize_wal(directory / f"{stem}.db-wal")
    return {
        "scenario": "wal",
        "table": "samples",
        "deleted_rows": doomed,
        "live_rows": live,
        "samples": {
            "page_count": page_count,
            "wal_pages": len(payload_bytes(directory / f"{stem}.db-wal")),
        },
    }


def payload_bytes(path):
    """Page numbers carried by a WAL, for the truth summary."""
    raw = path.read_bytes()
    page_size = struct.unpack(">I", raw[8:12])[0]
    frame = 24 + page_size
    pages = []
    for offset in range(32, len(raw) - frame + 1, frame):
        pages.append(struct.unpack(">I", raw[offset:offset + 4])[0])
    return sorted(set(pages))


def journal_record(checksum_nonce, page_size, page, image):
    payload = page.to_bytes(4, "big") + image
    checksum = checksum_nonce
    offset = page_size - 200
    while offset > 0:
        checksum = (checksum + image[offset]) & 0xFFFFFFFF
        offset -= 200
    return payload + checksum.to_bytes(4, "big")


def write_journal_truth(image, directory, stem, nonce=0x33333333, sector=512):
    """Delete rows, then keep the pages as they were before the delete in a
    journal beside the database: the state a crash after commit leaves."""
    original = Path(image).read_bytes()
    page_size = struct.unpack(">H", original[16:18])[0]
    target = directory / f"{stem}.db"
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        doomed = [
            row for row in before if int(row["rowid"]) % 3 == 0 or int(row["rowid"]) < 0
        ]
        db.execute(f'DELETE FROM "samples" WHERE {DELETE_PREDICATE}')
        live = table_rows(db, "samples")
    after = target.read_bytes()
    pages = min(len(original), len(after)) // page_size
    records = b""
    changed = 0
    for index in range(1, pages + 1):
        offset = (index - 1) * page_size
        before_image = original[offset:offset + page_size]
        if before_image == after[offset:offset + page_size]:
            continue
        records += journal_record(nonce, page_size, index, before_image)
        changed += 1
    header = struct.pack(
        ">IIIIIII",
        0xD9D505F9,
        0x20A163D7,
        changed,
        nonce,
        pages,
        sector,
        page_size,
    )
    header += b"\x00" * (sector - len(header))
    (directory / f"{stem}.db-journal").write_bytes(header + records)
    return {
        "scenario": "journal",
        "table": "samples",
        "deleted_rows": doomed,
        "live_rows": live,
        "samples": {"page_count": pages, "journal_records": changed},
    }


def table_columns(db, table):
    quoted = '"' + table.replace('"', '""') + '"'
    return [
        {"name": name, "declared_type": declared, "pk": pk}
        for _, name, declared, _, _, pk in db.execute(f"PRAGMA table_info({quoted})")
    ]


def payload_fields(columns, values):
    """The shape the record payload has on disk.

    An INTEGER PRIMARY KEY column is stored as NULL in the record; its value
    lives in the cell header as the rowid. Carving reads payloads, so ground
    truth has to use the same shape or nothing would ever match.
    """
    pk = next((i for i, column in enumerate(columns) if column["pk"]), None)
    return [["null"] if i == pk else field(value) for i, value in enumerate(values)]


def table_rows(db, table):
    quoted = '"' + table.replace('"', '""') + '"'
    columns = table_columns(db, table)
    return [
        {"rowid": str(rowid), "fields": payload_fields(columns, values)}
        for rowid, *values in db.execute(f"SELECT rowid, * FROM {quoted} ORDER BY rowid")
    ]


def write_truth(image, target, scenario):
    """Copy an image, delete rows from the copy, and describe the result."""
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        if scenario == "freelist":
            doomed = before
            db.execute('DELETE FROM "samples"')
        else:
            doomed = [
                row
                for row in before
                if int(row["rowid"]) % 3 == 0 or int(row["rowid"]) < 0
            ]
            db.execute(f'DELETE FROM "samples" WHERE {DELETE_PREDICATE}')
        db.commit()
        # Label by what actually happened: on small pages a third of the rows can
        # empty whole leaf pages, and those rows are then in the freelist, not in
        # an in-page hole. Reporting them as "in_page" would flatter the numbers.
        freed = db.execute("PRAGMA freelist_count").fetchone()[0]
        if scenario == "freelist":
            label = "freelist"
        elif freed == 0:
            label = "in_page"
        else:
            label = "freed_pages"
        return {
            "scenario": label,
            "table": "samples",
            "deleted_rows": doomed,
            "live_rows": table_rows(db, "samples"),
            "samples": {
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
            },
        }


def write_coalesced_image(path):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("PRAGMA page_size=4096")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE samples(id INTEGER PRIMARY KEY, pad TEXT)")
        db.executemany(
            "INSERT INTO samples VALUES (?,?)",
            [(i, chr(64 + i) * COALESCED_PAD) for i in range(1, COALESCED_ROWS + 1)],
        )
        db.commit()


def write_coalesced_truth(image, target):
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        db.execute(f'DELETE FROM "samples" WHERE {COALESCED_PREDICATE}')
        db.commit()
        remaining = {live["rowid"] for live in table_rows(db, "samples")}
        doomed = [row for row in before if row["rowid"] not in remaining]
        return {
            "scenario": "coalesced",
            "table": "samples",
            "deleted_rows": doomed,
            "live_rows": table_rows(db, "samples"),
            "samples": {
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
            },
        }


def write_bulk_truth(image, target, scenario="bulk"):
    """Delete a contiguous id range, then describe what is left."""
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        db.execute(f'DELETE FROM "samples" WHERE {BULK_PREDICATE}')
        db.commit()
        remaining = {live["rowid"] for live in table_rows(db, "samples")}
        doomed = [row for row in before if row["rowid"] not in remaining]
        return {
            "scenario": scenario,
            "table": "samples",
            "deleted_rows": doomed,
            "live_rows": table_rows(db, "samples"),
            "samples": {
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
            },
        }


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
    for name in ("ok", "corrupt", "expect", "deleted", "partial"):
        (out / name).mkdir(parents=True, exist_ok=True)
    rng = random.Random(seed)
    count = 0
    deleted_count = 0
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

                    # Ground truth for the carve metrics: an in-page delete always,
                    # plus a whole-table delete for the images listed above.
                    for suffix, kind in (
                        ("", "in_page"),
                        ("_freelist", "freelist"),
                    ):
                        if kind == "freelist" and name not in FREELIST_IMAGES:
                            continue
                        stem = f"{name}{suffix}"
                        truth = write_truth(image, out / "deleted" / f"{stem}.db", kind)
                        (out / "deleted" / f"{stem}.json").write_text(
                            json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
                            encoding="utf-8",
                        )
                        deleted_count += 1
                    image.replace(out / "ok" / image.name)
                    count += 1

    # One page, several rows wide enough to matter, deleted in the middle: the
    # freeblock that results holds more than one cell.
    coalesced = out / "ok" / f"{COALESCED_IMAGE}.db"
    write_coalesced_image(coalesced)
    with closing(sqlite3.connect(coalesced)) as db:
        expected = oracle(db, 4096, "UTF-8", "ok")
    (out / "expect" / f"{COALESCED_IMAGE}.json").write_text(
        json.dumps(expected, ensure_ascii=False, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )
    truth = write_coalesced_truth(coalesced, out / "deleted" / f"{COALESCED_IMAGE}.db")
    (out / "deleted" / f"{COALESCED_IMAGE}.json").write_text(
        json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )
    deleted_count += 1

    # Bulk deletes: a contiguous id range leaves coalesced freeblocks, one slot
    # holding several records.
    for name in BULK_IMAGES:
        truth = write_bulk_truth(out / "ok" / f"{name}.db", out / "deleted" / f"{name}_bulk.db")
        (out / "deleted" / f"{name}_bulk.json").write_text(
            json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
        deleted_count += 1

    # Sidecar images: the same delete, but the evidence lives in a WAL or a
    # rollback journal rather than in a page hole.
    for name in WAL_IMAGES:
        truth = write_wal_truth(out / "ok" / f"{name}.db", out / "deleted", f"{name}_wal")
        (out / "deleted" / f"{name}_wal.json").write_text(
            json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
        deleted_count += 1
    for name in JOURNAL_IMAGES:
        truth = write_journal_truth(
            out / "ok" / f"{name}.db", out / "deleted", f"{name}_journal"
        )
        (out / "deleted" / f"{name}_journal.json").write_text(
            json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
        deleted_count += 1

    base = (out / "ok" / "512_utf-8_many_overflow.db").read_bytes()
    # A file cut short is a supported input now (D16): it is analysed up to the
    # pages it actually has, and the report says how many are missing.
    (out / "partial" / "truncated.db").write_bytes(base[:len(base) // 2])
    (out / "corrupt" / "bad_magic.db").write_bytes(b"!" + base[1:])
    (out / "corrupt" / "bad_page_size.db").write_bytes(base[:16] + b"\x03\xe8" + base[18:])
    print(
        f"generated {count} ok, 2 corrupt, 1 truncated, {count} expectations, "
        f"{deleted_count} deleted images with ground truth (seed {seed})"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--seed", required=True, type=int)
    args = parser.parse_args()
    generate(args.out, args.seed)


if __name__ == "__main__":
    main()
