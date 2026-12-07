# Residual classification: delete, superseded version, or moved copy

Carving reads the complement of the live cell extents (D2). The complement is not
evidence of a deletion. An `UPDATE` that grows a cell writes the new cell somewhere
else and frees the old one; a page that a b-tree re-balances can move a row and
leave a stale copy behind. Both leave readable records inside a page, and both
belong to rows that are still in the table.

This note records how a record carved from a freed slot is classified, what
evidence each verdict needs, where the identity comes from, and what the page
cannot tell us. The classifier is `classify_slot_record` in
`core/carve/carve.mbt`; it reads `LiveEvidence` for the table — the live rowids, the
payload each live rowid holds now, and the payloads any live row holds.

## Evidence and verdicts

A record's identity is a rowid, and the only source that counts as evidence is a
b-tree walk. The page's cell pointer array names each cell, the walk validates its
header, and the row's own bytes sit behind it: that is how a freed page, an orphan
page and a WAL frame keep their rowids. (A hot journal's pre-images are not
residue at all: they are replayed into the current view, because that is what the
engine does with them — D12.) A page hole is the exception: it
is read inside a freed slot where nothing names the cell, so it has no identity
unless the bytes between two records happen to carry one, and on the measured
corpora none does.

| Evidence in the slot | Where the identity comes from | Evidence in the live view | Verdict | In the report |
|---|---|---|---|---|
| rowid, cell intact | a b-tree walk: freed page, orphan page, WAL frame | rowid live, payload identical to that row now | moved copy (`LiveCopy`) | dropped, `live_copy_rejected` + 1 |
| rowid, cell intact | the same walk | rowid live, payload differs from that row now | superseded version (`Superseded`) | reported, `medium`, basis `rowid_live,payload_changed,reuse_undecidable,cell_intact,rowid_from_cell_header,...` |
| rowid, cell intact | the same walk | rowid not live | deleted (`Deleted`) | reported, `medium`, basis `rowid_absent_from_live,cell_intact,rowid_from_cell_header,...` |
| no rowid | nothing: a page hole cannot vouch for one | payload equals the payload of a live row of the table | moved-copy suspect (`LivePayload`) | dropped, `live_payload_rejected` + 1 |
| no rowid | nothing | no live row holds this payload | undecidable (`Guessed`) | reported, `low`, basis `rowid_lost,payload_absent_from_live,delete_or_superseded_undecidable,inside_freeblock` |

Two of those verdicts are refusals rather than weaker claims: nothing was deleted
where a moved copy was dropped. The last one says the bytes are a record and does
not say which version it is.

No record reaches `high`. A `high` claim would need a certain table and a certain
rowid at once, and no residue carries both. A page hole
has the table — the freeblock sits on a page the b-tree still references, so the
table is the one being carved — and not the row. A freed page, an orphan page and a
history image have the row and not the table. That is why the freed-page and
history passes cap at `medium` even when a serial-type signature names exactly one
table (D11), and why a page hole is `low`; on the 61 measured fixtures the report
holds 10 042 recovered records, 5 601 `medium` and 4 441 `low`, and none `high`.

## Why a page hole has no identity

The bytes in front of a page-hole record are often still the freed cell's own
header: a `varint payload_size` followed by a `varint rowid`. Reading them looks
like recovering an identity, and an earlier classifier did exactly that. It is
refused here, because the only check available against those bytes is
self-referential.

The check compares the payload size the candidate header states with the record
length implied by the serial types of *that same record*. Nothing else constrains
which bytes are a cell header: a freeblock's interior carries no structure, the
cell pointer array of a page that compacted has been rewritten, and a stale
neighbour header is byte-identical to the right one. So any `[payload_len, rowid]`
pair of the right width that sits in front of a record of that length passes,
whether it is the row's own header, another cell's leftover header, or debris that
happens to line up.

