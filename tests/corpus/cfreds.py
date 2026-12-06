#!/usr/bin/env python3
"""Score mooncarve against the locally vendored NIST CFReDS SQLite answer key."""

import argparse
from collections import Counter
from contextlib import closing
from dataclasses import dataclass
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


ROOT = Path(__file__).resolve().parents[2]
SOURCE = Path(__file__).resolve().with_name("cfreds")
NATIVE = ROOT / "_build/native/debug/build/cmd/mooncarve/mooncarve.exe"
VERIFY_NATIVE = ROOT / "_build/native/debug/build/cmd/verify/verify.exe"
ANSWER_KEY = "CFReDS-SQLite-ground-truth.rtf"
UPSTREAM_README = "README.upstream.md"
VARIANTS = {
    "SFT-01-UTF8-WAL": (),
    "SFT-01-UTF16BE-PERSIST": ("-journal",),
    "SFT-01-UTF16LE-OFF": (),
    "SFT-03-PERSIST": ("-journal",),
    "SFT-03-WAL": ("-wal", "-shm"),
}
METRICS = (
    "truth_deleted", "matched", "spurious", "missed", "live_reread",
    "truth_updated", "matched_updated",
)
SWEEP_FIELDS = ("db", "pages", "records", "fragments", "diagnostics", "status")
SWEEP_COUNTS = ("databases", "reports", "refused", "unreadable", "nondeterministic")
RTF_TOKEN = re.compile(
    r"\\([a-z]+)(-?[0-9]+)? ?|\\'([0-9a-f]{2})|\\([^a-z'\r\n])|[{}]|[^\\{}]+",
    re.I,
)
RTF_BREAKS = {"par": "\n", "line": "\n", "tab": "\t", "cell": "\t", "row": "\x1e"}
VARIATION = re.compile(r"(?:^|[\n\x1e])\s*Variation *\t *([\w-]+)[^\x1e]*\x1e")
DELETE = re.compile(
    r"\s*Deleted rows:\s+DELETE FROM invoice_items WHERE "
    r"(InvoiceId|InvoiceLineId)\s+(.+?)\s*", re.I | re.S,
)
UPDATE = re.compile(
    r"\s*UPDATE invoice_items SET Quantity = 200 WHERE "
    r"(InvoiceId|InvoiceLineId)\s+(.+?)\s*",
    re.I | re.S,
)


@dataclass
class Answer:
    variant: str
    rtf_name: str
    md5: str
    sha1: str
    journal_mode: str
    encoding: str | None
    page_size: str
    rows: str
    delete_column: str | None
    deleted: tuple[int, ...]
    updated_column: str | None
    updated: tuple[int, ...]


def rtf_text(data):
    """Keep the answer key's text and cell/row boundaries, discarding formatting."""
    source = data.decode("cp1252").rstrip("\x00\r\n ")
    if not source.startswith(r"{\rtf1") or not source.endswith("}"):
        raise ValueError("invalid RTF envelope")
    text = []
    stack = []
    hidden, fallback_width, skip = False, 1, 0
    end = 0
    for token in RTF_TOKEN.finditer(source):
        if token.start() != end:
            raise ValueError(f"invalid RTF escape at offset {end}")
        end = token.end()
        raw = token[0]
        word, number, hex_byte, symbol = token.groups()
        if raw == "{":
            stack.append((hidden, fallback_width))
        elif raw == "}":
            if not stack or (len(stack) == 1 and end != len(source)):
                raise ValueError("unbalanced RTF groups")
            hidden, fallback_width = stack.pop()
        elif word in ("fonttbl", "colortbl", "stylesheet", "info") or symbol == "*":
            hidden = True
        elif not hidden:
            if word == "uc" and number is not None:
                fallback_width = int(number)
            elif word == "u" and number is not None:
                text.append(chr(int(number) & 0xffff))
                skip = fallback_width
            else:
                if word:
                    value = RTF_BREAKS.get(word, "")
                elif hex_byte:
                    value = bytes.fromhex(hex_byte).decode("cp1252")
                elif symbol:
                    value = {"~": " ", "_": "-", "-": ""}.get(symbol, symbol)
                else:
                    value = raw.replace("\r", "").replace("\n", "")
                text.append(value[skip:])
                skip = max(0, skip - len(value))
    if end != len(source) or stack:
        raise ValueError("truncated RTF")
    return "".join(text).encode("utf-16-le", "surrogatepass").decode("utf-16-le")


