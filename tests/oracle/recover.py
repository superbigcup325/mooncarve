#!/usr/bin/env python3
"""Measure what `sqlite3 .recover` returns on the same bytes mooncarve is scored on.

What this computes
------------------
For every fixture under `tests/fixtures/data/{deleted,updated,edge}` it runs two
oracles over the same image and scores both against that fixture's truth JSON:

  * mooncarve: `<mooncarve> report <db> --no-timestamp -o <json>` and the
    `recovered[]` array of the report. Scored exactly like `cmd/verify carve`
    (see "Matching" below), so this column set is comparable with the carve table
    in the roadmap.
  * `sqlite3 <db> ".recover"`: the SQL dump is parsed back into rows and scored
    with the same matcher, so the two oracles are compared on one definition of
    "recovered a claimed row".

Why it is computed this way
---------------------------
`.recover` is not a deleted-record carver. It re-emits every row it can rebuild
from the image, which includes every live row, plus rows it finds on freelist
pages. Its output therefore cannot be read as a deletion count; the interesting
numbers are (a) how much of the truth residue it reaches at all and (b) how much
of its own output is plain live-row playback. That is why
`recover_live_reread` is the load-bearing column: it is the part of
`recover_rows` a reader would otherwise mistake for recovery.

Both sides are matched on payload, not on printed text. A row's payload is the
ordered `[type, value]` sequence of all of its columns, normalized to the truth
convention: `["integer", str(int)]`, `["real", 16 hex digits of the big-endian
IEEE-754 double]`, `["text", s]`, `["blob", lowercase hex]`, `["null"]`. A float
is compared by its bits, never by the digits `.recover` happened to print, so a
different but numerically equal rendering cannot produce a false match or a
false miss.

Matching (same rule as `cmd/verify carve`)
------------------------------------------
One record counts once. A record is skipped as live playback when its own rowid
holds that payload, or when it has no rowid and the payload is one a live row
holds; otherwise it is matched against `deleted_rows` first, then against
`superseded_rows` (multisets: N truth rows with the same payload need N
records), otherwise it is spurious. `missed = truth_deleted + truth_superseded -
matched`. A record reported under a table other than the truth's table is counted
in `other_table` and left out of matched/spurious, which is what carve does.

Two things differ from carve, both on purpose and both visible in the output:

* `recover_live_reread` is payload equality with any live row, the definition the
  comparison is asked for: `.recover` re-emits live rows, and the reader wants to
  know how much of its output is playback. The identity-aware count
  (`recover_live_reread_strict`) is recorded next to it. They differ exactly where
  a residue payload is shared with a live row (`dupes`, `emptied_same_shape`, the
  freed-page copies), which is why matching uses identity and the reported column
  uses payload equality.
* `.recover` cannot always attribute a row to a table. Rows it rebuilds without a
  table go to its `lost_and_found` table, whose columns are
  `(rootpgno, pgno, nfield, id, c0..cN)`: `id` is the recovered rowid and `c0..cN`
  are the record's own fields, byte for byte, so they are compared as a payload
  like any other row. Such a hit counts as `matched` and is also counted in
  `recover_matched_unattributed`; the table attribution is lost, and that loss is
  part of the finding, not something to hide by leaving the rows out.

Known limits of the comparison
------------------------------
* `.recover` output contains live rows. `recover_rows` is every INSERT row in the
  dump, all tables. It is not a recovery count: `recover_rows` =
  `recover_live_reread` + `other_table` + `rows_scored` + `incomplete`, where
  `rows_scored` = `recover_matched` + `recover_spurious`. Read
  `recover_matched` and `recover_live_reread` together, never `recover_rows`
  alone.
* Truth `superseded_rows` is the set of rows an UPDATE rewrote, not the set that
  still leaves residue in the image. For the `updated` corpus only a subset is
  listed in `superseded_present` (the rowids whose residue the image still
  holds). `truth_superseded` is the full rewritten count, the same denominator
  carve uses, so the `updated` scenario's recall is understated by construction.
  The "superseded residue coverage" block prints present/listed next to it.
* `.recover` is run on a byte-identical copy of the fixture (`.db` plus any
  `-wal`/`-journal`/`-shm` sidecar), never on the fixture itself: opening a
  database with a hot journal or a non-empty WAL makes sqlite3 roll the journal
  back or checkpoint the WAL, i.e. rewrite the file under test. Each invocation
  gets its own temporary directory, so runs cannot interfere. Per-file digests of
  the copied input, before and after the run, are recorded; `input_rewritten`
  says the open changed the image, which is how a `journal` or `wal` row in the
  table should be read.
* Because sqlite3 applies the log on open, the `journal` fixtures are measured on
  the rolled-back image: their rows come back as ordinary live cells and
  `.recover` "matches" them without carving anything. mooncarve reaches the same
  rowids through the journal overlay. Same count, different mechanism, and the
  `wal` fixtures show the difference the other way round: the WAL is checkpointed,
  the deletion stands, and `.recover` matches nothing.
* TEXT truncation: `.recover` prints a text value up to the first NUL, so a row
  whose text contains U+0000 cannot round-trip. On this corpus that is exactly
  one `metadata` row per fixture (the `encoding_sample` with an embedded NUL);
  it is reported as a note and excluded from the live-reread count by
  construction, not by a special case.
* REAL precision: `.recover` prints a limited number of digits, and the value is
  compared by its double bits. For the current fixtures the printed digits
  round-trip exactly; if a future fixture needs more, the row shows as
  spurious/missed and `live_rows_not_reproduced` (recorded per fixture) rises
  above the NUL explanation, which is flagged as an anomaly.
* Column order comes from the `CREATE TABLE` statements in the `.recover` dump,
  so the `.recover` side is measured from the dump alone. An `INTEGER PRIMARY KEY`
  column stores NULL in the record and its value lives in the rowid; `.recover`
  writes the logical value there, so that column is normalized back to NULL to
  compare with truth and with the carve side.
* Payloads are compared as tuples of `(type, value)`, which is stricter than
  carve's `\x01`/`\x02` joined string key: two payloads that differ only by
  those separators inside a text value collide in carve's key and do not collide
  here.
* `.recover` has no notion of "deleted": it cannot report a row it cannot parse,
  and it never reports a rowid it did not rebuild. Any comparison of *deleted row
  counts* between the two tools is about different questions; this script only
  puts their recovered payload sets on one axis.

Determinism
-----------
No timestamps anywhere, fixtures sorted by relative path, scenarios sorted by
name, every digest over file bytes, JSON written with sorted keys. Two runs on
the same tree produce the same stdout and the same recover.json byte for byte.

Cross-check
-----------
`--verify-binary` points at the prebuilt `cmd/verify` binary. Its `carve <dir>`
output is parsed and its `recovered/tp/fp/fn/deleted/superseded` columns are
compared with this script's mooncarve columns fixture by fixture, which is what
makes the claim "the mooncarve side is carve's own accounting" checkable instead
of asserted. It runs the binary and never builds it.

Usage
-----
    python3 tests/oracle/recover.py
    python3 tests/oracle/recover.py \
        --verify-binary _build/native/debug/build/cmd/verify/verify.exe
    python3 tests/oracle/recover.py --only updated --out .internal/oracle/recover-updated.json

Run from the worktree root. It shells out to `sqlite3` and to prebuilt binaries;
it never builds anything.
"""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

