#!/usr/bin/env python3
"""Measure mooncarve against the Nemetz SQLite Forensic Corpus (L2).

The generated fixtures in `tests/fixtures/gen.py` are L1: controlled, but made by
the same engine the tool is written against, so they cannot prove the tool is not
grading its own homework. The SQLite Forensic Corpus (Nemetz, Schmitt, Freiling;
FAU Erlangen-Nuremberg; CC0) is L2: 141 databases built by a third party, each
with an XML answer key that marks every row as live or deleted and repeats the
column contents.

This script downloads the corpus at a pinned commit, turns each answer key into
typed rows, runs `cmd/mooncarve` on every database, and prints one row per
category with precision and recall against that key. It is deliberately a
separate Python driver, the same way `gen.py` is: the MoonBit side owns
reading and carving, the Python side owns the oracle. `moon run cmd/verify --
carve` still owns the L1 truth and the identity-aware live-reread gate.

Usage:
    python3 tests/corpus/nemetz.py [--out DIR] [--mooncarve BIN] [--json FILE]
                                   [--corpus DIR] [--no-fetch]

Exit codes: 0 nothing to report, 1 a gate failed (a live row re-reported, a
database that should have parsed raised, or a key that disagrees with itself),
2 bad arguments.

What is compared, and what is not
----------------------------------
* A recovered record is a true positive when its payload equals a deleted row of
  the same table in the answer key; the key is a multiset, so each truth row is
  consumed once. A record is a live reread when its payload equals a row the key
  says is live. The remainder is spurious.
* The answer key carries no rowid (the corpus tables mostly use plain
  `INT` columns, not `INTEGER PRIMARY KEY`), so the live check here is
  payload-equality, which is stricter than the identity-aware rule
  `cmd/verify carve` applies to L1. A duplicate payload shared by a deleted and a
  live row therefore counts as a reread here even when the rowid proves it is
  not; the corpus has no such pair, and the L1 harness owns the exact rule.
* Rows of a table the key marks deleted (categories 0A, 0B) are counted under
  `table_deleted_rows`, not in the row-level denominator: the corpus records the
  deletion at table level, and mooncarve refuses to attribute a freed page to a
  table that no longer exists. Publishing that as recall would compare the tool
  against a claim the key does not make per row.
* Categories 11-19 are the anti-forensic extension: files that deliberately do
  not conform to the format. Their keys describe the logical content, so any
  record recovered from them is counted as spurious or as a live reread. They
  also carry the robustness claim: no analysis may abort.
"""

import argparse
import hashlib
import json
import re
import struct
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

CORPUS_REPO = "compositionsystems/sqlite-forensic-corpus"
CORPUS_COMMIT = "b58e1263d5fbefb965cedf3b8e8995fb0d190212"
CORPUS_SHA256 = "0889208539ef5490b22d1cdbb75df0d71dcdbca466595d04626f6203526388fd"
CORPUS_DIR = f"sqlite-forensic-corpus-{CORPUS_COMMIT}/sqlite_forensic_corpus_v2.0"
# The second corpus release is a superset: the 77 v1 files are byte-identical
# to their v2 counterparts, and 64 anti-forensic variants are added.
DEFAULT_OUT = Path("tests/fixtures/data/nemetz")

# Category labels from the corpus README. The gate below keys off `malformed`:
# a category that is *meant* to be malformed may exit 2 or 3, everything else
# must parse.
CATEGORIES = {
    "01": ("weird table names", False),
    "02": ("encapsulated column definitions", False),
    "03": ("SQL separators and keywords", False),
    "04": ("UTF character sets", False),
    "05": ("trigger, views and indices", False),
    "06": ("virtual and temporary tables", False),
    "07": ("fragmented contents", False),
    "08": ("reserved bytes per page", False),
    "09": ("pointer-map page", False),
    "0A": ("deleted tables", False),
    "0B": ("overwritten tables", False),
    "0C": ("deleted records", False),
    "0D": ("overwritten records", False),
    "0E": ("deleted overflow pages", False),
    "11": ("anti-forensic: root page pointers", True),
    "12": ("anti-forensic: left child page pointers", True),
    "13": ("anti-forensic: overflow page chains", True),
    "14": ("anti-forensic: cell pointer array", True),
    "15": ("anti-forensic: cell metadata and serial types", True),
    "16": ("anti-forensic: zero-terminated contents", True),
    "17": ("anti-forensic: freeblock structures", True),
    "18": ("anti-forensic: freelist trunks", True),
    "19": ("anti-forensic: database size", True),
}