def parse_ids(text):
    tokens = re.split(r"\s*;\s*", text.strip().removesuffix(";").rstrip())
    if len(tokens) != 100 or any(not re.fullmatch(r"[0-9]+", x) for x in tokens):
        raise ValueError("expected 100 semicolon-separated row IDs")
    return tuple(map(int, tokens))


def file_key(name):
    # The RTF uses underscores for the WAL filenames and omits the f in the
    # Android UTF-16 filenames. Directory matching also ignores case.
    return name.casefold().replace("_", "-").replace("-ut16", "-utf16")


def parse_answers(data):
    try:
        _, *sections = VARIATION.split(rtf_text(data))
        answers = {}
        seen = set()
        for variant, body in zip(sections[::2], sections[1::2]):
            if variant == "SFT-05":
                continue
            if variant not in VARIANTS or variant in seen:
                raise ValueError(f"unexpected variation {variant}")
            seen.add(variant)
            fields = {}
            delete_column, updated_column = None, None
            deleted, updated = (), ()
            for row in body.split("\x1e"):
                if match := DELETE.fullmatch(row):
                    if deleted:
                        raise ValueError(f"{variant}: repeated DELETE list")
                    delete_column, ids = match.groups()
                    deleted = parse_ids(ids)
                elif match := UPDATE.fullmatch(row):
                    if updated:
                        raise ValueError(f"{variant}: repeated UPDATE list")
                    updated_column, ids = match.groups()
                    updated = parse_ids(ids)
                elif "\t" in row:
                    label, *values = (part.strip() for part in row.split("\t"))
                    label = label.lower().removesuffix(":")
                    if label in fields:
                        raise ValueError(f"{variant}: repeated field {label!r}")
                    fields[label] = [value for value in values if value]

            has_workload = variant.startswith("SFT-03")
            if bool(deleted) != has_workload or bool(updated) != has_workload:
                raise ValueError(f"{variant}: missing or unexpected DELETE/UPDATE list")
            names = fields["filenames"]
            encodings = fields.get("pragma encoding", [None, None] if has_workload else [])
            rows_label = "rows of data" if has_workload else "rows of data: (albums, weekly_ratings)"
            columns = (
                names, fields["md5 hash"], fields["sha1 hash"],
                fields["pragma journal mode"], encodings, fields["pragma page size"],
                fields[rows_label],
            )
            if any(len(column) != 2 for column in columns):
                raise ValueError(f"{variant}: expected two platform values per field")
            for name, md5, sha1, mode, encoding, page_size, rows in zip(*columns):
                key = file_key(name)
                if key in answers or not re.fullmatch(r"[\w-]+\.sqlite", name, re.I):
                    raise ValueError(f"{variant}: invalid or repeated filename {name!r}")
                if not re.fullmatch(r"[0-9a-fA-F]{32}", md5):
                    raise ValueError(f"{name}: malformed RTF MD5")
                if not re.fullmatch(r"[0-9a-fA-F]{40}", sha1):
                    raise ValueError(f"{name}: malformed RTF SHA1")
                if mode.upper() != variant.rsplit("-", 1)[1]:
                    raise ValueError(f"{name}: unexpected RTF journal mode {mode!r}")
                if not re.fullmatch(r"~?[0-9]+", rows):
                    raise ValueError(f"{name}: malformed RTF row count {rows!r}")
                answers[key] = Answer(
                    variant, name, md5.lower(), sha1.lower(), mode.upper(), encoding,
                    page_size, rows, delete_column, deleted, updated_column, updated,
                )
        if seen != VARIANTS.keys():
            raise ValueError(f"missing variations: {', '.join(sorted(VARIANTS.keys() - seen))}")
        return answers
    except (KeyError, ValueError) as error:
        raise ValueError(f"RTF parse failed: {error}") from error