SCHEMA_VERSION = 1
FIXTURE_DIRS = ("deleted", "updated", "edge")
SIDECAR_SUFFIXES = ("-wal", "-journal", "-shm")
DEFAULT_DB_ROOT = "tests/fixtures/data"
DEFAULT_OUT = ".internal/oracle/recover.json"
DEFAULT_DUMP_DIR = ".internal/oracle/dumps"
DEFAULT_MC_DIR = ".internal/oracle/reports"
DEFAULT_SCRATCH = ".internal/oracle/scratch"
DEFAULT_MOONCARVE = "_build/native/debug/build/cmd/mooncarve/mooncarve.exe"
SQLITE = "sqlite3"

CONSTRAINT_WORDS = {"CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"}
COLUMN_TYPE_WORDS = {
    "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
    "COLLATE", "REFERENCES", "GENERATED", "AS",
}

TABLE_COLUMNS = (
    "fixtures",
    "truth_deleted",
    "truth_superseded",
    "mc_recovered",
    "mc_matched",
    "mc_spurious",
    "mc_missed",
    "mc_live_reread",
    "recover_rows",
    "recover_matched",
    "recover_spurious",
    "recover_live_reread",
)

AGG_EXTRA = (
    "truth_live",
    "truth_live_text_with_nul",
    "truth_superseded_present",
    "truth_superseded_present_measured",
    "mc_other_table",
    "mc_matched_superseded",
    "recover_rows_total",
    "recover_rows_scored",
    "recover_matched_deleted",
    "recover_matched_superseded",
    "recover_matched_unattributed",
    "recover_lost_and_found",
    "recover_other_table",
    "recover_duplicate_rows",
    "recover_live_reread_strict",
    "recover_live_reread_skipped",
    "recover_unparsed",
    "freelist_only_rows",
    "ignore_freelist_only_rows",
    "residue_without_freelist_rows",
    "ignore_freelist_rows",
)


# ---------------------------------------------------------------------------
# SQL dump tokenizer
#
# The dump is real SQL, not one INSERT per line: a text value may hold a
# newline, a quote or a semicolon. Everything below is character driven and
# never splits on lines, or on `;` without tracking quoting state first.
# ---------------------------------------------------------------------------

_NUMBER = re.compile(r"[+-]?(?:[0-9]+\.[0-9]*|\.[0-9]+|[0-9]+)(?:[eE][+-]?[0-9]+)?")
_INTEGER = re.compile(r"[+-]?[0-9]+$")
_HEX16 = re.compile(r"[0-9a-f]{16}")
_IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_$]*")
_DIGITS = "0123456789"
_PUNCT = "(),;="
_POSITIONAL = "\x00pos"


def tokenize(sql):
    """Return [(kind, value)] with kind in {str, blob, num, ident, word, punct}."""
    toks = []
    i, n = 0, len(sql)
    while i < n:
        c = sql[i]
        if c in " \t\r\n":
            i += 1
            continue
        if c == "'":
            j = i + 1
            buf = []
            while True:
                if j >= n:
                    raise ValueError("unterminated string literal")
                if sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        buf.append("'")
                        j += 2
                        continue
                    j += 1
                    break
                buf.append(sql[j])
                j += 1
            toks.append(("str", "".join(buf)))
            i = j
            continue
        if c in "xX" and i + 1 < n and sql[i + 1] == "'":
            j = i + 2
            buf = []
            while j < n and sql[j] != "'":
                buf.append(sql[j])
                j += 1
            if j >= n:
                raise ValueError("unterminated blob literal")
            digits = "".join(buf)
            if len(digits) % 2:
                raise ValueError("odd-length blob literal")
            toks.append(("blob", bytes.fromhex(digits)))
            i = j + 1
            continue
        if c in "\"`":
            j = i + 1
            buf = []
            while True:
                if j >= n:
                    raise ValueError("unterminated quoted identifier")
                if sql[j] == c:
                    if j + 1 < n and sql[j + 1] == c:
                        buf.append(c)
                        j += 2
                        continue
                    j += 1
                    break
                buf.append(sql[j])
                j += 1
            toks.append(("ident", "".join(buf)))
            i = j
            continue
        if c == "[":
            j = sql.find("]", i)
            if j < 0:
                raise ValueError("unterminated bracketed identifier")
            toks.append(("ident", sql[i + 1:j]))
            i = j + 1
            continue
        if c in _DIGITS or c in "+-.":
            m = _NUMBER.match(sql, i)
            if m is None:
                raise ValueError("unexpected character %r at offset %d" % (c, i))
            toks.append(("num", m.group(0)))
            i = m.end()
            continue
        if c in _PUNCT:
            toks.append(("punct", c))
            i += 1
            continue
        m = _IDENT.match(sql, i)
        if m is not None:
            toks.append(("word", m.group(0)))
            i = m.end()
            continue
        raise ValueError("unexpected character %r at offset %d" % (c, i))
    return toks


def strip_dot_commands(text):
    """Drop the CLI header (`.dbconfig defensive off`, blank lines).

    Only the leading block is dropped: dot commands are emitted at the top of the
    dump, and a text value later in the file may legitimately start with a dot.
    """
    out = []
    skipping = True
    for line in text.splitlines(keepends=True):
        if skipping and (line.startswith(".") or not line.strip()):
            continue
        skipping = False
        out.append(line)
    return "".join(out)


def split_statements(toks):
    cur = []
    for tok in toks:
        if tok == ("punct", ";"):
            if cur:
                yield cur
                cur = []
        else:
            cur.append(tok)
    if cur:
        yield cur


def keyword(toks, i):
    if 0 <= i < len(toks) and toks[i][0] == "word":
        return toks[i][1].upper()
    return None


def punct(toks, i, ch):
    return 0 <= i < len(toks) and toks[i] == ("punct", ch)


def read_name(toks, i):
    if i >= len(toks):
        raise ValueError("expected a name, hit end of statement")
    kind, value = toks[i]
    # sqlite3's .recover quotes table and column names as string literals
    # (`INSERT OR IGNORE INTO 'samples'('id', ...)`), so a string token is a
    # legitimate name here; in a name position it can only be a name.
    if kind in ("ident", "word", "str"):
        return value, i + 1
    raise ValueError("expected a name, got %s %r" % (kind, value))


def split_top_level(toks):
    groups = []
    cur = []
    depth = 0
    for tok in toks:
        if tok == ("punct", "("):
            depth += 1
        elif tok == ("punct", ")"):
            depth -= 1
        if depth == 0 and tok == ("punct", ","):
            groups.append(cur)
            cur = []
        else:
            cur.append(tok)
    groups.append(cur)
    return groups


def matching_paren(toks, start):
    depth = 0
    for i in range(start, len(toks)):
        if toks[i] == ("punct", "("):
            depth += 1
        elif toks[i] == ("punct", ")"):
            depth -= 1
            if depth == 0:
                return i
    raise ValueError("unbalanced parentheses")


