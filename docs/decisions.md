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
