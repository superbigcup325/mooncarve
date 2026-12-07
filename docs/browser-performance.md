# Browser capacity and wasm-gc performance

Two things are measured here: what the page refuses to read, and how long each
backend takes on a fixed matrix.

The page now loads the **wasm-gc** build first — `web/build.sh wasm` writes
`web/dist/mooncarve.wasm` and a `mooncarve-wasm.js` wrapper that carries it as
base64, so the page never `fetch`es anything and works from `file://` — and falls
back to the JavaScript bundle when that wrapper is absent. The input limit
follows the backend that actually loaded: **64 MiB** on wasm-gc, **32 MiB** on the
JavaScript fallback, checked before `FileReader`.

## Test machine

| Component | Version or configuration |
|---|---|
| CPU | 11th Gen Intel Core i5-1140G7, 4 cores / 8 threads @ 1.10 GHz |
| RAM | 16 000 048 kB (15.26 GiB) |
| OS | CachyOS, Linux 7.3.7-2-cachyos, x86-64 |
| Chromium | 158.0.8127.107 (Arch package), `--headless=new`, DevTools over a pipe |
| Node | v26.13.1 (host-only runs) |
| MoonBit | `moonc v1.0.0-rc1+3c0520448` (2026-11-26), `moon 0.1.20261126 (ccd306a)` |
| SQLite (fixture generator) | 3.54.1 |

## Reproduction

```bash
python3 -B tests/bench/browser.py --browser chromium --budget-mib 64 \
  --max-analysis-seconds 30 --repeats 5 --out .internal/s5-evidence/browser/chromium --check
python3 -B tests/bench/browser.py --browser node --budget-mib 64 \
  --max-analysis-seconds 30 --repeats 5 --out .internal/s5-evidence/browser/node --check
```

Chromium has to start outside a file sandbox: inside it, crashpad fails with
`setsockopt: Operation not permitted` and the browser dies before the first
DevTools call. The harness passes `--disable-crashpad --disable-dev-shm-usage`
and speaks the protocol over an anonymous pipe (`--remote-debugging-pipe`), so no
port is opened.

The harness builds both bundles with `web/build.sh` (`js` and `wasm`), generates
4096-byte-page databases of exactly 16, 32 and 64 MiB with `sqlite3`, and adds a
64 MiB DB+WAL case (34 066 432-byte main file + 33 042 432-byte WAL, 8 020 frames
over 401 committed transactions that rewrite the same 20 rows). Every case records
input and artifact SHA-256s, and gives the same bytes to both bindings and to the
native CLI.

One warmup and then five timed trials per case. Analysis time starts immediately
before the binding call and covers base64 decoding, `@core.analyze_sources` and
rendering the report string; end-to-end time starts at the page's change handler
and adds the local file read, base64 encoding and the DOM update. Runtime startup,
wasm compilation and file-selection setup sit outside both timers. The harness
compares the report bytes of the five trials, of the warmup, of both bindings and
of the CLI (after stripping exactly the newline the CLI appends).

Memory: in Chromium, the sum of `VmHWM` over the browser's renderer processes —
Chromium keeps a spare renderer beside the one that serves the page, and the sum
is what the analysis costs the browser. In Node, the process's `maxRSS` over the
run. Both include startup and warmup.

## Chromium (the shipped path)

| case | input bytes | JS analysis median / max | wasm-gc analysis median / max | wasm-gc end-to-end median / max | JS peak | wasm-gc peak | report | reports agree |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| 16 MiB | 16 777 216 | 9 333 / 9 843 ms | **4 231 / 4 332 ms** | 4 337 / 4 449 ms | 2 775 776 KiB | 1 016 408 KiB | 953 B | JS = wasm-gc = CLI |
| 32 MiB | 33 554 432 | 24 514 / 26 558 ms | **9 151 / 10 238 ms** | 9 403 / 10 542 ms | 1 867 336 KiB | 1 201 392 KiB | 953 B | JS = wasm-gc = CLI |
| 64 MiB | 67 108 864 | n/a — above the JS limit | **18 500 / 19 341 ms** | 19 089 / 19 827 ms | — | 1 545 836 KiB | 958 B | wasm-gc = CLI |
| 64 MiB + WAL | 67 108 864 | n/a — above the JS limit | **9 350 / 9 510 ms** | 9 816 / 10 031 ms | — | 1 001 744 KiB | 966 B | wasm-gc = CLI |

