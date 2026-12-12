# Architecture: layers, dependency direction and contracts

One MoonBit module: a pure `core`, a native CLI and a browser entry that bind
it. This file fixes what belongs in which layer, which way dependencies point,
what each layer exports, and how each layer is accepted. The schedule is in
[`ROADMAP.md`](ROADMAP.md); the decisions below, and the alternatives they
rejected, are in [`decisions.md`](decisions.md).

The pure/impure split is not a style preference: it is what lets one build of
the core serve a native binary and a browser page, and what makes the core
testable against bytes without a filesystem.

## 1 Invariants the layers exist to protect

| # | Invariant | Enforced by |
|---|---|---|
| I1 | `core` does no I/O: no file, no network, no environment, no clock, no printing | imports reviewed at the package boundary; the wasm-gc build has nothing to link against |
| I2 | Same input, same report bytes | explicit sorting before output, one timestamp field, two-run diff in CI |
| I3 | No input panics | every read bounds-checked, failures are typed `suberror` |
| I4 | Every recovered record carries provenance and a `basis` | `CellRef` is a required field of every result, never optional |
| I5 | A live row is never reported as deleted | complement-first carving plus `live_rowids` exclusion (D2); `cmd/verify carve` computes an identity-aware `live_reread` and exits non-zero on any, on the whole corpus |

## 2 Layers and dependency direction

Edges are listed in the table below; they are authoritative, the sketch is not.

```
cmd/mooncarve ─┐
cmd/verify    ─┼─→ core ─┬─→ report ─┐
web/          ─┘         ├─→ carve ──┤
                         ├─→ freelist┼─→ btree ─→ record ─→ page
                         ├─→ wal ────┤
                         └─→ journal ┘
```

`wal` and `journal` take bytes and return records, so they depend on nothing but
the standard library; `freelist` reads `page`, `btree` reads `page` and `record`,
and `carve` reads `page`, `record`, `btree` and `freelist`. The table below, not
the sketch, is authoritative.

| Package | Responsibility | Change it absorbs | Depends on | Est. |
|---|---|---|---|---|
| `core/` (root) | `Source` port, `analyze` orchestration: the single entry point | entry shape (CLI, browser, a future MCP) | every core layer | 120 |
| `core/page` | header, page size, page kinds, page map, byte ranges | file-format version drift | — | 250 |
| `core/record` | varints, serial types, record header, column decode, UTF-8/UTF-16 | column-type and encoding extensions | `page` | 300 |
| `core/btree` | table b-tree walk, cell pointer array, `live_cell_extents`, `cell_at`, overflow chains | page layout and cell variants | `page`, `record` | 450 |
| `core/freelist` | trunk/leaf walk with cycle and bounds guards | freelist encoding versions | `page` | 150 |
| `core/carve` | complement-first reconstruction, exact-tiling acceptance, dedupe, tier, confidence and state | reconstruction strategy (the most volatile part; hence its own layer) | `page`, `record`, `btree`, `freelist` | 500 |
| `core/wal` | frames, checksums, commit boundaries, version merge | WAL format and concurrency model | — (bytes in, frames out) | 350 |
| `core/journal` | rollback-journal header and page replay (`DELETE` mode) | journal mode differences | — (bytes in, records out) | 180 |
| `core/export` | CSV and the rebuilt `.db`: values in, text or image out | export formats, spreadsheet and rebuild conventions | `record`, `carve` | 400 |
| `core/report` | evidence model, deterministic ordering, SHA-256, HTML | report schema, the external contract | `record`, `carve` | 300 |
| `cmd/mooncarve` | arguments, file → `Source`, report to disk, exit codes | command-line habits | `core`, `report`, `export` | 200 |
| `cmd/verify` | fixture and corpus harness, precision/recall tables | fixture format and corpus layout | `core` and every core layer it checks | 250 |
| `web/` | File API → `Source`, single-threaded, download (S4) | browser APIs | `core` | 300 |

Rules that keep this from rotting:

1. Dependencies point toward `core` and downward inside it. `core` never
   imports a binding: no `cmd/`, no `web/`, no printing.
2. A layer must be testable against a mock `Source` alone. If testing it needs
   two live packages, the boundary is wrong.
3. A new layer has to name the change it absorbs. If it cannot, it is a
   directory, not a layer.