# ---------------------------------------------------------------------------
# Fetch


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fetch(out_dir, no_fetch):
    """Return the corpus root, downloading the pinned archive if needed.

    The archive hash is pinned so a corpus that silently changes cannot make two
    runs of this script incomparable, and the extracted tree is reused when the
    marker matches.
    """
    marker = out_dir / ".pinned"
    root = out_dir / CORPUS_DIR
    if marker.is_file() and marker.read_text(encoding="utf-8").strip() == CORPUS_SHA256:
        (out_dir / "root.txt").write_text(str(root) + "\n", encoding="utf-8")
        return root
    if no_fetch:
        raise SystemExit(
            f"corpus missing at {out_dir} and --no-fetch was given; run once with network"
        )
    out_dir.mkdir(parents=True, exist_ok=True)
    archive = out_dir / "corpus.zip"
    url = f"https://codeload.github.com/{CORPUS_REPO}/zip/{CORPUS_COMMIT}"
    print(f"fetching {url}", file=sys.stderr)
    with urllib.request.urlopen(url) as response:
        archive.write_bytes(response.read())
    actual = sha256_of(archive)
    if actual != CORPUS_SHA256:
        raise SystemExit(
            f"corpus archive changed: expected {CORPUS_SHA256}, got {actual}"
        )
    with zipfile.ZipFile(archive) as bundle:
        bundle.extractall(out_dir)
    marker.write_text(CORPUS_SHA256 + "\n", encoding="utf-8")
    (out_dir / "root.txt").write_text(str(root) + "\n", encoding="utf-8")
    archive.unlink()
    return root


# ---------------------------------------------------------------------------
# SQL literals


class KeyError_(Exception):
    """The answer key disagrees with itself; reported, never guessed past."""


def _scan(text, separator=None, groups=False):
    """Split SQL text outside quotes and parentheses.

    One scanner for all three uses, because each of them needs the same two
    rules: a quoted string keeps its commas, semicolons and parentheses, and a
    doubled quote (`''`) inside a string is an escaped quote, not the end of it.
    With `groups=True` the result is the contents of each top-level parenthesis
    group instead of the text between separators.
    """
    parts = []
    current = []
    quote = None
    depth = 0
    start = None
    index = 0
    while index < len(text):
        char = text[index]
        if quote is not None:
            current.append(char)
            if char == quote:
                if index + 1 < len(text) and text[index + 1] == quote:
                    current.append(char)
                    index += 2
                    continue
                quote = None
            index += 1
            continue
        if char in "'\"":
            quote = char
            current.append(char)
        elif char == "[":
            quote = "]"
            current.append(char)
        elif char == "(":
            if groups and depth == 0:
                start = len(current) + 1
            depth += 1
            current.append(char)
        elif char == ")":
            depth = max(0, depth - 1)
            current.append(char)
            if groups and depth == 0 and start is not None:
                parts.append("".join(current[start:-1]))
                current = []
                start = None
        elif separator is not None and char == separator and depth == 0:
            parts.append("".join(current))
            current = []
        else:
            current.append(char)
        index += 1
    if not groups:
        parts.append("".join(current))
    return parts


def split_statements(text):
    """Split a SQL script on top-level semicolons."""
    return [part.strip() for part in _scan(text, separator=";") if part.strip()]


def unquote(identifier):
    """Unquote one SQL identifier (`'x'`, `"x"`, `` `x` ``, `[x]`) or a literal."""
    text = identifier.strip()
    if len(text) >= 2 and text[0] in "'\"`" and text[-1] == text[0]:
        return text[1:-1].replace(text[0] * 2, text[0])
    if len(text) >= 2 and text[0] == "[" and text[-1] == "]":
        return text[1:-1]
    return text


def split_top_level(text, separator=","):
    """Split on a separator outside quotes and parentheses."""
    return [part.strip() for part in _scan(text, separator=separator) if part.strip()]


