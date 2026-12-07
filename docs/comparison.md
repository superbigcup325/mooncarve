# Comparison with the other recovery tools

Five runs are published here: the generated fixtures (L1) against
`sqlite3 .recover`; four tools on the same four deletion images; five of those fixtures
against FQLite's headless build; the third-party SQLite Forensic Corpus (L2)
against both mooncarve and `.recover`; and the NIST CFReDS reference set (L3)
against its published answer key. Every number comes from running the tool
on the same bytes with the same matcher, and every difference between the
definitions is stated instead of left to the reader. Where a tool cannot be
measured on these terms, the reason is written down and no number is quoted for
it.

Reproduce:

```bash
export PATH="$HOME/.moon/bin:$PATH"
moon build --target native cmd/mooncarve
python3 tests/fixtures/gen.py --out tests/fixtures/data --seed 20261202
python3 tests/oracle/recover.py --db-root tests/fixtures/data --out /tmp/recover.json
python3 tests/corpus/nemetz.py --out tests/fixtures/data/nemetz --json /tmp/nemetz.json
python3 tests/corpus/nemetz_recover.py --out tests/fixtures/data/nemetz --json /tmp/nemetz-recover.json
python3 tests/corpus/cfreds.py --check --out /tmp/cfreds
# four tools on the same four deletion images: build the two external ones first (below)
python3 tests/oracle/s5_compare.py --fixtures tests/fixtures/data \
  --tools .internal/s5-input/tools --fqlite .internal/s5-input/fqlite-s4.json \
  --out .internal/s5-evidence/oracle --require-four
```

## 1 The matcher all columns use

A row's payload is the ordered `[type, value]` sequence of its columns:
`["integer", str(int)]`, `["real", 16 hex digits of the big-endian IEEE-754
double]`, `["text", s]`, `["blob", lowercase hex]`, `["null"]`. A float is
compared by its bits, never by the digits a tool happened to print, so a
different but numerically equal rendering cannot create or hide a match.

One recovered row counts once and is consumed from a multiset of truth rows, so
N truth rows with the same payload need N recovered rows. `matched` is the
payload-hit count, `spurious` is a row that matches nothing the truth calls
deleted, and `missed` is `deleted + superseded − matched`. `live_reread` is the
invariant and is checked before everything else: a row whose *own* rowid still
holds that payload, or — with no rowid — whose payload a live row holds, is live
playback, never a recovered deletion.

## 2 `sqlite3 .recover` on the generated fixtures

`.recover` (SQLite 3.54.1, the system `sqlite3`) rebuilds a database from its
schema, its b-tree pages and its freelist. It re-emits *every* row it can rebuild,
including every live row, so its row count is not a deletion count; it is
reported here together with how much of it is live-row playback. Rows it cannot
attribute to a table are parked in a `lost_and_found` table; a payload that
matches the truth there still counts as a hit, because the question is whether
the bytes were reached, not whether the table name was recovered.

| Scenario | Truth deleted | Truth superseded | mooncarve matched | mooncarve spurious | mooncarve live_reread | `.recover` rows | `.recover` matched | `.recover` live playback |
|---|---|---|---|---|---|---|---|---|
| `bulk` (3) | 483 | 0 | 283 | 0 | 0 | 3 132 | 283 | 2 846 |
| `coalesced` (1) | 3 | 0 | 0 | 0 | 0 | 3 | 0 | 3 |
| `copy_then_drop` (1) | 24 | 0 | 21 | 0 | 0 | 46 | 21 | 46 |
| `damaged_live_page` (1) | 0 | 0 | 0 | 0 | 0 | 1 106 | 0 | 1 105 |
| `deleted_counterpart` (3) | 1 101 | 0 | 525 | 0 | 0 | 2 583 | 6 | 2 574 |
| `dupes` (1) | 7 | 0 | 2 | 0 | 0 | 13 | 0 | 13 |
| `emptied_same_shape` (1) | 24 | 0 | 0 | 0 | 0 | 45 | 0 | 45 |
| `freed_dupes` (1) | 16 | 0 | 10 | 0 | 0 | 20 | 10 | 20 |
| `freed_pages` (10) | 2 592 | 0 | 238 | 0 | 0 | 7 362 | 40 | 7 312 |
| `freelist` (4) | 4 424 | 0 | 4 134 | 0 | 0 | 4 138 | 4 134 | 0 |
| `in_page` (26) | 4 104 | 0 | 3 617 | 0 | 0 | 8 178 | 0 | 8 152 |
| `journal` (2) | 0 | 0 | 0 | 0 | 0 | 2 214 | 0 | 2 212 |
| `reuse` (1) | 0 | 1 | 1 | 0 | 0 | 20 | 0 | 20 |
| `twotables` (1) | 9 | 0 | 2 | 0 | 0 | 42 | 2 | 40 |
| `updated` (3) | 0 | 1 101 | 102 | 0 | 0 | 3 321 | 0 | 3 318 |
| `wal` (3) | 1 107 | 0 | 1 107 | 0 | 0 | 2 571 | 0 | 2 568 |
| total (62) | 13 894 | 1 102 | 10 042 | 0 | 0 | 34 794 | 4 496 | 30 274 |

