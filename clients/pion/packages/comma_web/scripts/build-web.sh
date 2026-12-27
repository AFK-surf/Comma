#!/usr/bin/env bash
# Builds comma_web for the browser (wasm32 + WebGL2) into a static directory and prints its sizes.
#
#   PIONC=<pionc2> [PION_QBE=… PION_RT_LIB=…] [INVAR_DIR=<invar checkout at the pin>] \
#     clients/pion/packages/comma_web/scripts/build-web.sh <out_dir> [--channel staging|prod|dev] [--serve <port>] [--no-compress-report]
#
# Invar's own web build (`scripts/invar web build`, release: pionc --release --target wasm32 with optional wasm-opt -Oz, every
# Wasm import checked against the JS runtime, the JS glue minified with an explicit esbuild) makes comma_web.wasm and
# copies Invar's host (host.js, host_webgpu.js, pion_host_bridge.mjs, pion_wasm_rt_web.min.mjs) and its licences. Then this script puts
# in Comma's pages (web/index.html, web/task-panel.html), JS bridges, faces (Inter, Geist Mono: WOFF2, OFL), brand
# favicon, pdfjs-dist, and web-mesh wasm32, and prints each file's size raw, gzip -9 and brotli -q 11.
# --no-compress-report prints only the raw sizes (gzip and brotli as -): the files written are the same.
#
# INVAR_DIR: an AFK-surf/invar checkout at the pin in clients/pion/pion.toml; without it the pin is fetched into
# ${XDG_CACHE_HOME:-~/.cache}/comma-pion/invar-<rev>.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pkg="$(cd "$here/.." && pwd)"
clients="$(cd "$pkg/../../.." && pwd)"
repo="$(cd "$clients/.." && pwd)"

out=""
channel=""
serve_port=""
compress_report=1
while [ "$#" -gt 0 ]; do
  case "$1" in
    --channel)
      [ "$#" -ge 2 ] || { echo "usage: build-web.sh <out_dir> [--channel staging|prod|dev] [--serve <port>] [--no-compress-report]" >&2; exit 1; }
      channel="$2"
      shift 2
      ;;
    --channel=*)
      channel="${1#--channel=}"
      shift
      ;;
    --serve)
      [ "$#" -ge 2 ] || { echo "usage: build-web.sh <out_dir> [--channel staging|prod|dev] [--serve <port>] [--no-compress-report]" >&2; exit 1; }
      serve_port="$2"
      shift 2
      ;;
    --serve=*)
      serve_port="${1#--serve=}"
      shift
      ;;
    --no-compress-report)
      compress_report=0
      shift
      ;;
    -*)
      echo "build-web.sh: unknown option: $1" >&2
      exit 1
      ;;
    *)
      if [ -z "$out" ]; then
        out="$1"
        shift
      else
        echo "build-web.sh: unexpected positional argument: $1" >&2
        exit 1
      fi
      ;;
  esac
done

if [ -z "$out" ]; then
  echo "usage: build-web.sh <out_dir> [--channel staging|prod|dev] [--serve <port>] [--no-compress-report]" >&2
  exit 1
fi
if [ -n "$channel" ]; then
  case "$channel" in
    staging|prod|dev) ;;
    *)
      echo "build-web.sh: invalid --channel '$channel' (expected staging, prod, or dev)" >&2
      exit 1
      ;;
  esac
fi

mkdir -p "$out"
out="$(cd "$out" && pwd)"

rev="$(sed -n 's/.*AFK-surf\/invar.git", rev = "\([0-9a-f]*\)".*/\1/p' "$pkg/../../pion.toml" | sort -u)"
if [ "$(printf '%s\n' "$rev" | wc -l)" -ne 1 ] || [ -z "$rev" ]; then
  echo "clients/pion/pion.toml must pin one Invar rev" >&2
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
  echo "INVAR_DIR is at $have, clients/pion pins $rev" >&2
  exit 1
fi

# Only use optimizers the caller selects. Invar and pionc otherwise search PATH
# and the user's MoonBit installation, even for a release build.
if [ -z "${PION_WASM_OPT:-}" ]; then export PION_NO_WASM_OPT=1; fi
if [ -z "${INVAR_ESBUILD:-}" ]; then export INVAR_WEB_JS_MINIFY=0; fi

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

# Verify the lazy-loaded WebGPU companion was emitted beside host.js (prevents silent 404 fallback when WebGPU is enabled).
if [ ! -s "$out/host_webgpu.js" ]; then
  echo "build-web.sh: missing or empty $out/host_webgpu.js (expected from invar web build)" >&2
  exit 1
fi

# Remove Invar's default _headers / _redirects (Invar's _headers sets connect-src 'self', which blocks Salix & GIS).
rm -f "$out/_headers" "$out/_redirects" "$out/inter.woff2"