One byte shows what the check cannot see. The freed cell's own header survives in
front of the record at page 5 offset 238 of `deleted/4096_utf-16be_many.db`: bytes
235–237 read `82 5c 15` — payload size 348, rowid 21. Flip the rowid byte (`0x15` →
`0x16`), and the file is still a readable database: rowid 22 is a live row with a
different payload, the payload size still matches the record behind it, and the
check has nothing to object to, because it cannot ask which cell those bytes
belonged to. With that header accepted as an identity, `mooncarve report` listed
`rowid 22, state superseded, confidence medium` at page 5 offset 238, carrying the
truth payload of deleted row 21 while live row 22 held a different one. A live
row's identity sat on another row's bytes, and the harness stayed green: the payload
still matched the deleted truth row. The shipped code produces a report body
identical to the unflipped fixture's — the same 330 records, all `guessed`/low, the
same `carve` counters, the same diagnostics — because no slot byte is read as an
identity.

The boundary is therefore about where the bytes come from, not what they look like:

- a rowid from a b-tree walk is evidence — the cell pointer array names the cell,
  the walk validates its header, and the row sits behind it;
- a rowid from the bytes inside a freed slot is not — nothing in the slot names
  the cell those bytes belonged to.

A page hole reports `guessed` at low confidence, and the basis string says so:
`rowid_lost,payload_absent_from_live,delete_or_superseded_undecidable,inside_freeblock`.

The headers are still there to read on the 1024-byte repro: page 4 offset 72 holds
`36 1a` (payload size 54, rowid 26), page 6 offset 352 holds `36 32` (rowid 50),
page 9 offset 72 holds `36 57` (rowid 87), page 18 offset 59 holds `36 81 70`
(rowid 240), page 27 offset 59 holds `36 82 2c` (rowid 300). None of them is used.
The two records whose payload equals a live row's payload are dropped by the
payload guard instead, and the other three are reported without a rowid.

The `reuse` fixture is the shape where there is nothing left to misread: the
freeblock header `00 00 00 a0` at offset 3936 covers the four-byte cell header
(`81 1c 81 5b` — size 156, rowid 219) that sat immediately before the record at
offset 3940. Rowid 219 is live again with a new payload, the residue's payload
differs from it, and the record is reported `guessed`/low: no `deleted` claim for a
rowid that is live again, and no `superseded` claim either, because the bytes do
not identify it. The harness prints `live_reread = 0`.

A later record in the same page-hole chain can have the bytes of a header between it
and its neighbour, and the reachability pass reads them with the same self-check
(`verified_header`). On a chain those bytes decide which reading reaches the slot
boundary; the rowid they also encode is discarded, so no page-hole record carries
one.

## More than one tiling rejects the whole slot

A slot is accepted only when its records tile it exactly. The tiling check also
admits a chain that starts inside the slot and reaches the slot boundary, which is
what recovers a run whose first cell header was eaten. When two starts both reach
the boundary, two self-consistent readings of the same bytes exist, and the
earliest start is a parse preference, not evidence (D3). The slot is rejected
whole: `blocks_rejected` + 1, `ambiguous_slots` + 1, and an `AmbiguousSlot(page,
slot start, tiling count)` diagnostic.

A rowid read from the bytes does not resolve that ambiguity. Both readings can have
a header in front of them — on this note's fixture `36 81 4c` at offset 59 (rowid
204) and `36 81 4b` at offset 116 (rowid 203) — and the slot is rejected whole
before any record in it is classified, because the choice between the readings is
not a choice the bytes make.

