#!/usr/bin/env bash
# Builds comma_web for the browser (wasm32 + WebGL2) into a static directory and prints its sizes.
#
#   PIONC=<pionc2> [PION_QBE=… PION_RT_LIB=…] [INVAR_DIR=<invar checkout at the pin>] \
#     clients/pion/packages/comma_web/scripts/build-web.sh <out_dir> [--serve <port>]
#
# Invar's own web build (`scripts/invar web build`, release: pionc --release --target wasm32 with wasm-opt -Oz, every
# Wasm import checked against the JS runtime, the JS glue minified when esbuild is on PATH) makes comma_web.wasm and
# copies Invar's host (host.js, pion_host_bridge.mjs, pion_wasm_rt_web.min.mjs) and its licences. Then this script puts
# in Comma's page (web/index.html) and faces (Inter, Geist Mono: clients/packages/ui/src/fonts, WOFF2, OFL) and prints
# each file's size raw, gzip -9 and brotli -q 11 (brotli when the `brotli` command is there).
#
# INVAR_DIR: an AFK-surf/invar checkout at the pin in clients/pion/pion.toml; without it the pin is fetched into
# ${XDG_CACHE_HOME:-~/.cache}/comma-pion/invar-<rev>.
#
# The page: index.html?page=login|home|chat|tasks|inbox|drive|plugins|apps|people|settings&dark=0|1 (the demo), or
# index.html?api=<origin> (the API itself; it must allow the page's origin) (src/app.pion).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pkg="$(cd "$here/.." && pwd)"
clients="$(cd "$pkg/../../.." && pwd)"
out="${1:?usage: build-web.sh <out_dir> [--serve <port>]}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

rev="$(sed -n 's/.*AFK-surf\/invar.git", rev = "\([0-9a-f]*\)".*/\1/p' "$pkg/pion.toml" | sort -u)"
if [ "$(printf '%s\n' "$rev" | wc -l)" -ne 1 ] || [ -z "$rev" ]; then
  echo "comma_web/pion.toml must pin one Invar rev" >&2
  exit 1
fi
invar="${INVAR_DIR:-}"
if [ -z "$invar" ]; then
  invar="${XDG_CACHE_HOME:-$HOME/.cache}/comma-pion/invar-$rev"
  if [ ! -f "$invar/scripts/invar" ]; then
    rm -rf "$invar.tmp"
    git init -q "$invar.tmp"
    git -C "$invar.tmp" fetch -q --depth 1 https://github.com/AFK-surf/invar.git "$rev"
    git -C "$invar.tmp" checkout -q FETCH_HEAD
    mv "$invar.tmp" "$invar"
  fi
fi
have="$(git -C "$invar" rev-parse HEAD 2>/dev/null || echo unknown)"
if [ "$have" != "$rev" ]; then
  echo "INVAR_DIR is at $have, comma_web pins $rev" >&2
  exit 1
fi

# The wasm, Invar's host and its licences.
python3 "$invar/scripts/invar" web build --pkg "$pkg" --out "$out" --release --title Comma --json > "$out/.invar-web-build.json" || {
  cat "$out/.invar-web-build.json" >&2
  exit 1
}
python3 - "$out/.invar-web-build.json" <<'EOF'
import json, sys
r = json.load(open(sys.argv[1]))
if not r.get("ok"):
    sys.exit("invar web build failed: " + str(r.get("error")))
print("invar web build: wasm-opt by %s (%s), JS minified: %s, %d Wasm imports, none missing; built in %d ms" % (
    r.get("wasm_opt_by"), r.get("wasm_opt_skipped", "ran"), r.get("js_minify_ran"), r.get("imports_total", 0), r.get("elapsed_ms", 0)))
EOF
rm -f "$out/.invar-web-build.json"

# Comma's page and faces in place of Invar's (its inter.woff2 is a Latin subset; Comma's are the full variable faces).
rm -f "$out/inter.woff2"
cp "$pkg/web/index.html" "$out/index.html"
mkdir -p "$out/fonts"
cp "$clients/packages/ui/src/fonts/InterVariable.woff2" "$clients/packages/ui/src/fonts/GeistMono-Variable.woff2" "$out/fonts/"
cp "$clients/packages/ui/src/fonts/LICENSE.txt" "$out/fonts/LICENSE.txt"

# Sizes: what a browser downloads at start (the page, the host's JS, the wasm, the two faces).
gz() { gzip -9 -c "$1" | wc -c | tr -d ' '; }
br() { if command -v brotli > /dev/null; then brotli -q 11 -c "$1" | wc -c | tr -d ' '; else echo "-"; fi; }
total_raw=0 total_gz=0 total_br=0
printf '%-32s %10s %10s %10s\n' file raw gzip brotli
for f in comma_web.wasm host.js pion_host_bridge.mjs pion_wasm_rt_web.min.mjs index.html fonts/InterVariable.woff2 fonts/GeistMono-Variable.woff2; do
  raw="$(wc -c < "$out/$f" | tr -d ' ')"
  g="$(gz "$out/$f")"
  b="$(br "$out/$f")"
  printf '%-32s %10s %10s %10s\n' "$f" "$raw" "$g" "$b"
  total_raw=$((total_raw + raw))
  total_gz=$((total_gz + g))
  if [ "$b" != "-" ]; then total_br=$((total_br + b)); fi
done
printf '%-32s %10s %10s %10s\n' total "$total_raw" "$total_gz" "$( [ "$total_br" -gt 0 ] && echo "$total_br" || echo - )"

if [ "${2:-}" = "--serve" ]; then
  port="${3:-8080}"
  echo "serving $out on http://127.0.0.1:$port/"
  cd "$out" && exec python3 -m http.server "$port" --bind 127.0.0.1
fi
