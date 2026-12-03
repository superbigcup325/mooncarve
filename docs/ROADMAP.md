# Roadmap and acceptance

One month, four sprints of seven days, starting 2026-12-02. Two hackathon
review points: the December cycle (submission) and the January cycle (second
quarter and first half-year review), which adds no scope. The earlier eight-week
plan maps onto this one as S1 = W1–W2, S2 = W3–W4, S3 = W5–W6, S4 = W7–W8.

Layer boundaries, contracts and per-layer acceptance are in
[`architecture.md`](architecture.md).

| Sprint | Dates | Scope | Gate at the end |
|---|---|---|---|
| S1 | 12-02 → 12-08 | page, record, b-tree, fixture generator, `cmd/verify decode` | 30+ fixtures agree with Python `sqlite3`; corrupt files exit 2 |
| S2 | 12-09 → 12-15 | freelist, `free_regions`, carving, confidence/state | **Gate A**: precision and recall published with denominators |
| S3 | 12-16 → 12-22 | WAL, rollback journal, report (JSON), determinism, `cmd/mooncarve` | **Gate B**: 0 live-row re-read with overlays; two runs byte-identical |
| S4 | 12-23 → 12-29 | HTML report, browser entry, multi-tool comparison, docs, demo | native and browser entries produce the same report |
| freeze | 12-30 → 01-02 | submission material only | December cycle review |

Toolchain is pinned at `1.0.0-rc1+3c0520448`; do not upgrade mid-sprint.
Python is the system `python3` with the standard-library `sqlite3`; the fixture
generator installs nothing.

## S1 · Decode and walk (12-02 → 12-08)

**Deliverables**

- `core/page`: page-kind classification, page map, `free_regions` over the real
  freeblock chain (header, page size and encoding are already delivered)
- `core/record`: full serial-type table, record header, column decode, UTF-8 and
  UTF-16LE/BE
- `core/btree`: leaf and interior walk, cell pointer array, `live_cell_extents`,
  `cell_at`, overflow chain assembly
- `tests/fixtures/gen.py`: deterministic generator, matrix of 30+ databases plus
  `expect/*.json`. Generated output stays out of git; CI regenerates it with the
  fixed seed
- `cmd/verify decode`: row-for-row comparison, one summary table, non-zero exit
  on any mismatch
- fix: `text_encoding_of` reports an unknown encoding field as `BadPageSize`

**Prerequisites** — none beyond the toolchain; the module, CI and licence files
are in place.

**Exit criteria**

```bash
export PATH="$HOME/.moon/bin:$PATH"
moon version --all
moon check --deny-warn
moon test --target all
python3 tests/fixtures/gen.py --out tests/fixtures/data  --seed 20261202
python3 tests/fixtures/gen.py --out tests/fixtures/data2 --seed 20261202
diff -r tests/fixtures/data tests/fixtures/data2
moon run cmd/verify -- decode tests/fixtures/data/ok
moon run cmd/verify -- decode tests/fixtures/data/corrupt
moon build --target wasm-gc
```

| Check | Pass |
|---|---|
| `moon test --target all` | all green |
| `diff -r` | no output: the generator is deterministic |
| `decode` on `data/ok` | `mismatches = 0` over ≥30 databases |
| `decode` on `data/corrupt` | structured error, exit 2, no abort |
| `moon build --target wasm-gc` | succeeds |
| coverage | line coverage of `core` reported (no threshold, but reported) |

**Risk** — the fixture matrix, not the decoder, is what overruns. Response:
narrow page sizes to 512 and 4096 for the bulk, keep 65536 on two databases;
the decoders stay in scope.

## S2 · Free space and carving (12-09 → 12-15)

**Deliverables**

- `core/freelist`: trunk/leaf walk with cycle and bounds guards, diagnostics
  instead of aborts
- `core/carve`: complement-first reconstruction, exact-tiling acceptance,
  `(table, rowid)` exclusion, dedupe, tier, confidence and state with `basis`
- delete fixtures with hand-labelled ground truth
- `cmd/verify freelist` and `cmd/verify carve`: tp/fp/fn, precision, recall and
  the denominator printed as a table

**Prerequisites** — S1 green; `live_rowids` and `live_cell_extents` exported.

**Exit criteria**

```bash
moon test --target all
moon run cmd/verify -- freelist tests/fixtures/data/ok
moon run cmd/verify -- carve    tests/fixtures/data/deleted
```

| Check | Pass |
|---|---|
| `freelist` | agrees with `page_count`, `freelist_count`, `PRAGMA integrity_check` |
| `carve` | prints precision and recall with denominators, `live_reread = 0` |
| Gate A | the two numbers exist and are quotable without reading code |

**Landed 2026-12-03 (MVP).** `core/freelist` walks the chain and is checked
against the header; `core/carve` runs two passes — freeblocks on live pages, then
freed leaf pages attributed through the schema with a live-rowid guard;
`cmd/verify freelist` and `cmd/verify carve` print the tables below;
`core/report` renders deterministic JSON and a self-contained HTML page with
SHA-256; `cmd/mooncarve report` is the native entry.