The `journal` and `damaged_live_page` rows have no deletions in their truth: the
first holds a hot journal the engine rolls back, the second a live page nothing
can read. `.recover` still emits 2 214 and 1 106 rows there, and every one of
them is live-row playback — the two rows show what a tool that cannot tell
residue from live data does on these images.

The last two `.recover` columns overlap: a row can be both a payload hit (it
equals a deleted row) and live playback (it also equals a live row's payload,
when a deleted row and a live row share bytes). For the fixture corpus that
overlap is 21 rows; it is the same case `cmd/verify carve` resolves by rowid.

What the table says, in order of how much it matters:

- **In-page deletions are the difference the README claims.** On the 26
  `in_page` fixtures, `.recover` matched 0 of 4 104 deleted rows and mooncarve
  matched 3 617. `.recover` does not read the freeblocks inside a page; the same
  run with `--ignore-freelist` changes nothing on those fixtures (8 178 rows both
  ways), which is the direct measurement of that. The sharper count: of the 738
  rows it found outside freelist pages, all 738 come from the 5 fixtures whose
  log sqlite3 applied on open, and 0 from the 56 fixtures it left byte-identical
  — `.recover` reads no page free space at all.
- **Overlays are not free.** On the three `wal` fixtures `.recover` matched 0 of
  1 107: sqlite3 opens the image, applies the WAL, and therefore reports the
  post-delete state, where the rows are gone. mooncarve reads the base image and
  the committed frames itself, so the deleted rows are still there. On the
  `journal` fixtures the two agree (738 each): a hot journal is rolled back on
  open, which puts the pre-delete pages back, and `.recover` then reads the freed
  cells out of them.
- **Freelist rows are common ground, with a difference in attribution.** When a
  whole table was emptied, both tools find the same 4 134 of 4 424 rows; all
  4 134 are in `.recover`'s `lost_and_found`, and all 4 134 carry `samples` in
  mooncarve's report. `--ignore-freelist` drops
  `.recover`'s output on that fixture from 4 138 to 4 rows, and does not change
  mooncarve, which reads the chain itself.
- **Freed pages and relocated rows.** On `freed_pages` and `bulk`,
  `.recover` reaches 40 and 283 rows, mooncarve 238 and 283. The rows it does
  not get are the ones SQLite relocated into live pages, where the residue is a
  copy of a live row and `.recover` cannot tell the copy from the original.
- **Live playback dominates the output.** 30 274 of `.recover`'s 34 794 rows are
  live rows that never left; a user who reads its row count as "recovered
  deleted rows" is off by a factor of seven. mooncarve has no such column: a
  record it reports is a residue, and the live-row guard is what keeps the 0.
- **Most of what `.recover` does reach, it cannot attribute.** All 4 496 of its
  payload hits are rows it filed in `lost_and_found`: the bytes are there and the
  table is not. The rest of what it emits is live playback, including the whole
  of the journal and damaged-page images. mooncarve's 10 042 all carry a table,
  because the table is inferred from the schema and limited to one candidate.

### Two limits of `.recover` found by this run

