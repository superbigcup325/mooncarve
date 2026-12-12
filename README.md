# MoonCarve

**Recover deleted records from SQLite database files — with provenance, and a
report you can re-compute.** Pure MoonBit, one core, two entry points: a native
CLI and a browser page that never uploads your file.

`sqlite3 .recover` (since 3.29) walks the freelist page chain. It does not read
the freeblocks inside a page, so a row deleted into a page hole stays invisible.
MoonCarve reads both, and every recovered record carries where it came from.

> Status: **S1–S4 work** (all four sprints landed). `mooncarve report` reads a database,
> carves rows deleted into page freeblocks *and* rows left on freed pages, and
> applies the `-wal` and `-journal` sidecars, and writes a deterministic JSON or
> self-contained HTML report with provenance. On the fixtures: 100% precision,
> 100% recall where the evidence is a WAL or journal, 88.1% for in-page
> deletions, 93.4% when a whole table was deleted, zero live rows re-reported.
> The same core also runs in the browser with no upload (wasm-gc build first,
> 64 MiB of raw input; the JavaScript fallback takes 32 MiB). Measured against the
> the third-party SQLite Forensic Corpus, the NIST CFReDS reference set and, on
> the same bytes, against
> `sqlite3 .recover`, FQLite 5.41, sqlite4n6 0.12.0 and undark 0.7.1 —
> [docs/comparison.md](docs/comparison.md). The
> plan is in [docs/ROADMAP.md](docs/ROADMAP.md).

## What it does

| Capability | State | Notes |
|---|---|---|
| Structural diagnosis | shipped | header, page kinds, page ownership map |
| Live record reading | shipped | table b-tree walk, all serial types, overflow chains |
| Freelist accounting | shipped | trunk/leaf walk with cycle and bounds guards, checked against the header |
| WAL and journal overlay | shipped | committed frames are the current view; older versions are carved and classified `deleted` / `superseded` |
| Export | shipped | `--csv` for spreadsheets, `--rebuild` for a real database whose rows SQLite itself can read back (flat columns named from the source DDL, rowids preserved when they survived, overflow chains written when a value is too big for a page) |
| Coalesced freeblocks | shipped | one block holding several freed cells is read as a chain: payloads separated by up to eight bytes of debris left by the merge |
| Fragments | shipped | a record cut by a broken overflow chain reports the columns that survived, `tier: fragment`, `confidence: low`, never mixed with full records |
| Honest failures | shipped | `WITHOUT ROWID` tables and unreadable surfaces are diagnosed; a mutation suite asserts no mutant panics and every report is reproducible |
| Freed-page recovery | shipped | freed leaf pages still hold their cells; the table is inferred from the schema and rows whose rowid is live are dropped |
| In-page carving | shipped | a record is accepted only when it tiles the freed slot exactly; nothing is guessed |
| Provenance | shipped | every recovered record carries page, offset and length |
| Reproducible report | shipped (JSON, HTML) | SHA-256 of the main database bytes, sorted output, `--no-timestamp` for byte comparison, one self-contained page with no external request |
| Rebuild into `.db` | shipped | `--rebuild`: a real SQLite file whose rows the engine itself reads back (rowids and values compared) |
| Browser entry | shipped | `web/`: the same core compiled to JavaScript, File API as the `Source` adapter, report rendered in the page, no upload |

## What it does not do

| Excluded | Why |
|---|---|
| `secure_delete=ON` or post-`VACUUM` data | physically zeroed; no tool recovers it, and the report says so |
| BLOB type detection, plist/protobuf decoding | a separate problem from carving |
| CASE/UCO export, court-admissibility workflow | needs process, not code |
| SQLCipher | out of scope for the first release |
| Index page and ptrmap recovery | deliberately deferred to make room for rollback-journal replay |
| Streaming huge files | the browser entry has a size ceiling and points at the CLI |

## How it differs from the SQLite readers already in the MoonBit ecosystem

Five packages parse the SQLite file format; all of them are read-only and none
recovers a deleted row.

| Package | Capability | Difference |
|---|---|---|
| `chen333w/moon-lite` | pages, b-tree, records; reads the header's freelist fields only | no freelist walk, no WAL |
| `Derk2006/moonbase` | read/write `.db`, freelist at the pager layer | no WAL, no recovery |
| `geniuszby/pagelens` | walks freelist and WAL, read-only analysis | README states it does not recover |
| `prowk/MoonSQLiteFile` | read-only parser with a Node CLI | no recovery |
| `sssssurf/moonsqlite-inspect` | WAL version diff | no carving |

## Design rules

1. `core/` is pure: no I/O, no environment, no clock. That is what lets the same
   code run in the browser and in the CLI.
2. A record is never reported as deleted while its `(table, rowid)` is still live.
   This is enforced structurally and asserted in CI, not promised in prose.
3. Two runs on the same input produce byte-identical reports.

Layer boundaries, the `Source` port and the per-layer acceptance criteria are in
[docs/architecture.md](docs/architecture.md); the decisions and the alternatives
they rejected are in [docs/decisions.md](docs/decisions.md).

## Try it

Three commands, ten minutes, no upload: build the CLI, generate the fixtures with
the real `sqlite3` engine, and read a report from a database with rows deleted
inside page free space and one whose deletions are still only in its WAL.

```bash
moon build --target native cmd/mooncarve
python3 tests/fixtures/gen.py --out tests/fixtures/data --seed 20261202
./_build/native/debug/build/cmd/mooncarve/mooncarve.exe report \
  tests/fixtures/data/deleted/4096_utf-8_many.db --no-timestamp -o /tmp/report.json
```

[`docs/demo/README.md`](docs/demo/README.md) walks through what to look at — why
the in-page records say `guessed`/`low` with no rowid while a freed page's say
`deleted`/`medium`, what `overlay.wal_frames` means, and how the same analysis
renders in the browser.
A trimmed report is in [`docs/demo/sample-report.json`](docs/demo/sample-report.json).

## Build and test

The 0.1.1 development build uses compiler and core `1.0.0-rc2+ca74ebe6d` with Moon CLI `0.1.20261207`.

```bash
moon version --all
moon check --deny-warn
moon test
```

## License

Apache-2.0. See [NOTICE](NOTICE) for the format documentation and prior art this
project reads and compares against.
