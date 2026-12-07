#!/usr/bin/env python3
"""Compare recovery output on the five S5 fixtures using the fixture oracle."""

import argparse
import base64
from collections import Counter, defaultdict
import csv
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import recover

FIXTURES = (
    "deleted/4096_utf-8_many_wal.db",
    "deleted/512_utf-8_many.db",
    "deleted/512_utf-8_many_freelist.db",
    # The journal image is not a deletion fixture: its journal is hot, the engine
    # rolls it back, and every row it "removed" is live. It is covered as a
    # negative control by `cmd/verify carve`, and FQLite's recorded aggregate for
    # it was scored against the pre-correction truth, so it is not compared here.
    "edge/dupes.db",
)
REQUIRED = ("mooncarve", ".recover", "FQLite", "sqlite4n6")
TOOLS = (*REQUIRED, "undark")
METRICS = ("rows", "matched", "spurious", "missed", "live_reread", "undecidable")
FQLITE_JAR = "4d54c484101fea311aab43434f1a742c1a73f5c0a5f25a56517ab36f2af8b01b"
FQLITE_ARGV = ("java", "-jar", "fqlite-headless-5.41.jar", "--json", "out.json", "--summary", "<db>")
SQLITE4N6_RULE = {
    "scalar": 'JSON strings compare to rendered values (NULL as "NULL", integers as decimal, '
              "REAL as decimal, text as emitted); normalize equivalent numeric spellings across scalar strings",
    "blob": "base64 decoded to lowercase hex and kept distinct from scalar strings",
    "identity": "rowid 0 is a missing rowid in legacy output; the leading samples rowid alias "
                "is restored to stored NULL when it equals the separately emitted rowid",
    "table": "legacy rows have no table; compare their payloads to the fixture truth without attribution",
}
UNDARK_RULE = {
    "columns": "keep samples columns 1–6 and 13–14 on the 14-column fixtures, all three on dupes "
               "(one-based); omit the large-integer and REAL columns with lossy or unstable C rendering",
    "integer": "x-100 means signed decimal -100 (one-byte SQLite integer 0x9c), "
               "not hexadecimal -0x100; undark 0.7.1 emits x%d for serial type 1",
    "text": "CSV quoting; replace non-printable UTF-8 bytes with dots as in the C locale",
    "blob": "decode x'HEX' or undark's numbered .blob file",
    "identity": "key -1 is the free-space marker; no rowid or table is claimed",
}


@dataclass
class Record:
    table: str | None
    rowid: int | None
    payload: tuple | None
    state: str | None = None
    lost_and_found: bool = False


def json_file(path):
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8")


def file_hashes(db):
    return {
        db.name + suffix: recover.sha256_file(path)
        for suffix in ("", *recover.SIDECAR_SUFFIXES)
        if (path := db.with_name(db.name + suffix)).is_file()
    }


def path_label(path):
    if path is None:
        return None, None
    if path.is_relative_to(REPO):
        return path.relative_to(REPO).as_posix(), "repository"
    return path.relative_to(path.anchor).as_posix(), "filesystem_root"


def clean_message(message, scratch=None):
    if scratch is not None:
        message = message.replace(str(scratch), "<scratch>")
    message = message.replace(str(REPO), "<repo>")
    # Compiler/CLI diagnostics can contain host-specific paths.
    message = re.sub(r"(?<![\w>])/(?:[\w.~-]+/)+[\w.~-]+", "<path>", message)
    return message.strip()


def invoke(argv, cwd):
    proc = subprocess.run(argv, cwd=cwd, capture_output=True, check=False)
    return (proc.returncode, proc.stdout.decode("utf-8", "surrogateescape"),
            proc.stderr.decode("utf-8", "surrogateescape"))


def probe(argv, cwd):
    if not argv:
        return dict(exit_code=None, stdout=None, stderr=None)
    try:
        rc, stdout, stderr = invoke(argv, cwd)
    except OSError as exc:
        return dict(exit_code=None, stdout=None, stderr=exc.strerror)
    # Preserve version/help output, including usage and version text on stderr.
    return dict(exit_code=rc, stdout=clean_message(stdout), stderr=clean_message(stderr))