## Node (host-only, same page)

| case | JS analysis median / max | wasm-gc analysis median / max | wasm-gc end-to-end median / max | JS peak | wasm-gc peak | reports agree |
|---|---:|---:|---:|---:|---:|---|
| 16 MiB | 13 019 / 13 550 ms | 4 395 / 4 531 ms | 4 557 / 4 689 ms | 1 626 456 KiB | 616 228 KiB | JS = wasm-gc = CLI |
| 32 MiB | 29 279 / 30 521 ms | 8 597 / 9 020 ms | 8 913 / 9 389 ms | 2 324 116 KiB | 825 720 KiB | JS = wasm-gc = CLI |
| 64 MiB | n/a — above the JS limit | 18 144 / 18 878 ms | 18 846 / 19 584 ms | — | 1 709 200 KiB | wasm-gc = CLI |
| 64 MiB + WAL | n/a — above the JS limit | 9 783 / 10 422 ms | 10 463 / 11 110 ms | — | 1 164 940 KiB | wasm-gc = CLI |

Both bundles come from this tree: `web/dist/mooncarve.js` SHA-256
`91dc997b7cc836371fedb3828ff546732edc498fb304f80e46fddd046babdb88`,
`web/dist/mooncarve.wasm` SHA-256
`976383c5f2f659028127aef3568984cb619ceb6478e8dd499ea60dfc8e63ebdc` (156 554 bytes).

The 64 MiB budget (30 s, analysis) is met by wasm-gc in both runtimes: 19.3 s max
in Chromium, 18.9 s max in Node. The JavaScript backend is 2.1-2.7x slower and its
32 MiB case already touches the budget (26.6 s max in Chromium, 30.5 s max in
Node), which is why the fallback stops at 32 MiB.

## Capacity matrix

| case | declared sizes | read calls | result |
|---|---|---:|---|
| limit − 1 | 33 554 431 | 1 | analysed by the JS fallback |
| limit | 33 554 432 | 1 | analysed (inclusive) |
| limit + 1 | 33 554 433 | 0 | `Capacity` message, report panel hidden, download disabled |
| one file under, sidecars over | 33 554 431 + 1 + 1 | 0 | `Capacity` message, nothing read |

The probe runs the page's own change handler with synthetic `File` objects and
counts `FileReader.readAsArrayBuffer` calls; the JS fallback page is used because
its 32 MiB limit is the smaller of the two, so the same code path is exercised at
the tighter boundary. Invoking the download handler after either refusal produced
zero download attempts, and the message names the total, the active backend, the
limit and the CLI command.

## wasm-gc entry

`web/build.sh wasm` builds `web/dist/mooncarve.wasm` from `web/wasm/`, whose
`moon.pkg` sets `supported_targets = "wasm-gc"` and links with
`use-js-builtin-string` + `imported-string-constants = "_"`. The module exports
the same contract as the JS bundle: `analyze(base, name, wal, journal, html)`,
base64 strings for the three file arguments (empty means absent), a string back.
The page instantiates it with

```js
const { instance } = await WebAssembly.instantiate(bytes, {}, {
  builtins: ["js-string"],
  importedStringConstants: "_",
});
```

and sets `globalThis.mooncarve = { analyze: instance.exports.analyze }`; the
backend that loaded is published as `document.documentElement.dataset.backend` so
the harness can assert it instead of assuming.

## Decision

- **wasm-gc first, 64 MiB.** It meets the 64 MiB / 30 s budget in a real browser
  (19.3 s max, 1.5 GiB renderer peak) and produces byte-identical reports, so the
  page loads it whenever the wrapper exists.
- **The JavaScript fallback stays at 32 MiB.** It needs 26.6 s for 32 MiB in
  Chromium and 30.5 s in Node, and 64 MiB did not finish in five minutes; a page
  that promises 64 MiB and then hangs is worse than one that refuses early with a
  CLI path.

## Limits of this measurement

- One machine, one Chromium, one Node; the numbers describe that machine.
- Chromium's peak is the summed renderer `VmHWM`, which includes the spare
  renderer and the page's own DOM work, not just the analysis allocation.
- The 64 MiB + WAL case is faster than the plain 64 MiB case because the WAL is
  one commit of 20 rewritten pages: fewer live rows to walk, more residue.

Raw evidence: `.internal/s5-evidence/browser/{chromium,node}/{commands.log,
summary.json,*.json}` — one report per case and backend.
