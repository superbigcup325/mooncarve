#!/usr/bin/env python3
"""Run the S5-4 freeblock gate against fixed local fixture and Nemetz images."""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import shlex
import shutil
import subprocess
from typing import NamedTuple

import nemetz


ROOT = Path(__file__).resolve().parents[2]
GROUP_SIZES = {"deleted": 49, "updated": 6, "edge": 6, "nemetz": 141}
BASELINE_MATCHES = {"deleted": 10117, "updated": 627, "edge": 36, "nemetz": 11}
KEY_ERRORS = {"01/01-18.db", "05/05-04.db"}
REFUSALS = {"19/19-01_antifor.db", "19/19-02_antifor.db"}
COUNTS = ("truth", "matched", "spurious", "live_reread")
LANES = ("baseline", "candidate")


class TruthRow(NamedTuple):
    kind: str
    table: str
    index: int
    rowid: int | None


def json_text(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True)


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fields(pairs):
    return tuple(tuple(pair) for pair in pairs)


def fixture_matcher(db):
    truth = json.loads(db.with_suffix(".json").read_bytes())
    table = truth["table"]
    live = defaultdict(set)
    for row in truth["live_rows"]:
        payload = fields(row["fields"])
        live[int(row["rowid"])].add(payload)
        live[None].add(payload)

    answers = defaultdict(list)
    for kind in ("deleted", "superseded"):
        for index, row in enumerate(truth.get(f"{kind}_rows", [])):
            answers[fields(row["fields"])].append(TruthRow(kind, table, index, int(row["rowid"])))

    def match(record):
        payload = fields(record["columns"])
        reread = payload in live.get(record["rowid"], ())
        return reread, answers.get(payload, ()) if record["table"] == table else ()

    return sum(map(len, answers.values())), match


def nemetz_matcher(db):
    tables = nemetz.parse_key(db)
    schema = nemetz.table_schema(db)
    by_name = {}
    live = defaultdict(list)
    answers = defaultdict(list)
    for table in tables:
        name = table["name"]
        columns, alias = schema.get(name, (table["columns"], None))
        by_name[name] = {**table, "columns": columns, "alias": alias}
        for index, (deleted, typed) in enumerate(table["rows"]):
            if deleted:
                rowid = nemetz.rowid_of(by_name[name], typed)
                answers[name].append((TruthRow("deleted", name, index, rowid), typed))
            else:
                live[name].append(typed)

    def match(record):
        name = record["table"]
        table = by_name.get(name)
        if table is None:
            return False, ()
        pairs = list(record["columns"])
        alias = table["alias"]
        if alias is not None and alias < len(pairs):
            del pairs[alias]
        # Preserve nemetz.py's live check against the XML key's live payloads.
        reread = any(nemetz.row_matches(table, row, pairs) for row in live[name])
        return reread, (
            row for row, typed in answers[name] if nemetz.row_matches(table, typed, pairs)
        )

    return sum(map(len, answers.values())), match


def identity(record):
    key = [record["table"], record["rowid"], digest(json_text(record["columns"]).encode())]
    if record["rowid"] is None:
        first = record["provenance"][0]
        key.extend((first["page"], first["offset"]))
    return tuple(key)


def score(records, truth_count, match):
    matched_truth = set()
    matched_records = Counter()
    rereads, spurious = [], []
    # Let known rowids claim their exact truth before anonymous duplicate payloads.
    for record in sorted(records, key=lambda row: row["rowid"] is None):
        reread, answers = match(record)
        if reread:
            rereads.append(record)
            continue
        rowid = record["rowid"]
        hit = next((
            row for row in answers
            if row not in matched_truth
            and (rowid is None or row.rowid is None or rowid == row.rowid)
        ), None)
        if hit is None:
            spurious.append(record)
        else:
            matched_truth.add(hit)
            matched_records[identity(record)] += 1
    predicted = len(records)
    return {
        "truth": truth_count, "recovered": predicted, "matched": len(matched_truth),
        "spurious": len(spurious), "live_reread": len(rereads),
        "precision": len(matched_truth) / predicted if predicted else None,
        "spurious_records": spurious, "live_reread_records": rereads,
    }, matched_truth, matched_records