def parse_literal(token):
    """One SQL literal to the report's `[type, value]` encoding.

    `real` is the big-endian IEEE-754 bit pattern in hex, exactly the form the
    report writes, so a double never has to be compared as a printed decimal.
    """
    text = token.strip()
    lowered = text.lower()
    if lowered == "null":
        return ["null"]
    if lowered.startswith("x'") and text.endswith("'"):
        return ["blob", text[2:-1].lower()]
    if lowered.startswith("x\"") and text.endswith('"'):
        return ["blob", text[2:-1].lower()]
    if len(text) >= 2 and text[0] == "'" and text[-1] == "'":
        return ["text", text[1:-1].replace("''", "'")]
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        # SQLite accepts a double-quoted string in a VALUES list; the corpus
        # uses it in the trigger category.
        return ["text", text[1:-1].replace('""', '"')]
    if re.fullmatch(r"[+-]?\d+", text):
        return ["integer", str(int(text))]
    if re.fullmatch(r"[+-]?(\d+\.\d*|\.\d+|\d+)([eE][+-]?\d+)?", text):
        return ["real", struct.pack(">d", float(text)).hex()]
    raise KeyError_(f"not a literal: {text!r}")


def parse_value_list(body):
    """`(1, 'a', NULL)` — the text between the parentheses — to a row of literals."""
    return [parse_literal(token) for token in split_top_level(body)]


def parse_insert(statement):
    """Return `(table, columns | None, rows)` for an INSERT statement."""
    head = re.match(
        r"^\s*INSERT\s+(?:OR\s+\w+\s+)?INTO\s+(.+?)\s*(?:\((.*?)\))?\s*VALUES\s*(.+)$",
        statement,
        re.S | re.I,
    )
    if not head:
        return None
    table = unquote(head.group(1))
    columns = None if head.group(2) is None else [unquote(name) for name in split_top_level(head.group(2))]
    values_text = head.group(3)
    return table, columns, [parse_value_list(row) for row in _scan(values_text, groups=True)]


def parse_scripts(sql_text):
    """`{table: (columns | None, rows)}` from a corpus `.sql` script.

    A table can be filled by more than one INSERT (the scripts delete rows
    between inserts), so rows accumulate in order; a later INSERT with a
    different column list replaces the entry instead of mixing shapes.
    """
    inserts = {}
    for statement in split_statements(sql_text):
        if not re.match(r"^\s*INSERT\b", statement, re.I):
            continue
        parsed = parse_insert(statement)
        if parsed is None:
            continue
        table, columns, rows = parsed
        if table in inserts and inserts[table][0] == columns:
            inserts[table][1].extend(rows)
        else:
            inserts[table] = (columns, rows)
    return inserts


# ---------------------------------------------------------------------------
# Answer keys


def strip_control(text):
    return "".join(char for char in text if char.isprintable() or char in "\t")


def key_path(db, suffix):
    """The answer key next to a database; the anti-forensic files share theirs."""
    return db.with_name(db.stem.replace("_antifor", "") + suffix)


def parse_key(db):
    """One database's XML key plus the typed rows from its `.sql` script.

    The XML marks rows deleted and repeats every column's content as text; the
    `.sql` script holds the same rows as SQL literals, which carry the storage
    class. The two are zipped by position after checking that they agree. When
    they do not — a trigger rewrote a row, or the script continues past the
    delete — the table falls back to the key's text alone and is marked
    `typed: False`: a numeric string can then no longer be pinned to integer or
    to text, which weakens the match, so the count is reported instead of hidden.
    """
    import xml.etree.ElementTree as ET

    xml_path = key_path(db, ".xml")
    sql_path = key_path(db, ".sql")
    if not xml_path.is_file() or not sql_path.is_file():
        raise KeyError_(f"no answer key next to {db.name}")
    try:
        root = ET.parse(xml_path).getroot()
    except ET.ParseError as error:
        raise KeyError_(f"{xml_path.name}: {error}") from None
    inserts = parse_scripts(sql_path.read_text(encoding="utf-8", errors="replace"))
    tables = []
    for element in root.findall("element"):
        meta = element.find("meta")
        if meta is None or meta.findtext("type") != "table":
            continue
        name = strip_control(meta.findtext("name") or "")
        deleted_table = (meta.findtext("deleted") or "").strip().lower() == "true"
        columns = [
            strip_control(column.findtext("meta/name") or "")
            for column in element.findall("./sql/columnDefinition")
        ]
        declared = {
            strip_control(column.findtext("meta/name") or ""): (
                column.findtext("meta/attribute") or ""
            )
            for column in element.findall("./sql/columnDefinition")
        }
        xml_rows = []
        for row in element.findall("./entries/row"):
            contents = {}
            for column in row.findall("column"):
                contents[strip_control(column.findtext("name") or "")] = column.findtext(
                    "content"
                )
            xml_rows.append((row.get("deleted") == "1", contents))
        rows, typed = typed_rows(name, columns, xml_rows, inserts.get(name), declared)
        tables.append(
            {
                "name": name,
                "deleted_table": deleted_table,
                "columns": columns if columns else list(rows[0][1].keys()) if rows else [],
                "rows": rows,
                "typed": typed,
            }
        )
    return tables