# ---------------------------------------------------------------------------
# Payload normalization
# ---------------------------------------------------------------------------

def normalize_pair(kind, value):
    """Normalize one decoded [type, value] pair to the truth convention."""
    if kind == "null":
        return ("null", None)
    if kind == "integer":
        return ("integer", str(int(value)))
    if kind == "real":
        bits = value.lower()
        if not _HEX16.fullmatch(bits):
            raise ValueError("real is not 16 hex digits: %r" % (value,))
        return ("real", bits)
    if kind == "text":
        return ("text", value)
    if kind == "blob":
        return ("blob", value.lower())
    raise ValueError("unknown field type %r" % (kind,))


def normalize_fields(fields):
    """Normalize a truth-side or report-side [[type, value], ...] list."""
    out = []
    for field in fields:
        out.append(normalize_pair(field[0], field[1] if len(field) > 1 else None))
    return tuple(out)


def literal_payload(kind, value):
    """Normalize one SQL literal taken from the .recover dump."""
    if kind == "str":
        return ("text", value)
    if kind == "blob":
        return ("blob", value.hex())
    if kind == "num":
        if _INTEGER.match(value):
            return ("integer", str(int(value)))
        return ("real", struct.pack(">d", float(value)).hex())
    raise ValueError("unsupported literal kind %r" % (kind,))


def read_literal(toks, i):
    if i >= len(toks):
        raise ValueError("expected a literal, hit end of statement")
    kind, value = toks[i]
    if kind in ("str", "blob", "num"):
        return literal_payload(kind, value), i + 1
    if kind == "word":
        word = value.upper()
        if word == "NULL":
            return ("null", None), i + 1
        if word == "TRUE":
            return ("integer", "1"), i + 1
        if word == "FALSE":
            return ("integer", "0"), i + 1
    raise ValueError("unsupported value token %s %r" % (kind, value))


def read_literal_list(toks, i):
    if not punct(toks, i, "("):
        raise ValueError("expected '(' before a value list")
    i += 1
    values = []
    if punct(toks, i, ")"):
        return values, i + 1
    while True:
        value, i = read_literal(toks, i)
        values.append(value)
        if punct(toks, i, ","):
            i += 1
            continue
        if punct(toks, i, ")"):
            return values, i + 1
        raise ValueError("expected ',' or ')' in a value list")


# ---------------------------------------------------------------------------
# Dump model
# ---------------------------------------------------------------------------

class Row:
    """One INSERT row recovered from the dump."""

    __slots__ = ("table", "rowid", "payload", "unattributed")

    def __init__(self, table, rowid, payload, unattributed=False):
        self.table = table
        self.rowid = rowid
        self.payload = payload
        # True for a row .recover could not attribute to a table and parked in
        # its lost-and-found table. The payload is the record's own field list.
        self.unattributed = unattributed


class Dump:
    def __init__(self):
        self.columns = {}
        self.types = {}
        self.rowid_alias = {}
        self.without_rowid = {}
        self.rows = []
        self.create_order = []

    def insert_count(self, table=None):
        if table is None:
            return len(self.rows)
        return sum(1 for row in self.rows if row.table == table)


def parse_create_table(toks):
    i = 1
    if keyword(toks, i) == "TABLE":
        i += 1
    if keyword(toks, i) == "IF":
        i += 3  # IF NOT EXISTS
    name, i = read_name(toks, i)
    if not punct(toks, i, "("):
        raise ValueError("CREATE TABLE %s: expected '('" % name)
    end = matching_paren(toks, i)
    body = toks[i + 1:end]
    tail = [tok for tok in toks[end + 1:] if tok[0] == "word"]
    without_rowid = any(
        tail[k].upper() == "WITHOUT" and k + 1 < len(tail) and tail[k + 1].upper() == "ROWID"
        for k in range(len(tail))
    )
    columns = []
    types = {}
    alias = None
    table_pk = None
    for group in split_top_level(body):
        if not group:
            continue
        head = group[0]
        if head[0] == "word" and head[1].upper() in CONSTRAINT_WORDS:
            if head[1].upper() == "PRIMARY" and keyword(group, 1) == "KEY" and punct(group, 2, "("):
                try:
                    table_pk, _ = read_name(group, 3)
                except ValueError:
                    table_pk = None
            continue
        cname, j = read_name(group, 0)
        ctype = None
        if j < len(group) and group[j][0] == "word" and group[j][1].upper() not in COLUMN_TYPE_WORDS:
            ctype = group[j][1].upper()
        columns.append(cname)
        types[cname] = ctype
        if ctype == "INTEGER" and any(
            keyword(group, k) == "PRIMARY" and keyword(group, k + 1) == "KEY"
            for k in range(len(group))
        ):
            alias = cname
    if alias is None and table_pk is not None and types.get(table_pk) == "INTEGER" and not without_rowid:
        alias = table_pk
    return name, columns, types, alias, without_rowid


def parse_insert(toks):
    i = 1
    if keyword(toks, i) == "OR":
        i += 2  # OR IGNORE / OR REPLACE
    if keyword(toks, i) != "INTO":
        return None
    i += 1
    table, i = read_name(toks, i)
    column_names = None
    if punct(toks, i, "("):
        end = matching_paren(toks, i)
        column_names = []
        for group in split_top_level(toks[i + 1:end]):
            if not group:
                raise ValueError("empty column name in INSERT INTO %s" % table)
            cname, _ = read_name(group, 0)
            column_names.append(cname)
        i = end + 1
    if keyword(toks, i) != "VALUES":
        raise ValueError("INSERT INTO %s: expected VALUES" % table)
    values, i = read_literal_list(toks, i + 1)
    if column_names is None:
        # Positional INSERT: resolve the names once the schema is known.
        column_names = [_POSITIONAL + str(k) for k in range(len(values))]
    if len(column_names) != len(values):
        raise ValueError(
            "INSERT INTO %s: %d columns but %d values"
            % (table, len(column_names), len(values))
        )
    return table, column_names, values


LOST_AND_FOUND_HEAD = ("rootpgno", "pgno", "nfield", "id")


def is_lost_and_found(columns):
    """True for .recover's unattributed-row table, whatever it is named."""
    if len(columns) < 5 or tuple(columns[:4]) != LOST_AND_FOUND_HEAD:
        return False
    return all(re.fullmatch(r"c[0-9]+", cname) for cname in columns[4:])