def run(command, log, timeout=180):
    log.write(f"$ {shlex.join(map(str, command))}\n")
    log.flush()
    try:
        process = subprocess.run(command, cwd=ROOT, capture_output=True, timeout=timeout)
        log.write(f"exit {process.returncode}\n")
        return process.returncode, process.stdout, process.stderr
    except (OSError, subprocess.TimeoutExpired) as error:
        log.write(f"{error}\n")
        return -1, b"", str(error).encode()


def log_output(log, *outputs):
    for output in outputs:
        if output:
            log.write(output.decode(errors="replace").rstrip() + "\n")


def verify_fixtures(binary, fixtures, log, reject):
    rereads = {}
    for group in ("deleted", "updated", "edge"):
        code, stdout, stderr = run([binary, "carve", fixtures / group], log)
        log_output(log, stdout, stderr)
        if code:
            reject(group, "verify_exit", code)
        lines = stdout.decode(errors="replace").split("\n\n", 1)[0].splitlines()
        if not lines:
            continue
        header = lines[0].split("\t")
        for line in lines[1:]:
            row = dict(zip(header, line.split("\t")))
            value = row.get("live_reread", "")
            if value.isdecimal():
                rereads[group, row["db"]] = int(value)
    return rereads


def read_report(binary, db, log):
    command = [binary, "report", db, "--no-timestamp"]
    code, stdout, stderr = run(command, log)
    log.write(f"stdout sha256 {digest(stdout)} ({len(stdout)} bytes)\n")
    if code:
        log_output(log, stdout)
    log_output(log, stderr)
    return code, stdout, stderr


def compare_reports(binary, db, log, allow_refusal, reject):
    first = read_report(binary, db, log)
    second = read_report(binary, db, log)
    repeatable = first == second
    if not repeatable:
        reject("deterministic_report", False)
    code, raw, _ = first
    result = {"exit": code, "repeatable": repeatable, "sha256": digest(raw)}
    if code == 2 and allow_refusal and b"BadFileLength(" in raw:
        result["status"] = "expected_bad_file_length"
        return result, []
    if code:
        reject("report_exit", code)
        return result, []
    try:
        report = json.loads(raw)
        records = report["recovered"]
        input_sha256 = report["input"]["sha256"]
        if not isinstance(records, list) or not isinstance(input_sha256, str):
            raise ValueError("invalid recovered array or input hash")
    except (ValueError, KeyError, TypeError) as error:
        reject("invalid_report", str(error))
        return result, []
    result.update(status="reported", input_sha256=input_sha256)
    return result, records