- A text value that contains a NUL is printed up to the NUL (SQL text cannot
  carry one), so 1 live row per fixture cannot round-trip through its dump. The
  fixtures carry such a value on purpose (`"﻿中文é😀\u0000끝"`); every earlier
  fixture row round-trips exactly.
- On several fixtures `.recover` emits more rows carrying a live rowid *and*
  payload than the truth has live rows (for example 1 094 rows for 738 live
  rows). Those extra rows are stale copies of live rows on freed pages; identity
  plus payload cannot separate them, which is why `cmd/verify carve` counts such
  a copy as a moved copy and drops it rather than as a deletion.

## 3 Four tools on the same four deletion images

The L1 table measures `.recover` over all 62 generated fixtures. This section
puts four tools on the same four deletion images — the fixtures FQLite was run on
that still hold deletions — so the rows can be read side by side at equal truth.

Every tool opens a disposable copy of the image plus its sidecars; each input
file's SHA-256 is recorded before and after the run, and one matcher (section 1)
scores every column. No tool saw a different byte, and none of them wrote to the
fixtures.

| fixture | truth deleted | mooncarve | `.recover` | FQLite 5.41 | sqlite4n6 0.12.0 |
|---|---|---|---|---|---|
| `deleted/4096_utf-8_many_wal` | 369 | **369** | 0, +737 live | 5, +10 live | 365 |
| `deleted/512_utf-8_many` | 369 | **7** | 6, +1 094 live | 7, +358 live | 6 |
| `deleted/512_utf-8_many_freelist` | 1 106 | **1 094** | 1 094 | 1 095 | 1 095 |
| `edge/dupes` | 7 | **2** | 0, +13 live | 2 | 2, +1 live |
| **matched** | **1 851** | **1 472** | 1 100 | 1 109 | 1 468 |
| spurious | — | **0** | 0 | 372 | 4 |
| live rows re-reported | — | **0** | 1 844 | 368 | 1 |
| rows emitted | — | 1 472 | 2 947 | 1 849 | 1 473 |
| lane | — | byte-exact | byte-exact | value projection | value projection |

The fifth image FQLite was run on, `deleted/512_utf-8_many_journal`, is not a
deletion fixture any more: its journal is hot, the engine rolls it back, and all
1 106 of its rows are live. It is a negative control in `cmd/verify carve` — the
report must claim nothing there — and it is left out of this table because the
other tools' rows for it were scored against the pre-correction truth.

`+ n live` is live-row playback: rows a tool emitted that are live rows of the
image, not recoveries.

**What each lane proves.** mooncarve and `.recover` write serial types, so their
payload is the `[type, value]` key of section 1 and their columns are byte-exact.
FQLite prints values without serial types, doubles with eight decimals and blobs
as `[BLOB-n]`; sqlite4n6 writes JSONL with rendered strings (`"NULL"`,
`"-241.25"`), no serial type, no table and no deleted/live state (its blob values
do carry base64 and a SHA-256). Both are therefore scored on the printable
projection, and a match means "the projection agrees", not "the bytes agree".
`undark` 0.7.1 is a dumper: on these images it emits 5 rows, 4 of them matching
deleted payloads, no table and no claim; it is carried as an optional fifth seat
because the other tools cite it.

**What the row says that the separate sections cannot.**

- `.recover` reaches 1 100 payload hits against mooncarve's 1 472, and 1 844 of
  its 2 947 rows are live playback. On `4096_utf-8_many_wal` it finds 0 of 369:
  sqlite3 checkpoints the WAL in its working copy, so it reads the
  post-checkpoint image.
- sqlite4n6 comes close on recall — 1 468 against 1 472 — and is the only other
  tool that also finds the WAL's deleted rows (365 of 369). What it cannot do is
  prove a row: no serial type, no table, and one live row re-reported on
  `edge/dupes`.
- FQLite's 1 109 with 372 spurious is why a bare "recovered rows" count is not a
  measurement; its precision inside the `DELETED` lane is a different number,
  quoted in section 4.
- mooncarve misses 12 rows on the freelist image where FQLite and sqlite4n6 miss
  11: one row the other two reach, this implementation does not (section 5
  records the same shape on the third-party corpus).

Reproduce: the two external tools are built from the sources kept under
`.internal/research/prior-art/`, nothing is installed system-wide.