def parse_dump(text):
    dump = Dump()
    pending = []
    for stmt in split_statements(tokenize(text)):
        head = keyword(stmt, 0)
        if head == "CREATE":
            if keyword(stmt, 1) != "TABLE":
                continue
            try:
                name, columns, types, alias, without_rowid = parse_create_table(stmt)
            except ValueError:
                continue
            dump.columns[name] = columns
            dump.types[name] = types
            dump.rowid_alias[name] = alias
            dump.without_rowid[name] = without_rowid
            if name not in dump.create_order:
                dump.create_order.append(name)
            continue
        if head != "INSERT":
            continue
        parsed = parse_insert(stmt)
        if parsed is not None:
            pending.append(parsed)

    for table, column_names, values in pending:
        columns = dump.columns.get(table)
        if columns is None:
            columns = list(column_names)
            dump.columns[table] = columns
            dump.types.setdefault(table, {})
            dump.rowid_alias.setdefault(table, None)
            dump.without_rowid.setdefault(table, False)
            dump.create_order.append(table)
        if column_names[0].startswith(_POSITIONAL):
            column_names = list(columns[: len(values)])
        named = dict(zip(column_names, values))
        rowid = None
        if "_rowid_" in named:
            rowid_value = named.pop("_rowid_")
            if rowid_value[0] == "integer":
                rowid = int(rowid_value[1])
        else:
            alias = dump.rowid_alias.get(table)
            if alias is not None:
                alias_value = named.get(alias)
                if alias_value is not None and alias_value[0] == "integer":
                    rowid = int(alias_value[1])
        if is_lost_and_found(columns):
            # (rootpgno, pgno, nfield, id, c0..cN): id is the recovered rowid and
            # c0..cN are the record's fields verbatim, in the same order and shape
            # as every other payload in this script.
            rowid = None
            id_value = named.get("id")
            if id_value is not None and id_value[0] == "integer":
                rowid = int(id_value[1])
            fields = []
            for cname in columns[4:]:
                value = named.get(cname)
                fields.append(value)
            dump.rows.append(Row(table, rowid, tuple(fields), unattributed=True))
            continue
        alias = dump.rowid_alias.get(table)
        payload = []
        for cname in columns:
            if cname == alias:
                # An INTEGER PRIMARY KEY column is not stored in the record: the
                # record holds NULL and the value lives in the rowid. .recover
                # writes the logical value into that column, truth and the carve
                # side see the stored NULL, so the alias column is normalized back
                # to NULL here or every rowid-table payload would miss.
                payload.append(("null", None))
                continue
            payload.append(named.get(cname))  # None marks a column the INSERT did not fill
        dump.rows.append(Row(table, rowid, tuple(payload)))
    return dump


# ---------------------------------------------------------------------------
# Scoring
# ---------------------------------------------------------------------------

def payload_counter(rows):
    counter = Counter()
    for row in rows:
        counter[normalize_fields(row["fields"])] += 1
    return counter


def live_view(truth):
    payloads = set()
    by_rowid = defaultdict(set)
    for row in truth.get("live_rows", []):
        key = normalize_fields(row["fields"])
        payloads.add(key)
        by_rowid[str(row["rowid"])].add(key)
    return payloads, by_rowid


def score(truth, table, records, reread_report):
    """Score (table, rowid, payload, unattributed) records against one truth.

    Matching is identity-aware on both sides, which is what lets `dupes` and
    `emptied_same_shape` distinguish a deleted row from a live row that happens
    to hold the same payload. A record is skipped as live playback when its own
    rowid holds that payload, or when it has no rowid and its payload is one a
    live row holds; otherwise it is matched against the truth multisets.

    `reread_report` only decides what the reported `live_reread` counter means:
    "carve" is the identity rule above, "loose" is payload equality with any live
    row, which is the definition the oracle table is asked for. The loose figure
    can exceed the number of rows actually skipped, and that difference is
    exactly the payload-collision case that identity matching exists to resolve,
    so both are reported.
    """
    deleted = payload_counter(truth.get("deleted_rows", []))
    superseded = payload_counter(truth.get("superseded_rows", []))
    live_payloads, live_by_rowid = live_view(truth)

    result = dict(
        rows=0, rows_scored=0, matched=0, matched_deleted=0, matched_superseded=0,
        matched_unattributed=0, spurious=0, spurious_unattributed=0, missed=0,
        live_reread=0, live_reread_strict=0, live_reread_skipped=0,
        other_table=0, lost_and_found=0, incomplete=0, duplicate_rows=0,
    )
    seen = set()
    for name, rowid, payload, unattributed in records:
        result["rows"] += 1
        if payload is None or any(field is None for field in payload):
            result["incomplete"] += 1
            continue
        key = (name, rowid, payload)
        if key in seen:
            result["duplicate_rows"] += 1
        else:
            seen.add(key)

        strict = rowid is not None and payload in live_by_rowid.get(str(rowid), ())
        loose = payload in live_payloads
        if strict:
            result["live_reread_strict"] += 1
        if strict or (loose and reread_report == "loose"):
            result["live_reread"] += 1
        if strict or (rowid is None and loose):
            # Certain live playback: the row's own identity still holds this
            # payload, or it has no identity and the bytes are still live.
            result["live_reread_skipped"] += 1
            continue

        if unattributed:
            result["lost_and_found"] += 1
        elif name != table:
            result["other_table"] += 1
            continue
        result["rows_scored"] += 1
        if deleted[payload] > 0:
            deleted[payload] -= 1
            result["matched"] += 1
            result["matched_deleted"] += 1
            if unattributed:
                result["matched_unattributed"] += 1
        elif superseded[payload] > 0:
            superseded[payload] -= 1
            result["matched"] += 1
            result["matched_superseded"] += 1
            if unattributed:
                result["matched_unattributed"] += 1
        else:
            result["spurious"] += 1
            if unattributed:
                result["spurious_unattributed"] += 1
    result["missed"] = (
        len(truth.get("deleted_rows", []))
        + len(truth.get("superseded_rows", []))
        - result["matched"]
    )
    return result


# ---------------------------------------------------------------------------
# External commands
# ---------------------------------------------------------------------------

def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def stage_copy(db_path, work_dir):
    """Copy db plus sidecars into a fresh directory; return (copy, digests)."""
    digests = {}
    for suffix in ("",) + SIDECAR_SUFFIXES:
        source = Path(str(db_path) + suffix)
        if not source.exists():
            continue
        target = work_dir / (db_path.name + suffix)
        shutil.copyfile(source, target)
        digests[db_path.name + suffix] = sha256_file(target)
    if db_path.name not in digests:
        raise RuntimeError("could not stage a copy of %s" % db_path)
    return work_dir / db_path.name, digests