def file_metadata(data, kind):
    return dict(
        kind=kind, size=len(data), md5=hashlib.md5(data, usedforsecurity=False).hexdigest(),
        sha256=hashlib.sha256(data).hexdigest(), variant=None, encoding=None, page_size=None,
        journal_mode=None, truth_deleted=None, truth_updated=None,
    )


def database_metadata(name, data, answer):
    meta = file_metadata(data, "database")
    if meta["md5"] != answer.md5:
        raise ValueError(f"{name}: MD5 differs from RTF ({meta['md5']} != {answer.md5})")
    if hashlib.sha1(data, usedforsecurity=False).hexdigest() != answer.sha1:
        raise ValueError(f"{name}: SHA1 differs from RTF")
    if len(data) < 100 or not data.startswith(b"SQLite format 3\x00"):
        raise ValueError(f"{name}: invalid SQLite header")
    page_size = int.from_bytes(data[16:18], "big")
    page_size = 65536 if page_size == 1 else page_size
    encoding = {1: "UTF-8", 2: "UTF-16LE", 3: "UTF-16BE"}.get(int.from_bytes(data[56:60], "big"))
    if answer.page_size.lower() != "default" and page_size != int(answer.page_size):
        raise ValueError(f"{name}: page size differs from RTF")
    if encoding is None or (answer.encoding and encoding != answer.encoding.upper()):
        raise ValueError(f"{name}: encoding differs from RTF")
    return meta | dict(
        variant=answer.variant, encoding=encoding, page_size=page_size,
        journal_mode=answer.journal_mode, truth_deleted=len(answer.deleted),
        truth_updated=len(answer.updated), rtf_filename=answer.rtf_name,
        rtf_md5=answer.md5, rtf_sha1=answer.sha1, rtf_rows=answer.rows,
        rtf_delete_column=answer.delete_column,
    )


def inventory(source):
    key_bytes = (source / ANSWER_KEY).read_bytes()
    answers = parse_answers(key_bytes)
    files = {
        ANSWER_KEY: file_metadata(key_bytes, "answer_key"),
        UPSTREAM_README: file_metadata((source / UPSTREAM_README).read_bytes(), "upstream_readme"),
    }
    databases = {}
    remaining = answers.copy()
    for path in sorted(source.iterdir()):
        if path.suffix.lower() != ".sqlite":
            continue
        answer = remaining.pop(file_key(path.name), None)
        if answer is None:
            raise ValueError(f"{path.name}: unexpected database or duplicate RTF filename")
        meta = database_metadata(path.name, path.read_bytes(), answer)
        files[path.name] = meta
        databases[path.name] = answer
        for suffix in VARIANTS[answer.variant]:
            name = path.name + suffix
            sidecar = file_metadata((source / name).read_bytes(), suffix[1:])
            for field in ("variant", "encoding", "page_size", "journal_mode", "truth_deleted", "truth_updated"):
                sidecar[field] = meta[field]
            files[name] = sidecar
    if remaining:
        names = ", ".join(sorted(answer.rtf_name for answer in remaining.values()))
        raise ValueError(f"RTF database files missing: {names}")
    if extra := {path.name for path in source.iterdir()} - files.keys() - {"README.md", "manifest.json"}:
        raise ValueError(f"unlisted corpus files: {', '.join(sorted(extra))}")
    return {"schema_version": 1, "files": files}, databases


