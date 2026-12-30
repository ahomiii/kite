#!/bin/bash
# Packages build/Kite.app into build/Kite.dmg: a fixed 600×400 drag-to-Applications window with
# background art (@1x + @2x), custom volume icon, no toolbar/sidebar/status bar, LZMA-compressed.
#
# Usage: scripts/make-dmg.sh [--build]
#   --build   (re)build the release app first (via the shared build slots); also happens
#             automatically when build/Kite.app is missing.
# Environment:
#   KITE_DMG_FORMAT     hdiutil format, default ULMO (LZMA, macOS 10.15+; Kite needs 13): about a quarter
#                       smaller than ULFO (LZFSE) and about a second slower to open, once.
#   KITE_SIGN_IDENTITY  when set (not "-"), the DMG is code-signed with it too.
#   KITE_DMG_APP / KITE_DMG_OUT  another app bundle / DMG path (the Intel build:
#                       build/intel/Kite.app → build/intel/Kite.dmg)
#
# The Finder layout (.DS_Store) is written by dmgbuild (no Finder scripting, so no Automation
# prompt). dmgbuild lives in a throwaway venv under .build/, created on first use.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
APP="${KITE_DMG_APP:-$ROOT/build/Kite.app}"
OUT="${KITE_DMG_OUT:-$ROOT/build/Kite.dmg}"
FORMAT="${KITE_DMG_FORMAT:-ULMO}"
DMGBUILD_VERSION="2.0.0"

if [ "${1:-}" = "--build" ] || [ ! -d "$APP" ]; then
  "$ROOT/scripts/build-slot.sh" "$ROOT/scripts/build-app.sh" release
fi
[ -x "$APP/Contents/MacOS/Kite" ] || { echo "error: $APP is missing" >&2; exit 1; }

VENV="$ROOT/.build/dmg-venv"
if [ ! -f "$VENV/.dmgbuild-$DMGBUILD_VERSION" ]; then
  echo "Setting up dmgbuild $DMGBUILD_VERSION in ${VENV}…"
  rm -rf "$VENV"
  python3 -m venv "$VENV"
  "$VENV/bin/python" -m pip install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"
  touch "$VENV/.dmgbuild-$DMGBUILD_VERSION"
fi

rm -f "$OUT"
"$VENV/bin/dmgbuild" -s "$ROOT/scripts/dmg/settings.py" \
  -D app="$APP" \
  -D background="$ROOT/scripts/dmg/background.tiff" \
  -D volume_icon="$ROOT/Resources/AppIcon.icns" \
  -D format="$FORMAT" \
  "Kite" "$OUT" >/dev/null

if [ -n "${KITE_SIGN_IDENTITY:-}" ] && [ "$KITE_SIGN_IDENTITY" != "-" ]; then
  codesign --force --sign "$KITE_SIGN_IDENTITY" "$OUT"
fi
hdiutil verify -quiet "$OUT"
# The app as users get it (inside the image) must pass the strict signature check: anything the
# image adds to the bundle (e.g. a Finder-info flag) would fail it, and with it some update checks.
MNT="$(mktemp -d)"
hdiutil attach -quiet -nobrowse -readonly -noverify -mountpoint "$MNT" "$OUT"
if ! codesign --verify --deep --strict "$MNT/$(basename "$APP")"; then
  hdiutil detach -quiet "$MNT" || true; rmdir "$MNT" 2>/dev/null || true
  echo "error: the app inside $OUT fails codesign --verify --deep --strict" >&2; exit 1
fi
hdiutil detach -quiet "$MNT"; rmdir "$MNT" 2>/dev/null || true
echo "Built $OUT ($(du -h "$OUT" | cut -f1 | tr -d ' '), $FORMAT)"
