#!/usr/bin/env python3
"""Offline Linux benchmark of the JS and wasm-gc browser bindings."""

import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
MIB = 1 << 20
JS_LIMIT_BYTES = 32 * MIB
PAGE = 4096
WAL_FRAMES = 8020
INPUTS = ROOT / ".internal/s5-input/bench"
DIST = ROOT / "web/dist"
ENV = dict(os.environ, PATH=f"{Path.home() / '.moon/bin'}:{os.environ['PATH']}")
WASM_OPTIONS = {"builtins": ["js-string"], "importedStringConstants": "_"}
# Allow all five slow trials to finish even when they miss the analysis gate.
CASE_TIMEOUT = 900
COMMAND_ERRORS = (RuntimeError, OSError, subprocess.TimeoutExpired)

# Shared by Chromium and the explicit Node fallback. Use the page's change
# handler for file reading, conversion, analysis and report rendering.
PROBE = r"""
globalThis.bench = {
  async run(repeats) {
    const input = document.getElementById("file");
    const analyze = mooncarve.analyze;
    const trials = [];
    let first;
    let stable = true;
    let analysisMs;
    let calls = 0;
    mooncarve.analyze = (...args) => {
      const start = performance.now();
      const text = analyze(...args);
      analysisMs = performance.now() - start;
      ++calls;
      stable &&= first === undefined || first === text;
      first ??= text;
      return text;
    };
    try {
      for (let i = 0; i <= repeats; ++i) {
        const start = performance.now();
        await input.onchange();
        const endToEndMs = performance.now() - start;
        if (calls !== i + 1) throw Error(document.getElementById("status").textContent);
        trials.push({analysis_ms: analysisMs, end_to_end_ms: endToEndMs});
      }
    } finally {
      mooncarve.analyze = analyze;
    }
    this.report = first;
    return {warmup: trials.shift(), trials, stable, calls};
  },

  async capacity(limit, selectFiles) {
    const input = document.getElementById("file");
    const status = document.getElementById("status");
    const download = document.getElementById("download");
    const panel = document.getElementById("panel");
    const analyze = mooncarve.analyze;
    const read = FileReader.prototype.readAsArrayBuffer;
    const createURL = URL.createObjectURL;
    const cases = [
      ["limit-1", [limit - 1]],
      ["limit", [limit]],
      ["limit+1", [limit + 1]],
      ["sidecars", [limit - 1, 1, 1]],
    ];
    let reads = 0;
    let downloads = 0;
    FileReader.prototype.readAsArrayBuffer = function(file) {
      ++reads;
      return read.call(this, file);
    };
    mooncarve.analyze = () => '{"recovered":[],"pages":{"count":1}}';
    URL.createObjectURL = () => { ++downloads; throw new Error("download intercepted"); };
    const results = [];
    try {
      for (const [name, sizes] of cases) {
        // Prime a downloadable report before every new selection.
        selectFiles([1]);
        await input.onchange();
        if (download.disabled || panel.hidden) throw Error("could not prime the download");
        reads = downloads = 0;
        selectFiles(sizes);
        await input.onchange();
        if (sizes.reduce((total, size) => total + size, 0) > limit) {
          try { download.onclick(); } catch (error) {
            if (error.message !== "download intercepted") throw error;
          }
        }
        results.push({name, sizes, reads, status: status.textContent,
                      download_disabled: download.disabled, downloads, panel_hidden: panel.hidden});
      }
    } finally {
      FileReader.prototype.readAsArrayBuffer = read;
      URL.createObjectURL = createURL;
      mooncarve.analyze = analyze;
    }
    return results;
  }
};
"""

CAPACITY_FILES = r"""sizes => {
  const input = document.getElementById("file");
  const names = ["capacity.db", "capacity.db-wal", "capacity.db-journal"];
  const transfer = new DataTransfer();
  sizes.forEach((size, i) => transfer.items.add(new File(["x"], names[i])));
  input.files = transfer.files;
  sizes.forEach((size, i) => Object.defineProperty(input.files[i], "size", {value: size}));
}"""