def check_manifest(path, actual):
    expected = json.loads(path.read_text(encoding="utf-8"))
    if (not isinstance(expected, dict) or expected.keys() != actual.keys()
            or expected["schema_version"] != actual["schema_version"]):
        raise ValueError("manifest schema differs")
    if not isinstance(expected["files"], dict) or expected["files"].keys() != actual["files"].keys():
        raise ValueError("manifest file list differs from corpus")
    for name, observed in sorted(actual["files"].items()):
        saved = expected["files"][name]
        if not isinstance(saved, dict):
            raise ValueError(f"{name}: malformed manifest entry")
        if saved != observed:
            fields = sorted(key for key in saved.keys() | observed.keys()
                            if key not in saved or key not in observed or saved[key] != observed[key])
            raise ValueError(f"{name}: manifest metadata differs ({', '.join(fields)})")


def write_text(path, data):
    with tempfile.TemporaryDirectory(dir=path.parent) as directory:
        pending = Path(directory) / path.name
        pending.write_text(data, encoding="utf-8")
        pending.replace(path)


def write_json(path, data):
    write_text(path, json.dumps(data, indent=2, sort_keys=True) + "\n")


def truth_keys(answer):
    truth = dict(variant=answer.variant, rtf_filename=answer.rtf_name)
    for kind, column, values in (
        ("deleted", answer.delete_column, answer.deleted),
        ("updated", answer.updated_column, answer.updated),
    ):
        counts = Counter(values)
        truth[kind] = dict(
            column=column, ids=list(values), multiset=dict(counts),
            duplicates={key: count for key, count in counts.items() if count > 1},
        )
    return truth


def key_warnings(keys, rows):
    warnings = []
    for row in rows:
        for kind in ("deleted", "updated"):
            truth = keys[row["db"]][kind]
            column = truth["column"]
            for key, count in sorted(truth["duplicates"].items()):
                message = "All occurrences on the published list count toward truth."
                if column.casefold() == "invoicelineid":
                    message = f"{column} is a rowid alias and must be unique. " + message
                if (kind == "deleted" and column.casefold() == "invoicelineid"
                        and row["missed_keys"] == {key: 1}
                        and row["spurious"] == 1 and len(row["spurious_keys"]) == 1):
                    extra = next(iter(row["spurious_keys"]))
                    if extra not in truth["multiset"]:
                        recovered = sum(row["states"].values())
                        message += (
                            f" Mooncarve recovered {recovered} rows, including one with "
                            f"{column}={extra}, which fills the gap left by the repeat."
                            " Scoring the published list as written gives 1 spurious / 1 missed."
                        )
                warnings.append(dict(
                    db=row["db"], list=kind, column=column, key=key,
                    count=count, folded=count - 1, message=message,
                ))
    return warnings


def cell(value):
    if value is None:
        return ("null",)
    if isinstance(value, int):
        return ("integer", str(value))
    if isinstance(value, float):
        return ("real", struct.pack(">d", value).hex())
    if isinstance(value, bytes):
        return ("blob", value.hex())
    return ("text", value)


def live_table(connection, table):
    quoted = '"' + table.replace('"', '""') + '"'
    rows = connection.execute(f"SELECT rowid, * FROM {quoted}")
    # The report's DDL parser splits NUMERIC(10,2) at the comma and calls
    # the last invoice_items column "2". SQLite supplies the column order.
    columns = [field[0] for field in rows.description[1:]]
    primary = connection.execute(
        "SELECT cid, type FROM pragma_table_info(?) WHERE pk > 0", (table,)
    ).fetchall()
    indexes = connection.execute(
        "SELECT 1 FROM pragma_index_list(?) WHERE origin = 'pk'", (table,)
    ).fetchall()
    alias = None
    if len(primary) == 1 and primary[0][1].upper() == "INTEGER" and not indexes:
        alias = primary[0][0]
    by_rowid = {}
    for rowid, *values in rows:
        if alias is not None:
            # SQLite materializes the rowid alias. The record stores NULL there.
            values[alias] = None
        by_rowid[rowid] = tuple(map(cell, values))
    return columns, by_rowid, set(by_rowid.values())


def key_value(cells, column, rowid):
    if column is None:
        return None
    name = column.casefold()
    value = cells[name]
    if name == "invoicelineid" and value == ("null",):
        return rowid
    return int(value[1]) if value[0] == "integer" else None


