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

# A live b-tree page with its kind byte zeroed. Every row is still live; what is
# gone is the ability to prove it, so the fixture's truth has no deletions and
# the report must claim nothing. It is the negative control for the live-view
# rule: one unreadable page must not turn its rows into "deleted".
DAMAGED_LIVE_IMAGES = ("512_utf-8_many",)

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

# Update workload, with its delete-only counterpart. The same base image and the
# same deterministic rowid subset go through either an UPDATE to a longer payload
# (nothing is deleted: every old cell is freed on a page whose row stays live) or
# a DELETE. A carver that trusts the freeblock alone reads the previous version of
# a row that is still there; the pair makes that failure visible and lets the two
# workloads be compared on the same bytes. Ground truth for the update image has
# `deleted_rows` empty and the previous versions in `superseded_rows`.
UPDATE_IMAGES = ("512_utf-8_many", "4096_utf-8_many", "65536_utf-8_many")
UPDATE_PREDICATE = "rowid % 3 = 0"
UPDATE_PAD = 180

# How much of the update workload's residue is still physically in the image.
# The truth counts every rewritten row, but most previous versions are gone: the
# grown cell did not fit, SQLite moved it, and the old bytes were overwritten or
# merged into the unallocated gap. `superseded_present` names the rows whose
# previous payload can still be found in the file, so the harness can divide by
# the residue that survives as well as by every rewritten row. The test searches
# for the row's `data` blob: it is the longest field, it is unique per row, and
# the update rewrote it to a fixed length. A blob shorter than this bound, or one
# that also occurs in a post-update payload, would make the search ambiguous; the
# generator rejects such a fixture instead of counting it.
UPDATE_BLOB_MIN = 32

# Edge fixtures, in `<out>/edge`: one image per case the live-evidence rules are
# easiest to get wrong. Each has ground truth and a `note` the harness ignores.
# They are fixed constants, not drawn from the seeded generator, so adding them
# cannot reshuffle the images above.
EDGE_PAGE_SIZE = 4096
DUPES_ROWIDS = range(200, 220)
# Rows at or above this rowid all carry the same payload bytes.
DUPES_DUP_FROM = 208
DUPES_DELETED = (200, 202, 209, 211, 213, 215, 217)
DUPES_TAG_LEN = 150
REUSE_OLD_TAG_LEN = 150
TWOTABLES_PAGE_SIZE = 512
TWOTABLES_ROWIDS = range(200, 224)
TWOTABLES_OTHER_ROWIDS = range(400, 424)
TWOTABLES_TAG_LEN = 130
TWOTABLES_DELETED = (205, 207, 210, 211, 212, 213, 214, 215, 216)

# `emptied_same_shape`: two tables that hold byte-identical rows at identical
# rowids. Emptying one frees leaf pages whose cells are still live rows of the
# other, so no freed-page record may name either table: a payload-only gate would
# call every one of them a live reread, and an attribution to the emptied table
# would claim a row that is still there.
EMPTY_PAGE_SIZE = 512
EMPTY_ROWIDS = range(200, 224)
EMPTY_TAG_LEN = 130

# `copy_then_drop`: one table's rows copied into another at new rowids, then the
# source dropped. The freed pages fit the surviving table's column count, but that
# table's anchor live row carries another serial-type signature, so the rows can be
# attributed at Medium at worst and never as a High deletion.
COPY_PAGE_SIZE = 512
COPY_ROWIDS = range(200, 224)
COPY_SHIFT = 1000
COPY_TAG_LEN = 130
COPY_ANCHOR_ROWID = 100

# `freed_dupes`: every row carries the same payload. A contiguous delete frees
# whole leaf pages whose cells are byte-identical to rows that are still live, so
# the identity-aware gate has to count them as recovered deletions with dead
# rowids rather than as live rereads.
SHARED_PAGE_SIZE = 512
SHARED_ROWIDS = range(200, 224)
SHARED_DELETED = range(203, 219)
SHARED_TAG_LEN = 130

# The serial-type letter each truth field starts with, the same spelling the
# carver's signature uses. Kept here so a fixture can assert its own shape.
SERIAL_LETTER = {"null": "N", "integer": "I", "real": "R", "text": "T", "blob": "B"}


