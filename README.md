# MoonCarve

**Recover deleted records from SQLite database files — with provenance, and a
report you can re-compute.** Pure MoonBit, one core, two entry points: a native
CLI and a browser page that never uploads your file.

`sqlite3 .recover` (since 3.29) walks the freelist page chain. It does not read
the freeblocks inside a page, so a row deleted into a page hole stays invisible.
MoonCarve reads both, and every recovered record carries where it came from.

> Status: **sprint 1 of 4** (one month, December cycle). Page and record
> decoding are partly in place; the b-tree walk, carving, WAL/journal overlay and
> the report layer are not. See [docs/ROADMAP.md](docs/ROADMAP.md).

## What it does

| Capability | Notes |
|---|---|
| Structural diagnosis | header, page kinds, b-tree integrity, freelist counts, WAL state |
| Live record reading | table b-tree walk, all serial types, overflow chains |
| Freelist recovery | trunk/leaf page walk with cycle and bounds guards |
| In-page carving | freeblocks and unallocated regions; a record is accepted only when it tiles the freed slot exactly |
| Provenance | every recovered record carries page, offset and frame numbers |
| Reproducible report | JSON + self-contained HTML, SHA-256 of the input, deterministic ordering |
| WAL and rollback journal | WAL frames by commit boundary; rollback journal replayed for `DELETE` mode |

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

## Build and test

Requires the MoonBit toolchain `1.0.0-rc1+3c0520448`.

```bash
moon version --all
moon check --deny-warn
moon test
```

## License

Apache-2.0. See [NOTICE](NOTICE) for the format documentation and prior art this
project reads and compares against.
