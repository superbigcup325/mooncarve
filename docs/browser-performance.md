# Browser capacity and wasm-gc performance

Two things are measured here: what the page refuses to read, and how long each
backend takes on a fixed matrix. The page's limit is **32 MiB of raw input**
(database plus its `-wal` and `-journal`), checked before `FileReader`; the
`wasm-gc` build analyses **64 MiB in 16.6 s**, but the page loads the JavaScript
bundle today — the section "Decision" says why the two numbers differ.

## Test machine

| Component | Version or configuration |
|---|---|
| CPU | 11th Gen Intel Core i5-1140G7, 4 cores / 8 threads @ 1.10 GHz |
| RAM | 16 000 048 kB (15.26 GiB) |
| OS | CachyOS, Linux 7.3.7-2-cachyos, x86-64 |
| Node | v26.13.1 (the runtime that ran the harness) |
| Chromium | 158.0.8127.107 (Arch package) — see "Unmet criteria" |
| MoonBit | `moonc v1.0.0-rc1+3c0520448` (2026-11-26), `moon 0.1.20261126 (ccd306a)` |
| SQLite (fixture generator) | 3.54.1 |

## Reproduction

```bash
python3 -B tests/bench/browser.py --browser node --budget-mib 64 \
  --max-analysis-seconds 30 --repeats 5 --out .internal/s5-evidence/browser/node --check
python3 -B tests/bench/browser.py --browser chromium --budget-mib 64 \
  --max-analysis-seconds 30 --repeats 5 --out .internal/s5-evidence/browser/chromium --check
```

The harness builds both bundles with `web/build.sh` (`js` and `wasm`), generates
4096-byte-page databases of exactly 16, 32 and 64 MiB with `sqlite3`, and adds a
64 MiB DB+WAL case (34 066 432-byte main file + 33 042 432-byte WAL, 8 020
frames over 401 committed transactions that rewrite the same 20 rows). Every case
records the input SHA-256s, the artifact SHA-256s, and gives the same bytes to
both bindings and to the native CLI.

One warmup and then five timed trials per case. Analysis time starts immediately
before the binding call and covers base64 decoding, `@core.analyze_sources` and
rendering the report string; end-to-end time starts at the page's change handler
and adds the local file read, base64 encoding and the DOM update. Runtime
startup, wasm compilation and file-selection setup sit outside both timers. The
harness compares the report bytes of the five trials, of the warmup and of both
bindings, and against the CLI after stripping exactly the newline the CLI appends.

Peak memory is the whole Node process's `maxRSS` over the run (startup, warmup
and trials included) — a resident-set peak, not a heap measurement.

## Matrix (Node runtime)

| case | input bytes | JS analysis median / max | wasm-gc analysis median / max | wasm-gc end-to-end median / max | JS peak RSS | wasm-gc peak RSS | report | reports agree |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| 16 MiB | 16 777 216 | 10 737 / 11 729 ms | **4 260 / 4 418 ms** | 4 412 / 4 561 ms | 1 762 468 KiB | 616 408 KiB | 953 B | JS = wasm-gc = CLI |
| 32 MiB | 33 554 432 | 28 668 / 29 419 ms | **8 400 / 8 671 ms** | 8 703 / 8 978 ms | 2 328 612 KiB | 844 528 KiB | 953 B | JS = wasm-gc = CLI |
| 64 MiB | 67 108 864 | n/a — above the page limit | **16 446 / 16 613 ms** | 17 022 / 17 211 ms | — | 1 708 000 KiB | 958 B | wasm-gc = CLI |
| 64 MiB + WAL | 67 108 864 | n/a — above the page limit | **9 142 / 9 189 ms** | 9 747 / 9 810 ms | — | 1 108 900 KiB | 966 B | wasm-gc = CLI |

Both bundles come from this tree: `web/dist/mooncarve.js` SHA-256
`91dc997b7cc836371fedb3828ff546732edc498fb304f80e46fddd046babdb88`,
`web/dist/mooncarve.wasm` SHA-256
`976383c5f2f659028127aef3568984cb619ceb6478e8dd499ea60dfc8e63ebdc` (156 554 bytes).

Only the 64 MiB cases exceed 30 s for the JS backend: they were never timed,
because the page refuses them before reading (see below). The JS 32 MiB case at
29.4 s is already at the edge of the 30 s analysis budget, which is the measured
reason the page does not offer 64 MiB with that backend.

## Capacity matrix (page limit 32 MiB)

| case | declared sizes | Node read calls | result |
|---|---|---:|---|
| limit − 1 | 33 554 431 | 1 | analysed |
| limit | 33 554 432 | 1 | analysed (inclusive) |
| limit + 1 | 33 554 433 | 0 | `Capacity` message, report panel hidden, download disabled |
| one file under, sidecars over | 33 554 431 + 1 + 1 | 0 | `Capacity` message, nothing read |

The probe runs the page's own change handler with synthetic `File` objects and
counts `FileReader.readAsArrayBuffer` calls; invoking the download handler after
either refusal produced zero download attempts. The refusal text names the total,
the limit and the CLI command (`mooncarve report <database>`), and clears any
report and download from the previous selection.

## wasm-gc entry

`web/build.sh wasm` builds `web/dist/mooncarve.wasm` from `web/wasm/`, whose
`moon.pkg` sets `supported_targets = "wasm-gc"` and links with
`use-js-builtin-string` + `imported-string-constants = "_"`. The module exports
the same contract as the JS bundle: `analyze(base, name, wal, journal, html)`,
base64 strings for the three file arguments (empty means absent), a string back.

```js
const { instance } = await WebAssembly.instantiate(wasmBytes, {}, {
  builtins: ["js-string"],
  importedStringConstants: "_",
});
const report = instance.exports.analyze(base64OfDatabase, "input.db", "", "", false);
```

The harness instantiates exactly that way and drives the page's handler with the
exported function in place of the module import.

## Decision

- **The page's limit is 32 MiB**, not 64: the shipped bundle is the JavaScript
  backend, which needs 29.4 s for 32 MiB and did not finish 64 MiB in five
  minutes (measured 2026-12-07, before the limit was lowered). A page that
  promises 64 MiB and then hangs is worse than one that refuses early with a CLI
  path.
- **The wasm-gc build meets the 64 MiB / 30 s budget** (16.6 s median, 17.2 s
  max, 1.7 GiB peak) and produces the same bytes as the CLI. Loading it in the
  page — the loader above, with the limit raised to 64 MiB when that build is the
  one in use — is the documented next step; the harness already times it at that
  limit through the same handler.

## Unmet criteria

- **Chromium execution.** Chromium starts in this environment only far enough to
  fail: with Crashpad enabled it dies with
  `crashpad/util/linux/socket.cc:45 … setsockopt: Operation not permitted (1)`;
  with Crashpad disabled it exits 134 from `sandbox_host_linux.cc:41`. Requests to
  run it outside the sandbox were rejected. All Chromium columns are therefore
  `n/a`, and the numbers above are Node. The page's DOM path for the JS build was
  verified in S4 (`.internal/webtest`: DOM and byte parity against the CLI), so
  what is untested here is the browser's timer and memory behaviour, not the
  report bytes.
- **JS at 64 MiB** has no number by design; see "Decision".

Raw evidence: `.internal/s5-evidence/browser/node/{commands.log,summary.json,*.json}`
— one report per case and backend.