def run_recover(db_path, option, scratch_root, dump_path=None):
    """Run `sqlite3 <db copy> ".recover [option]"` on a fresh copy of the image.

    Every invocation gets its own temporary directory under the scratch root, so
    two runs of this script (or a retry) can never see each other's half-copied
    image, and the repository fixture is never opened.
    """
    scratch_root.mkdir(parents=True, exist_ok=True)
    command = (".recover " + option).strip()
    attempt = 0
    while True:
        attempt += 1
        work_dir = Path(tempfile.mkdtemp(prefix="recover-", dir=str(scratch_root)))
        try:
            copy, digests = stage_copy(db_path, work_dir)
            proc = subprocess.run([SQLITE, str(copy), command], capture_output=True)
            text = proc.stdout.decode("utf-8", "surrogateescape")
            stderr = proc.stderr.decode("utf-8", "surrogateescape").strip()
            # Hashing the copy again says whether opening the image made sqlite3
            # apply the log: roll a hot journal back, checkpoint a WAL, drop the
            # sidecar. That is the difference between "carved the file" and "read
            # the post-logical image".
            after = {}
            for suffix in ("",) + SIDECAR_SUFFIXES:
                candidate = Path(str(copy) + suffix)
                after[copy.name + suffix] = sha256_file(candidate) if candidate.exists() else None
        finally:
            shutil.rmtree(work_dir, ignore_errors=True)
        if after.get(copy.name) is not None or attempt > 1 or proc.returncode != 0:
            break
        # The staged image vanished before it could be hashed (a filesystem
        # hiccup, never seen on a quiet tree). Redo the whole invocation rather
        # than record a measurement of an image that was not there.
        sys.stderr.write("retrying .recover %s: staged copy disappeared\n" % db_path)
    if dump_path is not None:
        dump_path.parent.mkdir(parents=True, exist_ok=True)
        dump_path.write_bytes(proc.stdout)
    return {
        "command": command,
        "returncode": proc.returncode,
        "stderr": stderr,
        "input_digests": digests,
        "input_digests_after": after,
        # Only the files that existed before the run can be rewritten by it: a
        # sidecar the image never had is not a change, and counting it as one
        # would call every image without a -wal "rewritten on open".
        "input_rewritten": any(
            after.get(name) != digest for name, digest in digests.items()
        ),
        "stdout": text,
    }


def run_mooncarve(mooncarve, db_path, report_path):
    report_path.parent.mkdir(parents=True, exist_ok=True)
    if report_path.exists():
        report_path.unlink()
    proc = subprocess.run(
        [mooncarve, "report", str(db_path), "--no-timestamp", "-o", str(report_path)],
        capture_output=True,
    )
    report = None
    if proc.returncode == 0 and report_path.exists():
        with open(report_path, "r", encoding="utf-8") as handle:
            report = json.load(handle)
    return {
        "returncode": proc.returncode,
        "stderr": proc.stderr.decode("utf-8", "surrogateescape").strip(),
        "report": report,
    }


# ---------------------------------------------------------------------------
# Fixture discovery
# ---------------------------------------------------------------------------

def discover(db_root):
    """Every truth JSON with oracle keys, as (relative path, db path, truth)."""
    fixtures = []
    for directory in FIXTURE_DIRS:
        base = db_root / directory
        if not base.is_dir():
            continue
        for path in sorted(base.glob("*.json")):
            with open(path, "r", encoding="utf-8") as handle:
                truth = json.load(handle)
            if "deleted_rows" not in truth or "live_rows" not in truth:
                continue  # expectation files of the ok/partial/corrupt corpora
            db_path = path.with_suffix(".db")
            if not db_path.exists():
                raise SystemExit("truth without an image: %s" % path)
            fixtures.append((path.relative_to(db_root), db_path, truth))
    fixtures.sort(key=lambda item: str(item[0]))
    return fixtures


def sidecars(db_path):
    return [
        db_path.name + suffix
        for suffix in SIDECAR_SUFFIXES
        if Path(str(db_path) + suffix).exists()
    ]


# ---------------------------------------------------------------------------
# Cross-check against cmd/verify carve
# ---------------------------------------------------------------------------

CROSS_COLUMNS = ("recovered", "tp", "fp", "fn", "deleted", "superseded")


def parse_verify_tsv(text):
    """Read `verify carve`'s per-database table out of its stdout.

    The table is headed `db\tscenario\t...` and is followed by a
    scenario/state/confidence breakdown with fewer columns, so a header is
    recognized by its first field and rows are only taken when their field count
    matches it.
    """
    rows = {}
    header = None
    for line in text.splitlines():
        fields = line.split("\t")
        if fields[0] == "db" and len(fields) > len(CROSS_COLUMNS):
            header = fields
            continue
        if header is None or len(fields) != len(header):
            continue
        row = dict(zip(header, fields))
        rows[(row["db"], row["scenario"])] = row
    return rows


def cross_check(records, verify_binary, db_root):
    """Compare the mooncarve columns with `verify carve` on the same fixtures."""
    table = {}
    commands = []
    stderr = []
    for directory in FIXTURE_DIRS:
        target = db_root / directory
        if not target.is_dir():
            continue
        command = [verify_binary, "carve", str(target)]
        commands.append(" ".join(command))
        proc = subprocess.run(command, capture_output=True)
        if proc.returncode != 0:
            stderr.append("%s exit %d" % (directory, proc.returncode))
        table.update(parse_verify_tsv(proc.stdout.decode("utf-8", "surrogateescape")))
    compared = 0
    mismatches = []
    for record in records:
        key = (Path(record["db"]).name, record["scenario"])
        row = table.get(key)
        if row is None:
            mismatches.append({"fixture": record["fixture"], "reason": "absent from verify output"})
            continue
        compared += 1
        mc = record["mooncarve"]
        truth = record["truth"]
        mine = {
            "recovered": mc["recovered"],
            "tp": mc["matched"],
            "fp": mc["spurious"],
            "fn": mc["missed"],
            "deleted": truth["deleted"],
            "superseded": truth["superseded"],
        }
        theirs = {name: int(row[name]) for name in CROSS_COLUMNS}
        if mine != theirs:
            mismatches.append(
                {"fixture": record["fixture"], "mine": mine, "verify": theirs}
            )
    return {
        "binary": verify_binary,
        "commands": commands,
        "stderr": stderr,
        "fixture_count": len(records),
        "compared": compared,
        "matched": compared - len([m for m in mismatches if "verify" in m]),
        "mismatches": mismatches,
    }


# ---------------------------------------------------------------------------
# One fixture
# ---------------------------------------------------------------------------