NODE = r"""
import { readFile, stat } from "node:fs/promises";
import { readFileSync } from "node:fs";
import { runInThisContext } from "node:vm";
import { pathToFileURL } from "node:url";

const config = JSON.parse(readFileSync(0, "utf8"));
const nodes = new Map();
globalThis.document = {
  documentElement: {dataset: {}},
  getElementById(id) {
    if (!nodes.has(id)) nodes.set(id, {
      classList: {add() {}, remove() {}}, addEventListener() {}, replaceChildren() {},
    });
    return nodes.get(id);
  },
};
globalThis.FileReader = class {
  async readAsArrayBuffer(file) {
    try {
      if (file.path) {
        const bytes = await readFile(file.path);
        this.result = bytes.byteLength === bytes.buffer.byteLength ? bytes.buffer :
          bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      } else {
        this.result = await file.arrayBuffer();
      }
    } catch (error) {
      this.error = error;
      this.onerror();
      return;
    }
    this.onload();
  }
};
const page = await readFile(config.page, "utf8");
let inline = page.match(/<script type="module">([\s\S]*?)<\/script>/)[1];
// Node injects the selected artifact below, so skip the browser's loader.
const loader = "await loadBackend()";
if (!inline.includes(loader)) throw Error("page backend loader not found");
inline = inline.replace(loader, JSON.stringify(config.backend));
if (config.page_limit !== undefined) {
  inline = inline.replace(/^const MAX_INPUT_BYTES = .*;$/m, `const MAX_INPUT_BYTES = ${config.page_limit};`);
}
runInThisContext(inline, {filename: config.page});
runInThisContext(config.probe, {filename: "bench-probe.js"});
if (config.backend === "wasm-gc") {
  const { instance } = await WebAssembly.instantiate(
    await readFile(config.artifact), {}, config.wasmOptions
  );
  globalThis.mooncarve = {analyze: instance.exports.analyze};
} else {
  console.log = (...args) => console.error(...args);
  await import(pathToFileURL(config.artifact));
}
const input = document.getElementById("file");
let result;
if (config.limit !== undefined) {
  // The actual page checks only File.size. Keep the probe's read payload tiny.
  result = await bench.capacity(config.limit, sizes => {
    const names = ["capacity.db", "capacity.db-wal", "capacity.db-journal"];
    input.files = sizes.map((size, i) =>
      Object.defineProperty(new File(["x"], names[i]), "size", {value: size}));
  });
} else {
  input.files = await Promise.all(config.files.map(async path => ({
    path, name: path.split("/").at(-1), size: (await stat(path)).size,
  })));
  result = await bench.run(config.repeats);
  result.peak_rss_kib = process.resourceUsage().maxRSS;
  result.report = bench.report;
}
process.stdout.write(JSON.stringify(result));
"""


