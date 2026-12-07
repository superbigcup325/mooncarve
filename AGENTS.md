# mooncarve — AGENTS.md

This is a [MoonBit](https://docs.moonbitlang.com) project.

mooncarve recovers deleted records from SQLite database files and reports them
with provenance. It is a single module: a pure core, a native CLI and a browser
entry that share it.

Read [`docs/ROADMAP.md`](docs/ROADMAP.md) first: it carries the four-sprint plan,
the acceptance criteria and the hard gates. Layer boundaries, contracts and
per-layer acceptance are in [`docs/architecture.md`](docs/architecture.md).
Design decisions and the alternatives they rejected are in
[`docs/decisions.md`](docs/decisions.md). What a record left in a freed page slot
is — deleted row, an update's previous version, or a moved copy — is in
[`docs/residual-classification.md`](docs/residual-classification.md).

## Non-negotiables

1. **`core/` is pure.** No file I/O, no environment, no clock, no printing.
   Entry points live in `cmd/`; the browser build binds the same core.
2. **A live row is never reported as deleted.** Carving works on the complement
   of the page's live cell extents and drops any `(table, rowid)` that is still
   reachable. A residue whose payload equals a live row's payload is dropped as
   well when the rowid is unknown. What a residue is gets classified against the
   live view, not against the slot's own bytes: a rowid that survives a b-tree
   walk is `superseded` when that row is live with another payload and `deleted`
   only when it is absent; a page-hole record has no identity the page can vouch
   for, so it is `guessed`/low and never a deletion claim. A table whose live
   b-tree cannot be walked whole is not carved at all (D21): with a partial live
   view every rowid on the missing page looks absent, so the residue holding one
   of them would come back as a deletion claim. Asserted by `cmd/verify carve`,
   which exits non-zero on any identity-aware `live_reread`, and by the
   `damaged_live_page` fixture whose truth has no deletions.
3. **Two runs, one report.** Sets are sorted before output; the timestamp is one
   field and `--no-timestamp` removes it; CI diffs two runs.
4. **No C dependency, no libsqlite3.** Linking the real engine hides exactly the
   unreachable bytes this project exists to read.

## Layout

```
moon.mod                 module manifest
core/                    Source port and `analyze`, the only entry point    (S3)
core/page/               header, page size, page kinds, page map
core/record/             varints, serial types, record header
core/btree/              table b-tree walk, cell extents, overflow chains   (S1)
core/freelist/           trunk/leaf walk                                    (S2)
core/carve/              complement-first carving, confidence, state        (S2)
core/wal/                WAL frames and commit boundaries                   (S3)
core/journal/            rollback journal replay for DELETE mode            (S3)
core/report/             evidence model, deterministic output, hashes       (S3)
core/export/             CSV and database rebuild of recovered rows         (S4)
cmd/verify/              fixture and corpus harness                         (S1–S3)
cmd/mooncarve/           native CLI                                         (S3–S4)
web/                     browser entry, binds the same core                 (S4)
tests/fixtures/          generator and expectations                         (S1)
docs/                    roadmap, architecture, decisions
```

Dependencies point one way: `page ← record ← btree ← carve ← export`, with `freelist`,
`wal` and `journal` on `page`, `report` reading all of them, and the root `core`
package holding the port and the orchestration. `cmd/` and `web/` depend on
`core`; `core` never imports them, and that direction is what makes rule 1
checkable at a package boundary rather than by grep.

## Coding convention

- Block style: each block is separated by `///|`; block order is irrelevant, so
  a file can be processed block by block.
- Public types use `pub(all)`; derive `Eq`/`@debug.Debug` with `#derive(...)`
  when tests compare them.
- Blackbox tests are `_test.mbt`, whitebox tests `_wbtest.mbt`.
- Malformed input raises a typed `suberror`; it never panics and never reads out
  of bounds. Integer fields go through bounds-checked helpers.

## Commands

```bash
export PATH="$HOME/.moon/bin:$PATH"
moon check --deny-warn
moon test
moon fmt && moon info          # last step before committing; check the .mbti diff
```

Toolchain: `1.0.0-rc1+3c0520448` (pinned in CI). Do not upgrade mid-week.
