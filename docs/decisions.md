# Design decisions

One entry per decision that constrains the code. Format: what, why, and what was
rejected.

## D1 Reader and analyzer are one package with two faces

`core` exposes a reader face (structure, byte extents, live rowids) and an
analyzer face (carving, diagnosis, report). They are not two packages because
MoonBit package boundaries cost a published package and a dependency edge, and
the acceptance criterion here is a legible boundary, not a crate count.

The binding rule is that the reader must not normalize away byte-level detail
the analyzer needs: `live_cell_extents`, `free_regions`, `live_rowids` and
`cell_at(offset)` are part of the reader's contract.

Rejected: separate reader and analyzer packages (their frictions are Rust-workspace
frictions, not MoonBit ones); a single flattened package with no faces (no
readable boundary for a reviewer).

## D2 Carving is complement-first

Carve only the complement of the live cell extents on a page, then drop any
carved record whose `(table, rowid)` is still live. This makes "a live row is
never reported as deleted" a structural property instead of a post-filter.

Rejected: scanning free space by serial-type pattern and filtering afterwards
(that is the approach that re-surfaces live rows after a b-tree rebalance).

## D3 Freeblock reconstruction must tile the freed slot exactly

A coalesced freeblock run is accepted only when the reconstructed record spans
the freed slot exactly. Misaligned reads are rejected, not downgraded.

Rejected: accepting a self-consistent parse wherever it lands. That produces
column-shifted phantom rows, which are indistinguishable from real evidence.

## D4 Two result sets, never merged

A full row (every cell intact) and a fragment (one distinctive surviving cell)
are different claims. They go into separate collections and separate tables in a
rebuilt database. Fragments are off by default.

## D5 `confidence` and `state` are orthogonal

`confidence` says how sure we are that these bytes are a record; `state` says
which version it is (`current`, `superseded`, `deleted`, `guessed`,
`rowid-reused`). Every level carries a non-empty `basis` string.

## D6 Rollback journal is in scope for `DELETE` mode

`journal_mode=DELETE` is the default, and deletes made under it are not in the
WAL. Replaying the journal's original page images is a small amount of code
compared to the coverage it buys. `PERSIST`/`TRUNCATE` are diagnosed, not
replayed.

Accepted cost: index page recovery and ptrmap reconstruction are deferred.

## D7 Determinism is tested, not asserted

Sets are sorted explicitly before output, the timestamp lives in one field and
`--no-timestamp` removes it, and CI diffs two runs byte for byte. The rebuilt
`.db` output is checked the same way.

## D8 Dependencies point one way, and `core` has one entry point

`page ← record ← btree ← carve`, with `freelist`, `wal` and `journal` on `page`
(and `record` where they decode cells), `report` reading all of them, and the
root `core` package holding the `Source` port and `analyze`, the single
orchestration entry. Bindings (`cmd/`, the browser entry) depend on `core`;
`core` never imports them. That direction is what makes the purity rule
checkable at a package boundary instead of by grep.

Rejected: a shared `core/util` package — it becomes the place every layer's
leftovers land, and varints already belong to `record` while byte order belongs
to `page`; letting `report` call back into `carve` for more evidence — the report
is a projection of what `analyze` already produced, and a report that can re-run
the analyzer cannot be reproduced from its inputs alone.

## D9 One port, bytes in, value out

`core` reaches the outside world through a single `Source` trait (`size`,
`read`). Adapters live in the bindings: whole file (CLI), chunked reads (browser
File API), byte array (tests, a single WAL frame, a single journal page). There
is no `Sink`: the report is a value, and writing it is one call at each entry
point.

`core` stays pure because it only calls a function it was handed; the adapter
owns the handle.

Rejected: a `Reader`/`Pager`/`Storage` trio — each would have one implementation
per call site and no second consumer, which is a framework for one use.

## D10 Four error categories, one exit code each