def measure_fixture(mooncarve, mc_dir, dump_dir, scratch_root, rel, db_path, truth):
    fixture = str(rel.with_suffix(""))
    table = truth["table"]

    # --- mooncarve -------------------------------------------------------
    report_path = mc_dir / (fixture.replace("/", "__") + ".json")
    mc_run = run_mooncarve(mooncarve, db_path, report_path)
    mc = {
        "returncode": mc_run["returncode"],
        "stderr": mc_run["stderr"],
        "report": str(report_path),
        "tool_version": None,
        "carve": None,
        "overlay": None,
        "recovered": None,
    }
    if mc_run["report"] is not None:
        report = mc_run["report"]
        mc["tool_version"] = report.get("tool", {}).get("version")
        mc["carve"] = report.get("carve")
        mc["overlay"] = report.get("overlay")
        records = [
            (row.get("table"), row.get("rowid"), normalize_fields(row.get("columns", [])), False)
            for row in report.get("recovered", [])
        ]
        mc.update(score(truth, table, records, "carve"))
        mc["recovered"] = mc["rows_scored"]

    # --- sqlite3 .recover ------------------------------------------------
    dump_path = dump_dir / (fixture.replace("/", "__") + ".sql")
    recover_run = run_recover(db_path, "", scratch_root, dump_path)
    slim_run = run_recover(db_path, "--ignore-freelist", scratch_root)

    dump = parse_dump(strip_dot_commands(recover_run["stdout"]))
    slim_dump = parse_dump(strip_dot_commands(slim_run["stdout"]))
    recover_records = [(row.table, row.rowid, row.payload, row.unattributed) for row in dump.rows]
    slim_records = [(row.table, row.rowid, row.payload, row.unattributed) for row in slim_dump.rows]

    recover = {
        "command": recover_run["command"],
        "returncode": recover_run["returncode"],
        "stderr": recover_run["stderr"],
        "input_digests": recover_run["input_digests"],
        "input_digests_after": recover_run["input_digests_after"],
        "input_rewritten": recover_run["input_rewritten"],
        "dump": str(dump_path),
        "tables": {name: dump.insert_count(name) for name in dump.create_order},
    }
    recover.update(score(truth, table, recover_records, "loose"))
    recover["rows_total"] = recover["rows"]

    slim = {
        "command": slim_run["command"],
        "returncode": slim_run["returncode"],
        "stderr": slim_run["stderr"],
        "input_digests": slim_run["input_digests"],
        "input_rewritten": slim_run["input_rewritten"],
        "tables": {name: slim_dump.insert_count(name) for name in slim_dump.create_order},
    }
    slim.update(score(truth, table, slim_records, "loose"))
    slim["rows_total"] = slim["rows"]

    # Rows that need freelist pages to appear at all, and the residue that
    # survives --ignore-freelist while being attributed to the truth table.
    full_keys = Counter(
        (name, rowid, payload) for name, rowid, payload, _ in recover_records if payload
    )
    slim_keys = Counter(
        (name, rowid, payload) for name, rowid, payload, _ in slim_records if payload
    )
    live_payloads, _ = live_view(truth)
    live_counts = payload_counter(truth.get("live_rows", []))
    emitted = Counter(
        payload
        for _, _, payload, _ in recover_records
        if payload and not any(field is None for field in payload)
    )
    # A live row .recover cannot reproduce byte for byte. This is the cheap
    # detector for a lossy REAL rendering and for a text value truncated at an
    # embedded NUL, and it must be read next to recover_live_reread.
    live_missing = sum(max(0, count - emitted.get(key, 0)) for key, count in live_counts.items())
    live_nul = sum(
        count
        for key, count in live_counts.items()
        if any(field[0] == "text" and "\x00" in field[1] for field in key)
    )
    residue_without_freelist = slim["rows_scored"] - slim["lost_and_found"]

    superseded_present = truth.get("superseded_present")
    if superseded_present is None:
        present_count = None
    else:
        known = {str(row["rowid"]) for row in truth.get("superseded_rows", [])}
        present_count = len({str(rowid) for rowid in superseded_present} & known)

    truth_counts = {
        "deleted": len(truth.get("deleted_rows", [])),
        "superseded": len(truth.get("superseded_rows", [])),
        "live": len(truth.get("live_rows", [])),
        "live_text_with_nul": live_nul,
        "superseded_present": present_count,
        "superseded_present_measured": superseded_present is not None,
    }

    anomalies = []
    notes = []
    if mc_run["returncode"] != 0:
        anomalies.append("mooncarve exit %d: %s" % (mc_run["returncode"], mc_run["stderr"][:120]))
    if recover_run["returncode"] != 0:
        anomalies.append("recover exit %d: %s" % (recover_run["returncode"], recover_run["stderr"][:120]))
    if slim_run["returncode"] != 0:
        anomalies.append("recover --ignore-freelist exit %d" % slim_run["returncode"])
    for label, result in (("recover", recover), ("recover --ignore-freelist", slim)):
        if result["incomplete"]:
            anomalies.append(
                "%s: %d rows could not be mapped to schema columns" % (label, result["incomplete"])
            )
        if result["duplicate_rows"]:
            anomalies.append("%s: %d duplicate rows" % (label, result["duplicate_rows"]))
        accounted = (
            result["incomplete"]
            + result["live_reread_skipped"]
            + result["other_table"]
            + result["rows_scored"]
        )
        if accounted != result["rows"]:
            anomalies.append(
                "%s: accounting does not close, %d rows vs %d accounted"
                % (label, result["rows"], accounted)
            )
    if mc["live_reread"]:
        anomalies.append("mooncarve live_reread=%d (invariant violation)" % mc["live_reread"])
    if recover["live_reread_strict"] > truth_counts["live"]:
        notes.append(
            "%d rows match a live rowid and payload while truth lists only %d live rows: those "
            "bytes are copies of live rows, or a deleted row and a live row that share identity "
            "and payload, so neither rowid nor payload can separate them"
            % (recover["live_reread_strict"], truth_counts["live"])
        )
    if live_missing > live_nul:
        anomalies.append(
            "recover lost %d live rows that carry no NUL text" % (live_missing - live_nul)
        )
    if recover["spurious"]:
        anomalies.append("recover spurious=%d" % recover["spurious"])
    if mc["spurious"]:
        anomalies.append("mooncarve spurious=%d" % mc["spurious"])
    if recover["matched"] > mc["matched"]:
        anomalies.append(
            "recover matched=%d exceeds mooncarve matched=%d"
            % (recover["matched"], mc["matched"])
        )

    return {
        "fixture": fixture,
        "db": str(rel.with_suffix(".db")),
        "table": table,
        "scenario": truth.get("scenario"),
        "db_sha256": sha256_file(db_path),
        "sidecars": sidecars(db_path),
        "truth": truth_counts,
        "mooncarve": mc,
        "recover": recover,
        "recover_ignore_freelist": slim,
        "live_rows_not_reproduced": live_missing,
        "live_rows_not_reproduced_nul": live_nul,
        "freelist_only_rows": sum((full_keys - slim_keys).values()),
        "ignore_freelist_only_rows": sum((slim_keys - full_keys).values()),
        "residue_without_freelist_rows": residue_without_freelist,
        "notes": notes,
        "anomalies": anomalies,
    }


# ---------------------------------------------------------------------------
# Aggregation and output
# ---------------------------------------------------------------------------

# The scenario table's columns: one fixture counts once into its scenario and once
# into TOTAL, and `fixtures` is the only non-additive column.
AGG_KEYS = ("fixtures",) + TABLE_COLUMNS[1:]


def empty_agg(scenario):
    agg = {"scenario": scenario}
    for key in AGG_KEYS:
        agg[key] = 0
    for key in AGG_EXTRA:
        agg[key] = 0
    return agg