Measured on 49 delete fixtures (`gen.py`, seed 20261202), independently
recomputed from the report JSON:

| Scenario | Deleted | Recovered | Precision | Recall | live_reread |
|---|---|---|---|---|---|
| `in_page` (26 fixtures, `freelist_count = 0`) | 4104 | 3617 | 100% | 88.1% | 0 |
| `bulk` (3 fixtures, a contiguous id range) | 483 | 289 | 100% | 59.8% | 0 |
| `freed_pages` (10 fixtures, deletes emptied pages) | 2592 | 238 | 100% | 9.1% | 0 |
| `freelist` (4 fixtures, table emptied) | 4424 | 4134 | 100% | 93.4% | 0 |
| `coalesced` (1 fixture, several freed cells in one block) | 3 | 0 | — | 0% | 0 |

The scenario label comes from the file after the delete, not from the intent of
the test: on 512-byte pages a third of the rows can empty whole leaf pages, and
those rows sit in the freelist rather than in a hole. `freed_pages` stays low for
a structural reason: a page that is freed while holding rows that moved elsewhere
holds stale copies of live rows, and the live-rowid guard drops them (357 drops on
these fixtures). `freelist` is the case where the whole table was deleted, so no
surviving row can shadow the stale copies, and recall is 93.4%.

`bulk` is the shape a mass delete leaves: a contiguous id range frees whole leaf
pages, so most of those rows are in the freelist rather than in a hole, and the
scenario scores like `freed_pages` does. `coalesced` is measured at zero and kept
in the table rather than dropped: one freeblock holding several freed cells loses
the leading byte of the first record header, and the carver does not yet rebuild
it (D18).

**Risk** — exact tiling rejects more than expected and recall looks bad.
Response: publish the number. Relaxing the rule is a correctness regression
(D3), not a schedule fix.

## S3 · Overlay and report (12-16 → 12-22)

**Deliverables**

- `core/wal`: frames, two-part checksums, commit boundaries, version merge
- `core/journal`: header and page replay for `DELETE` mode; `PERSIST`/`TRUNCATE`
  diagnosed, not replayed
- `core/report`: evidence model, deterministic JSON, SHA-256 of input and of the
  normalized body, provenance on every record
- `core/` root package: `Source` port and `analyze`
- `cmd/mooncarve report`: file → `Source` → report, `--no-timestamp`, exit codes
  per [`architecture.md`](architecture.md) §6
- CI: a two-run byte diff job and the corpus Gate B job

**Prerequisites** — S2 green; Gate A numbers recorded.

**Exit criteria**

```bash
moon run cmd/verify -- wal     tests/fixtures/wal
moon run cmd/verify -- journal tests/fixtures/journal
moon run cmd/verify -- corpus  tests/fixtures/corpus
moon run cmd/mooncarve -- report tests/fixtures/deleted/a.db --no-timestamp -o a.json
moon run cmd/mooncarve -- report tests/fixtures/deleted/a.db --no-timestamp -o b.json
cmp a.json b.json
```

| Check | Pass |
|---|---|
| `wal` | commit boundaries and frame validity match `sqlite3` checkpoint behaviour |
| `journal` | replayed image matches the pre-`DELETE` state of the fixture |
| `corpus` | `live_reread = 0` over the whole corpus, overlays included |
| `cmp` | byte-identical reports |
| CI | both jobs red on a regression, no manual step |

**Risk** — WAL checksums and the journal nonce cost more than a day. Response:
ship `DELETE`-only, record the gap in the report diagnostics (D6 already accepts
that cost); `PERSIST`/`TRUNCATE` diagnosis is text, not logic.

## S4 · Entries and evidence (12-23 → 12-29)

**Deliverables**

- ~~self-contained HTML report (inline CSS, no network request when opened)~~ —
  delivered with the MVP: `report --html`
- ~~browser entry: File API → `Source`, download of the report, no upload~~ —
  delivered: `web/`, byte-identical reports against the CLI (JSON, HTML, WAL)
- ~~export path: `--csv` and a `.db` rebuild~~ — delivered; the rebuild is judged
  by opening the result with SQLite and comparing rowids and values
- browser entry: File API → `Source`, download of the report, no upload, single
  threaded
- CLI polish: `-o`, `--html`, documented exit codes
- multi-tool comparison table for the same fixtures: `sqlite3 .recover`,
  headless FQLite, sqlite4n6
- docs: README status and comparison, architecture and roadmap current
- demo material for the December review

**Prerequisites** — S3 green; Gate B holds.

**Exit criteria**

```bash
moon check --deny-warn
moon test --target all
moon fmt && moon info && git diff --exit-code
moon build --target wasm-gc
moon run cmd/mooncarve -- report tests/fixtures/deleted/a.db --no-timestamp -o native.json
```