`Format` (bad header, out-of-range page, incoherent structure) exits 2,
`Unsupported` (encrypted database, `PERSIST`/`TRUNCATE` journal, unknown
page-kind combination) exits 3, `Capacity` (browser ceiling, memory budget) exits
4, `Internal` (failed assertion) exits 70. Each layer raises its own `suberror`;
the conversion happens once, at the entry point. A single bad page is a
diagnostic and the scan continues; a bad file header is raised with what, where
and why.

Rejected: one flat error enum in `core` — every layer would carry codes for
failures it cannot produce; exit 1 for everything — a script cannot then tell
"nothing recovered" from "not a SQLite file".

## D11 Two passes, two kinds of evidence

Hole records come only from freeblocks and the unallocated gap on pages a b-tree
still references: the live cell extents are known per cell, the complement is
exact, and a record must tile its freed slot to the byte. A hole record's identity
cannot come from the slot — the bytes in front of it are checked against that same
record and are not evidence (D19) — so a page-hole record is reported `guessed` at
low confidence, and no page-hole record carries a rowid at all: the pass never
assigns one.

Freed pages are pages the freelist owns and nothing references. A freed leaf page
keeps its b-tree header, cell pointer array and cells, so its rows still carry
rowids — this is the pass `sqlite3 .recover` also walks — but the page carries no
table name. Orphan pages — pages no table reaches and the freelist does not own,
which SQLite has leaked — are carved the same way, because leaving them unread
would put real deletions in the harness's `fn` column with nothing said about them.
The two are accounted apart: `freed_pages_scanned`/`freed_records` and
`orphan_pages_scanned`/`orphan_records`.

The table is inferred from the schema, and the column count is the anchor. It is
parsed from the `CREATE TABLE` text in `sqlite_schema`, which is intact, and it has
to be unique: the schema's column count is a fact, and a second table with the same
count makes the page's owner undecidable. Such a page is dropped whole with an
`AmbiguousTable` diagnostic, and every row of it goes with the page. When a
serial-type signature of the page's rows also matches the one candidate, the basis
records it (`table_inferred_by_signature` rather than
`table_inferred_by_column_count`), but it does not raise confidence: the signature
is computed over the tables that still have rows, and the page's own table may be
the one that has none.

The false positive this pass invites is structural rather than statistical: after
deletions a page can be freed while holding stale copies of rows that moved
elsewhere and are still live. Every freed-page row is therefore classified against
its inferred table's live view under the same rule as a page hole (D19): a rowid
still live whose payload is the payload that row holds now is a moved copy, dropped
and counted in `live_rowid_rejected`; a live rowid whose payload changed is a
superseded version; a rowid absent from the live set is a deletion. Both of those
claims stop at `medium`, because the page names the row and not the table. On the
current delete fixtures that guard carries the re-balancing case the roadmap names,
and no live row reaches a report.

Measured over the 50 delete-only fixtures at 100% precision: in-page 88.1% recall,
freed-page images 9.1%, whole-table deletes 93.4%, `live_reread = 0` everywhere,
2 869 moved copies dropped by `live_rowid_rejected`, and 9 orphan pages read for 0
records. The freed-page number is low because deleting a third of the rows from a
small-page table usually empties pages whose surviving rows were relocated: the
stale copies are live rows, and the guard is supposed to reject them.

Rejected: scanning a freed page that is not a leaf table page for record-shaped
byte runs (pattern matching, D2); attributing a freed page when two tables share
its column count, which silently mislabels rows; letting a serial-type signature
raise a freed-page claim above `medium`, when the table the page belonged to may be
the emptied one that contributed no signature; reporting an unattributed row under
a synthetic table name (a consumer cannot tell it apart from a real table).

## D12 A WAL frame is a version; a hot journal is a rollback

