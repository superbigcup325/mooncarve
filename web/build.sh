#!/usr/bin/env bash
# Build the browser bundle next to the page. Not a package manager: the only
# tool it needs is the pinned MoonBit toolchain.
set -euo pipefail
export PATH="$HOME/.moon/bin:$PATH"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
moon build --target js --release web
mkdir -p web/dist
cp _build/js/release/build/web/web.js web/dist/mooncarve.js
printf 'web/dist/mooncarve.js  %s bytes\n' "$(wc -c < web/dist/mooncarve.js)"
