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

Hole records come only from freeblocks on pages a b-tree still references: the
live cell extents are known per cell, the complement is exact, and a record must
tile its freed slot to the byte.

Freed pages are pages the freelist owns and nothing references. A freed leaf page
keeps its b-tree header, cell pointer array and cells, so its rows still carry
rowids — this is the pass `sqlite3 .recover` also walks — but the page carries no
table name. The table is inferred from the schema: a unique serial-type signature
of a live row when the table still has one, otherwise a unique column count parsed
from the `CREATE TABLE` text, because the schema in `sqlite_schema` is intact and
its column count is a fact rather than a guess. Two candidates means the page is
dropped with a diagnostic.

The false positive this pass invites is structural rather than statistical: after
deletions a page can be freed while holding stale copies of rows that moved
elsewhere and are still live. Every freed-page row is therefore checked against
its inferred table's live rowids and dropped on a hit. On the current fixtures
that guard rejects 357 rows — the re-balancing case the roadmap names — and no
live row reaches a report.

Measured over all 40 fixtures at 100% precision: in-page 84.6% recall, freed-page
images 9.1%, whole-table deletes 93.4%, `live_reread = 0` everywhere. The freed-page
number is low because deleting a third of the rows from a small-page table usually
empties pages whose surviving rows were relocated: the stale copies are live rows,
and the guard is supposed to reject them.

Rejected: scanning a freed page that is not a leaf table page for record-shaped
byte runs (pattern matching, D2); attributing a freed page by column count alone
when two tables share that count (silently mislabels rows); reporting an
unattributed row under a synthetic table name (a consumer cannot tell it apart
from a real table).

## D12 A WAL frame and a journal record are versions, not pages to scan

The current view is the base image with the WAL's committed frames applied. Every
other version of a page becomes a *history image* for the carver: older frames,
the base image of a page the WAL replaced, and the journal's pre-image records.
A history image is read as the leaf page it still is — cells and rowids intact —
and each row is classified against the current view: absent from it means
`deleted`, present with a different payload means `superseded`, present with the
same payload is dropped.

This matters because the naive reading is wrong in both directions. Without the
overlay, a WAL-mode database reports the state of its last checkpoint and calls
rows current that the user already deleted. With a blind scan of the `-wal` file,
every older frame looks like deleted data, including rows that are still live.
Comparing versions against the view gives 100% precision and 100% recall on the
WAL fixtures, and the same code path covers the journal case.

A freed slot is now tiled record by record instead of demanding that one record
fill it: each record's header gives its length, the walk must land exactly on the
slot boundary, and more than one tiling still means the slot is ambiguous. That
change was forced by measurement — the single-record rule produced 624 spurious
rows on the sidecar fixtures, all of them shifted parses of multi-record slots.

Rejected: replaying the journal to a pre-transaction state and reporting that as
the database (it invents a state the file does not have); trusting uncommitted
WAL frames (a torn WAL's tail is exactly what a crash leaves); using the `-shm`
file (it is a cache, not evidence).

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