def load_fqlite(path):
    """Validate the historical entry against the pinned S4 artifact identity."""
    try:
        artifact = json_file(path)
        tool = artifact["tool"]
        if (artifact["schema_version"] != 1 or tool["name"] != "FQLite"
                or tool["version"] != "5.41" or tool["jar_sha256"] != FQLITE_JAR
                or tuple(tool["entry"].split()) != FQLITE_ARGV):
            raise ValueError("FQLite version, entry or pinned JAR digest differs")
        fixtures = {item["db"]: item for item in artifact["fixtures"]}
        if len(fixtures) != len(artifact["fixtures"]):
            raise ValueError("duplicate fixtures in FQLite evidence")
        return artifact, fixtures, None
    except (OSError, KeyError, TypeError, ValueError, AttributeError) as exc:
        return None, {}, clean_message(str(exc))


def identify_tools(tools_dir, fqlite):
    native = REPO / recover.DEFAULT_MOONCARVE
    moon = shutil.which("moon")
    if moon is None:
        home_moon = Path.home() / ".moon/bin/moon"
        moon = str(home_moon) if home_moon.is_file() else None
    entries = {
        "mooncarve": native if native.is_file() else Path(moon).resolve() if moon else None,
        ".recover": Path("/usr/bin/sqlite3"),
        "sqlite4n6": tools_dir / "bin/sqlite4n6",
        "undark": tools_dir / "bin/undark",
    }
    flags = {
        "mooncarve": ["report", "<db>", "--no-timestamp", "-o", "<report>"],
        ".recover": ["<db>", ".recover"],
        "sqlite4n6": ["carve", "-f", "jsonl", "-o", "-", "<db>"],
        "undark": ["-i", "<db>", "-v", "--freespace"],
    }
    if not native.is_file():
        flags["mooncarve"][:0] = ["run", "--frozen", "--target-dir", "<build>", "cmd/mooncarve", "--"]
    tools = {}
    for name, entry in entries.items():
        path, base = path_label(entry)
        available = entry is not None and entry.is_file()
        version = probe([entry, "--version"] if available else [], REPO)
        tools[name] = dict(
            path=path, path_base=base, sha256=recover.sha256_file(entry) if available else None,
            version=version["stdout"] or version["stderr"], version_probe=version,
            argv=[path, *flags[name]], mode="local",
        )
    tools["mooncarve"]["mode"] = "native" if native.is_file() else "moon run"
    tools["mooncarve"]["version"] = None  # CLI version is reported in report.tool.version.
    jar = fqlite["tool"] if fqlite else {}
    tools["FQLite"] = dict(
        path=FQLITE_ARGV[2], path_base="S4 artifact", sha256=jar.get("jar_sha256"),
        version=jar.get("version"), version_probe=probe([], REPO), argv=list(FQLITE_ARGV),
        mode="recorded S4 measurement",
    )
    sqlite4n6 = entries["sqlite4n6"]
    help_probe = probe([sqlite4n6, "carve", "--help"] if sqlite4n6.is_file() else [], REPO)
    help_text = help_probe["stdout"] or ""
    help_probe["argv"] = [tools["sqlite4n6"]["path"], "carve", "--help"]
    help_probe["supports_command"] = help_probe["exit_code"] == 0 and all(
        word in help_text for word in ("-f, --format", "jsonl", "-o, --out", "-o -")
    )
    tools["sqlite4n6"]["help_probe"] = help_probe
    return entries, tools


def tool_run(name, entry, spec, db, work):
    if entry is None or spec["sha256"] is None:
        raise ValueError("tool entry is unavailable")
    if name == "sqlite4n6" and not spec["help_probe"]["supports_command"]:
        raise ValueError("carve --help did not confirm JSONL stdout arguments")
    if name == ".recover":
        # The shared runner stages a second, disposable working copy. SQLite may
        # checkpoint or roll back there. The comparison input stays untouched.
        recover.SQLITE = str(entry)
        result = recover.run_recover(db, "", work)
        working = dict(before=result["input_digests"], after=result["input_digests_after"],
                       rewritten=result["input_rewritten"])
        return result["returncode"], result["stdout"], result["stderr"], working
    report = work / "report.json"
    args = {"<db>": str(db), "<report>": str(report), "<build>": str(work.parent / "moon-build")}
    cwd = REPO if spec["mode"] == "moon run" else work
    rc, stdout, stderr = invoke([entry, *(args.get(arg, arg) for arg in spec["argv"][1:])], cwd)
    if name == "mooncarve" and rc == 0 and report.is_file():
        stdout = report.read_text(encoding="utf-8")
    return rc, stdout, stderr, None


