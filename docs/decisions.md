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

## D11 Carving reads in-page freeblocks; freed pages are counted, not carved

A record is only carved from a freeblock on a page that a table b-tree still
references. There the live cell extents are known cell by cell, so the
complement is exact and a candidate can be required to tile its freed slot to
the byte. A page returned to the freelist has no b-tree header and no freeblock
chain: there is no structural anchor left, and scanning it is the pattern match
D2 rejects and the re-balancing false positive the roadmap names. Those pages
are walked, counted and reported, not carved.

Accepted cost, measured on the fixtures: deleting a third of the rows from a
small-page table can empty whole leaf pages, so that third lands in the freelist
and is out of scope until freed-page carving arrives with a live-rowid check.
In-page fixtures: 84.6% recall, 100% precision, zero live rows re-reported.
Freed-page fixtures: 7.6% recall over 2592 deleted rows. The metric table prints
both rows separately rather than one average.

A second limit is structural rather than deferred: the freeblock's four metadata
bytes overwrite the cell's payload-size and rowid varints, so a recovered record
usually has no rowid and its payload starts inside the slot. `rowid` is reported
as `null`; a record whose tail does not land on the slot boundary is dropped, and
a slot with more than one valid tiling is dropped as ambiguous.

Rejected for this milestone: scanning freelist pages and marking everything
`Guessed` (an unanchored claim, and the exact false-positive class in D2);
recovering a rowid by trying every varint length (it would invent identifiers).