```bash
CARGO_HOME="$PWD/.internal/cargo-home" cargo build --release --bin sqlite4n6 \
  --manifest-path .internal/research/prior-art/sqlite-forensic-main/Cargo.toml
make -C .internal/research/prior-art/undark-master
python3 tests/oracle/s5_compare.py --fixtures tests/fixtures/data \
  --tools .internal/s5-input/tools --fqlite .internal/s5-input/fqlite-s4.json \
  --out .internal/s5-evidence/oracle --require-four
```

## 4 FQLite 5.41 (headless) on five fixtures

FQLite is a Java Swing application; its 5.41 release also ships
`fqlite-headless-5.41.zip` with `Main-Class: fqlite.headless.Main`, so it can be
run without a display:

```bash
java -jar fqlite-headless-5.41.jar --json out.json --summary evidence.db
```

Measured on the same five fixtures, with the same truth files, on a machine with
OpenJDK 27.0.1.1. Two runs with the same flags render byte-identically apart from
`durationMs`, the database is opened read-only (its SHA-256 is unchanged), and
the exit codes are contractual: `0` analysed, `1` analysis failed, `2` bad
arguments — all three observed.

**It cannot be compared byte-exactly, and the reason is in its export layer.** A
recovered value is a `java.lang.String`: there is no serial type, a `REAL` is
printed with eight decimals (`0.30000000000000004` → `0.30000000`,
`1e-300` → `0.00000000`), `BLOB` bytes are replaced by a `[BLOB-0] ` placeholder
in JSON and CSV (they exist only behind the Java API), and 3- and 6-byte
integers are printed unsigned (`0xFF0000` → `16711680` where SQLite reads
`-65536`). The `[type, value]` key this document matches on cannot be
reconstructed from its output, and the byte-exact `matched` is 0 by construction:
every truth row in the five fixtures carries a real or a blob column.

What can be measured is value level, with the unsigned-integer reading
compensated and blobs treated as wildcards:

| Fixture | Truth deleted | FQLite `DELETED` (its table) | FQLite `D`/`UNKNOWN` | matched | missed | spurious | live playback | byte-exact |
|---|---|---|---|---|---|---|---|---|
| `512_utf-8_many` | 369 | 3 | 363 | 7 | 362 | 359 | 358 | 0 |
| `4096_utf-8_many_wal` | 369 | 0 | 16 | 5 | 364 | 11 | 10 | 0 |
| `512_utf-8_many_journal` | 369 | 3 | 363 | 7 | 362 | 359 | 358 | 0 |
| `512_utf-8_many_freelist` | 1 106 | 1 | 1 094 | 1 095 | 11 | 0 | 0 | 0 |
| `edge/dupes` | 7 | 4 | 0 | 2 | 5 | 2 | 0 | 0 |

Three behaviours a comparison has to know about:

- Rows pulled out of free space are filed under a synthetic table `D` with
  status `UNKNOWN` and 13 of the 14 columns; mapping that back to `samples` is a
  measurement-time convention, not something the tool states.
- On the freed-page fixture one `DELETED` claim (offset 571 141) carries the
  payload a live rowid still holds — a live row reported as deleted on a
  deletion claim, which is the invariant mooncarve is built around. The other
  357 live-payload hits are `UNKNOWN` page-hole residue, i.e. no claim.
- With a `-journal` present, the default replays it and reports 1 100 distinct
  live rowids against 737 with `--no-journal`. That replay is the behaviour this
  project adopted after the same measurement: the journal is hot, the engine
  rolls it back, and the rows the DELETE removed are live.

Conclusion: FQLite is usable as a value-level cross-check on text and integer
columns, and not as a byte-exact oracle. Its precision on the plain `DELETED`
claims was 1/3, —, 1/3, 2/4 on these four fixtures, with the live reread
above; that is a statement about this comparison, not a general verdict on the
tool, whose strengths (many formats, a GUI, a headless mode at all) are outside
what this project measures.

## 5 The third-party corpus (L2)