4. `core/` (root) is a real package, not a folder of subpackages: it holds the
   port and `analyze`, and importers address it as `@core`. Verified
   2026-12-02: a package named `core` at the module root compiles, an importer
   gets `@core`, and `"<module>/core" @alias` in `moon.pkg` works if that name
   ever clashes.

## 3 The two faces of `core`

`core` is one module with two documented faces (D1). The split is a contract
and a code review rule, not extra packages.

| Face | Exports | Consumers |
|---|---|---|
| reader | header, page kinds, page map, b-tree walk, record decode, overflow assembly, WAL/journal overlay | third parties using it as a plain parser, and the analyzer |
| analyzer | carving, diagnosis, confidence and state, report assembly | `cmd/`, `web/` |

The reader must not normalize away byte-level detail the analyzer needs. These
four exports are part of the contract and are checked in review:

- `live_cell_extents(page) -> Array[CellRef]` — byte ranges still live on that page
- `free_regions(page) -> Array[ByteRange]` — freeblock chain and unallocated area, coalesced
- `live_rowids(table) -> Set[Int64]` — rows reachable from the current image
- `cell_at(page, offset) -> CellRef raise RecordError` — read any offset, assume
  nothing is at a legal position

An implementation that computes the live complement inline and does not export
`free_regions` is rejected: `core/freelist` and S2's acceptance read exactly
that export.

Delivered form (S1): `free_regions` returns page-relative half-open ranges that
include each freeblock's four metadata bytes and coalesce with an adjacent
unallocated run; `CellRef.offset` is page-relative. Overflow chains that do not
end on a zero next-pointer are rejected rather than truncated, so a record is
never reported from a chain whose length cannot be established — S2 can relax
that to a `Medium` confidence once `basis` exists.

Carving has two passes. Pass 1 reads freeblocks on pages a b-tree still
references and accepts a record only when it ends exactly on the slot's last
byte. The freeblock header's four bytes overwrite the freed cell's payload-size
and rowid varints, so the payload begins inside the slot; the start offset is
found by requiring the whole decode to consume the slot, and more than one tiling
start drops the slot as ambiguous. A hole record never carries a rowid: the cell
header the slot may still hold is checked against the same record and is not
evidence of identity (D19), so the report says `null` instead of guessing.