The cost is real and measured. On this note's fixture the unallocated gap at page
15 runs from offset 30 (the end of the cell pointer array) to offset 173
(`cell_content_start`) and admits two tilings: a chain of the records at offsets 62
and 119, or the record at 119 alone. Both are lost, including a copy of a live row.
On the delete corpus the in-page fixtures have no ambiguous slot and recall stays at
88.1% with 100% precision; the corpus-wide cost is three records on the `bulk`
fixtures, measured against the run from before the rule — the two false positives on
the 4096-byte image and the single true deletion on the 64 KiB image, whose one
rejected slot admits six start offsets. That fixture now recovers 0 of its 161
deleted rows, the `bulk` scenario 283 of 483 (58.5%), at 100% precision rather than
99.3%. On the update corpus the 64 KiB image rejects five slots against 48 candidate
start offsets (20, 16, 6, 3 and 3).

## Worked cases: an update-only database, 1024-byte pages

The bytes below are from an update-only database: page size 1024, 300 rows of
`samples(id INTEGER PRIMARY KEY, a, b, c, d TEXT)`, and the 100 rows whose id is
divisible by 3 rewritten with a 40-byte `a` and a 40-byte `b`.
`tests/fixtures/gen.py` builds an `updated` corpus on the same principle: nothing
is deleted, and each rewritten row's previous version goes into `superseded_rows`
as the expected residue. The repro file deletes nothing either: 300 rows are live,
`freelist_count = 0`, `page_count = 28`. Every record in a page hole is therefore
residue, and a `deleted` claim on this file is wrong by construction.

The pre-classifier report on this file held seven records, every one
`confidence: high`, `state: deleted`, with `blocks_seen = 42`,
`blocks_accepted = 6`, `blocks_rejected = 36` and `live_rowid_rejected = 0`.

Each record is a 54-byte payload: a six-byte header, a NULL `id`, and four 12-byte
texts. The page:offset pairs below are the ones that report lists.

| page:offset | Payload decodes as | What the bytes are | Report now |
|---|---|---|---|
| 4:74 | `[NULL, "00026aaaaaaa" ×4]` | byte-identical to live row 26's payload (its live cell is page 5, offset 800) | dropped, `live_payload_rejected` — the bytes at offset 72 read `36 1a` (size 54, rowid 26) and are not used |
| 6:354 | `[NULL, "00050aaaaaaa" ×4]` | byte-identical to live row 50's payload (live cell page 7, offset 912) | dropped, `live_payload_rejected` — `36 32` at offset 352 reads rowid 50 |
| 9:74 | `[NULL, "00087aaaaaaa" ×4]` | pre-update image of row 87, still live with a 110-byte payload (`a` and `b` rewritten) | reported `guessed`/low, no rowid; the bytes at offset 72 read rowid 87 |
| 18:62 | `[NULL, "00240aaaaaaa" ×4]` | pre-update image of row 240, still live with a 110-byte payload | reported `guessed`/low, no rowid; `36 81 70` at offset 59 |
| 27:62 | `[NULL, "00300aaaaaaa" ×4]` | pre-update image of row 300, still live with a 110-byte payload | reported `guessed`/low, no rowid; `36 82 2c` at offset 59 |
| 15:62 | `[NULL, "00204aaaaaaa" ×4]` | pre-update image of row 204, still live with a 110-byte payload | not reported: the slot is rejected whole, and the header at offset 59 would not be evidence anyway |
| 15:119 | `[NULL, "00203aaaaaaa" ×4]` | byte-identical to live row 203's payload | not reported: same slot |

Which row a residue image belongs to comes from the fixture's ground truth: the
five-digit prefix in each text column names the row, and the classifier never reads
it.

After the change the report on this file holds three records, all `guessed` at low
confidence, at page 9 offset 74, page 18 offset 62 and page 27 offset 62, none of
them with a rowid. The slot at page 15 offset 30 carries `AmbiguousSlot`, and its
two records — the pre-update image of row 204 and the moved copy of live row 203 —
are gone from the report.

| Report field | Before | After |
|---|---|---|
| recovered records | 7, all `high` / `deleted` | 3, all `low` / `guessed`, no rowid |
| `blocks_accepted` | 6 | 5 |
| `blocks_rejected` | 36 | 37 |
| `live_rowid_rejected` | 0 | 0 |
| `live_payload_rejected` | not rendered | 2 |
| `live_copy_rejected` | not rendered | 0 |
| `ambiguous_slots` | not rendered | 1 |
| `superseded_records` | 0 | 0 (the hole pass does not increment it) |