def score(db, answer, report):
    deleted, updated = Counter(answer.deleted), Counter(answer.updated)
    states = Counter(record["state"] for record in report["recovered"])
    result = dict.fromkeys(METRICS, 0)
    result.update(
        db=db.name, variant=answer.variant, truth_deleted=len(answer.deleted),
        truth_updated=len(answer.updated), rtf_delete_column=answer.delete_column,
        rtf_updated_column=answer.updated_column, states=dict(states),
    )
    unexpected = Counter()
    live = {}
    with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as connection:
        for record in report["recovered"]:
            table, rowid = record["table"], record["rowid"]
            if table not in live:
                live[table] = live_table(connection, table)
            columns, by_rowid, payloads = live[table]
            payload = tuple(map(tuple, record["columns"]))
            if len(payload) != len(columns):
                raise ValueError(f"{table}: report record has the wrong number of columns")
            reread = payload in payloads if rowid is None else by_rowid.get(rowid) == payload
            if reread:
                result["live_reread"] += 1
                continue
            if table.casefold() != "invoice_items":
                result["spurious"] += 1
                continue
            cells = dict(zip((name.casefold() for name in columns), payload))
            delete_key = key_value(cells, answer.delete_column, rowid)
            update_key = key_value(cells, answer.updated_column, rowid)
            if deleted[delete_key] > 0:
                deleted[delete_key] -= 1
                result["matched"] += 1
            elif updated[update_key] > 0:
                updated[update_key] -= 1
                result["matched_updated"] += 1
            else:
                result["spurious"] += 1
                if delete_key is not None:
                    unexpected[delete_key] += 1
    result["missed"] = sum(deleted.values())
    result["missed_keys"] = dict(+deleted)
    result["spurious_keys"] = dict(unexpected)
    result["status"] = "live_reread" if result["live_reread"] else "ok"
    return result


def run_database(source, name, answer, build_dir, binary):
    with tempfile.TemporaryDirectory(prefix="cfreds-db-") as directory:
        work = Path(directory).resolve()
        db = work / name
        for suffix in ("", *VARIANTS[answer.variant]):
            shutil.copyfile(source / (name + suffix), work / (name + suffix))
        output = work / "report.json"
        if binary is not None:
            command = [str(binary)]
            cwd = work
        else:
            command = moon_run("cmd/mooncarve", build_dir)
            cwd = ROOT
        completed = subprocess.run(
            [*command, "report", str(db), "--no-timestamp", "-o", str(output)],
            cwd=cwd, capture_output=True, text=True,
        )
        if completed.returncode:
            message = (completed.stderr or completed.stdout).strip()
            raise ValueError(f"{name}: mooncarve exited {completed.returncode}: {message}")
        report = json.loads(output.read_text(encoding="utf-8"))
        result = score(db, answer, report)
        if answer.journal_mode == "PERSIST":
            count = report["overlay"]["journal_records"]
            result["journal"] = dict(
                records=count,
                replayed_as_history=count > 0,
                diagnostics=[d["message"] for d in report["diagnostics"]
                             if d["message"].startswith("journal:")],
                states=dict(Counter(record["state"] for record in report["recovered"]
                                    if record["basis"].startswith("journal_"))),
            )
        return result


def moon_run(package, build_dir):
    moon = shutil.which("moon") or str(Path.home() / ".moon/bin/moon")
    return [moon, "run", "--frozen", "--target", "native", "--target-dir",
            str(build_dir), package, "--"]


def sweep_status(status):
    if status == "report":
        return "reports"
    category = status.partition(":")[0]
    if category in ("unreadable", "nondeterministic"):
        return category
    if category in ("format", "unsupported"):
        return "refused"
    raise ValueError(f"verify corpus: unexpected status {status!r}")