# Comma's pages, JS bridges, and faces in place of Invar's (its inter.woff2 is a Latin subset; Comma's are full variable faces).
cp "$pkg/web/index.html" "$out/index.html"
cp "$pkg/web/store-bridge.mjs" "$out/store-bridge.mjs"
cp "$pkg/web/web-views.mjs" "$out/web-views.mjs"
cp "$pkg/web/collab-guest-net.mjs" "$out/collab-guest-net.mjs"
cp "$pkg/web/task-panel.html" "$out/task-panel.html"
cp "$pkg/web/telegram-panel.mjs" "$out/telegram-panel.mjs"
cp "$pkg/web/mesh-bridge.mjs" "$out/mesh-bridge.mjs"
cp "$pkg/web/wb-ws-bridge.mjs" "$out/wb-ws-bridge.mjs"
mkdir -p "$out/fonts"
cp "$clients/packages/ui/src/fonts/InterVariable.woff2" "$clients/packages/ui/src/fonts/GeistMono-Variable.woff2" "$out/fonts/"
cp "$clients/packages/ui/src/fonts/LICENSE.txt" "$out/fonts/LICENSE.txt"
# (KaTeX's faces are in the wasm itself, comma_ui/src/equation.pion)
cp "$clients/pion/packages/comma_ui/assets/KaTeX-LICENSE.txt" "$out/fonts/KaTeX-LICENSE.txt"

# Brand favicon (staging/prod/dev).
icon_copied=0
brand_icon="$clients/assets/brand/comma/${channel:-dev}.png"
if [ -f "$brand_icon" ]; then
  mkdir -p "$out/brand/comma"
  cp "$brand_icon" "$out/brand/comma/icon.png"
  icon_copied=1
fi

# The commit built (`COMMA_BUILD_SHA`, else Actions' `GITHUB_SHA`, else the checkout's HEAD) and the version said for
# it (`COMMA_APP_VERSION`, none by default: the browser build has no version of its own), told the page as analytics'
# `build_sha` and `app_version` (analytics.pion `web_build_of`).
build_sha="${COMMA_BUILD_SHA:-${GITHUB_SHA:-$(git -C "$repo" rev-parse HEAD 2> /dev/null || true)}}"

# Inject build-time <meta> tags (channel into both index.html and task-panel.html; PostHog and the build into
# index.html) and favicon link using proper HTML escaping.
COMMA_BUILD_SHA="$build_sha" python3 - "$out/index.html" "$out/task-panel.html" "$channel" "$icon_copied" <<'EOF'
import html, os, sys

index_path, task_panel_path, channel, icon_copied = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
posthog_host = os.environ.get("COMMA_POSTHOG_HOST", "").strip()
posthog_key = os.environ.get("COMMA_POSTHOG_KEY", "").strip()
build_sha = os.environ.get("COMMA_BUILD_SHA", "").strip()
app_version = os.environ.get("COMMA_APP_VERSION", "").strip()

def inject(path, is_index):
    with open(path, "r", encoding="utf-8") as f:
        doc = f.read()
    metas = []
    if channel:
        metas.append(f'<meta name="comma-channel" content="{html.escape(channel, quote=True)}">')
    if is_index:
        if posthog_host:
            metas.append(f'<meta name="comma-posthog-host" content="{html.escape(posthog_host, quote=True)}">')
        if posthog_key:
            metas.append(f'<meta name="comma-posthog-key" content="{html.escape(posthog_key, quote=True)}">')
        if build_sha:
            metas.append(f'<meta name="comma-build-sha" content="{html.escape(build_sha, quote=True)}">')
        if app_version:
            metas.append(f'<meta name="comma-app-version" content="{html.escape(app_version, quote=True)}">')
    if metas:
        marker = '<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">'
        assert marker in doc, f"viewport meta marker missing in {path}"
        doc = doc.replace(marker, marker + "\n" + "\n".join(metas), 1)
    if channel == "staging":
        doc = doc.replace("<title>Comma</title>", "<title>Comma Staging</title>", 1)
    if icon_copied:
        doc = doc.replace('<link rel="icon" href="data:,">', '<link rel="icon" type="image/png" href="/brand/comma/icon.png">', 1)
    with open(path, "w", encoding="utf-8") as f:
        f.write(doc)

inject(index_path, True)
inject(task_panel_path, False)
EOF

# Lazy-loaded browser Station Mesh (iroh WASM): copied to $out/mesh/ when available.
# Fails the build when REQUIRE_MESH=1 or in CI (unless REQUIRE_MESH=0); local builds warn and degrade gracefully.
mesh_present=0
mesh_dir=""
native_script="$repo/systems/station/scripts/native.ts"
if [ -f "$native_script" ] && command -v node > /dev/null; then
  mesh_mode="path"
  if [ -n "${CI:-}" ]; then mesh_mode="fetch"; fi
  if mesh_dir="$(node "$native_script" "$mesh_mode" web-mesh wasm32 | tail -n 1)" && [ -f "$mesh_dir/comma_mesh_wasm.js" ] && [ -f "$mesh_dir/comma_mesh_wasm_bg.wasm" ]; then
    mkdir -p "$out/mesh"
    cp "$mesh_dir/comma_mesh_wasm.js" "$out/mesh/comma_mesh_wasm.js"
    cp "$mesh_dir/comma_mesh_wasm_bg.wasm" "$out/mesh/comma_mesh_wasm_bg.wasm"
    mesh_present=1
  fi