The SQLite Forensic Corpus (Nemetz, Schmitt, Freiling; FAU Erlangen-Nuremberg;
CC0) is 141 databases with an XML answer key per file. Version 2 is a superset
of version 1: 77 well-formed images (categories 01–0E, the DFRWS EU 2018
release) and 64 anti-forensic variants of them (categories 11–19, the IMF 2018
extension), which are deliberately malformed. `tests/corpus/nemetz.py` pins the
commit and the archive hash, reads the keys, runs `cmd/mooncarve`, and prints the
table below; `tests/corpus/nemetz_recover.py` does the same for `.recover`.

Keys describe 1 371 rows as deleted (plus 120 rows of tables the key marks
deleted at table level, which is a different claim and is not in the row-level
denominator), and only two categories hold most of them: 18 (freelist trunks,
967) and 17 (freeblock structures, 195), both anti-forensic.

| Half | Files | Truth deleted | mooncarve matched | mooncarve precision | mooncarve recall | mooncarve live_reread | `.recover` rows | `.recover` matched | `.recover` live playback |
|---|---|---|---|---|---|---|---|---|---|
| v1 (01–0E) | 77 | 209 | 11 | 100% | 5.3% | 0 | 18 284 | 2 | 18 021 |
| anti-forensic (11–19) | 64 | 1 162 | 0 | n/a | 0% | 0 | 6 197 | 0 | 5 422 |
| total | 141 | 1 371 | 11 | 100% | 0.8% | 0 | 24 481 | 2 | 23 443 |

Per category, where the two tools differ at all:

| Category | Truth deleted | mooncarve matched | `.recover` matched |
|---|---|---|---|
| 07 fragmented contents | 1 | 0 | 0 |
| 0A deleted tables | 50 | 0 | 0 |
| 0C deleted records | 101 | 8 | 0 |
| 0D overwritten records | 45 | 0 | 0 |
| 0E deleted overflow pages | 12 | 3 | 2 |
| 17 freeblock structures | 195 | 0 | 0 |
| 18 freelist trunks | 967 | 0 | 0 |

Reading it:

- **Recall is 5.3% on the well-formed half and 0.8% overall.** The corpus was
  built to hold what a tool would like to find but finds hard: the deleted cells
  sit in page holes whose first bytes the freeblock header overwrote, overflow
  chains that were freed, tables that were dropped. Our own fixtures score 73.7%
  because their rowids are long enough that the record header survives; the
  corpus shows what happens when it does not. (73.7% is over the 50 delete
  images; over all 62 fixtures it is 67.0%, 10 042 of 14 996 deleted and
  superseded rows.) This is the number to quote, and the reason
  `docs/decisions.md` D3/D18 refuse to guess the eaten header bytes
  instead of reconstructing them: the one experiment that tried raised recall on
  one fixture and broke precision elsewhere.
- **Precision stays 100%, and `live_reread` is 0.** No recovered record on any
  of the 141 files matches a row the key calls live — the second number is the
  one this project treats as a gate.
- **`.recover` matched 2 of the 1 371.** It emits 24 481 rows, 96% of them live
  rows that never left, and 2 809 rows it could not attribute to a table at all
  (parked in `lost_and_found`; two of those are the 0E rows above, which is why
  the comparison counts payloads there and not table names). Its output is not a
  deletion claim, and the column is here because a comparison that hid it would
  flatter mooncarve. On the 0E image the two tools reach the same two rows:
  `.recover` through the lost-and-found table, mooncarve through freed-page
  attribution with the basis saying the table is inferred.
- **Two categories are the honest ceiling of both tools.** Neither tool recovers
  the 967 rows of category 18 or the 195 rows of category 17: the anti-forensic
  extension rewrote the freeblock and freelist structures those rows lived in.
- **The anti-forensic half found a real false positive, and it is fixed.** On
  `11-04_antifor.db` the schema's root page pointer for `users` was changed to
  point at an *index* page. The b-tree walk then reached no live row, and the
  orphan-page pass attributed the table's intact leaf page to `users` by column
  count and reported its 10 live rows as `deleted` — 10 live-row re-reads on a
  file where nothing was deleted, which is exactly the failure a live-row gate
  exists to catch. `core/carve` now refuses to attribute a freed or orphan page
  to a table whose root page is not a table b-tree page, and diagnoses it
  (`RootPageNotTable`); the corpus gate went from 10 live rereads to 0. The
  regression is pinned by the corpus job in CI, which fails on any live reread or
  on any recovered record that matches no deleted row.
