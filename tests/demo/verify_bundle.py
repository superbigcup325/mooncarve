#!/usr/bin/env python3
"""Verify the demo reports and January review evidence with offline inputs."""

import argparse
import csv
import hashlib
from html.parser import HTMLParser
import json
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
FIXTURES = Path("tests/fixtures/data/deleted")
NATIVE = ROOT / "_build/native/debug/build/cmd/mooncarve/mooncarve.exe"
REPORTS = (
    ("report.json", "4096_utf-8_many.db", ()),
    ("report.html", "4096_utf-8_many.db", ("--html",)),
    ("report-wal.json", "4096_utf-8_many_wal.db", ()),
)
SEATS = ("mooncarve", ".recover", "FQLite", "sqlite4n6")
SUM_LINE = re.compile(r"(\\?)([0-9a-fA-F]{64}) [ *](.+)")
SUM_ESCAPES = {"\\": "\\", "n": "\n", "r": "\r"}
SUM_TRANSLATION = str.maketrans({value: "\\" + key for key, value in SUM_ESCAPES.items()})


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_object(path):
    try:
        value = json.loads(path.read_bytes())
    except ValueError as error:
        raise ValueError(f"{path}: {error}") from error
    require(isinstance(value, dict), f"{path}: expected a JSON object")
    return value


def byte_difference(left, right):
    if left == right:
        return None
    offset = next((i for i, (a, b) in enumerate(zip(left, right)) if a != b),
                  min(len(left), len(right)))
    return f"first differing byte at offset {offset} ({len(left)} vs {len(right)} bytes)"


def native_report(binary, fixture, flags, output):
    # The report records the input path verbatim, including its relativity to ROOT.
    result = subprocess.run(
        [binary, "report", str(FIXTURES / fixture), "--no-timestamp", *flags, "-o", output],
        cwd=ROOT, capture_output=True, text=True, errors="replace",
    )
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()
        raise ValueError(f"native CLI exited {result.returncode}: {detail}")
    return output.read_bytes()


def check_reports(bundle, binary):
    regenerated, deterministic = [], []
    with tempfile.TemporaryDirectory(prefix="mooncarve-demo-") as directory:
        for name, fixture, flags in REPORTS:
            runs = []
            for run in (1, 2):
                try:
                    runs.append(native_report(binary, fixture, flags, Path(directory) / f"{run}-{name}"))
                except (OSError, ValueError) as error:
                    runs.append(None)
                    message = f"{name}, run {run}: {error}"
                    deterministic.append(message)
                    if run == 1:
                        regenerated.append(message)
            try:
                original = (bundle / name).read_bytes()
                if runs[0] is not None and (diff := byte_difference(original, runs[0])):
                    regenerated.append(f"{name}, bundle vs native: {diff}")
            except OSError as error:
                regenerated.append(f"{name}: {error}")
            if None not in runs and (diff := byte_difference(*runs)):
                deterministic.append(f"{name}, run 1 vs run 2: {diff}")
    return regenerated, deterministic


def bundle_files(bundle):
    files = {}
    directories = [bundle]
    for directory in directories:
        for path in directory.iterdir():
            name = path.relative_to(bundle).as_posix()
            if name == "SHA256SUMS":
                continue
            mode = path.lstat().st_mode
            if stat.S_ISDIR(mode):
                directories.append(path)
            elif stat.S_ISREG(mode):
                files[name] = path
            else:
                raise ValueError(f"{name!r}: expected a regular bundle file or directory")
    return files


def sha256(path):
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_sums(bundle, write_sums):
    files = bundle_files(bundle)
    manifest = bundle / "SHA256SUMS"
    if manifest.is_symlink():
        raise ValueError(f"{manifest}: expected a regular manifest")
    if manifest.exists():
        info = manifest.stat()
        require(stat.S_ISREG(info.st_mode), f"{manifest}: expected a regular manifest")
        require(not write_sums or info.st_nlink == 1, f"{manifest}: cannot rewrite a hard link")
    if write_sums:
        lines = []
        for name, path in sorted(files.items()):
            encoded = name.translate(SUM_TRANSLATION)
            prefix = "\\" if encoded != name else ""
            lines.append(f"{prefix}{sha256(path)}  {encoded}\n")
        manifest.write_bytes(os.fsencode("".join(lines)))
        print(f"  Wrote {manifest} ({len(files)} files)")

    errors, listed = [], {}
    for number, line in enumerate(os.fsdecode(manifest.read_bytes()).split("\n"), 1):
        if not line:
            continue
        match = SUM_LINE.fullmatch(line.removesuffix("\r"))
        if match is None:
            errors.append(f"SHA256SUMS line {number}: malformed checksum")
            continue
        escaped, digest, name = match.groups()
        if escaped:
            if not re.fullmatch(r"(?:[^\\]|\\[nr\\])+", name):
                errors.append(f"SHA256SUMS line {number}: invalid filename escape")
                continue
            name = re.sub(r"\\(.)", lambda item: SUM_ESCAPES[item[1]], name)
        if name in listed:
            errors.append(f"SHA256SUMS lists {name!r} more than once")
        listed[name] = digest.lower()
    errors.extend(f"SHA256SUMS missing {name!r}" for name in sorted(files.keys() - listed.keys()))
    errors.extend(f"SHA256SUMS lists extra file {name!r}" for name in sorted(listed.keys() - files.keys()))
    for name in sorted(files.keys() & listed.keys()):
        try:
            if sha256(files[name]) != listed[name]:
                errors.append(f"{name!r}: SHA-256 mismatch")
        except OSError as error:
            errors.append(f"{name!r}: {error}")
    if not errors:
        print(f"  SHA256SUMS covers {len(files)} files")
    return errors


