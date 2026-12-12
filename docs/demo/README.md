# Demo: three commands

This is the ten-minute version of the project: a database with rows deleted
inside page free space, a second one with deletions that are still only in its
WAL, and the report that comes out. Everything runs locally; nothing is
uploaded, and the same core runs in the browser.

The checked-in sample report and screenshot document the 0.1.0 run. The commands below generate reports with the version in the current checkout.

![A report rendered by the HTML writer](report.png)

## 1. Build, and generate the fixtures

```bash
export PATH="$HOME/.moon/bin:$PATH"
moon build --target native cmd/mooncarve
python3 tests/fixtures/gen.py --out tests/fixtures/data --seed 20261202
```

The generator drives the real `sqlite3` engine and writes, for each fixture, the
database plus a JSON ground truth of what it deleted. `--seed 20261202` is the
seed every published number uses.

## 2. In-page deletions

```bash
./_build/native/debug/build/cmd/mooncarve/mooncarve.exe report \
  tests/fixtures/data/deleted/4096_utf-8_many.db --no-timestamp -o /tmp/report.json
```

Read `recovered[0]` first: it carries `table`, `state`, `confidence`,
`provenance` (`page`, `offset`, `len`) and `basis`. On this fixture the rows sit
in page free space, and the freeblock header overwrote each cell's payload-size
and rowid varints — so every record comes back `state: "guessed"`,
`confidence: "low"`, `rowid: null`, with a `basis` of
`rowid_lost,payload_absent_from_live,delete_or_superseded_undecidable,…`. That
is the project's non-negotiable in one field: a slot whose rowid byte was eaten
supports "bytes that look like a row", not "a deleted row", and the report says
which it is.

`deleted` needs an identity the page can vouch for, and that appears elsewhere:
a freed page keeps its cell pointer array and its cells, so its rows come back
`state: "deleted"`, `confidence: "medium"` with `rowid` set — medium and never
high, because the table is inferred from the row's shape rather than named by a
reachable b-tree. There is no `high` state in the current build; the confidence
field distinguishes medium from low, not high from medium.

## 3. Deletions only in the WAL

```bash
./_build/native/debug/build/cmd/mooncarve/mooncarve.exe report \
  tests/fixtures/data/deleted/4096_utf-8_many_wal.db --no-timestamp -o /tmp/report-wal.json
```

`overlay` explains what the engine on disk could not show:
`wal_frames: 74`, `wal_commits: 1`, `base_images_replaced: 74` — 74 pages of the
main file were superseded by committed frames, and the report is a view of the
WAL's last commit, not of the file. All 369 deleted rows come back.

The HTML writer is the same analysis with a self-contained page:

```bash
./_build/native/debug/build/cmd/mooncarve/mooncarve.exe report \
  tests/fixtures/data/deleted/4096_utf-8_many.db --no-timestamp --html -o /tmp/report.html
```

It has no external script, font or image, so it opens from a file manager with
the network unplugged. `report.png` above is that page.

## 4. The browser

```bash
web/build.sh            # writes web/dist/mooncarve.js
xdg-open web/index.html # or drag the file onto the page
```

Drop the database (and its `-wal` if it has one) on the page; the report renders
in place and can be downloaded as JSON or HTML. The page loads the wasm-gc build
when `web/build.sh wasm` has produced it (64 MiB limit, 18.5 s at 64 MiB in
Chromium) and falls back to the JavaScript bundle otherwise (32 MiB limit,
26.6 s at 32 MiB). Over the limit it refuses before reading a byte and names the
CLI command. Measurements and the reason for the two limits:
[`../browser-performance.md`](../browser-performance.md).

## What to compare afterwards

`docs/comparison.md` puts these same bytes next to `sqlite3 .recover`, FQLite,
sqlite4n6 and undark, and `docs/ROADMAP.md` carries the acceptance criteria this
demo is a manual pass of. `tests/demo/verify_bundle.py` re-runs the three steps
and checks the packaged evidence in one command.