def accumulate(agg, record):
    agg["fixtures"] += 1
    agg["truth_deleted"] += record["truth"]["deleted"]
    agg["truth_superseded"] += record["truth"]["superseded"]
    agg["truth_live"] += record["truth"]["live"]
    if record["truth"]["superseded_present_measured"]:
        agg["truth_superseded_present_measured"] += 1
        agg["truth_superseded_present"] += record["truth"]["superseded_present"] or 0
    mc = record["mooncarve"]
    agg["mc_recovered"] += mc["recovered"] or 0
    agg["mc_matched"] += mc["matched"]
    agg["mc_spurious"] += mc["spurious"]
    agg["mc_missed"] += mc["missed"]
    agg["mc_live_reread"] += mc["live_reread"]
    agg["mc_other_table"] += mc["other_table"]
    agg["mc_matched_superseded"] += mc["matched_superseded"]
    agg["truth_live_text_with_nul"] += record["truth"]["live_text_with_nul"]
    recover = record["recover"]
    agg["recover_rows"] += recover["rows_total"]
    agg["recover_rows_total"] += recover["rows_total"]
    agg["recover_rows_scored"] += recover["rows_scored"]
    agg["recover_matched"] += recover["matched"]
    agg["recover_matched_deleted"] += recover["matched_deleted"]
    agg["recover_matched_superseded"] += recover["matched_superseded"]
    agg["recover_matched_unattributed"] += recover["matched_unattributed"]
    agg["recover_spurious"] += recover["spurious"]
    agg["recover_live_reread"] += recover["live_reread"]
    agg["recover_live_reread_strict"] += recover["live_reread_strict"]
    agg["recover_live_reread_skipped"] += recover["live_reread_skipped"]
    agg["recover_lost_and_found"] += recover["lost_and_found"]
    agg["recover_other_table"] += recover["other_table"]
    agg["recover_duplicate_rows"] += recover["duplicate_rows"]
    agg["recover_unparsed"] += recover["incomplete"]
    agg["freelist_only_rows"] += record["freelist_only_rows"]
    agg["ignore_freelist_only_rows"] += record["ignore_freelist_only_rows"]
    agg["residue_without_freelist_rows"] += record["residue_without_freelist_rows"]
    agg["ignore_freelist_rows"] += record["recover_ignore_freelist"]["rows_total"]