def serial_signature(row):
    """One letter per field, e.g. ``NTI`` for (rowid alias, TEXT, INTEGER)."""
    return "".join(SERIAL_LETTER[field[0]] for field in row["fields"])


def updated_label(rowid):
    """Per-row text longer than any initial label, so the old slot is freed."""
    tag = f"{rowid & 0xFFFFFFFF:08x}"
    return tag + chr(97 + rowid % 26) * (UPDATE_PAD - len(tag))


def updated_blob(rowid):
    """Per-row blob of the same length, so the new cell cannot reuse the slot."""
    return bytes((rowid * 31 + index) % 256 for index in range(UPDATE_PAD))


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
        live = all_live_rows(db)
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
        "superseded_rows": [],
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
    journal beside the database: a crash before the transaction committed.

    The journal keeps a valid header, which is what makes it *hot*: SQLite
    rolls it back the next time it opens the file, and the rows the delete
    removed are live. (A journal left behind after a commit has its header
    zeroed first, so it is not hot and nothing is replayed.) The truth here
    therefore has no deleted rows: the replayed state is the pre-delete one."""
    original = Path(image).read_bytes()
    page_size = struct.unpack(">H", original[16:18])[0]
    target = directory / f"{stem}.db"
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        # The replayed state is the pre-delete one, so the live view is taken
        # here rather than after the DELETE.
        live = all_live_rows(db)
        db.execute(f'DELETE FROM "samples" WHERE {DELETE_PREDICATE}')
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
        "deleted_rows": [],
        "superseded_rows": [],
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


def all_live_rows(db):
    """Live rows of every table, in schema order.

    The carve harness checks a recovered record's identity against the union of
    every table's live rows in the truth, so a truth has to carry all of them: a
    row misattributed to another table is still compared with that table's live
    rows. Callers that need one table's rowids (to compute what a delete removed)
    still read that table directly.
    """
    rows = []
    for (name,) in db.execute(
        "SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name"
    ):
        rows.extend(table_rows(db, name))
    return rows


def truth_key(row):
    """One comparable string per payload, for the generator's own sanity checks."""
    return json.dumps(row["fields"], ensure_ascii=False, separators=(",", ":"))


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
            "superseded_rows": [],
            "live_rows": all_live_rows(db),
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
            "superseded_rows": [],
            "live_rows": all_live_rows(db),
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
            "superseded_rows": [],
            "live_rows": all_live_rows(db),
            "samples": {
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
            },
        }


def data_blobs(row):
    """Every BLOB field of a truth row, as bytes."""
    return [bytes.fromhex(field[1]) for field in row["fields"] if field[0] == "blob"]


def row_blob(row):
    blobs = data_blobs(row)
    if len(blobs) != 1:
        raise ValueError(
            f"row {row['rowid']}: expected one data blob, saw {len(blobs)}"
        )
    return blobs[0]


def present_superseded(image, superseded, live, name):
    """Rowids whose pre-update blob is still somewhere in the image.

    This is an image-scan bound, not a proof that a slot still tiles. It searches
    the whole file for the old `data` blob, so a residue that survives inside a
    coalesced freeblock or a moved cell is counted even when the slot scan cannot
    read it; a blob that no longer occurs anywhere is not counted. It can
    therefore overstate what is recoverable, never understate it. The scan reads
    the main database image only: an update whose previous version survives only
    in a WAL or a rollback journal is out of scope for this bound.
    """
    raw = Path(image).read_bytes()
    live_blobs = [blob for row in live for blob in data_blobs(row)]
    old_blobs = [row_blob(row) for row in superseded]
    for index, row in enumerate(superseded):
        blob = old_blobs[index]
        if len(blob) < UPDATE_BLOB_MIN:
            raise ValueError(
                f"{name}: row {row['rowid']} has a {len(blob)}-byte data blob; "
                f"too short for the {UPDATE_BLOB_MIN}-byte presence scan"
            )
        # The scan is only meaningful when the old blob is not also the new one,
        # and when no other survivor's blob contains it.
        for other in live_blobs:
            if blob in other:
                raise ValueError(
                    f"{name}: row {row['rowid']}'s old blob also occurs in a "
                    "post-update payload"
                )
        for other_index, other in enumerate(old_blobs):
            if other_index != index and blob in other:
                raise ValueError(
                    f"{name}: row {row['rowid']}'s old blob also occurs in another "
                    "rewritten row"
                )
    return [row["rowid"] for row, blob in zip(superseded, old_blobs) if blob in raw]