def parse_sweep(output, aliases):
    header, *lines, totals = output.decode("utf-8").splitlines()
    if header != "\t".join(SWEEP_FIELDS):
        raise ValueError(f"verify corpus: unexpected table header {header!r}")
    counts = {key: int(value) for key, value in re.findall(r"(\w+) = (\d+)", totals)}
    rows = {}
    observed = Counter(databases=len(aliases))
    for line in lines:
        db, pages, records, fragments, diagnostics, status = line.split("\t", 5)
        name = aliases.get(Path(db).name)
        if name is None:
            raise ValueError(f"verify corpus: unexpected database {db!r}")
        if name in rows:
            raise ValueError(f"verify corpus: repeated status for {name}")
        rows[name] = dict(
            db=name, pages=int(pages), records=int(records), fragments=int(fragments),
            diagnostics=int(diagnostics), status=status,
        )
        observed[sweep_status(status)] += 1
    if len(rows) != len(aliases) or any(counts.get(key) != observed[key] for key in SWEEP_COUNTS):
        raise ValueError("verify corpus: sweep table and totals do not cover the input databases")
    return {key: counts[key] for key in SWEEP_COUNTS}, [rows[name] for name in sorted(rows)]


def run_sweep(source, databases, work, binary):
    # `verify corpus` discovers `.db` and `.sqlite`, so the sweep runs over the
    # committed directory itself — the same bytes the scoring pass uses.
    staged = source
    aliases = {name: name for name in sorted(databases)}

    fallback = moon_run("cmd/verify", work / "verify-build")
    command = [str(binary)] if binary.is_file() else fallback

    def invoke(command):
        return subprocess.run([*command, "corpus", str(staged)], cwd=ROOT, capture_output=True)

    first = invoke(command)
    # An existing default build may predate the corpus subcommand.
    if (binary == VERIFY_NATIVE and command != fallback and first.returncode
            and first.stdout.startswith(b"usage:") and b"-- corpus" not in first.stdout):
        command = fallback
        first = invoke(command)
    second = invoke(command)
    if not first.stdout.startswith(b"db\t"):
        message = (first.stderr or first.stdout).decode("utf-8", errors="replace").strip()
        raise ValueError(f"verify corpus exited {first.returncode}: {message}")
    totals, rows = parse_sweep(first.stdout, aliases)
    sweep = totals | dict(
        byte_identical=(first.stdout, first.stderr) == (second.stdout, second.stderr),
        exit_codes=[first.returncode, second.returncode],
    )
    return sweep, rows


def summarize(results):
    totals = {key: sum(row[key] for row in results) for key in METRICS}
    return dict(
        databases=len(results),
        status="live_reread" if totals["live_reread"] else "ok", **totals,
    )


def tsv(fields, rows):
    header = "\t".join(fields)
    lines = ["\t".join(str(row[field]) for field in fields) for row in rows]
    return "\n".join([header, *lines]) + "\n"


