#!/usr/bin/env bash
# Draw comma_ui's pictures offscreen (Invar film: Metal on macOS, EGL/GLES3 on Linux) into <dir>, light and dark:
#   PIONC=<pionc2> scripts/shots.sh [dir]
# Inter and Geist Mono come from packages/ui/src/fonts (WOFF2); FONT_DIR may hold them already as TTF
# (InterVariable.ttf, GeistMono-Variable.ttf), else python3 with fontTools converts them.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$here/shots}"
mkdir -p "$out"
fonts="${FONT_DIR:-$out/.fonts}"
mkdir -p "$fonts"
for n in InterVariable GeistMono-Variable; do
  if [ ! -f "$fonts/$n.ttf" ]; then
    python3 -c "from fontTools.ttLib import TTFont; f=TTFont('$here/../packages/ui/src/fonts/$n.woff2', recalcTimestamp=False); f.flavor=None; f.save('$fonts/$n.ttf')"
  fi
done
cd "$here"
COMMA_SHOTS="$out" COMMA_SHOTS_FONT="$fonts/InterVariable.ttf" COMMA_SHOTS_MONO="$fonts/GeistMono-Variable.ttf" \
  "${PIONC:?set PIONC to pionc2}" run packages/comma_ui_shots