def write_update_truth(image, target):
    """Rewrite the selected rows to a longer payload. Nothing is deleted."""
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        rowids = [
            rowid
            for (rowid,) in db.execute(
                f'SELECT rowid FROM "samples" WHERE {UPDATE_PREDICATE} ORDER BY rowid'
            )
        ]
        if not rowids:
            raise ValueError(f"{target.name}: the update workload selected no rows")
        db.executemany(
            'UPDATE "samples" SET label=?, data=? WHERE rowid=?',
            [(updated_label(rowid), updated_blob(rowid), rowid) for rowid in rowids],
        )
        db.commit()
        live = table_rows(db, "samples")
        selected = {str(rowid) for rowid in rowids}
        superseded = [row for row in before if row["rowid"] in selected]
        live_by_rowid = {row["rowid"]: row for row in live}
        live_keys = {truth_key(row) for row in live}
        for row in superseded:
            if row["rowid"] not in live_by_rowid:
                raise ValueError(f"{target.name}: row {row['rowid']} is no longer live")
            if truth_key(row) == truth_key(live_by_rowid[row["rowid"]]):
                raise ValueError(f"{target.name}: row {row['rowid']} was not changed")
            # The whole point of the workload: the old payload must no longer be a
            # live payload, or the carver's live-copy guard would hide the row.
            if truth_key(row) in live_keys:
                raise ValueError(f"{target.name}: row {row['rowid']} kept its old payload")
        present = present_superseded(target, superseded, live, target.name)
        live_all = all_live_rows(db)
        return {
            "scenario": "updated",
            "table": "samples",
            "deleted_rows": [],
            "superseded_rows": superseded,
            # The honest denominator: superseded rows whose previous payload the
            # image still physically contains. The rest of `superseded_rows` is
            # truth the carver could not reach because the bytes are gone.
            "superseded_present": present,
            "live_rows": live_all,
            "samples": {
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
                "updated_rows": len(rowids),
                "payload_pad": UPDATE_PAD,
                "superseded_present": len(present),
            },
        }


def write_delete_counterpart(image, target):
    """Delete the rowids the update workload rewrites: the control corpus."""
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db, db:
        db.execute("PRAGMA secure_delete=OFF")
        before = table_rows(db, "samples")
        rowids = [
            rowid
            for (rowid,) in db.execute(
                f'SELECT rowid FROM "samples" WHERE {UPDATE_PREDICATE} ORDER BY rowid'
            )
        ]
        db.execute(f'DELETE FROM "samples" WHERE {UPDATE_PREDICATE}')
        db.commit()
        live = table_rows(db, "samples")
        remaining = {row["rowid"] for row in live}
        doomed = [row for row in before if row["rowid"] not in remaining]
        if {row["rowid"] for row in doomed} != {str(rowid) for rowid in rowids}:
            raise ValueError(f"{target.name}: the counterpart removed a different rowid set")
        freed = db.execute("PRAGMA freelist_count").fetchone()[0]
        live_all = all_live_rows(db)
        return {
            "scenario": "deleted_counterpart",
            "table": "samples",
            "deleted_rows": doomed,
            "superseded_rows": [],
            "live_rows": live_all,
            "samples": {
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": freed,
                # Name the shape, not the intent: a third of the rows can empty
                # whole leaf pages, and those cells then sit in the freelist.
                "shape": "freed_pages" if freed else "in_page",
            },
        }


def dupes_tag(rowid):
    if rowid >= DUPES_DUP_FROM:
        return "d" * DUPES_TAG_LEN
    return f"u{rowid:03d}".ljust(DUPES_TAG_LEN, "u")