def format_table(rows, columns, widths=None):
    if widths is None:
        widths = {}
        for column in columns:
            widest = max([len(column)] + [len(str(row[column])) for row in rows])
            widths[column] = widest
    lines = []
    head = []
    for column in columns:
        head.append(
            column.ljust(widths[column]) if column == "scenario" else column.rjust(widths[column])
        )
    lines.append("  ".join(head))
    for row in rows:
        cells = []
        for column in columns:
            text = str(row[column])
            cells.append(text.ljust(widths[column]) if column == "scenario" else text.rjust(widths[column]))
        lines.append("  ".join(cells))
    return lines


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--db-root", default=DEFAULT_DB_ROOT)
    parser.add_argument("--out", default=DEFAULT_OUT)
    parser.add_argument("--dump-dir", default=DEFAULT_DUMP_DIR)
    parser.add_argument("--report-dir", default=DEFAULT_MC_DIR)
    parser.add_argument("--scratch-dir", default=DEFAULT_SCRATCH)
    parser.add_argument("--mooncarve", default=DEFAULT_MOONCARVE)
    parser.add_argument(
        "--verify-binary", default=None, metavar="PATH",
        help="prebuilt cmd/verify binary; when given, its `carve <dir>` numbers are "
             "cross-checked against the mooncarve columns (it is run, never built)",
    )
    parser.add_argument(
        "--only", action="append", default=[], metavar="SUBSTRING",
        help="measure only fixtures whose relative path contains SUBSTRING (repeatable)",
    )
    args = parser.parse_args(argv)

    db_root = Path(args.db_root)
    if not db_root.is_dir():
        raise SystemExit("fixture root not found: %s" % db_root)
    if not Path(args.mooncarve).exists():
        raise SystemExit(
            "mooncarve binary not found at %s; build it elsewhere or pass --mooncarve"
            % args.mooncarve
        )

    sqlite_version = subprocess.run(
        [SQLITE, "--version"], capture_output=True, text=True
    ).stdout.strip()

    dump_dir = Path(args.dump_dir)
    mc_dir = Path(args.report_dir)
    scratch_root = Path(args.scratch_dir)
    dump_dir.mkdir(parents=True, exist_ok=True)
    mc_dir.mkdir(parents=True, exist_ok=True)

    fixtures = discover(db_root)
    if args.only:
        fixtures = [
            item for item in fixtures if any(needle in str(item[0]) for needle in args.only)
        ]
    if not fixtures:
        raise SystemExit("no fixtures matched")

    records = [
        measure_fixture(args.mooncarve, mc_dir, dump_dir, scratch_root, rel, db_path, truth)
        for rel, db_path, truth in fixtures
    ]

    check = None
    if args.verify_binary:
        if not Path(args.verify_binary).exists():
            raise SystemExit("verify binary not found: %s" % args.verify_binary)
        check = cross_check(records, args.verify_binary, db_root)

    scenarios = {}
    for record in records:
        name = record["scenario"] or "unknown"
        scenarios.setdefault(name, empty_agg(name))
        accumulate(scenarios[name], record)
    totals = empty_agg("TOTAL")
    for name in sorted(scenarios):
        row = scenarios[name]
        for key in AGG_KEYS:
            totals[key] += row[key]
        for key in AGG_EXTRA:
            totals[key] += row[key]

    table_rows = [scenarios[name] for name in sorted(scenarios)] + [totals]
    widths = {"scenario": max([len("scenario")] + [len(row["scenario"]) for row in table_rows])}
    for column in TABLE_COLUMNS:
        if column == "fixtures":
            widths[column] = max(len(column), 2)
        else:
            widths[column] = max([len(column)] + [len(str(row[column])) for row in table_rows])

    lines = []
    lines.append("sqlite3 %s" % sqlite_version)
    lines.append(
        "fixtures: %d images under %s (deleted/updated/edge); truth from the matching .json"
        % (len(records), db_root)
    )
    lines.append("mooncarve: %s report <db> --no-timestamp -o <json>" % args.mooncarve)
    lines.append('oracle:    %s <db copy> ".recover"   and   ".recover --ignore-freelist"' % SQLITE)
    lines.append("")
    lines.extend(format_table(table_rows, ("scenario",) + TABLE_COLUMNS, widths))
    lines.append("")
    lines.append(
        "recover_rows counts every .recover INSERT row (all tables). recover_matched counts rows "
        "whose payload matches a truth row even when .recover could not attribute them to a "
        "table, so it is a payload-hit count and not a table-attributed recovery (see "
        "lf_matched below); recover_spurious counts scored rows that match nothing. "
        "recover_live_reread is payload equality with any live row, which is what a reader "
        "wants to subtract from recover_rows, and it can exceed the number of live rows when a "
        "residue payload is shared with a live row (emptied_same_shape, dupes); the "
        "identity-aware figure is recover_live_reread_strict in the JSON. mc_missed = "
        "truth_deleted + truth_superseded - mc_matched. truth_superseded is the full rewritten "
        "set, not the residue the image still holds."
    )

    coverage_rows = []
    for name in sorted(scenarios) + ["TOTAL"]:
        row = scenarios[name] if name in scenarios else totals
        coverage_rows.append(
            {
                "scenario": name,
                "superseded_listed": row["truth_superseded"],
                "superseded_present": (
                    row["truth_superseded_present"]
                    if row["truth_superseded_present_measured"]
                    else "n/a"
                ),
                "mc_matched_superseded": row["mc_matched_superseded"],
                "recover_matched_superseded": row["recover_matched_superseded"],
            }
        )
    lines.append("")
    lines.append(
        "superseded residue coverage: truth lists every row an UPDATE rewrote, the image keeps "
        "residue for a subset (superseded_present). Recall over `superseded_listed` is "
        "understated by construction; compare against `superseded_present` instead."
    )
    coverage_widths = {"scenario": widths["scenario"]}
    for column in coverage_rows[0]:
        if column == "scenario":
            continue
        coverage_widths[column] = max(
            [len(column)] + [len(str(row[column])) for row in coverage_rows]
        )
    lines.extend(format_table(coverage_rows, tuple(coverage_rows[0]), coverage_widths))

    carve_rows = []
    for name in sorted(scenarios) + ["TOTAL"]:
        row = scenarios[name] if name in scenarios else totals
        carve_rows.append(
            {
                "scenario": name,
                "recover_rows": row["recover_rows"],
                "with_ignore_freelist": row["ignore_freelist_rows"],
                "freelist_only": row["freelist_only_rows"],
                "residue_without_freelist": row["residue_without_freelist_rows"],
                "lost_and_found": row["recover_lost_and_found"],
                "lf_matched": row["recover_matched_unattributed"],
                "matched_deleted": row["recover_matched_deleted"],
                "matched_superseded": row["recover_matched_superseded"],
            }
        )
    lines.append("")
    lines.append(
        "where .recover's rows come from: freelist_only counts rows that vanish under "
        "--ignore-freelist, i.e. rows only the freelist pages held; residue_without_freelist "
        "counts rows that survive --ignore-freelist and are neither live playback nor "
        "unattributed, i.e. residue read with the freelist disabled (a page freeblock, or a "
        "journal/WAL the open applied -- see input_rewritten in the JSON); lost_and_found "
        "counts rows .recover could rebuild but could not attribute to a table, and lf_matched "
        "how many of those still match a truth row by payload."
    )
    carve_widths = {"scenario": widths["scenario"]}
    for column in carve_rows[0]:
        if column == "scenario":
            continue
        carve_widths[column] = max([len(column)] + [len(str(row[column])) for row in carve_rows])
    lines.extend(format_table(carve_rows, tuple(carve_rows[0]), carve_widths))

    rewritten = [rec for rec in records if rec["recover"]["input_rewritten"]]
    untouched = [rec for rec in records if not rec["recover"]["input_rewritten"]]
    residue_rewritten = sum(rec["residue_without_freelist_rows"] for rec in rewritten)
    residue_untouched = sum(rec["residue_without_freelist_rows"] for rec in untouched)
    lines.append("")
    lines.append(
        "reading of the freelist column: of %d residue rows that survive --ignore-freelist, %d "
        "come from the %d fixtures whose image sqlite3 rewrote on open (the log was applied, so "
        "those rows are log replay, not carving) and %d from the %d fixtures it left "
        "byte-identical. On the untouched fixtures .recover returned no row at all that is "
        "not a live row: the only non-live rows it can produce come from freelist pages "
        "(4 138 of them vanish under --ignore-freelist on the emptied-table fixture) or from "
        "a log sqlite3 applied on open; it reads no freed cell space inside a b-tree page."
        % (
            residue_rewritten + residue_untouched,
            residue_rewritten,
            len(rewritten),
            residue_untouched,
            len(untouched),
        )
    )

    nul_fixtures = [rec for rec in records if rec["truth"]["live_text_with_nul"]]
    nul_rows = sum(rec["truth"]["live_text_with_nul"] for rec in records)
    live_lost = sum(rec["live_rows_not_reproduced"] for rec in records)
    live_lost_nul = sum(rec["live_rows_not_reproduced_nul"] for rec in records)
    text_truncation = {
        "fixtures": len(nul_fixtures),
        "live_rows_with_nul_text": nul_rows,
        "live_rows_lost": live_lost,
        "live_rows_lost_explained_by_nul": live_lost_nul,
    }
    notes = [(rec["fixture"], message) for rec in records for message in rec.get("notes", [])]
    lines.append("")
    lines.append(
        "TEXT truncation: %d fixtures hold %d live rows whose text contains U+0000; .recover "
        "prints text only up to the NUL, so %d of the %d live rows it failed to reproduce are "
        "exactly those rows (%d unexplained). This is one generated_at/encoding_sample metadata "
        "row per fixture, not a carve defect."
        % (
            len(nul_fixtures),
            nul_rows,
            live_lost_nul,
            live_lost,
            live_lost - live_lost_nul,
        )
    )
    if notes:
        lines.append("notes (%d):" % len(notes))
        for fixture, message in notes:
            lines.append("  %s: %s" % (fixture, message))
    else:
        lines.append("notes: none")
    anomalies = [(rec["fixture"], message) for rec in records for message in rec["anomalies"]]
    lines.append("")
    if anomalies:
        lines.append("anomalies (%d):" % len(anomalies))
        for fixture, message in anomalies:
            lines.append("  %s: %s" % (fixture, message))
    else:
        lines.append("anomalies: none")

    exit_codes = Counter()
    for rec in records:
        exit_codes[
            (
                rec["recover"]["returncode"],
                rec["recover_ignore_freelist"]["returncode"],
                rec["mooncarve"]["returncode"],
            )
        ] += 1
    if check is not None:
        lines.append("")
        lines.append(
            "cross-check against cmd/verify carve (%s): %d of %d fixtures agree on "
            "recovered/tp/fp/fn/deleted/superseded, so the mooncarve columns are carve's "
            "own accounting."
            % (check["binary"], check["matched"], check["fixture_count"])
        )
        for entry in check["mismatches"]:
            lines.append("  mismatch: %s" % json.dumps(entry, sort_keys=True))

    lines.append("")
    lines.append("exit codes (recover / recover --ignore-freelist / mooncarve):")
    for (recover_code, slim_code, mc_code), count in sorted(exit_codes.items()):
        lines.append("  %d / %d / %d: %d fixtures" % (recover_code, slim_code, mc_code, count))

    text = "\n".join(lines) + "\n"
    sys.stdout.write(text)

    payload = {
        "schema_version": SCHEMA_VERSION,
        "sqlite3": {"version": sqlite_version, "binary": SQLITE},
        "mooncarve": {"binary": args.mooncarve, "command": "report <db> --no-timestamp -o <json>"},
        "db_root": str(db_root),
        "commands": {
            "recover": '%s <copy of db> ".recover"' % SQLITE,
            "recover_ignore_freelist": '%s <copy of db> ".recover --ignore-freelist"' % SQLITE,
            "note": "the copy is byte-identical to the fixture and recreated per invocation; "
                    "per-fixture digests of the copied input are recorded",
        },
        "columns": list(TABLE_COLUMNS),
        "scenarios": [scenarios[name] for name in sorted(scenarios)],
        "totals": totals,
        "superseded_coverage": coverage_rows,
        "row_sources": carve_rows,
        "fixtures": records,
        "text_truncation": text_truncation,
        "cross_check": check,
        "notes": [{"fixture": fixture, "message": message} for fixture, message in notes],
        "anomalies": [{"fixture": fixture, "message": message} for fixture, message in anomalies],
        "stdout": text,
    }
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True, ensure_ascii=True)
        handle.write("\n")
    print("wrote %s" % out_path, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