fi
if [ "$mesh_present" -eq 0 ]; then
  if [ "${REQUIRE_MESH:-}" = "1" ] || { [ -n "${CI:-}" ] && [ "${REQUIRE_MESH:-}" != "0" ]; }; then
    echo "build-web.sh: web-mesh:wasm32 artifact missing (CI or REQUIRE_MESH=1)" >&2
    exit 1
  fi
  echo "build-web.sh: warning: web-mesh:wasm32 artifact unavailable; browser station mesh will return unavailable" >&2
fi

# Copy pdfjs-dist (lazy-loaded on first PDF open; zero startup cost).
pdfjs_pkg=""
for cand in \
  "$clients/packages/app/node_modules/pdfjs-dist" \
  "$clients/node_modules/pdfjs-dist" \
  "$clients/../node_modules/pdfjs-dist"; do
  if [ -f "$cand/build/pdf.min.mjs" ] && [ -f "$cand/build/pdf.worker.min.mjs" ]; then
    pdfjs_pkg="$cand"
    break
  fi
done
if [ -z "$pdfjs_pkg" ] && command -v node > /dev/null; then
  pdfjs_cand="$(node -e "try{const p=require('path');console.log(p.dirname(require.resolve('pdfjs-dist/package.json',{paths:['$clients/packages/app','$clients','$repo']})));}catch{}" 2>/dev/null || true)"
  if [ -n "$pdfjs_cand" ] && [ -f "$pdfjs_cand/build/pdf.min.mjs" ] && [ -f "$pdfjs_cand/build/pdf.worker.min.mjs" ]; then
    pdfjs_pkg="$pdfjs_cand"
  fi
fi
if [ -n "$pdfjs_pkg" ]; then
  mkdir -p "$out/pdfjs"
  cp "$pdfjs_pkg/build/pdf.min.mjs" "$pdfjs_pkg/build/pdf.worker.min.mjs" "$out/pdfjs/"
  if [ -f "$pdfjs_pkg/LICENSE" ]; then
    cp "$pdfjs_pkg/LICENSE" "$out/pdfjs/LICENSE"
  fi
elif [ "${REQUIRE_PDFJS:-}" = "1" ] || { [ -n "${CI:-}" ] && [ "${REQUIRE_PDFJS:-}" != "0" ]; }; then
  echo "error: pdfjs-dist not found (CI or REQUIRE_PDFJS=1); run pnpm --dir clients install" >&2
  exit 1
else
  echo "warning: pdfjs-dist not found under clients/node_modules; run pnpm --dir clients install to bundle pdfjs/" >&2
fi

# Sizes: what a browser downloads at start (the page, the host's JS, the wasm, the two faces).
gz() { if [ "$compress_report" -eq 1 ]; then gzip -9 -c "$1" | wc -c | tr -d ' '; else echo "-"; fi; }
br() { if [ "$compress_report" -eq 1 ] && command -v brotli > /dev/null; then brotli -q 11 -c "$1" | wc -c | tr -d ' '; else echo "-"; fi; }
total_raw=0 total_gz=0 total_br=0
printf '%-32s %10s %10s %10s\n' file raw gzip brotli
for f in comma_web.wasm host.js pion_host_bridge.mjs pion_wasm_rt_web.min.mjs store-bridge.mjs web-views.mjs index.html collab-guest-net.mjs task-panel.html telegram-panel.mjs fonts/InterVariable.woff2 fonts/GeistMono-Variable.woff2; do
  raw="$(wc -c < "$out/$f" | tr -d ' ')"
  g="$(gz "$out/$f")"
  b="$(br "$out/$f")"
  printf '%-32s %10s %10s %10s\n' "$f" "$raw" "$g" "$b"
  total_raw=$((total_raw + raw))
  if [ "$g" != "-" ]; then total_gz=$((total_gz + g)); fi
  if [ "$b" != "-" ]; then total_br=$((total_br + b)); fi
done
printf '%-32s %10s %10s %10s\n' total "$total_raw" "$( [ "$compress_report" -eq 1 ] && echo "$total_gz" || echo - )" "$( [ "$total_br" -gt 0 ] && echo "$total_br" || echo - )"

# Lazy-loaded WebGPU companion, Station Mesh, and PDF.js assets (zero initial-load cost under default WebGL2).
for f in host_webgpu.js mesh-bridge.mjs mesh/comma_mesh_wasm.js mesh/comma_mesh_wasm_bg.wasm pdfjs/pdf.min.mjs pdfjs/pdf.worker.min.mjs; do
  if [ -f "$out/$f" ]; then
    raw="$(wc -c < "$out/$f" | tr -d ' ')"
    g="$(gz "$out/$f")"
    b="$(br "$out/$f")"
    printf '%-32s %10s %10s %10s\n' "lazy:$f" "$raw" "$g" "$b"
  fi
done

if [ -n "$serve_port" ]; then
  echo "serving $out on http://127.0.0.1:$serve_port/"
  cd "$out" && exec python3 -m http.server "$serve_port" --bind 127.0.0.1
fi