class OfflineHTML(HTMLParser):
    url_attributes = {
        "action", "background", "cite", "formaction", "href", "manifest", "ping",
        "poster", "src", "srcdoc", "srcset", "xlink:href",
    }
    css_reference = re.compile(r"@import\b|\burl\s*\(|\bimage-set\s*\(", re.IGNORECASE)

    def __init__(self):
        super().__init__()
        self.tags = set()
        self.references = set()
        self.in_style = False

    def handle_starttag(self, tag, attrs):
        self.tags.add(tag)
        self.in_style = self.in_style or tag == "style"
        if tag == "link":
            self.references.add("<link>")
        for name, value in attrs:
            if (name in self.url_attributes or (tag, name) == ("object", "data")
                    or (tag, name) == ("meta", "http-equiv") and (value or "").lower() == "refresh"):
                self.references.add(f"<{tag}> {name}")
            if name == "style" and self.css_reference.search(value or ""):
                self.references.add(f"<{tag}> style URL or import")

    def handle_endtag(self, tag):
        if tag == "style":
            self.in_style = False

    def handle_data(self, data):
        if self.in_style and self.css_reference.search(data):
            self.references.add("<style> URL or import")


def check_html(bundle):
    html = (bundle / "report.html").read_text(encoding="utf-8")
    parser = OfflineHTML()
    parser.feed(html)
    parser.close()
    if re.search(r"https?://", html, re.IGNORECASE):
        parser.references.add("http:// or https://")
    errors = [f"report.html contains {ref}" for ref in sorted(parser.references)]
    errors.extend(f"report.html is missing <{tag}>" for tag in sorted({"html", "table"} - parser.tags))
    report = read_object(bundle / "report.json")
    entries = report.get("recovered", [])
    entry_id = entries[0].get("entryId") if entries else None
    digest = report.get("input", {}).get("sha256", "")
    has_entry = isinstance(entry_id, str) and entry_id and entry_id in html
    has_digest = (isinstance(digest, str) and re.fullmatch(r"[0-9a-fA-F]{64}", digest)
                  and digest.lower() in html.lower())
    if not (has_entry or has_digest):
        errors.append("report.html lacks the first entryId or input SHA-256 from report.json")
    return errors


def check_oracle(evidence):
    rows = read_object(evidence / "oracle/rows.json")
    provenance = read_object(evidence / "oracle/provenance.json")
    markdown = (evidence / "oracle/summary.md").read_text(encoding="utf-8").splitlines()
    gate = rows["gate"]
    require(gate == provenance["gate"] and gate["passed"] is True and gate["missing_seats"] == []
            and set(gate["required"]) == set(gate["valid_seats"]) == set(SEATS),
            "rows.json and provenance.json must agree on all four passing seats")
    fixtures = rows["fixtures"]
    require(fixtures and set(fixtures) == set(provenance["inputs"]),
            "rows.json and provenance.json must cover the same fixtures")
    gate_line = f"Four-seat gate PASS (4/4) — {', '.join(gate['valid_seats'])}."
    require(gate_line in markdown, "summary.md is missing the four-seat gate result")
    scores = []
    for seat in SEATS:
        summary = rows["summary"][seat]
        require(seat in provenance["tools"] and summary["valid_fixtures"] == len(fixtures),
                f"{seat}: incomplete fixture scores or tool provenance")
        score = summary["full_payload"] or summary["projection"]
        scores.append(f"{seat} matched={score['matched']}")
    print(f"  Oracle four seats 4/4, {', '.join(scores)}")
    return []


