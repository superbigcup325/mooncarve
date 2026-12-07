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
- delete and update fixtures with hand-labelled ground truth: `deleted_rows` for
  a delete workload, `superseded_rows` for an update that leaves the previous
  version of a live row in a hole
- `cmd/verify freelist` and `cmd/verify carve`: tp/fp/fn, precision, recall and
  the denominator printed as a table, for both workloads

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
| `carve` | prints precision and recall with denominators (`deleted + superseded`), `live_reread = 0` |
| Gate A | the two numbers exist and are quotable without reading code |

**Landed 2026-12-03 (MVP).** `core/freelist` walks the chain and is checked
against the header; `core/carve` runs two passes — freeblocks on live pages, then
freed leaf pages attributed through the schema with a live-rowid guard;
`cmd/verify freelist` and `cmd/verify carve` print the tables below;
`core/report` renders deterministic JSON and a self-contained HTML page with
SHA-256; `cmd/mooncarve report` is the native entry.

Measured on 50 delete-only fixtures (`gen.py`, seed 20261202), independently
recomputed from the report JSON. Delete-only is a scope, not a formality: these
files have `deleted_rows` and an empty `superseded_rows`, so the precision column
below says nothing about an update's old version — the update workload is
measured separately, further down.

| Scenario | Deleted | Recovered | Precision | Recall | live_reread |
|---|---|---|---|---|---|
| `in_page` (26 fixtures, `freelist_count = 0`) | 4104 | 3617 | 100% | 88.1% | 0 |
| `bulk` (3 fixtures, a contiguous id range) | 483 | 283 | 100% | 58.5% | 0 |
| `freed_pages` (10 fixtures, deletes emptied pages) | 2592 | 238 | 100% | 9.1% | 0 |
| `freelist` (4 fixtures, table emptied) | 4424 | 4134 | 100% | 93.4% | 0 |
| `coalesced` (1 fixture, several freed cells in one block) | 3 | 0 | — | 0% | 0 |
| `wal` (the delete committed into a `-wal`) | 1107 | 1107 | 100% | 100% | 0 |
| `journal` (a hot rollback journal, replayed to its pre-transaction state) | 0 | 0 | — | — | 0 |
| `damaged_live_page` (one live leaf page's kind byte zeroed) | 0 | 0 | — | — | 0 |
| total (50 fixtures) | 12713 | 9379 | 100% | 73.7% | 0 |

The `damaged_live_page` row is the other negative control: every row of the
image is still live, one leaf page can no longer be read, and the report must
claim nothing for that table — the rows on it would otherwise look absent from
the live view and be carved back out as residue.

The `journal` row is zero by construction, not by failure. A rollback journal
that still carries a valid header is *hot*: SQLite rolls it back the next time it
opens the file, so the rows the DELETE removed are live. The report replays those
pre-images and says so in its diagnostics; the fixture is a negative control that
the tool does not claim a deletion the engine would undo. (A journal left behind
after a commit has its header zeroed before it is unlinked, so it is not hot and
nothing is replayed.) Verified against `sqlite3`: on the same pair the engine
rolls back to 1 106 live rows, and the report recovers none.

The scenario label comes from the file after the delete, not from the intent of
the test: on 512-byte pages a third of the rows can empty whole leaf pages, and
those rows sit in the freelist rather than in a hole. `freed_pages` stays low for
a structural reason: a page that is freed while holding rows that moved elsewhere
holds stale copies of live rows, and the freed-page pass drops them as moved
copies, counted in `live_rowid_rejected`. `freelist` is the case where the whole
table was deleted, so no surviving row can shadow the stale copies, and recall is
93.4%.

`bulk` is the shape a mass delete leaves: a contiguous id range frees whole leaf
pages, so most of those rows are in the freelist rather than in a hole, and the
scenario scores like `freed_pages` does. `coalesced` is measured at zero and kept
in the table rather than dropped: one freeblock holding several freed cells loses
the leading byte of the first record header, and the carver does not yet rebuild
it (D18).

The numbers above are the post-classifier run of `cmd/verify carve` on the
regenerated corpus. The classifier can only remove records, never add them: it
drops moved copies, refuses a rowid-less record whose payload a live row holds, and
rejects ambiguous slots. The table is unchanged by labelling except where the
whole-slot rule bites: against the run from before the rule, it costs three records
on the `bulk` fixtures — two shifted parses on the 4096-byte image that used to
score, and one true deletion on the 64 KiB image, whose one rejected slot admits six
start offsets. That fixture now recovers 0 of its 161 deleted rows, and `bulk`
precision is 100% rather than 99.3%.

The state split is a medium/low split. Recovered records: 5 564 `deleted`/medium and
3 815 `guessed`/low, no `high`. The 5 564 are the 4 134 `freelist` rows, 283
`bulk`, 40 `freed_pages` and 1 107 `wal`: a freed page, an orphan
page or a history image gives the row a rowid the b-tree walk can vouch for, but the
table stays an inference, so the claim stops at `medium` (D11). The 3 815 are
page-hole records whose slot cannot vouch for a rowid (3 617 `in_page`, 198
`freed_pages`), reported `guessed`/low (D19). No residue carries both a certain
table and a certain rowid, so nothing in the delete corpus is `high` — and nothing
in any other corpus either: across the 62 fixtures the report holds 10 042 records,
5 601 `medium` and 4 441 `low`. Labelling a record does not change precision or
recall; it changes what the confidence label claims, and the label now says what the
bytes support.

The same run accounts for orphan pages: 8 pages that no table reaches and the
freelist does not own were read as leaf table pages, and their rows fit no table by
column count, so each was dropped with an `AmbiguousTable` diagnostic
(`orphan_pages_scanned = 8`, `orphan_records = 0`). They are counted rather than
skipped because a leaked page is residue like any other, and leaving it out would
put its rows in the `fn` column with nothing said about them.

### Update corpus

An update workload is not a delete workload with other numbers. The row is still
live, so nothing in the hole it left may be reported as `deleted`: a residue
record is scored against `superseded_rows` (the version each rewritten row left
behind), and recall's denominator is `deleted + superseded`. `cmd/verify carve`
prints those columns.

Six fixtures from `gen.py` (`<out>/updated`), same seed, both members of each
pair derived from the same base image and the same rowid set
(`rowid % 3 = 0`, 367 rows of `samples`). `residue_present` counts the rewritten
rows whose previous payload the image still physically contains, so the two
recall columns have different denominators:

| Scenario | Superseded truth | Residue present | Recovered | Precision | Recall (of truth) | Recall present (of residue present) | live_reread | superseded_found |
|---|---|---|---|---|---|---|---|---|
| `updated` (3 fixtures, nothing deleted) | 1 101 superseded | 116 | 102 | 100% | 9.2% | 87.9% | 0 | 102 |
| `deleted_counterpart` (3 fixtures, same bytes, `DELETE`) | 1 101 deleted | — | 525 | 100% | 47.6% | — | 0 | — |
| total | 2 202 | 116 | 627 | 100% | 28.4% | 87.9% | 0 | 102 |

Every recovered record on an update image is an exact pre-update payload: no
false positive, no live row read back, and no record labelled `deleted` in a file
where nothing was deleted. That is the claim the delete-only table could not make.

The 9.2% is not a measure of what the carver did with the bytes that exist. Most
previous versions are no longer in the file at all: scanning each image for each
old row's unique data blob finds 0 of 367 in the 512-byte image, 38 of 367 in the
4096-byte image and 78 of 367 in the 64 KiB image — 116 of the 1 101 rewritten
rows. The residue was overwritten: the old payload no longer occurs anywhere in
the image. No tool can recover bytes that are not there, and the carver's zero on
the 512-byte image is the correct answer, not a slot the scan refused to read.
Against the 116 residues the images still hold, the carver recovers 102 — 87.9%,
made of 35 of 38 on 4096-byte pages and 67 of 78 on 64 KiB pages.
`residue_present` is an image-scan bound: it searches the main database file for
the old blob, so it can count residue a slot scan still cannot read (a coalesced
block, a blob inside a moved cell), but it never understates what is recoverable.
Raising the old 9.2% is not a tuning target; the denominator that matches the file
is 116.

State split: all 102 update-corpus records are `guessed`/low — the slot cannot
vouch for a rowid, so there is nothing to identify them with (D19). On the 4096-byte
image the measured cause is that every one of its 35 records begins exactly four
bytes behind a freeblock header (`00 00 00 ff`), which ate the cell's own header;
on the 512-byte image the old payload is not in the file at all. The 1024-byte repro
is the case where the headers are still readable in the gap: they read rowids 87,
240 and 300 in front of three records, and those three are also `guessed`/low,
because those bytes are exactly the class the rule refuses
([`residual-classification.md`](residual-classification.md)). The
`deleted_counterpart` reports 6 `deleted`/medium and 519 `guessed`/low.

### Adversarial fixtures

Six fixtures target the rules' refusals (`<out>/edge`):

| Fixture | What it builds | Result |
|---|---|---|
| `dupes` | 7 live rows share one byte-identical payload; 7 rows deleted, 2 of them unique | the 2 unique deletions recovered at 100% precision; the other 5 are dropped by the payload guard (`live_payload_rejected = 5`) |
| `reuse` | rowid 219 deleted, then reinserted with a new payload | 1 of 1 superseded payload recovered, no `deleted` claim, `live_reread = 0`; the cell header was overwritten, so the record is `guessed`/low |
| `twotables` | `t1` and `t2` with the same column count and serial-type signature; a freed page whose rows fit both | 2 of 9 deleted rows recovered; the 3 rows on the freed page are dropped with an `AmbiguousTable` diagnostic ("2 by signature, 2 by column count") rather than attributed to either table |
| `freed_dupes` | every row carries the same payload; a contiguous delete frees whole pages while the table keeps live rows | 10 of 16 deleted rows recovered at 100% precision, all `deleted`/medium, `live_reread = 0`: the rowids are dead, so a shared payload is not a reread |
| `copy_then_drop` | one table's rows copied into another at new rowids, then the source dropped | 21 of 24 at 87.5%, all `deleted`/medium under the surviving table; the dropped table's pages fit it by column count, and the basis says the attribution is inferred (`table_inferred_by_column_count`) |
| `emptied_same_shape` | two tables that hold byte-identical rows at identical rowids; both emptied | 0 of 24: every freed page fits both tables by column count and is dropped as ambiguous |

Totals: 80 deleted rows and one superseded payload in truth, 36 recovered, 100%
precision, 44.4% recall, `live_reread = 0`. `dupes` buys its precision with five
refusals, `emptied_same_shape` recovers nothing, and `copy_then_drop` reports a
dropped table's rows under the surviving one on purpose: two tables of one shape are
not distinguishable from a page's bytes, so the report names the table it can and
the basis says the attribution is inferred.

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
- `cmd/verify corpus`: every `.db` under a directory, twice — a report or a typed
  refusal, never an abort, and byte-identical between the runs (delivered 12-07)
- CI: a two-run byte diff job and the corpus Gate B job

**Prerequisites** — S2 green; Gate A numbers recorded.

**Exit criteria**

The fixtures are generated, not committed (`tests/fixtures/data*` is ignored), and
the WAL and journal images land in `deleted/` next to the databases they belong
to. Run the generators first; the corpus one downloads the pinned third-party set.

```bash
python3 tests/fixtures/gen.py --out tests/fixtures/data --seed 20261202
python3 tests/corpus/nemetz.py --out tests/fixtures/data/nemetz
moon run cmd/verify -- wal     tests/fixtures/data/deleted
moon run cmd/verify -- journal tests/fixtures/data/deleted
moon run cmd/verify -- corpus  "$(cat tests/fixtures/data/nemetz/root.txt)"
moon run cmd/mooncarve -- report tests/fixtures/data/deleted/4096_utf-8_many.db --no-timestamp -o a.json
moon run cmd/mooncarve -- report tests/fixtures/data/deleted/4096_utf-8_many.db --no-timestamp -o b.json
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
- ~~multi-tool comparison table for the same fixtures~~ — delivered
  2026-12-07 in [`comparison.md`](comparison.md): `sqlite3 .recover` on all 61
  generated fixtures and both tools on the 141-file third-party corpus
  (`tests/oracle/recover.py`, `tests/corpus/nemetz.py`,
  `tests/corpus/nemetz_recover.py`), FQLite 5.41 headless on five fixtures, and
  sqlite4n6 0.12.0 built from `SecurityRonin/sqlite-forensic` and run on the same
  four deletion images (the upstream was identified late — the repository is
  named `sqlite-forensic`, so searching for the binary's name finds nothing).
  Differences and the limits of each measurement are printed, not summarised
  away.
- ~~docs: README status and comparison, architecture and roadmap current~~ —
  delivered; `comparison.md` is the new page, and the numbers in README and here
  are the re-measured ones
- ~~demo material for the December review~~ — delivered 2026-12-07:
  [`demo/README.md`](demo/README.md) with the three commands and a rendered
  report, a trimmed sample report, and `tests/demo/verify_bundle.py`, which
  re-runs those steps and checks the packaged evidence (8/8 checks)

**Prerequisites** — S3 green; Gate B holds.

**Exit criteria**

```bash
moon check --deny-warn
moon test --target all
moon fmt && moon info && git diff --exit-code
moon build --target wasm-gc
moon run cmd/mooncarve -- report tests/fixtures/data/deleted/4096_utf-8_many.db --no-timestamp -o native.json
```

| Check | Pass |
|---|---|
| native vs browser | the bytes the page downloads for the same fixture equal `native.json` |
| HTML | opens offline, no outbound request |
| comparison table | every difference against the other tools explained, none hidden — [`comparison.md`](comparison.md) |
| third-party corpus | `live_reread = 0` and every recovered record matches a deleted row, over 141 images (`tests/corpus/nemetz.py`, CI job `corpus`) |
| `moon fmt && moon info` | clean diff |

The browser comparison is run by hand in S4 and recorded with the acceptance
output: there is no headless browser harness, and inventing one is not in scope.

## Hard gates

- **Gate A, end of S2.** Precision and recall on the fixtures exist as published
  numbers with denominators. No numbers means the harness is not built, and
  adding features before that is a regression in priority.
- **Gate B, end of S2 on the main image and end of S3 with overlays.** Zero live
  rows re-reported as deleted across the corpus. The harness measures it
  identity-aware: a record is a live reread when its own rowid still holds that
  payload, or — with no rowid — when its payload is one a live row holds. A record
  whose rowid is dead but whose payload a live row shares is a deletion of another
  row, not a reread. `cmd/verify carve` exits non-zero when the count is not zero.
  If it fails, feature work stops and the carving acceptance rule is revisited.

## Validation layers

| Layer | Source | Purpose |
|---|---|---|
| L1 | fixtures generated by `tests/fixtures/gen.py` from the real `sqlite3` engine | controlled scenarios, reproducible |
| L2 | Nemetz SQLite Forensic Corpus (DFRWS EU 2018, CC0, per-database XML answer keys) | third-party ground truth |
| L3 | NIST CFReDS (CFTT) reference set, committed under `tests/corpus/cfreds/` (public domain) | real device data with a published answer key |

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

## Status, 2026-12-07 (S1–S4 landed; classifier revised 12-06; L2 corpus and the
comparison table landed 12-07; S5 evidence — four-way comparison, NIST CFReDS,
wasm-gc matrix, refused freeblock experiment — landed 12-07)

| Area | State |
|---|---|
| module manifest, Apache-2.0, NOTICE, README | delivered |
| CI: `check --deny-warn`, fmt diff, `test --target all`, interface diff | delivered |
| CI: `decode-fixtures` and `carve-mvp` jobs | delivered; GitHub Actions green on `9790435` (run 47676475428, four jobs) |
| `core/page`: header, page kinds, page map, `free_regions`, `free_blocks` | delivered |
| `core/record`: varint, serial types, record header, column decode, UTF-16 | delivered |
| `core/btree`: table walk, cell extents, `cell_at`, overflow chains, `live_rowids` | delivered |
| `core/freelist`: trunk/leaf walk, header cross-check, diagnostics | delivered |
| `core/wal`: header and frame parsing, running checksums, commit boundaries | delivered |
| `core/journal`: header, records, checksums, torn-journal tolerance | delivered |
| `core/carve`: freeblocks and gap chains, rowid-less page holes, freed-page and orphan-page classification against the live view, ambiguous-slot and ambiguous-table rejection, medium confidence cap, tier/state with `basis` | delivered |
| `core/report`: deterministic JSON, SHA-256, RFC 3339 from millis | delivered |
| `core/` root package: `Source` port, `analyze` | delivered |
| `cmd/mooncarve report`: JSON or `--html`, stdout or `-o`, `--no-timestamp`, exit codes 2/3 | delivered |
| `cmd/verify`: `decode`, `freelist`, `wal`, `journal`, `carve`, `fuzz` | delivered |
| `tests/fixtures/gen.py`: database matrix, 2 corrupt and 1 truncated files, 50 delete images, 6 update images, 6 adversarial edge fixtures, all with ground truth | delivered (output not committed) |
| freed-page carving (schema-attributed, classified against the live view) | delivered |
| in-page carving of both freeblocks and the unallocated gap | delivered |
| robustness: deterministic mutation suite, `WITHOUT ROWID` diagnosed | delivered |
| truncated files tolerated (clamped to physical pages) with a diagnostic | delivered |
| export: CSV, and a rebuilt database accepted by SQLite itself | delivered |
| fragments (inline prefix of a cut record), index pages | fragments delivered; index pages not read |
| browser entry (`web/`) | delivered |
| `cmd/verify corpus`: every `.db` under a directory, twice, a report or a typed refusal, never an abort | delivered 12-07 |
| `tests/corpus/nemetz.py`: pinned SQLite Forensic Corpus (CC0), XML answer keys, precision/recall with denominators, `live_reread` and spurious-record gates | delivered 12-07 |
| `tests/corpus/nemetz_recover.py`: `sqlite3 .recover` scored on the same corpus images with the same matcher | delivered 12-07 |
| `tests/oracle/recover.py`: same-bytes `.recover` table on all 62 generated fixtures, with `--ignore-freelist` contrast | delivered 12-07 |
| `core/carve`: a table whose schema root page is not a table b-tree page is diagnosed and no freed or orphan page is attributed to it | delivered 12-07 (found by the anti-forensic corpus: 10 live rows were re-read as deleted) |
| CI: `corpus` job (answer-key run plus the directory sweep) | delivered; green on `9790435` (run 47676475428) |
| `tests/oracle/s5_compare.py`: four tools (mooncarve, `.recover`, FQLite 5.41, sqlite4n6 0.12.0; `undark` as an optional fifth) on the same four deletion images, per-tool provenance and a live-row gate | delivered 12-07 (mooncarve 1 472 matched / 0 spurious; sqlite4n6 1 468 projected / 4 spurious; `.recover` 1 100 with 1 844 live playback; FQLite 1 109 with 372 spurious). The hot-journal image is a negative control in `carve`, not a comparison row |
| `tests/corpus/cfreds.py` + the committed NIST CFReDS sample: answer key parsed from NIST's RTF, 10/10 MD5 and 20/20 manifest hashes checked per run, per-file scoring, sweep over the directory | delivered 12-07 (SFT-03 WAL 99/100 per file, the one miss being a duplicate in NIST's key; SFT-03 PERSIST 0/100 recorded — no cell-level residue; SFT-01 0 deletions, 0 recovered, 0 live re-reads) |
| `docs/comparison.md`: `.recover`, the four-way same-image table, FQLite 5.41 headless, the third-party corpus and NIST CFReDS, with the limits of each column written down | delivered 12-07 |
| `tests/corpus/s5_carve_gate.py`: baseline vs candidate gate (`spurious = live_reread = 0` per database on L1 and L2, precision 100%, no lost hits, one named gain) | delivered 12-07; the freeblock first-byte candidate gained 497 L1 hits and `coalesced.db` 3/3 but re-reported 11 live rows on `nemetz/09/09-01.db`, so it was refused and `core/` left unchanged ([`decisions.md`](decisions.md) D20) |
| `tests/bench/browser.py` + `docs/browser-performance.md`: pre-read capacity gate, wasm-gc matrix (16/32/64/64+WAL, one warmup + five trials), report parity against the CLI | delivered 12-07 in both runtimes: Chromium wasm-gc 64 MiB 18.5 s median / 19.3 s max, JS 32 MiB 26.6 s max; the page loads wasm-gc first (64 MiB limit) and falls back to JS (32 MiB) |

Measured at landing (2026-12-03): 37 tests green on wasm, wasm-gc, js and native;
50 delete fixtures with `live_reread = 0`; two report runs byte-identical; SHA-256
matches `hashlib` on every fixture; core line coverage reported by `moon coverage`.
Re-measured 2026-12-06: `moon check --deny-warn` and 38 tests green on every
target; `live_reread = 0` on the delete, update and edge corpora; two report runs
byte-identical. Every recovered record that carries a rowid (5 601 of 10 042) was
checked against the truth that owns its rowid and payload, and none disagreed.

Measured 2026-12-07 on the third-party corpus (141 images, 1 371 rows the keys
call deleted): 11 recovered, all 11 matching a deleted row (precision 100%),
`live_reread = 0`, recall 5.3% on the 77 well-formed images and 0.8% overall —
the anti-forensic half holds 1 162 of the deleted rows and neither mooncarve nor
`.recover` reaches any of them. On the same bytes `sqlite3 .recover` matched 2 of
the 1 371 and emitted 24 481 rows, 96% of them live-row playback (2 809 rows it
could not attribute to a table were parked in `lost_and_found`; two of those are
the two matches). The directory
sweep over the same corpus: 141 databases, 139 reports, 2 refusals
(`Format: BadFileLength`), 0 unreadable, 0 nondeterministic. The full tables and
what each column means are in [`comparison.md`](comparison.md).

Known gaps: a page hole has no identity the page can vouch for, so a hole record is
`guessed` at low confidence even when its old cell header is still readable in the
gap — the bytes in front of a record are self-checked against that same record and
are not evidence (D19); a coalesced block is read as a chain, but the cell that was
freed first also loses the leading byte of its record header and stays unread
(D18); `WITHOUT ROWID` tables are diagnosed, not read; freed pages whose rows fit
two tables are dropped rather than attributed, and a dropped table of the same shape
as the surviving one is reported under the survivor at `medium` with the basis
saying the attribution is inferred; `freelist` and `freed_pages` scenarios still
lose rows SQLite relocated into live pages; update recall over every rewritten row
is 9.2%, and 87.9% over the 116 old payloads that survive in the image, since the
residue measure is an image scan (a slot scan can still fail on residue the file
holds); third-party corpus recall is 5.3% on the well-formed half: the deleted
cells there lose their record-header bytes to the four-byte freeblock header, so
the exact-tiling rule refuses them (D3/D18), and the anti-forensic half is
unreachable by design and by both tools measured; a table whose root page is not
a table b-tree page is diagnosed instead of read, so a dropped table's rows are
not attributed to a surviving table of the same shape; and `WITHOUT ROWID` tables
and `ALTER TABLE` default backfill are not compared.
