#!/bin/bash
# Regenerates every logo/icon asset from scripts/logo/icon.swift (run after editing it):
#   docs/logo/kite-logo.svg, kite-logo-dark.svg, kite-mark.svg, refinements.png, appearances.png
#   Resources/Pages/kite-logo.svg
#   Resources/AppIcon.icon   (Icon Composer bundle: light / dark / tinted / clear; compiled at build time)
#   Resources/AppIcon.icns   (fallback for macOS before 26)
#   scripts/dmg/background.tiff (DMG window art, @1x + @2x)
# Needs Xcode 26+ (ictool) only for the appearances.png preview.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
swiftc -O -o "$TMP/icon" "$ROOT/scripts/logo/icon.swift"
I="$TMP/icon"

"$I" svg "$ROOT"
"$I" icon "$ROOT/Resources/AppIcon.icon"
"$I" iconset "$TMP/AppIcon.iconset"
iconutil -c icns -o "$ROOT/Resources/AppIcon.icns" "$TMP/AppIcon.iconset"
"$I" compare "$ROOT/docs/logo/refinements.png"

mkdir -p "$TMP/dmg" "$ROOT/scripts/dmg"
"$I" dmg "$TMP/dmg"
tiffutil -cathidpicheck "$TMP/dmg/background.png" "$TMP/dmg/background@2x.png" -out "$ROOT/scripts/dmg/background.tiff" 2>/dev/null

# System renderings of the .icon in every appearance (what macOS 26+ shows).
ICTOOL="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
if [ -x "$ICTOOL" ]; then
  for r in Default Dark TintedLight TintedDark ClearLight ClearDark; do
    "$ICTOOL" "$ROOT/Resources/AppIcon.icon" --export-image --output-file "$TMP/$r.png" \
      --platform macOS --rendition "$r" --width 256 --height 256 --scale 2 >/dev/null
  done
  "$I" sheet "$ROOT/docs/logo/appearances.png" "$TMP"/{Default,Dark,TintedLight,TintedDark,ClearLight,ClearDark}.png
else
  echo "note: Icon Composer's ictool not found; skipped docs/logo/appearances.png" >&2
fi
echo "Regenerated logo assets."