| Check | Pass |
|---|---|
| native vs browser | the bytes the page downloads for the same fixture equal `native.json` |
| HTML | opens offline, no outbound request |
| comparison table | every difference against the other tools explained, none hidden |
| `moon fmt && moon info` | clean diff |

The browser comparison is run by hand in S4 and recorded with the acceptance
output: there is no headless browser harness, and inventing one is not in scope.

## Hard gates

- **Gate A, end of S2.** Precision and recall on the fixtures exist as published
  numbers with denominators. No numbers means the harness is not built, and
  adding features before that is a regression in priority.
- **Gate B, end of S2 on the main image and end of S3 with overlays.** Zero live
  rows re-reported as deleted across the corpus. If it fails, feature work stops
  and the carving acceptance rule is revisited.

## Validation layers

| Layer | Source | Purpose |
|---|---|---|
| L1 | fixtures generated by `tests/fixtures/gen.py` from the real `sqlite3` engine | controlled scenarios, reproducible |
| L2 | Nemetz SQLite Forensic Corpus (DFRWS EU 2018, CC0, per-database XML answer keys) | third-party ground truth |
| L3 | a small NIST CFReDS sample | real-world malformed input |

Two scenarios are mandatory because they are the known structural sources of
false positives: a b-tree rebalancing merge that moves a live row onto a freed
page, and a table dropped and recreated with the same schema.

## Cutting order when a sprint slips

Already cut; do not build unless the sprint empties: browser worker concurrency
(single-threaded instead), the rebuilt `.db` output branch, journal
`PERSIST`/`TRUNCATE` replay (diagnosis only), index page and ptrmap recovery.

Order when a sprint actually slips:

1. HTML depth — inline CSS only, one page, no charts
2. rebuilt `.db` output branch
3. journal `PERSIST`/`TRUNCATE` (diagnostic only, already the default)
4. index page and ptrmap diagnosis (already out)

The page → record → b-tree → freelist → carving → report → CLI chain is not cut.
There is no project without carving and the zero-live-re-read rule.

## Status, 2026-12-03 (S1–S4 landed)

| Area | State |
|---|---|
| module manifest, Apache-2.0, NOTICE, README | delivered |
| CI: `check --deny-warn`, fmt diff, `test --target all`, interface diff | delivered |
| CI: `decode-fixtures` and `carve-mvp` jobs | delivered (local runs; GitHub Actions not exercised yet) |
| `core/page`: header, page kinds, page map, `free_regions`, `free_blocks` | delivered |
| `core/record`: varint, serial types, record header, column decode, UTF-16 | delivered |
| `core/btree`: table walk, cell extents, `cell_at`, overflow chains, `live_rowids` | delivered |
| `core/freelist`: trunk/leaf walk, header cross-check, diagnostics | delivered |
| `core/wal`: header and frame parsing, running checksums, commit boundaries | delivered |
| `core/journal`: header, records, checksums, torn-journal tolerance | delivered |
| `core/carve`: in-page freeblocks, tail-aligned exact tiling, dedupe, tier/confidence/state with `basis` | delivered |
| `core/report`: deterministic JSON, SHA-256, RFC 3339 from millis | delivered |
| `core/` root package: `Source` port, `analyze` | delivered |
| `cmd/mooncarve report`: JSON or `--html`, stdout or `-o`, `--no-timestamp`, exit codes 2/3 | delivered |
| `cmd/verify`: `decode`, `freelist`, `wal`, `journal`, `carve`, `fuzz` | delivered |
| `tests/fixtures/gen.py`: 37 databases, 2 corrupt, 1 truncated, 49 delete images with ground truth | delivered (output not committed) |
| freed-page carving (schema-attributed, live-rowid guarded) | delivered |
| in-page carving of both freeblocks and the unallocated gap | delivered |
| robustness: deterministic mutation suite, `WITHOUT ROWID` diagnosed | delivered |
| truncated files tolerated (clamped to physical pages) with a diagnostic | delivered |
| export: CSV, and a rebuilt database accepted by SQLite itself | delivered |
| fragments (inline prefix of a cut record), index pages | fragments delivered; index pages not read |
| browser entry (`web/`) | delivered |

Measured at landing: 37 tests green on wasm, wasm-gc, js and native; 49 delete
fixtures with `live_reread = 0`; two report runs byte-identical; SHA-256 matches
`hashlib` on every fixture; core line coverage reported by `moon coverage`.

Known gaps: hole records usually carry no rowid (the freeblock header overwrites
the cell header) unless another pass recovers the same row; a coalesced block is
read as a chain, but the cell that was freed first also loses the leading byte of
its record header and stays unread (D18); `WITHOUT ROWID` tables are diagnosed, not read; freed pages whose rows
fit two tables are dropped rather than attributed; `freelist` and `freed_pages`
scenarios still lose rows SQLite relocated into live pages; `WITHOUT ROWID` tables
and `ALTER TABLE` default backfill are not compared.