The current view is the base image with the WAL's committed frames applied. Every
older version of a page becomes a *history image* for the carver: older frames and
the base image of a page the WAL replaced. A history image is read as the leaf
page it still is — cells and rowids intact — and each row is classified against
the current view: absent from it means `deleted`, present with a different payload
means `superseded`, present with the same payload is dropped.

A rollback journal is not a version, it is a rollback. A journal that still has a
valid header is *hot*, and SQLite replays it the next time it opens the file, so
its pre-images are the current state, not an older one. Treating them as history
called every row an uncommitted DELETE had removed `deleted` — 738 of them on the
journal fixtures — while the engine would have shown those rows as live. Measured
on the fixture pair: `sqlite3` rolls back to 1 106 live rows, and a report that
replays recovers none. The discriminator is the header: a journal left behind
after a commit has its first eight bytes zeroed before it is unlinked, and the
engine does not replay a zeroed or page-size-mismatched header (verified by
zeroing the magic and by changing the journal's page size — neither rolls back).
So `analyze` applies the journal's pre-images as an overlay, the same way it
applies committed WAL frames, and says in the diagnostics that it did.

This matters because the naive reading is wrong in both directions. Without the
overlay, a WAL-mode database reports the state of its last checkpoint and calls
rows current that the user already deleted. With a blind scan of the `-wal` file,
every older frame looks like deleted data, including rows that are still live.
Comparing versions against the view gives 100% precision and 100% recall on the
WAL fixtures.

A freed slot is now tiled record by record instead of demanding that one record
fill it: each record's header gives its length, the walk must land exactly on the
slot boundary, and more than one tiling still means the slot is ambiguous. That
change was forced by measurement — the single-record rule produced 624 spurious
rows on the sidecar fixtures, all of them shifted parses of multi-record slots.

Rejected: treating a hot journal's pre-images as history (the engine rolls them
back, so the rows they hold are live, and calling them `deleted` asserts a state
the database does not have); trusting uncommitted WAL frames (a torn WAL's tail is
exactly what a crash leaves); using the `-shm` file (it is a cache, not
evidence).

## D13 Identity by position, and the hole SQLite does not mark

A page hole is two different things. The first is a freeblock: the page's chain
says where it is and how long. The second is the unallocated gap between the cell
pointer array and the content area: when cells at the top of the page are freed,
SQLite lowers `cell_content_offset` and writes no freeblock at all. Reading only
the chain leaves that second kind of hole invisible; reading the gap as well took
in-page recall from 84.6% to 88.1% with no change in precision.

A hole record has no rowid, so its identity cannot be its payload. Rows that
differ only in an `INTEGER PRIMARY KEY` are byte-identical — SQLite stores the key
as NULL in the payload — and keying on payload alone silently merged 270 distinct
deleted rows into one. Identity is therefore (table, page, offset, payload) for a
rowid-less record and (table, rowid, payload) when a sidecar preserved the rowid.
A rowid-less sighting folds into an identified record with the same bytes (that is
the same row seen twice), and the identified pass runs first so it can do the
folding.

The slot scan is now length-first: it reads record headers to find which start
offsets chain to the slot boundary exactly, and decodes values only for the one
tiling it accepts. A slot costs one header parse per offset instead of a full
decode per offset, which is what keeps a 64 KiB page with a large coalesced
freeblock from turning into a quadratic scan.

Known limit, recorded rather than papered over: the freeblock header overwrites
the first four bytes of the freed cell, which are its payload-size and rowid
varints and sometimes the first byte of the record header. When the record
header's own length varint is lost, the record cannot be decoded directly; the
scan finds the tiling that fits, which recovers one record per slot but not the
rowid and not the other cells of a coalesced block.

## D14 A surface the tool cannot read is a diagnostic, not silence

Two shapes of input have no honest recovery story in this build: a `WITHOUT ROWID`
table, whose cells are index records keyed by the row itself, and a torn record
header, whose length varint the freeblock header ate. Both now produce an explicit
`Unsupported` diagnostic. Silence would be worse than a wrong answer: an empty
recovery section reads as "nothing was deleted here", and that is a claim we
cannot support.

