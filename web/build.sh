#!/usr/bin/env bash
# Build the browser bundle next to the page with the pinned MoonBit toolchain.
set -euo pipefail
command -v moon >/dev/null || export PATH="$HOME/.moon/bin:$PATH"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
mode="${1:-js}"
case "$mode" in
  js)
    moon build --frozen --target js --release --deny-warn web
    artifact=_build/js/release/build/web/web.js
    bundle=web/dist/mooncarve.js
    ;;
  wasm)
    moon build --frozen --target wasm-gc --release --deny-warn web/wasm
    artifact=_build/wasm-gc/release/build/web/wasm/wasm.wasm
    bundle=web/dist/mooncarve.wasm
    ;;
  *)
    printf 'usage: %s [js|wasm]\n' "$0" >&2
    exit 2
    ;;
esac
mkdir -p web/dist
cp "$artifact" "$bundle"
printf '%s  %s bytes\n' "$bundle" "$(wc -c < "$bundle")"
if [[ "$mode" == js ]]; then
  # The page loads the wasm bundle first when both are present, so a js-only
  # rebuild would otherwise leave the old wasm pair in place and the browser
  # would keep running the previous core with nothing to say so.
  for stale in web/dist/mooncarve.wasm web/dist/mooncarve-wasm.js; do
    if [[ -e "$stale" ]]; then
      rm -- "$stale"
      printf 'removed stale %s (js build)\n' "$stale"
    fi
  done
fi
if [[ "$mode" == wasm ]]; then
  wrapper=web/dist/mooncarve-wasm.js
  encoded="$(base64 < "$bundle" | tr -d '\n')"
  printf 'globalThis.__mooncarveWasmBase64 = "%s";\n' "$encoded" > "$wrapper"
  printf '%s  %s bytes\n' "$wrapper" "$(wc -c < "$wrapper")"
fi