def write_dupes(target):
    """A table where 12 of its 20 rows carry byte-identical payloads.

    Seven rows are deleted. Five of them are copies of the shared payload, so the
    residue is still a live payload: it must be dropped as a moved-copy suspect
    even though its rowid is gone. The two deleted rows with unique payloads keep
    the precision column from having an empty denominator. The table fits on one
    leaf page, so the deletes cannot trigger a rebalance that moves the survivors.
    """
    with closing(sqlite3.connect(target)) as db, db:
        db.execute(f"PRAGMA page_size={EDGE_PAGE_SIZE}")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE samples(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        db.executemany(
            "INSERT INTO samples VALUES (?,?,?)",
            [(rowid, dupes_tag(rowid), 7) for rowid in DUPES_ROWIDS],
        )
        db.commit()
        before = table_rows(db, "samples")
        doomed_ids = ", ".join(str(rowid) for rowid in DUPES_DELETED)
        db.execute(f"DELETE FROM samples WHERE id IN ({doomed_ids})")
        db.commit()
        live = table_rows(db, "samples")
        remaining = {row["rowid"] for row in live}
        doomed = [row for row in before if row["rowid"] not in remaining]
        if {row["rowid"] for row in doomed} != {str(rowid) for rowid in DUPES_DELETED}:
            raise ValueError(f"{target.name}: deleted a different rowid set")
        live_keys = [truth_key(row) for row in live]
        shared = truth_key(next(row for row in doomed if row["rowid"] == "209"))
        if live_keys.count(shared) < 2:
            raise ValueError(f"{target.name}: the shared payload is not live")
        for row in doomed:
            unique = row["rowid"] in {"200", "202"}
            if unique and truth_key(row) in live_keys:
                raise ValueError(f"{target.name}: unique row {row['rowid']} is live")
            if not unique and truth_key(row) not in live_keys:
                raise ValueError(f"{target.name}: duplicate row {row['rowid']} left no copy")
        # Every deleted duplicate must still have a residue in the image, or the
        # fixture would be testing fewer refusals than it claims. One occurrence
        # per live copy, one per surviving deleted copy.
        raw = target.read_bytes()
        shared_tag = ("d" * DUPES_TAG_LEN).encode()
        live_copies = sum(1 for row in live if truth_key(row) == shared)
        if raw.count(shared_tag) < live_copies + 5:
            raise ValueError(f"{target.name}: a deleted duplicate left no residue")
        for rowid in (200, 202):
            tag = next(row["fields"][1][1] for row in doomed if row["rowid"] == str(rowid))
            if tag.encode() not in raw:
                raise ValueError(f"{target.name}: unique row {rowid} left no residue")
        return {
            "scenario": "dupes",
            "table": "samples",
            "deleted_rows": doomed,
            "superseded_rows": [],
            "live_rows": live,
            "note": (
                "five deleted rows share their payload with 7 live rows, so the "
                "live-payload guard must refuse them; rows 200 and 202 are unique "
                "deletions that keep precision measurable"
            ),
            "samples": {
                "page_size": EDGE_PAGE_SIZE,
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
            },
        }


def write_reuse(target):
    """Delete the highest rowid, then insert a new row at that rowid.

    The freeblock header overwrites the freed cell's four-byte header, so the
    residue loses its rowid; the new cell is longer, so SQLite appends it instead
    of reusing the slot and the old payload survives. No `deleted` claim for this
    rowid is possible: the row is live with a different payload, and the residue
    is either `superseded` or `guessed`, never `deleted`.
    """
    with closing(sqlite3.connect(target)) as db, db:
        db.execute(f"PRAGMA page_size={EDGE_PAGE_SIZE}")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE samples(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        # Descending rowids put row 219's cell at the page end rather than at the
        # cell content boundary, so deleting it leaves a freeblock instead of
        # letting SQLite absorb the space and overwrite it on the next insert.
        db.executemany(
            "INSERT INTO samples VALUES (?,?,?)",
            [
                (rowid, f"old-{rowid:03d}".ljust(REUSE_OLD_TAG_LEN, "o"), 7)
                for rowid in reversed(range(200, 220))
            ],
        )
        db.commit()
        before = table_rows(db, "samples")
        old = next(row for row in before if row["rowid"] == "219")
        db.execute("DELETE FROM samples WHERE id = 219")
        db.commit()
        # Longer than the freed cell, so the slot is not reused.
        new_tag = f"new-219-{'x' * 150}"
        db.execute("INSERT INTO samples VALUES (219, ?, 9)", (new_tag,))
        db.commit()
        live = table_rows(db, "samples")
        reused = next(row for row in live if row["rowid"] == "219")
        if truth_key(old) == truth_key(reused):
            raise ValueError(f"{target.name}: the reinserted row kept its old payload")
        if truth_key(old) in {truth_key(row) for row in live}:
            raise ValueError(f"{target.name}: the old payload is still live")
        if b"old-219" not in target.read_bytes():
            raise ValueError(
                f"{target.name}: the old payload did not survive the reinsertion"
            )
        return {
            "scenario": "reuse",
            "table": "samples",
            "deleted_rows": [],
            "superseded_rows": [old],
            # The marker check above is this fixture's presence scan: the old
            # payload is still in the image, so the superseded truth is reachable.
            "superseded_present": ["219"],
            "live_rows": live,
            "note": (
                "rowid 219 is live again with a different payload; the freed old "
                "payload must never be reported as deleted"
            ),
            "samples": {
                "page_size": EDGE_PAGE_SIZE,
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": db.execute("PRAGMA freelist_count").fetchone()[0],
            },
        }


def write_twotables(target):
    """Two tables with the same column count and the same serial-type signature.

    A contiguous delete frees whole leaf pages of `t1`. Those pages keep their
    rows and rowids, but nothing on them names a table, and their shape fits both
    tables, so the freed-page pass must drop them as ambiguous instead of
    attributing them to one table or crashing. Two isolated in-page deletes keep
    a live page and give the harness a precedent for `t1`'s shape.
    """
    with closing(sqlite3.connect(target)) as db, db:
        db.execute(f"PRAGMA page_size={TWOTABLES_PAGE_SIZE}")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE t1(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        db.execute("CREATE TABLE t2(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        db.executemany(
            "INSERT INTO t1 VALUES (?,?,?)",
            [
                (rowid, "A" * TWOTABLES_TAG_LEN, rowid - 199)
                for rowid in TWOTABLES_ROWIDS
            ],
        )
        db.executemany(
            "INSERT INTO t2 VALUES (?,?,?)",
            [
                (rowid, "B" * TWOTABLES_TAG_LEN, rowid - 399)
                for rowid in TWOTABLES_OTHER_ROWIDS
            ],
        )
        db.commit()
        before = table_rows(db, "t1")
        doomed_ids = ", ".join(str(rowid) for rowid in TWOTABLES_DELETED)
        db.execute(f"DELETE FROM t1 WHERE id IN ({doomed_ids})")
        db.commit()
        live_t1 = table_rows(db, "t1")
        live_t2 = table_rows(db, "t2")
        removed = {row["rowid"] for row in before} - {row["rowid"] for row in live_t1}
        if removed != {str(rowid) for rowid in TWOTABLES_DELETED}:
            raise ValueError(f"{target.name}: deleted a different rowid set")
        doomed = [row for row in before if row["rowid"] in removed]
        freed = db.execute("PRAGMA freelist_count").fetchone()[0]
        if freed == 0:
            raise ValueError(f"{target.name}: the contiguous delete freed no page")
        # The freed pages and the live rows must share a serial-type signature or
        # the fixture does not exercise the ambiguous-table path.
        signatures = {
            name: sorted({tuple(field[0] for field in row["fields"]) for row in rows})
            for name, rows in (("t1", live_t1), ("t2", live_t2))
        }
        if signatures["t1"] != signatures["t2"]:
            raise ValueError(f"{target.name}: the two tables do not share a signature")
        return {
            "scenario": "twotables",
            "table": "t1",
            "deleted_rows": doomed,
            "superseded_rows": [],
            "live_rows": live_t1 + live_t2,
            "note": (
                "t1 and t2 have the same column count and serial-type signature; "
                "the rows on the freed pages of t1 fit both and must be dropped "
                "as ambiguous, not attributed to either table"
            ),
            "samples": {
                "page_size": TWOTABLES_PAGE_SIZE,
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": freed,
            },
        }


def write_emptied_same_shape(target):
    """Two same-shape tables holding the same rows; empty one of them.

    Emptying `e1` frees whole leaf pages, and every cell on them is byte-identical
    to a row `e2` still holds at the same rowid. The pages fit both tables by
    column count and serial-type signature, so the freed-page pass must drop them
    as ambiguous: any record naming either table would claim a row that is live.
    """
    with closing(sqlite3.connect(target)) as db, db:
        db.execute(f"PRAGMA page_size={EMPTY_PAGE_SIZE}")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE e1(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        db.execute("CREATE TABLE e2(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        rows = [(rowid, "E" * EMPTY_TAG_LEN, 5) for rowid in EMPTY_ROWIDS]
        db.executemany("INSERT INTO e1 VALUES (?,?,?)", rows)
        db.executemany("INSERT INTO e2 VALUES (?,?,?)", rows)
        db.commit()
        before = table_rows(db, "e1")
        db.execute('DELETE FROM "e1"')
        db.commit()
        live_e1 = table_rows(db, "e1")
        live_e2 = table_rows(db, "e2")
        freed = db.execute("PRAGMA freelist_count").fetchone()[0]
        if live_e1:
            raise ValueError(f"{target.name}: the emptied table still has live rows")
        if freed == 0:
            raise ValueError(f"{target.name}: emptying the table freed no page")
        if {serial_signature(row) for row in before} != {
            serial_signature(row) for row in live_e2
        }:
            raise ValueError(f"{target.name}: the two tables do not share a signature")
        live_by_rowid = {row["rowid"]: truth_key(row) for row in live_e2}
        for row in before:
            if live_by_rowid.get(row["rowid"]) != truth_key(row):
                raise ValueError(
                    f"{target.name}: emptied row {row['rowid']} is not identical to "
                    "a live row of the other table"
                )
        return {
            "scenario": "emptied_same_shape",
            "table": "e1",
            "deleted_rows": before,
            "superseded_rows": [],
            "live_rows": live_e2,
            "note": (
                "e1 and e2 hold identical rows at identical rowids; emptying e1 frees "
                "leaf pages whose cells are still live rows of e2, so the freed-page "
                "pass must drop them as ambiguous and no record may name either table"
            ),
            "samples": {
                "page_size": EMPTY_PAGE_SIZE,
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": freed,
            },
        }


def write_copy_then_drop(target):
    """Copy one table's rows into another at new rowids, then drop the source.

    The freed pages of `src` fit the surviving table's column count, and their
    payloads are live rows of `dst` at other rowids. `dst`'s anchor live row (the
    lowest rowid, the one the carver's signature comes from) carries a different
    serial-type signature, so the freed rows cannot be attributed strongly: at
    worst they are Medium deletions of dead rowids, never a High claim.
    """
    with closing(sqlite3.connect(target)) as db, db:
        db.execute(f"PRAGMA page_size={COPY_PAGE_SIZE}")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE src(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        db.execute("CREATE TABLE dst(id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)")
        db.execute(
            "INSERT INTO dst VALUES (?,?,?)", (COPY_ANCHOR_ROWID, None, 7)
        )
        db.executemany(
            "INSERT INTO src VALUES (?,?,?)",
            [(rowid, "C" * COPY_TAG_LEN, rowid - 199) for rowid in COPY_ROWIDS],
        )
        db.commit()
        before = table_rows(db, "src")
        db.execute(
            "INSERT INTO dst(id, tag, n) SELECT id + ?, tag, n FROM src",
            (COPY_SHIFT,),
        )
        db.commit()
        db.execute('DROP TABLE "src"')
        db.commit()
        live = table_rows(db, "dst")
        freed = db.execute("PRAGMA freelist_count").fetchone()[0]
        if freed == 0:
            raise ValueError(f"{target.name}: dropping the source freed no page")
        survivors = [
            name
            for (name,) in db.execute(
                "SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name"
            )
        ]
        if survivors != ["dst"]:
            raise ValueError(f"{target.name}: tables left behind: {survivors}")
        source_rowids = {row["rowid"] for row in before}
        live_rowids = {row["rowid"] for row in live}
        if source_rowids & live_rowids:
            raise ValueError(
                f"{target.name}: the copy reused a source rowid, so the fixture does "
                "not exercise a deleted rowid"
            )
        live_keys = {truth_key(row) for row in live}
        for row in before:
            if truth_key(row) not in live_keys:
                raise ValueError(
                    f"{target.name}: row {row['rowid']} was not copied to the survivor"
                )
        # A signature match on the unique surviving table would make the freed rows
        # a strong attribution, which is exactly the High claim this fixture rules
        # out; the generator refuses to write a fixture that cannot hold.
        if serial_signature(live[0]) in {serial_signature(row) for row in before}:
            raise ValueError(
                f"{target.name}: the surviving table's anchor row matches the freed "
                "pages' signature, so a High attribution would be possible"
            )
        return {
            "scenario": "copy_then_drop",
            "table": "dst",
            "deleted_rows": before,
            "superseded_rows": [],
            "live_rows": live,
            "note": (
                "src's rows were copied into dst at new rowids before src was dropped; "
                "the freed pages hold payloads that are live under dst, and must be "
                "dropped as ambiguous or reported as Medium at worst, never a High "
                "deletion"
            ),
            "samples": {
                "page_size": COPY_PAGE_SIZE,
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": freed,
            },
        }


def write_freed_dupes(target):
    """A table whose rows all carry the same payload; free whole leaf pages.

    The deleted rows keep dead rowids and payloads that are byte-identical to the
    surviving rows. A payload-only live gate would call every recovered record a
    live reread; the identity-aware gate has to count them as deletions, because
    the freed-page pass reads each rowid off the cell and no live row has it.
    """
    with closing(sqlite3.connect(target)) as db, db:
        db.execute(f"PRAGMA page_size={SHARED_PAGE_SIZE}")
        db.execute("PRAGMA secure_delete=OFF")
        db.execute("CREATE TABLE samples(id INTEGER PRIMARY KEY, tag TEXT)")
        tag = "z" * SHARED_TAG_LEN
        db.executemany(
            "INSERT INTO samples VALUES (?,?)",
            [(rowid, tag) for rowid in SHARED_ROWIDS],
        )
        db.commit()
        before = table_rows(db, "samples")
        doomed_ids = ", ".join(str(rowid) for rowid in SHARED_DELETED)
        db.execute(f"DELETE FROM samples WHERE id IN ({doomed_ids})")
        db.commit()
        live = table_rows(db, "samples")
        live_rowids = {row["rowid"] for row in live}
        deleted = [row for row in before if row["rowid"] not in live_rowids]
        freed = db.execute("PRAGMA freelist_count").fetchone()[0]
        if {row["rowid"] for row in deleted} != {str(rowid) for rowid in SHARED_DELETED}:
            raise ValueError(f"{target.name}: deleted a different rowid set")
        if freed == 0:
            raise ValueError(f"{target.name}: the contiguous delete freed no page")
        live_keys = {truth_key(row) for row in live}
        if len(live_keys) != 1:
            raise ValueError(f"{target.name}: the surviving rows do not share one payload")
        deleted_keys = {truth_key(row) for row in deleted}
        if deleted_keys != live_keys:
            raise ValueError(
                f"{target.name}: the deleted payloads are not identical to the live ones"
            )
        for row in deleted:
            if row["rowid"] in live_rowids:
                raise ValueError(f"{target.name}: deleted rowid {row['rowid']} is live")
        # The freed cells have to be in the image or the fixture tests fewer
        # refusals than it claims: one tag per surviving row plus the deleted cells
        # on the pages that did not become a freelist trunk.
        if target.read_bytes().count(tag.encode()) <= len(live):
            raise ValueError(f"{target.name}: the deleted payloads left no residue")
        return {
            "scenario": "freed_dupes",
            "table": "samples",
            "deleted_rows": deleted,
            "superseded_rows": [],
            "live_rows": live,
            "note": (
                "every row carries the same payload; the deleted rows have dead rowids "
                "and payloads that are still live in the surviving rows, so they are "
                "recovered deletions, not live rereads"
            ),
            "samples": {
                "page_size": SHARED_PAGE_SIZE,
                "page_count": db.execute("PRAGMA page_count").fetchone()[0],
                "freelist_count": freed,
            },
        }


def write_edge_fixtures(out):
    """Write `<out>/edge`: one image per adversarial live-evidence case."""
    edge = out / "edge"
    edge.mkdir(parents=True, exist_ok=True)
    builders = (
        ("dupes", write_dupes),
        ("reuse", write_reuse),
        ("twotables", write_twotables),
        ("emptied_same_shape", write_emptied_same_shape),
        ("copy_then_drop", write_copy_then_drop),
        ("freed_dupes", write_freed_dupes),
    )
    for name, builder in builders:
        truth = builder(edge / f"{name}.db")
        (edge / f"{name}.json").write_text(
            json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
    return len(builders)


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


def write_damaged_live_truth(image, directory, stem):
    """Zero the kind byte of one live leaf page, leaving its cells untouched.

    The rows on it are still live; the point is that a tool which reads the page
    cannot reach them, and must therefore stop asserting deletions for that table
    rather than report live rows as residue."""
    original = Path(image).read_bytes()
    page_size = struct.unpack(">H", original[16:18])[0]
    target = directory / f"{stem}.db"
    shutil.copyfile(image, target)
    with closing(sqlite3.connect(target)) as db:
        # Taken before the damage: the logical content does not change.
        live = all_live_rows(db)
    pages = len(original) // page_size
    damaged = 0
    # The last leaf page with cells: a root page would take the whole table out,
    # and the fixture is about one unreadable page inside a readable table.
    for index in range(pages, 1, -1):
        offset = (index - 1) * page_size
        if original[offset] == 0x0D and struct.unpack(">H", original[offset + 3:offset + 5])[0] > 0:
            damaged = index
            break
    if damaged == 0:
        raise SystemExit(f"{image}: no live leaf page to damage")
    raw = bytearray(original)
    raw[(damaged - 1) * page_size] = 0x00
    target.write_bytes(bytes(raw))
    return {
        "scenario": "damaged_live_page",
        "table": "samples",
        "deleted_rows": [],
        "superseded_rows": [],
        "live_rows": live,
        "samples": {"page_count": pages, "damaged_page": damaged},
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
    for name in ("ok", "corrupt", "expect", "deleted", "updated", "partial"):
        (out / name).mkdir(parents=True, exist_ok=True)
    rng = random.Random(seed)
    count = 0
    deleted_count = 0
    updated_count = 0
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
    # The coalesced image is written outside the matrix loop, so it is counted
    # here: it is one more ok image and one more expectation.
    count += 1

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

    for name in DAMAGED_LIVE_IMAGES:
        truth = write_damaged_live_truth(
            out / "ok" / f"{name}.db", out / "deleted", f"{name}_damaged_live"
        )
        (out / "deleted" / f"{name}_damaged_live.json").write_text(
            json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
        deleted_count += 1

    # Update workload and its delete-only counterpart: same image, same rowid
    # subset, so the two corpora differ only in what happened to those rows.
    for name in UPDATE_IMAGES:
        for suffix, write in (
            ("_updated", write_update_truth),
            ("_deleted", write_delete_counterpart),
        ):
            stem = f"{name}{suffix}"
            truth = write(out / "ok" / f"{name}.db", out / "updated" / f"{stem}.db")
            (out / "updated" / f"{stem}.json").write_text(
                json.dumps(truth, ensure_ascii=False, separators=(",", ":")) + "\n",
                encoding="utf-8",
            )
            updated_count += 1

    base = (out / "ok" / "512_utf-8_many_overflow.db").read_bytes()
    # A file cut short is a supported input now (D16): it is analysed up to the
    # pages it actually has, and the report says how many are missing.
    (out / "partial" / "truncated.db").write_bytes(base[:len(base) // 2])
    (out / "corrupt" / "bad_magic.db").write_bytes(b"!" + base[1:])
    (out / "corrupt" / "bad_page_size.db").write_bytes(base[:16] + b"\x03\xe8" + base[18:])
    edge_count = write_edge_fixtures(out)
    print(
        f"generated {count} ok, 2 corrupt, 1 truncated, {count} expectations, "
        f"{deleted_count} deleted images with ground truth, "
        f"{updated_count} update/counterpart images, "
        f"{edge_count} edge images (seed {seed})"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--seed", required=True, type=int)
    args = parser.parse_args()
    generate(args.out, args.seed)


if __name__ == "__main__":
    main()