def file_sha(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def run_logged(args, log, *, cwd=ROOT, stdin=None, timeout=300):
    log.write("$ " + shlex.join(map(str, args)) + f" (cwd {cwd})\n")
    try:
        process = subprocess.run(
            args, cwd=cwd, env=ENV, input=stdin, capture_output=True, timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        log.write(f"{error}\n")
        raise
    log.write(f"exit {process.returncode}\n")
    log.write(process.stderr.decode(errors="replace"))
    if process.returncode:
        detail = process.stderr or process.stdout
        raise RuntimeError(f"{shlex.join(map(str, args))} exited {process.returncode}: "
                           f"{detail.decode(errors='replace').strip()}")
    return process.stdout


def make_database(path, pages):
    with closing(sqlite3.connect(path)) as db:
        db.executescript("""
            PRAGMA page_size = 4096;
            PRAGMA secure_delete = OFF;
            CREATE TABLE samples(id INTEGER PRIMARY KEY, data BLOB);
            CREATE TABLE residue(id INTEGER PRIMARY KEY, label TEXT);
        """)
        db.executemany("INSERT INTO residue VALUES (?, ?)",
                       ((i, f"résidu-{i:04d}-" * 8) for i in range(1, 151)))
        db.execute("DELETE FROM residue WHERE id IN (12, 32, 58, 82, 107, 132)")
        payload = b"A" * 3500
        rows = pages - pages // 100 - 16
        db.executemany("INSERT INTO samples VALUES (?, ?)",
                       ((i, payload) for i in range(1, rows + 1)))
        # One row per leaf. Interior splits can grow by more than one
        # page, so roll back a split that would cross the exact target.
        while db.execute("PRAGMA page_count").fetchone()[0] < pages:
            db.execute("SAVEPOINT fill")
            db.execute("INSERT INTO samples(data) VALUES (?)", (payload,))
            if db.execute("PRAGMA page_count").fetchone()[0] > pages:
                db.execute("ROLLBACK TO fill")
                db.execute("RELEASE fill")
                # A blob this small leaves a local payload and exactly one
                # overflow page without adding a new samples leaf.
                missing = pages - db.execute("PRAGMA page_count").fetchone()[0]
                db.execute("INSERT INTO residue(label) VALUES (zeroblob(?))",
                           (missing * (PAGE - 4) + 600,))
                break
            db.execute("RELEASE fill")
        actual = db.execute("PRAGMA page_count").fetchone()[0]
        if actual != pages:
            raise RuntimeError(f"{path.name}: expected {pages} pages, got {actual}")
        db.commit()
        if db.execute("PRAGMA integrity_check").fetchone() != ("ok",):
            raise RuntimeError(f"{path.name}: SQLite integrity check failed")


def fixtures(directory):
    wal_size = 32 + WAL_FRAMES * (PAGE + 24)
    cases = {}
    for label, size, wal_bytes in [
        ("16", 16 * MIB, 0), ("32", 32 * MIB, 0),
        ("64", 64 * MIB, 0), ("64+wal", 64 * MIB, wal_size),
    ]:
        path = directory / f"{label}.db"
        make_database(path, (size - wal_bytes) // PAGE)
        files = [path]
        if wal_bytes:
            # Preserve the uncheckpointed pair while SQLite still holds it
            # open. Each update touches 20 full leaf pages without a split.
            with closing(sqlite3.connect(path)) as db:
                db.executescript("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
                db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                for i in range(WAL_FRAMES // 20):
                    db.execute("UPDATE samples SET data=? WHERE id BETWEEN 1 AND 20",
                               (bytes([66 - i % 2]) * 3500,))
                    db.commit()
                snapshot = directory / "wal-pair"
                snapshot.mkdir()
                files = [snapshot / path.name, snapshot / (path.name + "-wal")]
                shutil.copyfile(path, files[0])
                shutil.copyfile(str(path) + "-wal", files[1])
        if files[0].stat().st_size != size - wal_bytes or (
            wal_bytes and files[1].stat().st_size != wal_bytes
        ):
            raise RuntimeError(f"{label}: unexpected DB/WAL byte sizes")
        cases[label] = files
    return cases


class ChromiumStartupError(RuntimeError):
    pass


class Chromium:
    """Chrome DevTools Protocol over its anonymous pipe, with no listener."""

    def __init__(self, browser, profile, log):
        self.browser, self.profile, self.log = browser, profile, log

    def __enter__(self):
        args = [
            self.browser, "--headless=new", "--no-sandbox", "--disable-gpu",
            "--disable-crashpad", "--disable-dev-shm-usage",
            "--allow-file-access-from-files", "--disable-background-networking",
            "--disable-component-update", "--disable-sync", "--no-first-run",
            "--no-default-browser-check", "--no-proxy-server",
            "--host-resolver-rules=MAP * ~NOTFOUND", "--renderer-process-limit=1",
            "--remote-debugging-pipe", f"--user-data-dir={self.profile}", "about:blank",
        ]
        request, write_fd = os.pipe()
        read_fd, response = os.pipe()
        self.errors = tempfile.TemporaryFile(dir=self.profile.parent)
        # Chromium expects fd 3 for requests and fd 4 for responses.
        command = ["bash", "-c", 'exec 3<&"$1" 4>&"$2"; shift 2; exec "$@"',
                   "chromium-pipe", str(request), str(response), *args]
        self.log.write("$ " + shlex.join(command) + "\n")
        try:
            self.process = subprocess.Popen(
                command, pass_fds=(request, response), stdout=subprocess.DEVNULL,
                stderr=self.errors, env=ENV,
            )
        finally:
            os.close(request)
            os.close(response)
        self.write_fd = os.fdopen(write_fd, "wb")
        self.read_fd = os.fdopen(read_fd, "rb", buffering=0)
        self.buffer = bytearray()
        self.message_id = 0
        try:
            targets = self.call("Target.getTargets", timeout=20)["targetInfos"]
            page = next(target for target in targets if target["type"] == "page")
            self.session = self.call("Target.attachToTarget", {
                "targetId": page["targetId"], "flatten": True,
            })["sessionId"]
            return self
        except Exception as error:
            self.__exit__(None, None, None)
            raise ChromiumStartupError(
                f"Chromium startup: {error}; exit {self.process.returncode}; {self.stderr.strip()}"
            ) from error

    def __exit__(self, *_):
        if self.process.poll() is None:
            try:
                self.call("Browser.close", timeout=5)
            except (OSError, RuntimeError):
                pass
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.write_fd.close()
        self.read_fd.close()
        self.errors.seek(0)
        self.stderr = self.errors.read().decode(errors="replace")
        self.errors.close()
        self.log.write(f"Chromium exit {self.process.returncode}\n{self.stderr}")

    def call(self, method, params=None, *, page=False, timeout=300):
        self.message_id += 1
        message = {"id": self.message_id, "method": method, "params": params or {}}
        if page:
            message["sessionId"] = self.session
        self.write_fd.write(json.dumps(message).encode() + b"\0")
        self.write_fd.flush()
        deadline = time.monotonic() + timeout
        while True:
            end = self.buffer.find(b"\0")
            if end == -1:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([self.read_fd], [], [], remaining)[0]:
                    raise RuntimeError(f"{method} timed out")
                chunk = self.read_fd.read(1 << 20)
                if not chunk:
                    raise RuntimeError(f"Chromium closed its pipe during {method}")
                self.buffer.extend(chunk)
                continue
            response = json.loads(self.buffer[:end])
            del self.buffer[:end + 1]
            if response.get("id") == self.message_id:
                if "error" in response:
                    raise RuntimeError(f"{method}: {response['error']}")
                return response["result"]

    def evaluate(self, expression, *, timeout=300):
        result = self.call("Runtime.evaluate", {
            "expression": expression, "awaitPromise": True, "returnByValue": True,
        }, page=True, timeout=timeout)
        if "exceptionDetails" in result:
            details = result["exceptionDetails"]
            raise RuntimeError(details.get("exception", {}).get("description", details["text"]))
        return result["result"].get("value")

    def load_page(self, page):
        self.call("Page.navigate", {"url": page.as_uri()}, page=True)
        for _ in range(100):
            backend = self.evaluate("document.documentElement?.dataset.backend")
            if backend:
                return backend
            time.sleep(0.05)
        raise RuntimeError("page did not select an analysis backend")

    def peak_rss_kib(self):
        # Chromium keeps a spare renderer next to the one that serves the page,
        # so the metric is the summed peak RSS of all renderers of this browser
        # rather than a single process. The spare is idle and empty; the sum is
        # what the page's analysis actually costs the browser.
        processes = self.call("SystemInfo.getProcessInfo")["processInfo"]
        renderers = [process["id"] for process in processes if process["type"] == "renderer"]
        if not renderers:
            raise RuntimeError("no Chromium renderer found")
        total = 0
        for pid in renderers:
            status = Path(f"/proc/{pid}/status").read_text()
            for line in status.splitlines():
                if line.startswith("VmHWM:"):
                    total += int(line.split()[1])
                    break
            else:
                raise RuntimeError(f"VmHWM is unavailable for renderer {pid}")
        return total

    def set_files(self, files):
        self.evaluate('globalThis.onBenchChange = document.getElementById("file").onchange; '
                      'document.getElementById("file").onchange = null')
        root = self.call("DOM.getDocument", page=True)["root"]["nodeId"]
        node = self.call("DOM.querySelector", {"nodeId": root, "selector": "#file"}, page=True)["nodeId"]
        self.call("DOM.setFileInputFiles", {"nodeId": node, "files": list(map(str, files))}, page=True)
        self.evaluate('document.getElementById("file").onchange = globalThis.onBenchChange')


def execute(browser, backend, artifact, log, *, limit=None, files=(), repeats=0, page_limit=None):
    if browser == "node":
        config = dict(page=str(ROOT / "web/index.html"), probe=PROBE, backend=backend,
                      artifact=str(artifact), wasmOptions=WASM_OPTIONS)
        if limit is not None:
            config["limit"] = limit
        else:
            config.update(files=list(map(str, files)), repeats=repeats)
            if page_limit is not None:
                config["page_limit"] = page_limit
        with tempfile.TemporaryDirectory(prefix="mooncarve-node-") as tmp:
            runner = Path(tmp) / "bench.mjs"
            runner.write_text(NODE, encoding="utf-8")
            return json.loads(run_logged(
                ["node", runner], log, stdin=json.dumps(config).encode(), timeout=CASE_TIMEOUT,
            ))
    with tempfile.TemporaryDirectory(prefix="mooncarve-chromium-") as tmp:
        staging = Path(tmp)
        page = ROOT / "web/index.html"
        if backend == "js":
            # Exercise the JS fallback in isolation by omitting the wasm wrapper.
            (staging / "dist").mkdir()
            shutil.copyfile(page, staging / page.name)
            shutil.copyfile(artifact, staging / "dist/mooncarve.js")
            page = staging / page.name
        with Chromium(browser, staging / "profile", log) as chrome:
            actual = chrome.load_page(page)
            log.write(f"Page selected backend {actual!r}, expected {backend!r}\n")
            if actual != backend:
                raise RuntimeError(f"page selected backend {actual!r}, expected {backend!r}")
            chrome.evaluate(PROBE)
            if limit is not None:
                return chrome.evaluate(f"bench.capacity({limit}, {CAPACITY_FILES})")
            chrome.set_files(files)
            result = chrome.evaluate(f"bench.run({repeats})", timeout=CASE_TIMEOUT)
            try:
                result["peak_rss_kib"] = chrome.peak_rss_kib()
            except COMMAND_ERRORS as error:
                result.update(peak_rss_kib=None, memory_error=str(error))
            result["report"] = chrome.evaluate("bench.report")
            return result


def get_machine(browser, log):
    def field(path, key):
        return next(line.split(":", 1)[1].strip() for line in Path(path).read_text().splitlines()
                    if line.startswith(key))

    return {
        "cpu": field("/proc/cpuinfo", "model name"),
        "ram": field("/proc/meminfo", "MemTotal:"),
        "os": Path("/etc/os-release").read_text().split('PRETTY_NAME=')[1].splitlines()[0].strip('"'),
        "kernel": " ".join(os.uname()[2:]),
        "sqlite": sqlite3.sqlite_version,
        "runtime": run_logged([browser, "--version"], log).decode().strip(),
        "moonbit": run_logged(["moon", "version", "--all"], log).decode().strip(),
    }


def capacity_ok(results, limit):
    if len(results) != 4:
        return False
    for case in results:
        reads = case["reads"]
        if sum(case["sizes"]) > limit:
            if (reads != 0 or "Capacity" not in case["status"] or "mooncarve report" not in case["status"]
                or not case["download_disabled"] or case["downloads"] or not case["panel_hidden"]):
                return False
        elif reads != 1 or case["download_disabled"] or case["panel_hidden"]:
            return False
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", default="chromium", help="Chromium executable, or node for a host-only run")
    parser.add_argument("--budget-mib", type=int, default=64)
    parser.add_argument("--max-analysis-seconds", type=float, default=30)
    parser.add_argument("--repeats", type=int, default=5)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if min(args.budget_mib, args.max_analysis_seconds, args.repeats) <= 0:
        parser.error("budget, analysis threshold and repeat count must be positive")
    if args.check and args.repeats != 5:
        parser.error("--check requires five timed trials")

    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    INPUTS.mkdir(parents=True, exist_ok=True)
    artifacts = {"js": DIST / "mooncarve.js", "wasm-gc": DIST / "mooncarve.wasm"}
    summary = {
        "runtime": args.browser, "budget_bytes": args.budget_mib * MIB,
        "repeats": args.repeats, "max_analysis_seconds": args.max_analysis_seconds,
        "js_limit_bytes": JS_LIMIT_BYTES,
        "capacity": [], "artifacts": {}, "cases": {}, "failures": [],
        "memory": ("Node process lifetime maxRSS (KiB)" if args.browser == "node"
                   else "Sum of VmHWM over this Chromium's renderer processes (KiB)"),
    }
    failures = summary["failures"]

    def fail(message):
        failures.append(message)
        print(f"FAIL {message}", flush=True)

    print(f"Runtime {args.browser}, one warmup + {args.repeats} timed trials", flush=True)
    with (out / "commands.log").open("w", buffering=1) as log, tempfile.TemporaryDirectory(
        dir=INPUTS, prefix="browser-"
    ) as directory:
        cases = fixtures(Path(directory))
        try:
            summary["machine"] = get_machine(args.browser, log)
        except COMMAND_ERRORS as error:
            fail(str(error))

        for backend, mode in (("js", "js"), ("wasm-gc", "wasm")):
            try:
                log.write(run_logged(["web/build.sh", mode], log).decode())
                summary["artifacts"][backend] = file_sha(artifacts[backend])
            except COMMAND_ERRORS as error:
                fail(f"{backend} build: {error}")

        cli = ROOT / "_build/native/release/build/cmd/mooncarve/mooncarve.exe"
        try:
            log.write(run_logged(
                ["moon", "build", "--frozen", "--target", "native", "--release", "cmd/mooncarve"], log
            ).decode())
            cli_available = True
        except COMMAND_ERRORS as error:
            fail(f"CLI build: {error}")
            cli_available = False

        runtime_available = "js" in summary["artifacts"]
        if runtime_available:
            try:
                # Exercise the capacity guard on the JS fallback.
                limit = JS_LIMIT_BYTES
                summary["capacity"] = execute(args.browser, "js", artifacts["js"], log, limit=limit)
                for case in summary["capacity"]:
                    print(f"Capacity {case['name']}: {case['reads']} reads", flush=True)
                if not capacity_ok(summary["capacity"], limit):
                    fail("capacity matrix")
            except COMMAND_ERRORS as error:
                fail(f"capacity matrix: {error}")
                # Browser setup failure applies to both bundles. A failed probe
                # after startup can still leave the timing path usable.
                runtime_available = not isinstance(error, ChromiumStartupError)

        for label, files in cases.items():
            results = dict(inputs=[
                dict(name=path.name, bytes=path.stat().st_size, sha256=file_sha(path)) for path in files
            ], js=None, **{"wasm-gc": None, "reports_equal": None})
            summary["cases"][label] = results
            reports = {}
            if cli_available:
                try:
                    reports["cli"] = run_logged(
                        [cli, "report", files[0].name, "--no-timestamp"],
                        log, cwd=files[0].parent,
                    ).removesuffix(b"\n")
                    (out / f"{label}.cli.json").write_bytes(reports["cli"])
                except COMMAND_ERRORS as error:
                    fail(f"{label} CLI: {error}")
            total_bytes = sum(path.stat().st_size for path in files)
            for backend, artifact in artifacts.items():
                if runtime_available and backend in summary["artifacts"]:
                    if backend == "js" and total_bytes > JS_LIMIT_BYTES:
                        # The page refuses this input before reading it, so a
                        # timed trial would measure a code path the browser
                        # never takes.
                        results["js_skipped"] = (
                            f"{total_bytes} bytes is above the JS backend limit of {JS_LIMIT_BYTES}"
                        )
                        print(f"{backend:7} {label:6} n/a (above the JS limit)", flush=True)
                        continue
                    try:
                        data = execute(
                            args.browser, backend, artifact, log, files=files,
                            repeats=args.repeats,
                            page_limit=(JS_LIMIT_BYTES if backend == "js" else summary["budget_bytes"]),
                        )
                        report = data.pop("report").encode()
                        parsed = json.loads(report)
                        if (parsed.get("input", {}).get("size") != results["inputs"][0]["bytes"]
                            or parsed.get("overlay", {}).get("wal_frames") != (WAL_FRAMES if len(files) > 1 else 0)):
                            raise RuntimeError(f"unexpected input or WAL frame count: {report[:250]!r}")
                        if not data["stable"] or len(data["trials"]) != args.repeats:
                            raise RuntimeError("missing timed trials or report changed between runs")
                        results[backend] = data
                        reports[backend] = report
                        (out / f"{label}.{backend}.json").write_bytes(report)
                        data.update(report_bytes=len(report), report_sha256=hashlib.sha256(report).hexdigest())
                        analysis = [trial["analysis_ms"] for trial in data["trials"]]
                        e2e = [trial["end_to_end_ms"] for trial in data["trials"]]
                        peak = data["peak_rss_kib"]
                        print(f"{backend:7} {label:6} analysis median/max "
                              f"{statistics.median(analysis):.1f}/{max(analysis):.1f} ms  end-to-end "
                              f"{statistics.median(e2e):.1f}/{max(e2e):.1f} ms  peak "
                              f"{peak if peak is not None else 'n/a'} KiB  report {len(report)} B", flush=True)
                        if peak is None:
                            fail(f"{backend} {label}: {data['memory_error']}")
                        if label.startswith("64") and max(analysis) > args.max_analysis_seconds * 1000:
                            fail(f"{backend} {label}: {max(analysis) / 1000:.3f}s exceeds "
                                 f"{args.max_analysis_seconds:g}s")
                    except (*COMMAND_ERRORS, ValueError) as error:
                        fail(f"{backend} {label}: {error}")
                if results[backend] is None:
                    print(f"{backend:7} {label:6} n/a", flush=True)
            expected = 3 if "js_skipped" not in results else 2
            if len(reports) == expected:
                results["reports_equal"] = len(set(reports.values())) == 1
                if results["reports_equal"]:
                    print(f"{label}: {'JS, ' if expected == 3 else ''}wasm-gc and CLI reports match byte for byte", flush=True)
                else:
                    fail(f"{label}: reports differ between the backends or the CLI")
            else:
                fail(f"{label}: report comparison incomplete")

    if any(case["wasm-gc"] is None for case in summary["cases"].values()):
        fail("wasm-gc was not verified on the complete matrix")
    if not summary["capacity"]:
        fail("capacity read counts unavailable")
    passed = not failures
    summary["check_passed"] = passed
    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(f"{'PASS' if passed else 'FAIL'} benchmark gates. Evidence: {out / 'summary.json'}", flush=True)
    return int(args.check and not passed)


if __name__ == "__main__":
    sys.exit(main())