def rebuilt_samples(db, records, limit):
    tagged = [
        (record, part.removeprefix("header_length_rebuilt="))
        for record in records for part in record["basis"].split(",")
        if part.startswith("header_length_rebuilt=")
    ][:limit]
    if not tagged:
        return []
    with db.open("rb") as image:
        image.seek(16)
        page_size = int.from_bytes(image.read(2), "big")
        page_size = 65536 if page_size == 1 else page_size
        samples = []
        for record, rebuilt in tagged:
            origin = record["provenance"][0]
            offset = (origin["page"] - 1) * page_size + origin["offset"]
            image.seek(offset)
            observed = image.read(1)
            samples.append({
                "page": origin["page"], "offset": origin["offset"],
                "absolute_offset": offset, "rebuilt_byte": f"{int(rebuilt):02x}",
                "base_image_byte": observed.hex(), "following_bytes": image.read(8).hex(" "),
                "table": record["table"], "rowid": record["rowid"],
            })
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline-bin", "fixtures", "nemetz", "out"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    parser.add_argument("--check", action="store_true", help="exit 1 for a rejected candidate")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    failures = []

    def reject(database, metric, observed, lane=None):
        failure = {"database": database, "metric": metric, "observed": observed}
        if lane:
            failure["lane"] = lane
        failures.append(failure)

    moon = shutil.which("moon") or str(Path.home() / ".moon/bin/moon")
    commands = [
        [moon, "check", "--deny-warn"],
        [moon, "test", "--target", "all"],
        [moon, "build", "--target", "native", "cmd/mooncarve", "cmd/verify"],
    ]
    validation = {}
    with (out / "validation.log").open("w", encoding="utf-8") as log:
        for command in commands:
            label = shlex.join(["moon", *command[1:]])
            code, stdout, stderr = run(command, log, timeout=600)
            log_output(log, stdout, stderr)
            validation[label] = code
            if code:
                reject("candidate", label, code)

    built = validation["moon build --target native cmd/mooncarve cmd/verify"] == 0
    baseline = {name: args.baseline_bin.resolve() / f"{name}.exe" for name in ("verify", "mooncarve")}
    candidate = {
        name: ROOT / f"_build/native/debug/build/cmd/{name}/{name}.exe" for name in baseline
    }
    binaries = {"baseline": baseline, "candidate": candidate}
    fixtures = args.fixtures.resolve()
    databases = [
        (group, db.name, db) for group in ("deleted", "updated", "edge")
        for db in sorted((fixtures / group).glob("*.db"), key=lambda path: (path.name != "coalesced.db", path.name))
    ]
    corpus = args.nemetz.resolve()
    databases.extend(("nemetz", db.relative_to(corpus).as_posix(), db) for _, db in nemetz.discover(corpus))
    for group, size in GROUP_SIZES.items():
        count = sum(item[0] == group for item in databases)
        if count != size:
            reject(group, "database_count", count)

    totals = {group: {lane: Counter() for lane in LANES} for group in GROUP_SIZES}
    targets = {name: {lane: Counter() for lane in LANES} for name in ("coalesced.db", "0C")}
    details, samples = {}, []
    with (
        (out / "baseline.log").open("w", encoding="utf-8") as baseline_log,
        (out / "candidate.log").open("w", encoding="utf-8") as candidate_log,
    ):
        logs = {"baseline": baseline_log, "candidate": candidate_log}
        ready, rereads, binary_hashes = {}, {}, {}
        for lane in LANES:
            ready[lane] = lane == "baseline" or built
            binary_hashes[lane] = {}
            for name, path in binaries[lane].items():
                if ready[lane] and path.is_file():
                    binary_hashes[lane][name] = digest(path.read_bytes())
                else:
                    ready[lane] = False
                    reject(lane, "binary_unavailable", str(path))
            if ready[lane]:
                rereads[lane] = verify_fixtures(
                    binaries[lane]["verify"], fixtures, logs[lane],
                    lambda db, metric, value: reject(db, metric, value, lane),
                )

        for group, name, db in databases:
            label = f"{group}/{name}"
            key_error = None
            try:
                truth, match = nemetz_matcher(db) if group == "nemetz" else fixture_matcher(db)
            except (OSError, ValueError, KeyError, nemetz.KeyError_) as error:
                key_error = str(error)
                if group != "nemetz" or name not in KEY_ERRORS or not isinstance(error, nemetz.KeyError_):
                    reject(label, "answer_key", key_error)
                truth, match = 0, lambda _record: (False, ())
            results = {}
            entry = details[label] = {"key_error": key_error}
            for lane in LANES:
                if not ready[lane]:
                    continue
                report, records = compare_reports(
                    binaries[lane]["mooncarve"], db, logs[lane],
                    group == "nemetz" and name in REFUSALS,
                    lambda metric, value: reject(label, metric, value, lane),
                )
                try:
                    metrics, hits, identities = score(records, truth, match)
                except (KeyError, TypeError, ValueError, IndexError) as error:
                    reject(label, "invalid_recovered_record", str(error), lane)
                    continue
                results[lane] = hits, identities
                entry[lane] = {**report, **metrics}
                for metric in ("spurious", "live_reread"):
                    if metrics[metric]:
                        reject(label, metric, metrics[metric], lane)
                if group != "nemetz":
                    verified = rereads[lane].get((group, name))
                    if verified != metrics["live_reread"]:
                        reject(label, "verify_live_reread", verified, lane)
                counts = {key: metrics[key] for key in COUNTS}
                totals[group][lane].update(counts)
                if label == "deleted/coalesced.db":
                    targets["coalesced.db"][lane].update(counts)
                if group == "nemetz" and name.startswith("0C/"):
                    targets["0C"][lane].update(counts)
                if lane == "candidate" and len(samples) < 3:
                    try:
                        for row in rebuilt_samples(db, records, 3 - len(samples)):
                            samples.append({"database": label, **row})
                    except (OSError, KeyError, ValueError, IndexError) as error:
                        reject(label, "invalid_rebuilt_sample", str(error), lane)

            if len(results) != 2:
                continue
            if entry["baseline"].get("input_sha256") != entry["candidate"].get("input_sha256"):
                reject(label, "input_sha256", [entry[lane].get("input_sha256") for lane in LANES])
            if entry["baseline"]["exit"] != entry["candidate"]["exit"]:
                reject(label, "changed_report_exit", [entry[lane]["exit"] for lane in LANES])
            old_hits, old_rows = results["baseline"]
            new_hits, new_rows = results["candidate"]
            entry["diff"] = {
                "lost_truth": sorted(old_hits - new_hits),
                "added_truth": sorted(new_hits - old_hits),
                "lost_matched_identities": sorted((old_rows - new_rows).elements(), key=json_text),
                "added_matched_identities": sorted((new_rows - old_rows).elements(), key=json_text),
            }
            for metric in ("lost_truth", "lost_matched_identities"):
                if entry["diff"][metric]:
                    reject(label, metric, len(entry["diff"][metric]), "candidate")

    for group, expected in BASELINE_MATCHES.items():
        match_count = totals[group]["baseline"]["matched"]
        if match_count != expected:
            reject(group, "baseline_matched", match_count, "baseline")
    gains = {}
    for name, expected in {"coalesced.db": (0, 3), "0C": (8, 101)}.items():
        before, after = (targets[name][lane] for lane in LANES)
        if (before["matched"], before["truth"]) != expected:
            reject(name, "baseline_target_score", [before["matched"], before["truth"]], "baseline")
        gains[name] = {
            "baseline": before["matched"], "candidate": after["matched"], "truth": before["truth"],
            "gain": after["matched"] - before["matched"],
        }
    if max(item["gain"] for item in gains.values()) < 1:
        reject("coalesced.db or 0C", "gain", gains, "candidate")

    verdict = "rejected" if failures else "accepted"
    write_json(out / "scores.json", {"binaries_sha256": binary_hashes, "groups": totals, "databases": details})
    write_json(out / "decision.json", {
        "verdict": verdict, "failures": failures, "gains": gains,
        "rebuilt_byte_samples": samples, "validation_exit_codes": validation,
    })
    print("group\tbaseline matched/spurious/live_reread\tcandidate matched/spurious/live_reread")
    for group, lanes in totals.items():
        print(group, *("/".join(str(lanes[lane][key]) for key in COUNTS[1:]) for lane in LANES), sep="\t")
    for name, gain in gains.items():
        print(f"{name}: {gain['baseline']}/{gain['truth']} -> {gain['candidate']}/{gain['truth']} ({gain['gain']:+d})")
    print(f"{verdict}: {len(failures)} failed checks; {out / 'decision.json'}")
    return int(args.check and bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