def mooncarve_records(stdout):
    report = json.loads(stdout)
    rows = [Record(row.get("table"), row.get("rowid"), recover.normalize_fields(row["columns"]),
                   row["state"]) for row in report["recovered"]]
    return rows, report["tool"]["version"]


def recover_records(stdout, truth):
    dump = recover.parse_dump(recover.strip_dot_commands(stdout))
    live = recover.live_view(truth)[1]
    rows = []
    for row in dump.rows:
        payload = row.payload
        # Identify the documented NUL loss using the live fixture row's own
        # rowid. Keep the occurrence as incomplete instead of scoring clipped text.
        for original in live.get(str(row.rowid), ()):
            clipped = tuple((kind, value.split("\0", 1)[0]) if kind == "text" else (kind, value)
                            for kind, value in original)
            if payload == clipped and clipped != original:
                payload = None
                break
        rows.append(Record(row.table, row.rowid, payload, lost_and_found=row.unattributed))
    return rows


def sqlite4n6_records(stdout, target):
    rows = []
    sources = Counter()
    formats = set()
    for line in io.StringIO(stdout):
        obj = json.loads(line)
        state = obj.get("state")
        table = obj.get("table")
        rowid = obj.get("rowid")
        if rowid is not None:
            rowid = int(rowid)
        sources[obj.get("recovery_source", obj.get("kind", "unspecified"))] += 1
        if obj.get("kind") == "fragment":
            rows.append(Record(table, rowid, None, state))
            continue
        values = obj["values"]
        if not isinstance(values, list) or not values:
            raise ValueError("sqlite4n6 values is not a populated array")
        if all(isinstance(value, list) for value in values):
            formats.add("typed")
            payload = recover.normalize_fields(values)
        else:
            formats.add("rendered")
            # Legacy 0.12.0 has no state/table column, and uses rowid 0 for
            # destroyed rowids. Its sources are retained as observations.
            if state is None and rowid == 0:
                rowid = None
            payload = tuple(sqlite4n6_cell(value) for value in values)
            if (len(payload) == target and rowid is not None and values[0] == str(rowid)):
                payload = (("text", "NULL"), *payload[1:])
        rows.append(Record(table, rowid, payload, state))
    if len(formats) > 1:
        raise ValueError("sqlite4n6 mixed typed and rendered payload formats")
    return rows, formats != {"typed"}, dict(sources)


def sqlite4n6_cell(value):
    if isinstance(value, dict) and "blob_base64" in value:
        blob = base64.b64decode(value["blob_base64"], validate=True)
        if "sha256" in value and sha256(blob).hexdigest() != value["sha256"]:
            raise ValueError("sqlite4n6 BLOB digest mismatch")
        return recover.normalize_pair("blob", blob.hex())
    if isinstance(value, str):
        return recover.normalize_pair("text", decimal_spelling(value))
    raise ValueError("unsupported sqlite4n6 JSONL value")


