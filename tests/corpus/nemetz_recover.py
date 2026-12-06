#!/usr/bin/env python3
"""Score `sqlite3 .recover` on the third-party corpus, with the same matcher.

`tests/corpus/nemetz.py` measures mooncarve against the corpus answer keys;
`tests/oracle/recover.py` measures `.recover` on the generated fixtures. This
script crosses the two: it runs `.recover` over the same corpus images and folds
its output into the same key comparison, so both tools are quoted against one
definition of "recovered a deleted row" on one set of bytes.

Three things make the two tools' columns mean different things, and the table
prints all of them instead of leaving the difference to prose:

- `.recover` does not separate a deletion from a live row: it re-emits every row
  it can rebuild, so most of its output is live-row playback (`live_reread`).
- sqlite3 opens the image before recovering. If a `-journal` or `-wal` is hot it
  applies it first, so `.recover` reports the post-logical image while mooncarve
  reads the raw bytes and overlays the log itself. `rewritten` counts the
  fixtures where the staged copy changed under sqlite3.
- `.recover`'s SQL text cannot carry a NUL inside a string, so a text value is
  truncated at the first NUL. Those rows score as misses here and are counted in
  `incomplete`.

Exit codes: 0 the oracle ran everywhere, 1 an image could not be analyzed by
either side, 2 bad arguments.
"""

import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "oracle"))

import nemetz  # noqa: E402
import recover  # noqa: E402


def report_like(dump_text):
    """`.recover` rows in the shape `nemetz.score` reads from a report.

    The dump is parsed with this repository's own SQL literal reader rather than
    `recover.py`'s schema-aware dump parser: that parser was written for the
    generated fixtures' plain DDL, and the corpus's deliberately hostile
    `CREATE TABLE` text (keywords as names, bracketed identifiers) is exactly
    what it is not built for. Only the INSERT statements are needed here — the
    key already says what the schema is — so the schema is skipped, not guessed.
    """
    recovered = []
    incomplete = 0
    for statement in nemetz.split_statements(recover.strip_dot_commands(dump_text)):
        if not statement.lstrip().upper().startswith("INSERT"):
            continue
        parsed = nemetz.parse_insert(statement)
        if parsed is None:
            incomplete += 1
            continue
        table, columns, values = parsed
        if columns is None or columns[0].startswith("\x00pos"):
            # A positional INSERT is `.recover`'s lost-and-found table: four
            # metadata columns (rootpgno, pgno, nfield, id), then the record's
            # own fields. The table has no name to attribute, so it goes in as
            # `lost_and_found` and the scorer matches it by payload alone.
            for literals in values:
                if len(literals) < 4:
                    incomplete += 1
                    continue
                recovered.append(
                    {"table": "lost_and_found", "rowid": None, "columns": list(literals[4:])}
                )
            continue
        # `_rowid_` is the rowid under another name: not a column of the record,
        # and keeping it would shift every later column by one.
        positions = [index for index, name in enumerate(columns) if name != "_rowid_"]
        kept = [columns[index] for index in positions]
        for literals in values:
            if len(literals) != len(columns):
                incomplete += 1
                continue
            kept_literals = [literals[index] for index in positions]
            recovered.append(
                {
                    "table": table,
                    "rowid": None,
                    "columns": kept_literals,
                }
            )
    return {"recovered": recovered}, incomplete


