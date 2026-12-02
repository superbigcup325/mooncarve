# mooncarve — AGENTS.md

This is a [MoonBit](https://docs.moonbitlang.com) project.

mooncarve recovers deleted records from SQLite database files and reports them
with provenance. It is a single module: a pure core, a native CLI and a browser
entry that share it.

Read [`docs/ROADMAP.md`](docs/ROADMAP.md) first: it carries the week plan, the
acceptance criteria and the hard gates. Design decisions and the alternatives
they rejected are in [`docs/decisions.md`](docs/decisions.md).

## Non-negotiables

1. **`core/` is pure.** No file I/O, no environment, no clock, no printing.
   Entry points live in `cmd/`; the browser build binds the same core.
2. **A live row is never reported as deleted.** Carving works on the complement
   of the page's live cell extents and drops any `(table, rowid)` that is still
   reachable. This is a structural property, asserted in CI.
3. **Two runs, one report.** Sets are sorted before output; the timestamp is one
   field and `--no-timestamp` removes it; CI diffs two runs.
4. **No C dependency, no libsqlite3.** Linking the real engine hides exactly the
   unreachable bytes this project exists to read.

## Layout

```
moon.mod                 module manifest
core/page/               header, page size, page kinds, page map
core/record/             varints, serial types, record header
core/btree/              table b-tree walk, cell extents, overflow chains   (W2)
core/freelist/           trunk/leaf walk                                   (W3)
core/carve/              complement-first carving, confidence, state       (W4)
core/wal/                WAL frames and commit boundaries                  (W5)
core/journal/            rollback journal replay for DELETE mode           (W5)
core/report/             evidence model, deterministic output, hashes      (W6)
cmd/verify/              fixture verification harness
tests/fixtures/          generator and expectations                        (W1)
docs/                    roadmap, decisions
```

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