def typed_rows(name, columns, xml_rows, insert, declared):
    """Zip the key's rows with the script's literals, or fall back to text only.

    The script is the *insert* text, not the stored bytes: SQLite applies column
    affinity on the way in, so a `'85465'` inserted into an `INT UNSIGNED`
    column is stored and read back as the integer 85465. The declared type from
    the key's own column definitions is what lets the harness reproduce that,
    and without it a value-level comparison would call a true match spurious.
    """
    if insert is None:
        return xml_only_rows(columns, xml_rows), False
    insert_columns, sql_rows = insert
    names = columns if insert_columns is None else insert_columns
    if len(sql_rows) != len(xml_rows):
        return xml_only_rows(columns or names, xml_rows), False
    rows = []
    for index, ((deleted, contents), literals) in enumerate(zip(xml_rows, sql_rows)):
        if len(literals) != len(names):
            return xml_only_rows(columns or names, xml_rows), False
        typed = {}
        for column_name, literal in zip(names, literals):
            literal = apply_affinity(literal, affinity(declared.get(column_name, "")))
            expected = contents.get(column_name)
            if expected is not None and not content_agrees(literal, expected):
                return xml_only_rows(columns or names, xml_rows), False
            typed[column_name] = literal
        rows.append((deleted, typed))
    return rows, True


def affinity(declared):
    """SQLite's column affinity rules, from the declared type text."""
    kind = declared.strip().upper()
    if "INT" in kind:
        return "integer"
    if "CHAR" in kind or "CLOB" in kind or "TEXT" in kind:
        return "text"
    if "BLOB" in kind or kind == "":
        return "blob"
    if "REAL" in kind or "FLOA" in kind or "DOUB" in kind:
        return "real"
    return "numeric"


def apply_affinity(literal, affinity_kind):
    """The stored value a literal becomes under a column's affinity."""
    kind = literal[0]
    if kind == "text":
        text = literal[1].strip()
        if affinity_kind == "text":
            return literal
        if re.fullmatch(r"[+-]?\d+", text):
            return ["integer", str(int(text))]
        if re.fullmatch(r"[+-]?(\d+\.\d*|\.\d+|\d+)([eE][+-]?\d+)?", text):
            return ["real", struct.pack(">d", float(text)).hex()]
        return literal
    if kind == "integer" and affinity_kind == "text":
        return ["text", literal[1]]
    if kind == "integer" and affinity_kind == "real":
        return ["real", struct.pack(">d", float(int(literal[1]))).hex()]
    return literal


def xml_only_rows(columns, xml_rows):
    """Truth rows whose storage class is unknown: `("?", content)` per column."""
    names = list(columns)
    if not names and xml_rows:
        names = list(xml_rows[0][1].keys())
    return [
        (deleted, {name: ("?", contents.get(name)) for name in names})
        for deleted, contents in xml_rows
    ]


def content_agrees(literal, content):
    """Whether an XML `<content>` matches the typed literal it is paired with."""
    kind, value = literal[0], literal[1] if len(literal) > 1 else ""
    if kind == "null":
        return content is None or content.strip() == ""
    if content is None:
        return False
    if kind == "integer":
        try:
            return int(content) == int(value)
        except ValueError:
            return False
    if kind == "real":
        try:
            return float(content) == struct.unpack(">d", bytes.fromhex(value))[0]
        except ValueError:
            return False
    if kind == "text":
        return content == value
    if kind == "blob":
        return content.lower() == value
    return False


def render(literal):
    kind = literal[0]
    value = literal[1] if len(literal) > 1 else ""
    if kind == "null":
        return "NULL"
    if kind == "real":
        return repr(struct.unpack(">d", bytes.fromhex(value))[0])
    return value


# ---------------------------------------------------------------------------
# Report and metrics