The same reasoning drives `cmd/verify fuzz`: eight deterministic mutations per
image (truncation, zeroed header, impossible cell area, absurd page count, bytes
flipped, a page of zeros) are analyzed twice. A mutant may fail cleanly, but it
must not panic, must not read out of bounds, and must render the same bytes twice.
The seeded generator means a failing mutant is reproducible from its index alone.
48 mutants over six images: 18 analyzed, 30 rejected cleanly, 0 failures.

## D15 The browser binding hands the page one function

This toolchain has no `link.js.exports` and no way to call a MoonBit library from
a page directly, so `web/` is an executable bundle whose `main` registers a single
handler on `globalThis` through `extern "js"`. The page reads files with the File
API, base64-encodes them, and calls
`analyze(base, name, wal, journal, html) -> String`.

Bytes cross the boundary as base64 rather than as a typed array: it keeps the
marshalling rule trivial (`@base64.decode` on one side, `btoa` on the other) and
makes the call testable without a DOM file picker. The clock is not consulted, so
the report is reproducible and can be compared to the CLI's output byte for byte;
the cross-target test does exactly that for JSON, for HTML and for a WAL sidecar.

Rejected: writing the analysis in JavaScript (it would fork the core); fetching the
file over HTTP in the page (that is an upload); driving the DOM from MoonBit (it
would put UI state inside the pure layer's neighbourhood for no gain).

## D16 A cut record is a fragment, and a short file still gets read

Two inputs used to be refused or dropped. A file whose header promises more pages
than the file holds is now clamped to the physical page count and analysed, with a
`Format` diagnostic saying how many pages are missing: a truncated database is the
commonest recovery case, and refusing to look at it is the one answer that helps
nobody. A cell whose payload continues in an overflow chain that cannot be followed
keeps the columns its inline prefix still holds and is reported as `tier:
fragment`, `confidence: low`, with `basis` naming how many columns of how many
survived. Fragments live in their own array, so a full record and a fragment are
never mixed.

`--fragments` is gone with this change: fragments are always reported separately,
so a flag that turned them on would be a flag that turned nothing.

## D17 A rebuild is a database SQLite accepts, not a dump that looks like one

`--rebuild` writes a complete database file from recovered rows: header, schema
page, a b-tree per table, overflow chains for payloads that do not fit a page. The
judge is SQLite itself — `PRAGMA integrity_check` on the result, and a comparison
of rowids and values against the fixture's ground truth.

Three rules follow from what a recovered row is:

- **Rowids are kept, not regenerated.** A row that still has its rowid gets that
  rowid back, including negative ones (a 9-byte varint whose last byte carries a
  full eight bits). A row whose rowid the freeblock header ate gets the next free
  one above the highest in its table, and the count is reported.
- **One row per rowid.** Two records can carry the same rowid (a deleted version
  and a superseded one); a database cannot hold both, so the first is kept and the
  rest are counted as collapsed rather than silently dropped.
- **Columns are named, not numbered, and untyped.** Names come from the source
  DDL, which the report already carries; every column is declared without a type,
  so SQLite keeps each value's own storage class (an integer stays an integer, a
  blob stays a blob) instead of coercing it into an affinity nobody measured.

Rejected: writing a `.sql` dump of INSERTs (it moves the schema problem to the
reader and cannot represent a rowid-less row); copying the source DDL verbatim
(its types would coerce recovered values, and its constraints could reject them).

## D18 A freed slot is read as a chain with bounded gaps, not as one record

When SQLite frees a cell it writes a four-byte freeblock header over the cell's own
header, and when two freed cells are adjacent it removes the second block's header
and merges the run. What is left inside one block is therefore a chain of payloads
separated by debris: the four bytes of the block that was merged in, plus whatever
part of the next cell's own header they did not cover.