Sidecars: `core/wal` and `core/journal` parse `-wal` and `-journal` without I/O.
The analyzer builds the current view (base plus committed WAL frames, resized to
the last commit's page count). Replaced checkpoint pages and earlier committed
images provide history. Writes superseded within one transaction never became
visible. Classification compares each history record with the live view.
A torn WAL or journal stops at the first inconsistent frame or
record and keeps what it validated.

Pass 2 reads pages the freelist owns and nothing references, and pages no table
reaches at all (orphans). A freed leaf page keeps its header, cell array and cells,
so its rows carry rowids, but the page carries no table name: the table is inferred
from the schema and the row is attributed only when exactly one table has its
column count, otherwise the page is dropped with a diagnostic. The row is then
classified against that table's live view — an unchanged live rowid is a moved copy
and is dropped, a live rowid with another payload is `superseded`, and only a rowid
absent from the live set is `deleted` — never above `medium`, because the table is
an inference (D19).

## 4 The one port

```moonbit
pub(open) trait Source {
  size(Self) -> UInt64
  read(Self, offset : UInt64, len : Int) -> Bytes raise SourceError
}
```

Verified against the pinned toolchain on 2026-12-02: this trait, an
`impl Source for X with size(self) { … }` body, and calls made from a
`fn[S : Source]` context all compile. A concrete value cannot call `size()` as a
method without an explicit promotion, so `analyze` is written as
`fn[S : Source] analyze(source : S, …)` — one static entry, no trait objects.

Three adapters: whole file (CLI) and chunked reads over the File API (browser)
live in the bindings; the byte-array adapter can live in `core`, because reading
from bytes needs nothing from the outside. An out-of-range read is a `Format`
error, never a panic.

There is no `Sink`. The report is a value; writing a file and triggering a
download are one call each at the entry point. A port earns its trait on the
third use (D9).

`core` stays pure because it only calls a function it was handed: the adapter
owns the handle, the core owns the arithmetic.

## 5 Data model

| Type | Meaning | Constraint |
|---|---|---|
| `FileHeader` | page size, encoding, freelist head, schema page, journal clues | page size a power of two in 512..65536, else `Format` |
| `PageId` | 1-based page number | 0 and numbers past `page_count` are rejected |
| `PageKind` | interior/leaf table, interior/leaf index, overflow, freelist trunk/leaf, ptrmap, lock | unknown kinds keep their raw value; they are not dropped |
| `CellRef` | `{page, offset, len}` | provenance of every result, never empty |
| `ByteRange` | `{start, len}` | set arithmetic for free regions and carve intervals |
| `Record` | column values plus the raw byte span | column count capped, so a forged header cannot force a huge allocation |
| `RecoveryTier` | `Full` \| `Fragment` | two result sets, never merged (D4) |
| `RecordState` | `Current` \| `Superseded` \| `Deleted` \| `Guessed` \| `RowidReused` | which version this is; orthogonal to confidence (D5) |
| `Confidence` | `High` \| `Medium` \| `Low` | always carries a non-empty `basis` |
| `Report` | header, diagnosis, both result sets, parameters, version, hashes | serialization is deterministic (§7) |

## 6 Errors and exit codes

Each package raises its own `suberror`. The conversion to a user-facing
category happens once, at the entry point (D10).

| Category | Triggers | CLI exit | Web |
|---|---|---|---|
| `Format` | bad header, page out of range, incoherent structure | 2 | error bar plus the partial result already parsed |
| `Unsupported` | encrypted database, `PERSIST`/`TRUNCATE` journal, unknown page-kind combination | 3 | points at the CLI |
| `Capacity` | browser size ceiling, memory budget | not raised: the native CLI has no ceiling and reads what the filesystem gives it | refuses the file and points at the CLI |
| `Internal` | assertion failed | 70, if a build ever raises it; the current one has no assertion that can fire on input | carries a diagnostic id |

The native CLI produces 0, 1 (usage), 2 and 3. `Capacity` is the browser's
ceiling — a measured one, see `browser-performance.md` — and there is no
equivalent in the CLI, so no number is invented for it. A report that would not
fit in memory fails as an allocation error rather than a typed exit.

Recoverable failures are per page: record a diagnostic, keep scanning.
Unrecoverable failures are per file: raise with what, where and why. No empty
catch, no catch-and-log, no `catch Exception` fallback. A batch failure names
the page it happened on.

## 7 Determinism

| Source of nondeterminism | Countermeasure |
|---|---|
| map/set iteration order | every collection is sorted before output, by `(page, offset, table, rowid, state)` or `(table, rowid)`; the record order is a total order, not a key with ties |
| time | a single `generated_at` field; `--no-timestamp` removes it for byte comparison |
| floats | not used |
| hashing | `input.sha256` covers the original main database bytes. To reproduce an overlay analysis, retain its sidecars as well. Hash the rendered report separately when packaging evidence. |
| versioning | tool version and `schema_version` are both in the report |
| rebuilt `.db` | table names and rowid order fixed; `Full` and `Fragment` land in `recovered_records` and `recovered_fragments`, never mixed |

## 8 Acceptance per layer

| Layer | Harness | Criterion |
|---|---|---|
| `page`, `record` | unit tests plus row-for-row comparison against Python `sqlite3` on 30+ fixtures | all green |
| `btree` | agreement with `PRAGMA integrity_check`, `page_count`, `freelist_count` | all green |
| `freelist` | hand-labelled expectations on the delete fixtures | all green |
| `carve` | fixture ground truth, Nemetz answer keys and the NIST CFReDS reference set, precision and recall with denominators | numbers published, compared per version ([`comparison.md`](comparison.md); L2 wired 2026-12-07, L3 2026-12-07) |
| I5 | the whole corpus, main image and overlays | 0 live-row re-read; CI gate, no switch |
| `wal`, `journal` | double run against `sqlite3` checkpoint and journal behaviour | all green |
| malformed input | truncation, bit flips, page-number cycles | 0 panics |
| report | two runs byte-identical; wasm and native identical | empty diff |
| oracle | same bytes through `sqlite3 .recover`, headless FQLite 5.41, sqlite4n6 0.12.0 and undark 0.7.1 | one matcher, two lane kinds: `.recover` and mooncarve byte-exact, FQLite and sqlite4n6 on the printable projection; per-tool provenance and a live-row gate; differences documented in [`comparison.md`](comparison.md) |

## 9 Not a layer

- No `services/` (there are no business rules) and no `utils/`: varints belong
  to `record`, byte order to `page`, intervals to `carve`.
- Index pages and ptrmap are diagnosed, not recovered (D6 accepted cost).
- No MCP or HTTP interface in this release.