def run_report(cli, db, out_path):
    """Analyse one database. Returns `(report | None, exit code, stderr)`."""
    command = [str(part) for part in cli] + [
        "report",
        str(db),
        "--no-timestamp",
        "-o",
        str(out_path),
    ]
    finished = subprocess.run(command, capture_output=True, text=True)
    report = None
    if finished.returncode == 0 and out_path.is_file():
        try:
            report = json.loads(out_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            report = None
    return report, finished.returncode, finished.stderr.strip()


def table_schema(db):
    """`{table: (column names, rowid alias index | None)}` from a live database.

    Read through Python's `sqlite3` because the corpus DDL is deliberately
    hostile (weird names, quoted keywords); the engine's own parser is the only
    reliable reader here, and this is oracle-side code, not the tool. When the
    anti-forensic file defeats the engine, the caller falls back to the key's
    column order and no rowid comparison.
    """
    import sqlite3

    connection = None
    try:
        connection = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        schema = {}
        rows = connection.execute(
            "select name, type from sqlite_schema where type in ('table')"
        ).fetchall()
        for name, _kind in rows:
            quoted = '"' + name.replace('"', '""') + '"'
            try:
                info = connection.execute(f"pragma table_info({quoted})").fetchall()
            except sqlite3.DatabaseError:
                continue
            columns = [row[1] for row in info]
            alias = None
            for index, row in enumerate(info):
                # `INTEGER PRIMARY KEY` is the rowid under another name, and the
                # record stores NULL there; the value is the cell's rowid.
                if len(row) > 5 and row[5] and (row[2] or "").strip().upper() == "INTEGER":
                    alias = index
            schema[name] = (columns, alias)
        return schema
    except sqlite3.DatabaseError:
        return {}
    finally:
        if connection is not None:
            connection.close()


def pairs_of(table, typed, include_alias=True):
    """A truth row's payload in schema column order, skipping the rowid alias."""
    pairs = []
    for index, name in enumerate(table["columns"]):
        if index == table.get("alias") and not include_alias:
            continue
        value = typed.get(name)
        if value is not None:
            pairs.append(value)
    return pairs


def column_matches(pair, value):
    """One recovered column against one truth column (possibly untyped)."""
    if value[0] != "?":
        return list(pair) == value
    return matches_content(pair, value[1])


def matches_content(pair, content):
    """A recovered `[type, value]` against the answer key's text for that column.

    Used only for keys that fell back to text (a trigger rewrote a row), where a
    numeric string could have been stored either as a number or as text.
    """
    kind = pair[0]
    value = pair[1] if len(pair) > 1 else ""
    if content is None:
        return kind == "null"
    if kind == "null":
        return content.strip() == ""
    if kind == "integer":
        try:
            return int(content.strip()) == int(value)
        except ValueError:
            return False
    if kind == "real":
        try:
            return float(content.strip()) == struct.unpack(">d", bytes.fromhex(value))[0]
        except ValueError:
            return False
    if kind == "text":
        return content == value
    if kind == "blob":
        return content.lower() == value
    return False


def row_matches(table, typed, pairs):
    """Whether a recovered payload is this truth row's payload, column by column."""
    position = 0
    for index, name in enumerate(table["columns"]):
        if index == table.get("alias"):
            continue
        value = typed.get(name)
        if value is None:
            continue
        if position >= len(pairs) or not column_matches(pairs[position], value):
            return False
        position += 1
    return position == len(pairs)


def rowid_of(table, typed):
    """The rowid a truth row stands for, when the schema's alias column is in it."""
    alias = table.get("alias")
    if alias is None:
        return None
    value = typed.get(table["columns"][alias])
    if value is not None and value[0] == "integer":
        return int(value[1])
    return None


def match_without_table(pairs, by_name, deleted_rows, live_rows, used):
    """Payload-only match for a row a tool could not attribute to a table.

    `.recover` parks rows it cannot attribute in `lost_and_found`. The question
    this comparison asks is whether the bytes were reached, so the payload is
    tried against every table's truth; the table name is not evidence the tool
    failed to keep, it is a thing the tool did not have. A rowid alias column is
    not stored in the record, so a payload is also tried with one column removed —
    without knowing the table, its position can only be guessed across all of them.
    """
    for name, table in by_name.items():
        candidates = [pairs]
        alias = table["alias"]
        if alias is not None and alias < len(pairs):
            candidates.append(pairs[:alias] + pairs[alias + 1 :])
        for _deleted, typed in live_rows[name]:
            if any(row_matches(table, typed, candidate) for candidate in candidates):
                return "live"
    for name, table in by_name.items():
        candidates = [pairs]
        alias = table["alias"]
        if alias is not None and alias < len(pairs):
            candidates.append(pairs[:alias] + pairs[alias + 1 :])
        for index, (_deleted, typed) in enumerate(deleted_rows[name]):
            if used[name][index]:
                continue
            if any(row_matches(table, typed, candidate) for candidate in candidates):
                used[name][index] = True
                return "deleted"
    return "none"


def score(report, tables, schema, unattributed=None):
    """Fold one report against its key.

    A truth row is consumed at most once, so precision is not flattered by a
    duplicate payload. The invariant is checked first and for every record: a
    record whose payload equals a row the key calls live is a reread, never a
    deletion, whatever the deleted multiset would otherwise say.
    """
    result = {
        "deleted": 0,
        "table_deleted_rows": 0,
        "untyped_tables": 0,
        "recovered": 0,
        "matched": 0,
        "spurious": 0,
        "missed": 0,
        "live_reread": 0,
        "unknown_table": 0,
        "unattributed": 0,
        "unattributed_matched": 0,
        "rowid_checked": 0,
        "rowid_unverified": 0,
    }
    prepared = []
    for table in tables:
        columns, alias = schema.get(table["name"], (table["columns"], None))
        prepared.append(
            {
                "name": table["name"],
                "columns": columns,
                "alias": alias,
                "rows": table["rows"],
            }
        )
        result["deleted"] += sum(1 for deleted, _ in table["rows"] if deleted)
        if table["deleted_table"]:
            result["table_deleted_rows"] += len(table["rows"])
        if not table.get("typed", True):
            result["untyped_tables"] += 1
    by_name = {table["name"]: table for table in prepared}
    if "recovered" not in report:
        return result
    deleted_rows = {name: [row for row in table["rows"] if row[0]] for name, table in by_name.items()}
    live_rows = {
        name: [row for row in table["rows"] if not row[0]] for name, table in by_name.items()
    }
    used = {
        name: [False] * len(rows) for name, rows in deleted_rows.items()
    }
    for record in report["recovered"]:
        result["recovered"] += 1
        table = by_name.get(record.get("table"))
        if table is None:
            if unattributed is not None and record.get("table") == unattributed:
                result["unattributed"] += 1
                pairs = list(record["columns"])
                verdict = match_without_table(
                    pairs, by_name, deleted_rows, live_rows, used
                )
                if verdict == "live":
                    result["live_reread"] += 1
                elif verdict == "deleted":
                    result["matched"] += 1
                    result["unattributed_matched"] += 1
                else:
                    result["spurious"] += 1
                continue
            result["unknown_table"] += 1
            continue
        pairs = list(record["columns"])
        if table["alias"] is not None and table["alias"] < len(pairs):
            del pairs[table["alias"]]
        name = table["name"]
        if any(row_matches(table, typed, pairs) for _deleted, typed in live_rows[name]):
            result["live_reread"] += 1
            continue
        matched = False
        for index, (_deleted, typed) in enumerate(deleted_rows[name]):
            if used[name][index] or not row_matches(table, typed, pairs):
                continue
            truth_rowid = rowid_of(table, typed)
            record_rowid = record.get("rowid")
            if (
                truth_rowid is not None
                and record_rowid is not None
                and int(record_rowid) != truth_rowid
            ):
                # Same payload under another rowid: this row is not that row.
                continue
            used[name][index] = True
            result["matched"] += 1
            if truth_rowid is None or record_rowid is None:
                result["rowid_unverified"] += 1
            else:
                result["rowid_checked"] += 1
            matched = True
            break
        if not matched:
            result["spurious"] += 1
    result["missed"] = result["deleted"] - result["matched"]
    return result


# ---------------------------------------------------------------------------
# Main


def discover(corpus_root):
    """Every `.db` with an answer key, grouped by category directory."""
    found = []
    for path in sorted(corpus_root.rglob("*.db")):
        category = path.parent.name
        if category not in CATEGORIES:
            continue
        found.append((category, path))
    return found


def fraction(numerator, denominator):
    return "n/a" if denominator == 0 else f"{100.0 * numerator / denominator:.1f}%"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT, help="corpus cache")
    parser.add_argument(
        "--corpus", type=Path, default=None, help="use an extracted corpus tree instead"
    )
    parser.add_argument("--no-fetch", action="store_true", help="never download")
    parser.add_argument(
        "--mooncarve",
        default=None,
        help="report CLI to run (default: the native build, else `moon run cmd/mooncarve --`)",
    )
    parser.add_argument("--json", type=Path, default=None, help="write the table as JSON")
    args = parser.parse_args(argv)

    if args.corpus is not None:
        corpus_root = args.corpus
    else:
        corpus_root = fetch(args.out.resolve(), args.no_fetch)
    if not corpus_root.is_dir():
        raise SystemExit(f"no corpus at {corpus_root}")

    if args.mooncarve is not None:
        cli = [args.mooncarve]
    else:
        candidate = Path("_build/native/debug/build/cmd/mooncarve/mooncarve.exe")
        cli = [str(candidate)] if candidate.is_file() else ["moon", "run", "cmd/mooncarve", "--"]

    work = args.out / "reports"
    work.mkdir(parents=True, exist_ok=True)
    buckets = {}
    failures = []
    key_failures = []
    details = []
    for category, db in discover(corpus_root):
        bucket = buckets.setdefault(
            category,
            {
                "category": category,
                "label": CATEGORIES[category][0],
                "malformed": CATEGORIES[category][1],
                "files": 0,
                "variants": 0,
                "keys": 0,
                "key_errors": 0,
                "analyzed": 0,
                "analyze_errors": 0,
                "diagnostics": 0,
                "deleted": 0,
                "table_deleted_rows": 0,
                "untyped_tables": 0,
                "recovered": 0,
                "matched": 0,
                "spurious": 0,
                "missed": 0,
                "live_reread": 0,
                "unknown_table": 0,
                "rowid_checked": 0,
                "rowid_unverified": 0,
            },
        )
        bucket["files"] += 1
        variant = db.name.endswith("_antifor.db")
        bucket["variants"] += 1 if variant else 0
        tables = None
        key_error = None
        try:
            tables = parse_key(db)
        except KeyError_ as error:
            key_error = str(error)
        report, code, stderr = run_report(cli, db, work / (db.stem + ".json"))
        if report is None:
            bucket["analyze_errors"] += 1
            # A deliberate malformation may be refused; that is a diagnosis, not
            # a failure. A file that should parse must not raise.
            expected = bucket["malformed"]
            if code in (2, 3) and expected:
                bucket["diagnostics"] += 1
            else:
                failures.append(
                    (category, db.name, f"analysis exit {code}: {stderr[:120]}")
                )
            continue
        if code in (2, 3):
            # The report was written despite a formatted diagnostic stream.
            bucket["diagnostics"] += 1
        bucket["analyzed"] += 1
        bucket["diagnostics"] += len(report.get("diagnostics") or [])
        if key_error is not None:
            # Two XML keys in the corpus are not well-formed (one table name is
            # cut by a raw control character, one file has a mismatched tag).
            # The analysis still ran; the file is counted for robustness only.
            bucket["key_errors"] += 1
            key_failures.append((category, db.name, f"key: {key_error}"))
            continue
        bucket["keys"] += 1
        scores = score(report, tables, table_schema(db))
        for field in (
            "deleted",
            "table_deleted_rows",
            "untyped_tables",
            "recovered",
            "matched",
            "spurious",
            "missed",
            "live_reread",
            "unknown_table",
            "rowid_checked",
            "rowid_unverified",
        ):
            bucket[field] += scores[field]
        details.append(
            {
                "category": category,
                "db": db.name,
                "variant": variant,
                **scores,
                "diagnostics": len(report.get("diagnostics") or []),
            }
        )

    header = (
        "category\tlabel\tfiles\ttruth_deleted\ttable_deleted_rows\trecovered\t"
        "matched\tspurious\tmissed\tprecision\trecall\tlive_reread\t"
        "unknown_table\tuntyped_tables\tanalyze_errors\tkey_errors\tdiagnostics"
    )
    print(header)
    totals = {}
    for category in sorted(buckets):
        bucket = buckets[category]
        for field, value in bucket.items():
            if isinstance(value, int):
                totals[field] = totals.get(field, 0) + value
        print(
            "\t".join(
                [
                    category,
                    bucket["label"],
                    str(bucket["files"]),
                    str(bucket["deleted"]),
                    str(bucket["table_deleted_rows"]),
                    str(bucket["recovered"]),
                    str(bucket["matched"]),
                    str(bucket["spurious"]),
                    str(bucket["missed"]),
                    fraction(bucket["matched"], bucket["matched"] + bucket["spurious"]),
                    fraction(bucket["matched"], bucket["deleted"]),
                    str(bucket["live_reread"]),
                    str(bucket["unknown_table"]),
                    str(bucket["untyped_tables"]),
                    str(bucket["analyze_errors"]),
                    str(bucket["key_errors"]),
                    str(bucket["diagnostics"]),
                ]
            )
        )
    print(
        "\t".join(
            [
                "total",
                "all categories",
                str(totals.get("files", 0)),
                str(totals.get("deleted", 0)),
                str(totals.get("table_deleted_rows", 0)),
                str(totals.get("recovered", 0)),
                str(totals.get("matched", 0)),
                str(totals.get("spurious", 0)),
                str(totals.get("missed", 0)),
                fraction(totals.get("matched", 0), totals.get("matched", 0) + totals.get("spurious", 0)),
                fraction(totals.get("matched", 0), totals.get("deleted", 0)),
                str(totals.get("live_reread", 0)),
                str(totals.get("unknown_table", 0)),
                str(totals.get("untyped_tables", 0)),
                str(totals.get("analyze_errors", 0)),
                str(totals.get("key_errors", 0)),
                str(totals.get("diagnostics", 0)),
            ]
        )
    )
    # The corpus has two halves and they answer different questions. 01-0E is the
    # original DFRWS EU 2018 corpus: well-formed files with deliberately deleted
    # content, which is what a recovery number means. 11-19 are the anti-forensic
    # extension: files that were then doctored, and their keys describe the
    # content before the doctoring. Printing one denominator over both halves
    # would let the doctored files hide the recovery number and the recovery
    # number hide the doctoring, so each half gets its own line.
    groups = (
        ("v1 (01-0E)", lambda category: category.startswith("0")),
        ("anti-forensic (11-19)", lambda category: category.startswith("1")),
    )
    print(
        "group\tfiles\ttruth_deleted\ttable_deleted_rows\trecovered\tmatched\tspurious\tmissed\tprecision\trecall\tlive_reread\tanalyze_errors"
    )
    for label, belongs in groups:
        members = [buckets[key] for key in sorted(buckets) if belongs(key)]
        total = (
            {
                field: sum(bucket[field] for bucket in members)
                for field in members[0]
                if isinstance(members[0][field], int)
            }
            if members
            else {}
        )
        print(
            "\t".join(
                [
                    label,
                    str(total.get("files", 0)),
                    str(total.get("deleted", 0)),
                    str(total.get("table_deleted_rows", 0)),
                    str(total.get("recovered", 0)),
                    str(total.get("matched", 0)),
                    str(total.get("spurious", 0)),
                    str(total.get("missed", 0)),
                    fraction(total.get("matched", 0), total.get("matched", 0) + total.get("spurious", 0)),
                    fraction(total.get("matched", 0), total.get("deleted", 0)),
                    str(total.get("live_reread", 0)),
                    str(total.get("analyze_errors", 0)),
                ]
            )
        )
    if totals.get("live_reread", 0):
        print(
            f"GATE: {totals['live_reread']} recovered records equal a live row in the key",
            file=sys.stderr,
        )
    if totals.get("spurious", 0):
        print(
            f"GATE: {totals['spurious']} recovered records match no deleted row in the key",
            file=sys.stderr,
        )
    for category, name, message in failures:
        print(f"GATE {category}/{name}: {message}", file=sys.stderr)
    for category, name, message in key_failures:
        print(f"key {category}/{name}: {message}", file=sys.stderr)
    if args.json is not None:
        args.json.write_text(
            json.dumps(
                {
                    "corpus": {
                        "repo": CORPUS_REPO,
                        "commit": CORPUS_COMMIT,
                        "sha256": CORPUS_SHA256,
                    },
                    "categories": [buckets[key] for key in sorted(buckets)],
                    "total": totals,
                    "details": details,
                    "failures": [
                        {"category": c, "db": n, "message": m} for c, n, m in failures
                    ],
                    "key_failures": [
                        {"category": c, "db": n, "message": m}
                        for c, n, m in key_failures
                    ],
                },
                indent=2,
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
    return (
        1
        if failures
        or totals.get("live_reread", 0)
        or totals.get("spurious", 0)
        else 0
    )


if __name__ == "__main__":
    sys.exit(main())