The two moved copies are now dropped because their payload is a live row's, not
because a header named them: `live_payload_rejected` goes to 2 while
`live_copy_rejected` stays 0. The five accepted slots hold five records — the three
reported and the two the payload guard drops. The sixth, the page 15 gap with its
two records, is the one the ambiguity rule rejects. The earlier classifier reported
the same three as `deleted`/high; what changed is the claim, not the bytes.

`live_copy_rejected`, `live_payload_rejected` and `ambiguous_slots` were added to
the report's `carve` block later than the "before" report, so those three rows have
no "before" value to compare.

## Corpus

Corpus-wide numbers, with the per-scenario table, are in `ROADMAP.md`. On the 50
delete-only fixtures the classifier removes records and adds none: 12 713 deleted,
9 379 recovered, 100% precision, 73.7% recall, `live_reread = 0`, 9 orphan pages
read for 0 records. The state split is 5 564 `deleted`/medium and 3 815
`guessed`/low, with no `high`: the medium set is every freed-page, orphan-page and
history row, whose rowid survived the walk but whose table is an inference.

On the update corpus — 1 101 superseded payloads, nothing deleted — the report
recovers 102 pre-update payloads at 100% precision with `live_reread = 0`, no
`deleted` claim, and all 102 `guessed`/low. That is 9.2% of every rewritten row,
but 87.9% of the 116 old payloads the images still hold: the 512-byte image keeps 0
of 367 (the bytes were overwritten, so there is nothing to refuse), the 4096-byte
image 38 and the 64 KiB image 78. The 1024-byte repro above is the same workload at
another page size, and behaves the same way: its three records are `guessed`/low,
not `superseded`.

The six edge fixtures hold 80 deleted rows and one superseded payload, and the
carver recovers 36 of them at 100% precision (44.4% recall). Every `deleted` claim
on them is `medium`; `dupes` drops 5 of its 7 deletions through the payload guard,
`copy_then_drop` reports 21 rows under the surviving table because the dropped
table's pages fit it by column count, and `emptied_same_shape` recovers nothing
because both tables share the shape.

All of these come from `moon run cmd/verify -- carve` over the corpus generated by
`python3 tests/fixtures/gen.py --out tests/fixtures/data --seed 20261202`, on the
delete, update and edge directories; the run exits 0, and exits 1 on a
`live_reread`.

## The invariant the harness checks

The gate is identity-aware, and it is an invariant rather than a score. A record is
a live reread when its own rowid still holds that payload, or — when the record has
no rowid — when its payload is one a live row holds. A record whose rowid is dead
but whose payload happens to equal a live row's is a legitimate deletion of a
different row, not a reread: the freed-page pass reads that rowid off the cell, and
calling it a reread would fail every fixture with duplicate payloads (`freed_dupes`
is exactly that case). `metric_of` in `cmd/verify/carve.mbt` implements the rule for
every record, whatever table it is reported under, and `cmd/verify carve` exits
non-zero when `live_reread` is not zero — "the one result the project does not ship,
whatever the precision column says". On the 1024-byte repro the pre-classifier
report held three such records — the payload-identical copies at 4:74, 6:354 and
15:119 — and the report holds none now.

The update measure prints its own coverage. `residue_present` is the number of
distinct rowids that appear in both `superseded_present` and `superseded_rows`,
printed as `116/1101` so it cannot be read as if it described the whole corpus, and
`recall_present` divides the recovered old versions by that same surviving residue.
The run fails when a present rowid names no superseded row, when the present count
exceeds the truth, or when recovered residue exceeds the present count: a truth that
breaks its own invariant is broken, not a good score.