def check_cfreds(evidence):
    keys = read_object(evidence / "cfreds/keys.json")
    scores = read_object(evidence / "cfreds/scores.json")
    with (evidence / "cfreds/sweep.tsv").open(encoding="utf-8", newline="") as stream:
        header, *sweep = csv.reader(stream, delimiter="\t")
    require(header == ["db", "pages", "records", "fragments", "diagnostics", "status"],
            "sweep.tsv has an unexpected header")
    for row in sweep:
        require(len(row) == len(header) and row[-1] and all(value.isdecimal() for value in row[1:-1]),
                f"sweep.tsv has an invalid row: {row!r}")
    databases = scores["databases"]
    require(keys and len(keys) == len(databases) == len(sweep)
            and set(keys) == {row["db"] for row in databases} == {row[0] for row in sweep},
            "keys.json, scores.json and sweep.tsv must cover the same databases")
    for row in databases:
        for kind in ("deleted", "updated"):
            ids = keys[row["db"]][kind]["ids"]
            require(isinstance(ids, list) and len(ids) == row[f"truth_{kind}"],
                    f"{row['db']}: {kind} key count differs from scores.json")
    total = scores["total"]
    metrics = ("truth_deleted", "matched", "spurious", "missed", "live_reread",
               "truth_updated", "matched_updated")
    require(total["databases"] == len(databases) and all(
        total[key] == sum(row[key] for row in databases) for key in metrics
    ), "scores.json total differs from the per-database scores")
    print("  CFReDS total " + " ".join(f"{key}={total[key]}" for key in ("databases", *metrics, "status")))
    return []


BROWSER_EVIDENCE = ("browser/chromium", "browser/node")


def check_browser(evidence):
    # The shipped path is Chromium; the Node run is the host-only replay of the
    # same page. Prefer the browser, fall back to the host run when the sandbox
    # could not start Chromium.
    for name in BROWSER_EVIDENCE:
        path = evidence / name / "summary.json"
        if path.is_file():
            summary = read_object(path)
            runtime = name.split("/")[-1]
            break
    else:
        raise Missing(f"no browser evidence under {evidence}")
    trials = summary["cases"]["64"]["wasm-gc"]["trials"]
    timings = [trial["analysis_ms"] for trial in trials]
    limit = summary["max_analysis_seconds"]
    require(timings and all(math.isfinite(value) and value >= 0 for value in timings)
            and math.isfinite(limit) and limit > 0, "invalid 64 MiB timings or analysis limit")
    maximum = max(timings) / 1000
    print(f"  Browser {runtime} wasm-gc 64 MiB max analysis={maximum:.3f} s, limit={limit:g} s")
    errors = []
    if summary["check_passed"] is not True or summary["failures"] != []:
        errors.append(f"check_passed={summary['check_passed']!r}, failures={summary['failures']!r}")
    if maximum > limit:
        errors.append("64 MiB max analysis exceeds the recorded limit")
    return errors


def check_carve(evidence):
    decision = read_object(evidence / "carve/decision.json")
    verdict = decision["verdict"]
    require(verdict in ("rejected", "accepted"), f"decision.json has invalid verdict {verdict!r}")
    failures = decision["failures"]
    require(isinstance(failures, list), "decision.json failures must be an array")
    databases = ", ".join(sorted({item["database"] for item in failures})) or "none"
    print(f"  Carve verdict={verdict}, rejected databases={databases}")
    return []


def run_check(check, *args):
    try:
        return check(*args)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, IndexError, csv.Error) as error:
        return [str(error)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True, help="directory with the demo reports")
    parser.add_argument("--evidence", type=Path, default=ROOT / ".internal/s5-evidence",
                        help="directory with the January review evidence")
    parser.add_argument("--mooncarve", type=Path, default=NATIVE, help="path to the native CLI")
    parser.add_argument("--write-sums", action="store_true", help="rewrite the bundle's SHA256SUMS")
    parser.add_argument("--check", action="store_true", help="exit 1 if any verification fails")
    args = parser.parse_args()

    try:
        regenerated, deterministic = check_reports(args.bundle, args.mooncarve.resolve())
    except OSError as error:
        regenerated = deterministic = [str(error)]
    results = {
        "Report reproduction": regenerated,
        "SHA-256 coverage and digests": run_check(check_sums, args.bundle, args.write_sums),
        "Self-contained HTML": run_check(check_html, args.bundle),
        "Oracle evidence": run_check(check_oracle, args.evidence),
        "CFReDS evidence": run_check(check_cfreds, args.evidence),
        "Browser evidence": run_check(check_browser, args.evidence),
        "Carve evidence": run_check(check_carve, args.evidence),
        "Two-run determinism": deterministic,
    }
    failures = {name: errors for name, errors in results.items() if errors}
    for name in results:
        print(f"{'FAIL' if name in failures else 'PASS'} {name}")
    if failures:
        print(f"Summary: {len(failures)}/{len(results)} checks failed")
        for name, errors in failures.items():
            for error in errors:
                print(f"  {name}: {error}")
    else:
        print(f"Summary: all {len(results)} checks passed")
    return int(args.check and bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