The carver reads a slot as a chain: every position that parses as a record with the
table's column count is a candidate, a chain may jump up to eight bytes of debris,
and a chain is accepted only when it accounts for the whole slot. That is what
turns the "one record per freeblock" reading into nine rows in a coalesced block.

**Known limit, measured, not hidden.** The first freed cell in a coalesced block
loses more than its four-byte header: the freeblock header also overwrites the
leading byte of the *record* header, which is the byte that states the header size.
The surviving serial types still imply the header length, so the record can be
rebuilt — and a rebuild is checked against the header-length invariant plus the
shape of the rows the table actually holds. Two attempts to turn that into a
general rule both cost precision or recall elsewhere (a chain that prefers the
longest reading swallows the rows beside it; one that prefers the most records
finds chains of absurdly short ones), so the repair is not in the carver yet. The
`coalesced` fixture exists to hold the number: 0 of 3, with the bytes above as the
reason.

## D19 No residue carries both a certain table and a certain rowid

What a record in a freed slot is depends on evidence outside the slot. The
classifier takes a rowid and a payload (`classify_slot_record` over `LiveEvidence`
in `core/carve/carve.mbt`) and produces three outcomes: a moved copy and a
moved-copy suspect are dropped and counted; a superseded version (live rowid,
different payload) and a deleted row (rowid absent from the live set) are reported
`medium`; a record with no rowid whose payload no live row holds is reported
`guessed` at low confidence. The table, the basis strings and the worked bytes are
in [`residual-classification.md`](residual-classification.md).

The rule behind the confidence cap is one sentence: a claim is only as strong as
the weaker half of its identity. `high` would need a certain table *and* a certain
rowid, and no residue has both. A page hole has the table — the freeblock is on a
page the b-tree still references — and not the row. A freed page, an orphan page
and a WAL or journal image have the row — a b-tree walk read it off an intact
cell — and not the table, which is an inference over the schema. So a deletion from
a freed page is `medium` whatever the inference was, a superseded version is
`medium`, and a page hole has no rowid and is `low`. The report therefore has no
`high` record at all: `classify_slot_record` cannot produce one.

The rowid that counts as evidence comes from a b-tree walk. The bytes in front of a
page-hole record are often still the freed cell's own
`varint payload_size, varint rowid` header, and reading them recovers a rowid often
enough to be tempting. They are refused, because the only check available against
them is self-referential: the payload size such a header states is compared with
the record length implied by the *same* record's serial types, so any debris of the
right width that holds the right size passes, and no byte in the page says which
cell the header belonged to. Flip the rowid byte of one such header (`0x15` →
`0x16`, rowid 21 into 22) and the payload size still matches the record behind it;
with that header accepted, the residue of deleted row 21 was reported as the
previous version of live row 22 — a live row's identity on another row's bytes,
invisible to the payload-based gate because the payload still matched the deleted
truth row. A wrong identity is worse than none, because the live view is read with
it, so it decides delete versus superseded for the wrong row.

That is why every record the update corpus recovers is `guessed`/low: on the
4096-byte image all 35 begin exactly four bytes behind a freeblock header that ate
the cell's own header, and on the 512-byte image the old payload is not in the file
at all.
The 1024-byte repro is the case where the headers are still readable in the gap —
they read rowids 87, 240 and 300 in front of three records — and the report still
says `guessed`/low, because those bytes are exactly the class the rule refuses.
Before the classifier that same file produced seven `high`/`deleted` records in a
file where nothing had been deleted; now it produces three `low`/`guessed`, drops
the two moved copies of live rows 26 and 50 through `live_payload_rejected` (0 → 2)
and rejects one ambiguous slot.