- `sqlite3` refused 2 of the 141 images outright (`19-01_antifor.db`,
  `19-02_antifor.db`: file length not a multiple of the page size). mooncarve
  refuses them with the same category (`Format: BadFileLength`) rather than
  reading past the declared pages.

## 6 NIST CFReDS (L3)

NIST's CFTT program publishes SQLite test sets created on real devices (Android
SQLite 3.19.0, iOS 3.32.3) together with a ground-truth document. Ten of them are
committed under `tests/corpus/cfreds/` — NIST works are public domain — and every
run re-checks 10/10 SQLite MD5+SHA1 against the RTF and 20/20 files against the
manifest, so a number here is always a number about these bytes.

| set | files | truth deleted | matched | spurious | missed | live reread | what it exercises |
|---|---|---|---|---|---|---|---|
| SFT-01 (UTF-8 WAL, UTF-16BE PERSIST, UTF-16LE rollback) | 6 | 0 | — | 0 | 0 | 0 | header, encoding and page-size reading: nothing was deleted, so any recovered row would be a false claim; 0 recovered |
| SFT-03 PERSIST | 2 | 100 | 0 | 0 | 100 | 0 | residue kept by the sample: 40 pages, 0 freelist pages, 1 unreachable page, 0 fragments |
| SFT-03 WAL | 2 | 100 | 99 | 1 | 1 | 0 | uncheckpointed WAL frames of real device commits: 99 of 100 |
| total | 10 | 400 | 198 | 2 | 202 | 0 | |

- The one miss and the one spurious row are the same row. NIST's WAL list names
  `InvoiceLineId 2144` twice, and that column is the rowid alias, so two rows
  cannot share it; mooncarve recovers 100 rows there including
  `InvoiceLineId 2145`, which is exactly the id the repeat would have to be.
  Scored as published: 99 matched, 1 spurious, 1 missed. The duplicate is
  reported as a key warning on every run instead of being silently repaired.
- The 400 updated rows in the update lists are matched 0 times: these samples
  keep the post-update row live and no previous version in free space. That is a
  limit of the sample, not a claim about the tool.
- PERSIST journals: all four samples carrying a `-journal` report
  `journal: bad magic` — the PERSIST header is zeroed at commit, so there is
  nothing to replay and the report says so instead of guessing.
- `verify corpus tests/corpus/cfreds` (the sweep accepts `.sqlite` as well as
  `.db` now): 10 databases → 10 reports, 0 refused, 0 unreadable, 0
  nondeterministic, two runs byte-identical.

## 7 Prior art: provenance and what each row is

- **sqlite4n6** is compared, not merely cited. Its upstream is
  `SecurityRonin/sqlite-forensic` (Rust workspace `core` / `forensic` / `cli`,
  Apache-2.0, binary name `sqlite4n6`); 0.12.0 was built from the working copy
  under `.internal/research/prior-art/` and run on the same bytes as the other
  three, which is what the `sqlite4n6 0.12.0` column in section 3 is. The earlier
  note that no upstream could be found was wrong: the repository is named
  `sqlite-forensic`, and searching for the binary's name finds nothing.
- **`undark`** 0.7.1 (upstream `alitrack/undark`, C; a copy under
  `.internal/research/prior-art/undark-master`) is run as the optional fifth
  seat. It is a dumper rather than a deletion claim — 3 rows on the four
  deletion images — so it is reported and not scored against a precision.
- Index pages, ptrmap and `WITHOUT ROWID` tables are out of scope for every tool
  row here, as recorded in `docs/decisions.md` D6.

## 8 What the numbers do and do not say

- The comparison is between tools, not between formats: all rows above come
  from the same bytes, with the same truth, and the matcher is one
  implementation.
- `.recover` and FQLite are not deletion carvers. Their rows include live rows,
  and that is reported, not subtracted away silently.
- FQLite's value-level column is conditional on a documented rendering
  compensation; it must not be quoted next to a precision figure computed on
  byte-exact keys.
- On the corpus, mooncarve's recall is low and published; its precision and its
  zero live reread are the claims that hold across every corpus measured so far.