# Rust and Python use different exponent/decimal cutoffs for the same REAL.
# Normalize decimal spellings without applying binary rounding to integer/text.
def decimal_spelling(text):
    if not re.fullmatch(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?", text):
        return text
    try:
        negative, digits, exponent = Decimal(text).as_tuple()
    except InvalidOperation:
        return text
    coefficient = "".join(map(str, digits))
    significant = coefficient.rstrip("0")
    sign = "-" if negative else ""
    if not significant:
        return sign + "0"
    return f"{sign}{significant}e{exponent + len(coefficient) - len(significant)}"


def sqlite4n6_project(payload):
    projected = []
    for kind, value in payload:
        if kind == "blob":
            projected.append((kind, value))
            continue
        if kind == "null":
            value = "NULL"
        if kind == "real":
            value = str(struct.unpack(">d", bytes.fromhex(value))[0])
        projected.append(("text", decimal_spelling(value)))
    return tuple(projected)


def undark_columns(width):
    return (0, 1, 2, 3, 4, 5, 12, 13) if width == 14 else tuple(range(width))


def undark_project(payload):
    projected = []
    for index in undark_columns(len(payload)):
        kind, value = payload[index]
        if kind == "text":
            value = "".join(chr(byte) if 32 <= byte <= 126 else "." for byte in value.encode("utf-8"))
        projected.append((kind, value))
    return tuple(projected)


def undark_records(stdout, work, target):
    records = []
    for row in csv.reader(io.StringIO(stdout), strict=True):
        if not row:
            continue
        if not re.fullmatch(r"-?[0-9]+", row[0]):
            raise ValueError("undark CSV row has no integer key")
        if row[0] != "-1":
            continue
        payload = None
        if len(row) == target + 1:
            try:
                payload = tuple(undark_cell(row[i + 1], i, target, work) for i in undark_columns(target))
            except (ValueError, OSError):
                pass  # CSV row exists, but the selected projection is incomplete.
        records.append(Record(None, None, payload, "removed"))
    return records


def undark_cell(value, index, target, work):
    if index == (12 if target == 14 else 1):
        return recover.normalize_pair("text", value)
    if target == 14 and index == 13:
        if match := re.fullmatch(r"x'([0-9a-fA-F]*)'", value):
            return recover.normalize_pair("blob", bytes.fromhex(match[1]).hex())
        if re.fullmatch(r"[0-9]+\.blob", value):
            return recover.normalize_pair("blob", (work / value).read_bytes().hex())
        raise ValueError("unreadable undark BLOB token")
    if value == "NULL":
        return recover.normalize_pair("null", None)
    if match := re.fullmatch(r"x(-?[0-9]+)", value):
        number = int(match[1])
        if not -128 <= number <= 127:
            raise ValueError("invalid undark signed byte")
        return recover.normalize_pair("integer", number)
    if re.fullmatch(r"-?[0-9]+", value):
        return recover.normalize_pair("integer", value)
    raise ValueError("unreadable undark integer token")


def project_truth(truth, project):
    projected = {"table": truth["table"]}
    originals = defaultdict(set)
    for kind in ("live_rows", "deleted_rows", "superseded_rows"):
        projected[kind] = []
        for row in truth.get(kind, []):
            payload = recover.normalize_fields(row["fields"])
            key = project(payload)
            projected[kind].append(dict(rowid=row["rowid"], fields=key))
            originals[key].add(payload)
    return projected, {key for key, exact_keys in originals.items() if len(exact_keys) > 1}


def score_records(truth, rows, ambiguous=()):
    """Adapt oracle scores without duplicating its live check or truth counters."""
    claims, declared_live = [], []
    undecidable = 0
    for row in rows:
        collision = row.payload is not None and row.payload in ambiguous
        undecidable += collision
        payload = None if collision else row.payload
        item = (row.table, row.rowid, payload, row.lost_and_found or row.table is None)
        (declared_live if row.state and row.state.lower() == "live" else claims).append(item)
    score = recover.score(truth, truth["table"], claims, "carve")
    live_score = recover.score({"live_rows": truth["live_rows"]}, truth["table"], declared_live, "carve")
    # recover.score("carve") reports strict rowid rereads in live_reread.
    # live_reread_skipped also includes the rowid-less payload guard.
    live_reread = score["live_reread_skipped"] + live_score["live_reread_skipped"]
    incomplete = score["incomplete"] + live_score["incomplete"] - undecidable
    return dict(
        rows=len(rows), matched=score["matched"], spurious=score["spurious"], missed=score["missed"],
        live_reread=live_reread, matched_deleted=score["matched_deleted"],
        matched_superseded=score["matched_superseded"], unknown_table=sum(
            row.table is None or row.lost_and_found for row in rows),
        other_table=score["other_table"], incomplete=incomplete,
        lost_and_found=sum(row.lost_and_found for row in rows),
        lost_and_found_matched=score["matched_unattributed"] if any(row.lost_and_found for row in rows) else 0,
        declared_live_other=len(declared_live) - live_score["live_reread_skipped"] - live_score["incomplete"],
        ambiguous_projection=undecidable,
    )


def unavailable(reason):
    return dict(full_payload=None, projection=None, notes=[reason])


def measure_fqlite(fixture, files, truth, artifact, observations, artifact_error):
    if artifact_error:
        return unavailable(artifact_error)
    record = observations.get(fixture)
    if record is None:
        return unavailable("FQLite evidence has no entry for this fixture")
    try:
        expected = {item["file"]: item["sha256"] for item in record["inputs"]}
        if expected != files or len(expected) != len(record["inputs"]):
            return unavailable("FQLite input SHA-256 or sidecar set differs from this fixture")
        metrics = {key: record[key] for key in ("matched", "spurious", "missed", "live_reread")}
        if (any(type(number) is not int or number < 0 for number in metrics.values())
                or record["truth_deleted"] != len(truth["deleted_rows"])
                or truth.get("superseded_rows")
                or metrics["matched"] + metrics["missed"] != record["truth_deleted"]):
            raise ValueError("FQLite S4 counts do not reconcile with the fixture truth")
        metrics.update(rows=metrics["matched"] + metrics["spurious"] + metrics["live_reread"],
                       undecidable=None, unknown_table=None, incomplete=None)
        rule = dict(artifact["tool"]["projection"])
        rule.pop("byte_exact_matched", None)
        rule["table"] = "S4 mapped synthetic D/UNKNOWN rows to samples for payload comparison"
        notes = [
            "Recorded S4 value-level counts. Rows sums matched, spurious and live playback.",
            "S4 contains aggregate counts only. Per-row ambiguity, unknown-table total, incomplete total, "
            "--version output and process exit codes are unavailable.",
        ]
        if record.get("note"):
            notes.append(clean_message(record["note"]))
        return dict(full_payload=None, projection=dict(metrics, rule=rule), notes=notes)
    except (TypeError, KeyError, ValueError, AttributeError) as exc:
        return unavailable(f"Invalid FQLite evidence: {clean_message(str(exc))}")


def measure(name, db, truth, expected, work, entry, spec, historical):
    execution = dict(exit_code=None, input_before=None, input_after=None)
    notes = []
    output = unavailable("tool did not run")
    staged = None
    try:
        staged, before = recover.stage_copy(db, work)
        execution["input_before"] = before
        if before != expected:
            raise ValueError("staged SHA-256 differs from the source digest")
        if name == "FQLite":
            rel, files, artifact, observations, error = historical
            output = measure_fqlite(rel, files, truth, artifact, observations, error)
        else:
            rc, stdout, stderr, working = tool_run(name, entry, spec, staged, work)
            execution["exit_code"] = rc
            if stderr.strip():
                execution["stderr"] = clean_message(stderr, work)
            if working is not None:
                execution["sqlite_working_copy"] = working
                if working["before"] != before:
                    raise ValueError("SQLite working copy started with different bytes")
                if working["rewritten"]:
                    if staged.with_name(staged.name + "-journal").is_file():
                        notes.append("SQLite rolled back the journal in its disposable working copy. Matched "
                                     "rows include deleted fixture payloads restored into ordinary live cells.")
                    else:
                        notes.append("SQLite checkpointed the WAL in its disposable working copy. "
                                     "The score uses the committed view against fixture truth.")
            if rc != 0:
                if stdout.strip():
                    execution["stdout"] = clean_message(stdout, work)
                raise ValueError(f"tool exited {rc}")
            output = score_output(name, stdout, truth, work, execution)
    except (OSError, ValueError, KeyError, TypeError, OverflowError, csv.Error) as exc:
        output = unavailable(clean_message(str(exc), work))
    finally:
        if staged is not None:
            execution["input_after"] = file_hashes(staged)
        execution["source_after"] = file_hashes(db)
    if execution["input_before"] is not None and execution["input_before"] != execution["input_after"]:
        output = unavailable("staged input SHA-256 or sidecar set changed during the run")
    if execution["source_after"] != expected:
        output = unavailable("source input SHA-256 or sidecar set changed during the run")
    output["notes"].extend(notes)
    return output, execution


def score_output(name, stdout, truth, work, execution):
    project = None
    rule = None
    notes = []
    # The column count comes from a truth row. A negative control has no deleted
    # row, so fall back to the live view, which has the same columns.
    sample = truth["deleted_rows"][0] if truth["deleted_rows"] else truth["live_rows"][0]
    target = len(sample["fields"])
    if name == "mooncarve":
        rows, execution["report_version"] = mooncarve_records(stdout)
    elif name == ".recover":
        rows = recover_records(stdout, truth)
        notes.append("lost_and_found uses payload matching without table attribution. The documented "
                     "embedded-NUL truncation is incomplete; live playback is excluded before matching.")
    elif name == "sqlite4n6":
        rows, projected, execution["recovery_sources"] = sqlite4n6_records(stdout, target)
        if projected:
            project, rule = sqlite4n6_project, SQLITE4N6_RULE
            notes.append("Legacy JSONL omits table and state. Recovery source is preserved without inferring "
                         "a state; rendered scalars support a value projection only.")
    else:
        rows = undark_records(stdout, work, target)
        project, rule = undark_project, UNDARK_RULE
        notes.append(UNDARK_RULE["integer"])
    execution["emitted_states"] = dict(Counter(row.state or "unreported" for row in rows))
    if rows and all(row.payload is None for row in rows):
        output = unavailable("no emitted row can be scored using the adapter's payload representation")
        output["notes"].extend(notes)
        execution["incomplete"] = len(rows)
        return output
    if project is not None:
        truth, ambiguous = project_truth(truth, project)
        metrics = score_records(truth, rows, ambiguous)
        metrics["undecidable"] = metrics["incomplete"] + metrics["ambiguous_projection"]
        return dict(full_payload=None, projection=dict(metrics, rule=rule), notes=notes)
    metrics = score_records(truth, rows)
    return dict(full_payload=metrics, projection=None, notes=notes)


def collect(fixtures, entries, specs, fqlite, observations, error, scratch):
    inputs = {}
    rows = {}
    for fixture in FIXTURES:
        db = fixtures / fixture
        truth_path = db.with_suffix(".json")
        digests = file_hashes(db)
        files = {str(Path(fixture).with_name(name)): digest for name, digest in digests.items()}
        inputs[fixture] = dict(files=files, truth=None)
        try:
            truth = json_file(truth_path)
            inputs[fixture]["truth"] = dict(file=str(Path(fixture).with_suffix(".json")),
                                            sha256=recover.sha256_file(truth_path))
            if db.name not in digests:
                raise ValueError("missing database image")
            if (fixture.endswith("_wal.db") and db.name + "-wal" not in digests
                    or fixture.endswith("_journal.db") and db.name + "-journal" not in digests):
                raise ValueError("missing required fixture sidecar")
            # A fixture with no deletions is a legitimate negative control: the
            # hot-journal image has all its rows live, and the point of the row
            # is that a tool claims nothing there.
            if not isinstance(truth["deleted_rows"], list) or not isinstance(truth["live_rows"], list):
                raise ValueError("fixture truth is missing deleted or live rows")
            if not truth["deleted_rows"] and not truth["live_rows"]:
                raise ValueError("fixture truth is empty")
        except (ValueError, TypeError, KeyError, OSError) as exc:
            rows[fixture] = dict(truth=None, tools={name: unavailable(clean_message(str(exc))) for name in TOOLS})
            for spec in specs.values():
                spec["runs"][fixture] = dict(exit_code=None, input_before=None, input_after=None)
            continue
        results = {}
        rows[fixture] = dict(truth={kind: len(truth.get(kind + "_rows", []))
                                    for kind in ("deleted", "superseded", "live")}, tools=results)
        for name in TOOLS:
            spec = specs[name]
            with tempfile.TemporaryDirectory(dir=scratch) as temp:
                results[name], execution = measure(name, db, truth, digests, Path(temp), entries.get(name),
                                                   spec, (fixture, files, fqlite, observations, error))
            spec["runs"][fixture] = execution
    return inputs, rows


def summary_of(rows):
    summary = {}
    for name in TOOLS:
        results = [row["tools"][name] for row in rows.values()]
        summary[name] = dict(fixtures=len(results), valid_fixtures=0, full_payload=None, projection=None)
        for lane in ("full_payload", "projection"):
            counted = [result[lane] for result in results if result[lane] is not None]
            if not counted:
                continue
            totals = {"fixtures": len(counted)}
            for key in (*METRICS, "unknown_table", "incomplete", "lost_and_found", "lost_and_found_matched"):
                values = [value.get(key) for value in counted]
                totals[key] = sum(values) if None not in values else None
            summary[name][lane] = totals
            summary[name]["valid_fixtures"] += len(counted)
    return summary


def table_line(values):
    return "| " + " | ".join("n/a" if value is None else str(value) for value in values) + " |"


def render(rows, summary, gate):
    header = ("fixture", *[f"{name} {field}" for name in TOOLS for field in ("lane", *METRICS)])
    lines = ["# S5 same-input comparison", "", table_line(header), table_line(["---"] * len(header))]
    for fixture, row in rows.items():
        cells = [fixture]
        for result in row["tools"].values():
            lane = next((lane for lane in ("full_payload", "projection") if result[lane] is not None), None)
            cells.extend((lane, *((result.get(lane) or {}).get(key) for key in METRICS)))
        lines.append(table_line(cells))
    header = ("tool", "lane", "fixtures", *METRICS)
    lines.extend(("", table_line(header), table_line(["---"] * len(header))))
    for name, totals in summary.items():
        for lane in ("full_payload", "projection"):
            if result := totals[lane]:
                lines.append(table_line((name, lane, result["fixtures"], *(result[key] for key in METRICS))))
        if not totals["valid_fixtures"]:
            lines.append(table_line((name, None, 0, *[None] * len(METRICS))))
    seats = ", ".join(gate["valid_seats"]) or "none"
    status = "PASS" if gate["passed"] else "FAIL"
    lines.extend(("", f"Four-seat gate {status} ({len(gate['valid_seats'])}/4) — {seats}.",
                  "A required seat needs a measured lane on every fixture. `undark` is optional.",
                  "Projection scores count observed values. Undecidable counts incomplete rows and collisions "
                  "between distinct truth payloads after projection. FQLite only supplies historical aggregates."))
    notes = defaultdict(list)
    for fixture, row in rows.items():
        for name, result in row["tools"].items():
            for note in result["notes"]:
                notes[name, note].append(fixture)
    if notes:
        lines.append("")
    for (name, note), fixtures in notes.items():
        scope = "all fixtures" if len(fixtures) == len(rows) else ", ".join(fixtures)
        lines.append(f"- {name} ({scope}) — {note}")
    return "\n".join(lines) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixtures", type=Path, default=REPO / "tests/fixtures/data")
    parser.add_argument("--tools", type=Path, default=REPO / ".internal/s5-input/tools")
    parser.add_argument("--fqlite", type=Path, default=REPO / ".internal/s5-input/fqlite-s4.json")
    parser.add_argument("--out", type=Path, default=REPO / ".internal/s5-evidence/oracle")
    parser.add_argument("--require-four", action="store_true")
    args = parser.parse_args(argv)
    os.environ["LC_ALL"] = "C"
    fqlite, observations, error = load_fqlite(args.fqlite)
    entries, specs = identify_tools(args.tools.resolve(), fqlite)
    for spec in specs.values():
        spec["runs"] = {}
    with tempfile.TemporaryDirectory(prefix="s5-compare-") as scratch:
        inputs, rows = collect(args.fixtures.resolve(), entries, specs, fqlite, observations, error, scratch)
    for spec in specs.values():
        spec["exit_codes"] = {fixture: run["exit_code"] for fixture, run in spec["runs"].items()}
    versions = {run["report_version"] for run in specs["mooncarve"]["runs"].values() if "report_version" in run}
    if len(versions) == 1:
        specs["mooncarve"]["version"] = versions.pop()
    summary = summary_of(rows)
    valid = [name for name in REQUIRED if summary[name]["valid_fixtures"] == len(FIXTURES)]
    gate = dict(required=list(REQUIRED), valid_seats=valid, passed=len(valid) == len(REQUIRED),
                missing_seats=[name for name in REQUIRED if name not in valid], enforced=args.require_four)
    args.tools.mkdir(parents=True, exist_ok=True)
    write_json(args.tools / "tools.json", {"schema_version": 1, "tools": {
        name: {key: value for key, value in spec.items() if key not in ("runs", "exit_codes")}
        for name, spec in specs.items()
    }})
    args.out.mkdir(parents=True, exist_ok=True)
    write_json(args.out / "provenance.json", dict(schema_version=1, inputs=inputs, tools=specs, gate=gate,
               fqlite_evidence_sha256=recover.sha256_file(args.fqlite) if args.fqlite.is_file() else None))
    write_json(args.out / "rows.json", dict(schema_version=1, fixtures=rows, summary=summary, gate=gate))
    markdown = render(rows, summary, gate)
    (args.out / "summary.md").write_text(markdown, encoding="utf-8")
    print(markdown, end="")
    return int(args.require_four and not gate["passed"])


if __name__ == "__main__":
    raise SystemExit(main())