def print_results(summary, sweep_rows):
    fields = (*METRICS[:5], "status", *METRICS[5:])
    print("\nPer database")
    print(tsv(("db", "variant", *fields, "states"), [
        row | {"states": ", ".join(f"{state}={n}" for state, n in sorted(row["states"].items())) or "-"}
        for row in summary["databases"]
    ]), end="")
    print("\nPer variant")
    print(tsv(("variant", "databases", *fields), summary["variants"]), end="")
    print("\nKey warnings")
    if summary["key_warning"]:
        print(tsv(("db", "list", "column", "key", "count", "folded", "key_warning"), [
            row | {"key_warning": row["message"]} for row in summary["key_warning"]
        ]), end="")
    else:
        print("None")
    print("\nPERSIST journals")
    print("db\tjournal_records\treplayed_as_history\tjournal_states\tdiagnostics")
    for row in summary["databases"]:
        if journal := row.get("journal"):
            states = ", ".join(f"{state}={n}" for state, n in sorted(journal["states"].items()))
            print("\t".join((
                row["db"], str(journal["records"]), str(journal["replayed_as_history"]).lower(),
                states or "-", " | ".join(journal["diagnostics"]) or "-",
            )))
    print("\nSweep")
    if sweep := summary.get("sweep"):
        print(", ".join(f"{key} = {sweep[key]}" for key in SWEEP_COUNTS))
        print(f"byte_identical = {str(sweep['byte_identical']).lower()}, exit_codes = {sweep['exit_codes']}")
        print(tsv(SWEEP_FIELDS, sweep_rows), end="")
    elif error := summary.get("sweep_error"):
        print(f"Failed. {error}")
    else:
        print("Skipped (enable with --sweep or --out).")
    print("\nTotal")
    print(tsv(("databases", *fields), [summary["total"]]), end="")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=SOURCE, help="directory with the vendored corpus layout")
    parser.add_argument("--mooncarve", type=Path, help="use this native executable")
    parser.add_argument("--verify-bin", type=Path, default=VERIFY_NATIVE, help="native executable for the sweep")
    parser.add_argument("--sweep", action="store_true", help="run the verify corpus sweep twice")
    parser.add_argument("--refresh-manifest", action="store_true", help="regenerate manifest.json from the corpus")
    parser.add_argument("--check", action="store_true", help="fail on integrity errors or any live reread")
    parser.add_argument("--json", type=Path, help="write the scoring table and diagnostics to JSON")
    parser.add_argument("--out", type=Path, help="write keys.json, scores.json and sweep.tsv here")
    args = parser.parse_args()
    try:
        manifest, databases = inventory(args.source)
        manifest_path = args.source / "manifest.json"
        if args.check or not args.refresh_manifest:
            check_manifest(manifest_path, manifest)
        if args.refresh_manifest:
            write_json(manifest_path, manifest)
        print("Integrity")
        print(f"{len(databases)}/{len(databases)} SQLite MD5 and SHA1 match the RTF")
        if args.refresh_manifest:
            print(f"Wrote manifest for {len(manifest['files'])} source files")
            if not (args.check or args.json or args.out or args.sweep):
                return 0
        else:
            print(f"{len(manifest['files'])}/{len(manifest['files'])} files match manifest MD5 and SHA-256")
        binary = args.mooncarve.resolve() if args.mooncarve else (NATIVE if NATIVE.is_file() else None)
        sweep, sweep_rows, sweep_error = None, [], None
        with tempfile.TemporaryDirectory(prefix="cfreds-build-") as directory:
            work = Path(directory)
            rows = [
                run_database(args.source, name, databases[name], work, binary)
                for name in sorted(databases, key=lambda name: (databases[name].variant, name))
            ]
            if args.sweep or args.out:
                try:
                    sweep, sweep_rows = run_sweep(args.source, databases, work, args.verify_bin.resolve())
                except (OSError, ValueError) as error:
                    sweep_error = str(error)
        keys = {name: truth_keys(answer) for name, answer in databases.items()}
        summary = dict(
            databases=rows,
            variants=[
                dict(variant=variant) | summarize([row for row in rows if row["variant"] == variant])
                for variant in sorted(VARIANTS)
            ],
            key_warning=key_warnings(keys, rows),
            total=summarize(rows),
        )
        if sweep is not None:
            summary["sweep"] = sweep
        elif sweep_error is not None:
            summary["sweep_error"] = sweep_error
        print_results(summary, sweep_rows)
        if args.json:
            write_json(args.json, summary)
        if args.out:
            args.out.mkdir(parents=True, exist_ok=True)
            write_json(args.out / "keys.json", keys)
            write_json(args.out / "scores.json", summary)
            if sweep is not None:
                write_text(args.out / "sweep.tsv", tsv(SWEEP_FIELDS, sweep_rows))
        if sweep_error is not None:
            return 1
        if sweep is not None and (
            not sweep["byte_identical"] or any(sweep["exit_codes"])
            or sweep["unreadable"] or sweep["nondeterministic"]
        ):
            return 1
        return int(args.check and summary["total"]["live_reread"] > 0)
    except (OSError, KeyError, ValueError, sqlite3.Error) as error:
        print(f"cfreds: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
