#!/usr/bin/env node
// Run the browser bundle outside a browser and print the report it produces.
//
// The page hands the binding base64 strings from the File API; this does the
// same with the filesystem, so the two entries can be compared byte for byte
// without a headless browser in the loop.
//
//   node tests/demo/parity.cjs <bundle.js> <file.db>
//
// The binding does not consult the clock, so the report is the one the native
// CLI writes with --no-timestamp (bar the trailing newline the CLI appends).

const fs = require("fs");
const path = require("path");

const [bundlePath, database] = process.argv.slice(2);
if (!bundlePath || !database) {
  process.stderr.write("usage: parity.cjs <bundle.js> <file.db>\n");
  process.exit(2);
}

const source = fs.readFileSync(bundlePath, "utf8");
// The bundle announces itself on stdout when it loads. That is fine in a browser
// console and wrong here, where stdout is the report.
const write = process.stdout.write.bind(process.stdout);
process.stdout.write = () => true;
// The bundle registers itself on globalThis; run it in this process.
new Function(source)();
process.stdout.write = write;

function sidecar(suffix) {
  const candidate = database + suffix;
  return fs.existsSync(candidate) ? fs.readFileSync(candidate).toString("base64") : "";
}

const base = fs.readFileSync(database).toString("base64");
const name = path.basename(database);
const text = globalThis.mooncarve.analyze(base, name, sidecar("-wal"), sidecar("-journal"), false);
const manifest = fs.readFileSync(path.join(__dirname, "../../moon.mod"), "utf8");
const [, version] = manifest.match(/^version\s*=\s*"([^"]+)"/m);
if (globalThis.mooncarve.version !== version || JSON.parse(text).tool.version !== version) {
  throw new Error(`Browser binding and report must identify mooncarve ${version}`);
}
// The native CLI appends a newline; match it so `cmp` is the whole test.
process.stdout.write(text + "\n");