The cost is on record too: against the run from before the rule, it took three
recovered records off the `bulk` fixtures — two shifted parses on the 4096-byte
image that scored as rows and one true deletion on the 64 KiB image, whose one
rejected slot admits six start offsets — so that fixture now recovers 0 of its 161
deleted rows, and `coalesced` stays at 0 of 3 (D18). What it buys is a label that
means what the bytes support: no record on this corpus claims a rowid it cannot
show, and none claims a table it cannot name.

Rejected: trusting the slot's own bytes — a slot is self-consistent under shifted
parses (D3), and the records at `4:74` and `6:354` are byte-identical to live rows
26 and 50, so a bytes-only reading calls two live rows deleted; accepting the
header in front of the first record when its payload size matches the record's own
serial types — that check is self-referential, and the one-byte experiment above is
what it cost; keeping `high` confidence for rowid-lost residue — that was the
measured defect, seven high-confidence deletion claims in a file where nothing was
deleted; accepting one of several tilings at the earliest offset — the earliest
start is a parse preference and nothing more, and on page 15 of the same fixture it
would keep the 62+119 reading while hiding that 119 alone also reaches the slot
boundary. That slot is rejected whole and diagnosed (`AmbiguousSlot`) instead.
## D20 The one-byte reconstruction is measured again, and refused by the third-party corpus

2026-12-07: `tests/corpus/s5_carve_gate.py` replays the D18/D3 question behind a
written gate instead of an argument. The candidate derives the first record-header
byte a 4-byte freeblock header overwrote, from the surviving serial types, and
accepts an explanation only when it is one byte, in range, and tiles the slot
uniquely.

What it buys on L1: 10 117 → 10 614 recovered rows, `updated` 627 → 714, and
`coalesced.db` 0/3 → 3/3. The three headers come back as `04` on page 2 at offsets
1671, 2278 and 2885 — the bytes there are `1d`, `be` and `5f` in the current image
and `04` in the pre-delete image. `0C` does not move (8/101).

Those are the numbers as measured; the baseline moved afterwards. The journal
fixtures used to contribute 738 "deleted" rows that the engine would roll back,
so once the report replays a hot journal the delete-only baseline is 9 379 rather
than 10 117. The gain this decision records is unaffected in kind, and it was
refused for precision, not for size.

What it costs: on `nemetz/09/09-01.db` the same reconstruction reports **11 live
rows as deleted**. Precision on the generated fixtures stays 100%, so a
fixtures-only gate would have accepted it; the invariant is what refuses it.

Rejected, `core/` unchanged. The patch sits in
`.internal/s5-evidence/carve/candidate.patch` next to `decision.json`, with both
score logs. A retry has to beat: `spurious = live_reread = 0` per database on L1
*and* L2, no lost truth hits, and at least one of those two gains.

## D21 An unreadable live page stops the table, not just the claim

The live-row rule needs a live view. When a page of a table's b-tree cannot be
walked — a kind byte zeroed, a cell pointer past the page — the walk still
returns every row it could reach, and that partial set is *wrong in a way the
carver cannot see*: every rowid on the missing page looks absent, so a residue
holding one of those rowids reads as `deleted`.

Downgrading those records to `guessed`/low was not enough. The bytes on the
unreadable page are live rows, their payloads are in the truth, and a record
reported for them — however softly labelled — is a live row in the report. The
live-row gate counts it as `live_reread`, correctly.

So the table is not carved at all while its live view is incomplete. The report
says which table and how many issues the walk raised, and carves nothing for it:
no page holes, no freed pages attributed to it, no history, no fragments. The
cost is the whole table's recall, and it is the only reading that keeps "a live
row is never reported as deleted" true.

`tests/fixtures/gen.py` grows a `damaged_live_page` fixture for it: one live leaf
page's kind byte zeroed, all 1 107 rows still live, truth `deleted_rows: []`.
Before this decision the report claimed 8 rows from that image; now it claims 0
and prints the diagnostic. The fixture is the negative control — a regression
shows up as `live_reread > 0`, not as a smaller number.