def empty_bucket(category, label, malformed):
    return {
        "category": category,
        "label": label,
        "malformed": malformed,
        "files": 0,
        "keys": 0,
        "key_errors": 0,
        "ran": 0,
        "failed": 0,
        "rewritten": 0,
        "incomplete": 0,
        "deleted": 0,
        "table_deleted_rows": 0,
        "recovered": 0,
        "matched": 0,
        "spurious": 0,
        "missed": 0,
        "live_reread": 0,
        "unknown_table": 0,
        "unattributed": 0,
        "unattributed_matched": 0,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", type=Path, default=nemetz.DEFAULT_OUT)
    parser.add_argument("--corpus", type=Path, default=None)
    parser.add_argument("--no-fetch", action="store_true")
    parser.add_argument("--json", type=Path, default=None)
    parser.add_argument(
        "--scratch", type=Path, default=None, help="where the staged copies go"
    )
    args = parser.parse_args(argv)

    corpus_root = args.corpus or nemetz.fetch(args.out.resolve(), args.no_fetch)
    if not corpus_root.is_dir():
        raise SystemExit(f"no corpus at {corpus_root}")
    scratch_root = args.scratch or (args.out / "recover-scratch")
    scratch_root.mkdir(parents=True, exist_ok=True)

    buckets = {}
    details = []
    failures = []
    for category, db in nemetz.discover(corpus_root):
        label, malformed = nemetz.CATEGORIES[category]
        bucket = buckets.setdefault(
            category, empty_bucket(category, label, malformed)
        )
        bucket["files"] += 1
        try:
            tables = nemetz.parse_key(db)
            bucket["keys"] += 1
        except nemetz.KeyError_ as error:
            bucket["key_errors"] += 1
            details.append(
                {"category": category, "db": db.name, "key_error": str(error)}
            )
            continue
        run = recover.run_recover(db, "", scratch_root / (db.stem + ".stage"))
        if run["returncode"] != 0:
            bucket["failed"] += 1
            failures.append((category, db.name, f"recover exit {run['returncode']}"))
            continue
        bucket["ran"] += 1
        if run.get("input_rewritten"):
            bucket["rewritten"] += 1
        report, incomplete = report_like(run["stdout"])
        bucket["incomplete"] += incomplete
        scores = nemetz.score(
            report, tables, nemetz.table_schema(db), unattributed="lost_and_found"
        )
        for field in (
            "deleted",
            "table_deleted_rows",
            "recovered",
            "matched",
            "spurious",
            "missed",
            "live_reread",
            "unknown_table",
            "unattributed",
            "unattributed_matched",
        ):
            bucket[field] += scores[field]
        details.append(
            {
                "category": category,
                "db": db.name,
                "rows": len(report["recovered"]),
                "incomplete": incomplete,
                "rewritten": bool(run.get("input_rewritten")),
                **scores,
            }
        )

    print(
        "category\tlabel\tfiles\ttruth_deleted\ttable_deleted_rows\trows\t"
        "incomplete\tmatched\tspurious\tmissed\tprecision\trecall\tlive_reread\t"
        "unknown_table\tunattributed\tunattributed_matched\trewritten\tfailed"
    )
    totals = {
        field: 0
        for field in (
            "files",
            "deleted",
            "table_deleted_rows",
            "recovered",
            "incomplete",
            "matched",
            "spurious",
            "missed",
            "live_reread",
            "unknown_table",
            "unattributed",
            "unattributed_matched",
            "rewritten",
            "failed",
        )
    }
    for category in sorted(buckets):
        bucket = buckets[category]
        for field in totals:
            totals[field] += bucket[field]
        print(
            "\t".join(
                [
                    category,
                    bucket["label"],
                    str(bucket["files"]),
                    str(bucket["deleted"]),
                    str(bucket["table_deleted_rows"]),
                    str(bucket["recovered"]),
                    str(bucket["incomplete"]),
                    str(bucket["matched"]),
                    str(bucket["spurious"]),
                    str(bucket["missed"]),
                    nemetz.fraction(
                        bucket["matched"], bucket["matched"] + bucket["spurious"]
                    ),
                    nemetz.fraction(bucket["matched"], bucket["deleted"]),
                    str(bucket["live_reread"]),
                    str(bucket["unknown_table"]),
                    str(bucket["unattributed"]),
                    str(bucket["unattributed_matched"]),
                    str(bucket["rewritten"]),
                    str(bucket["failed"]),
                ]
            )
        )
    print(
        "\t".join(
            [
                "total",
                "all categories",
                str(totals["files"]),
                str(totals["deleted"]),
                str(totals["table_deleted_rows"]),
                str(totals["recovered"]),
                str(totals["incomplete"]),
                str(totals["matched"]),
                str(totals["spurious"]),
                str(totals["missed"]),
                nemetz.fraction(
                    totals["matched"], totals["matched"] + totals["spurious"]
                ),
                nemetz.fraction(totals["matched"], totals["deleted"]),
                str(totals["live_reread"]),
                str(totals["unknown_table"]),
                str(totals["unattributed"]),
                str(totals["unattributed_matched"]),
                str(totals["rewritten"]),
                str(totals["failed"]),
            ]
        )
    )
    groups = (
        ("v1 (01-0E)", lambda category: category.startswith("0")),
        ("anti-forensic (11-19)", lambda category: category.startswith("1")),
    )
    print(
        "group\tfiles\ttruth_deleted\trecovered\tmatched\tspurious\tmissed\tprecision\trecall\tlive_reread"
    )
    for label, belongs in groups:
        members = [buckets[key] for key in sorted(buckets) if belongs(key)]
        if not members:
            continue
        line = {field: sum(bucket[field] for bucket in members) for field in totals}
        print(
            "\t".join(
                [
                    label,
                    str(line["files"]),
                    str(line["deleted"]),
                    str(line["recovered"]),
                    str(line["matched"]),
                    str(line["spurious"]),
                    str(line["missed"]),
                    nemetz.fraction(
                        line["matched"], line["matched"] + line["spurious"]
                    ),
                    nemetz.fraction(line["matched"], line["deleted"]),
                    str(line["live_reread"]),
                ]
            )
        )
    for category, name, message in failures:
        print(f"FAILED {category}/{name}: {message}", file=sys.stderr)
    if args.json is not None:
        args.json.write_text(
            json.dumps(
                {
                    "oracle": {"binary": recover.SQLITE, "command": ".recover"},
                    "corpus": {
                        "repo": nemetz.CORPUS_REPO,
                        "commit": nemetz.CORPUS_COMMIT,
                    },
                    "categories": [buckets[key] for key in sorted(buckets)],
                    "total": totals,
                    "details": details,
                },
                indent=2,
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
