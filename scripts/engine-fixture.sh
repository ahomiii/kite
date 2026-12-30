#!/bin/bash
# Builds the local engine zips EngineInstallSelfTest installs from (docs/chromium-engine.md, "Testing the
# installer"), from an installed Ardia.app, which is only read (APFS clones, never changed):
#
#   <out>/ardia-fixture.zip    Ardia.app/Contents/{Frameworks/Chromium Framework.framework, Resources/Extensions/ublock},
#                              zipped like Ardia's own release zips (ditto -c -k --keepParent)
#   <out>/ardia-tampered.zip   the same with the framework re-signed ad hoc (must be refused)
#
# Usage: scripts/engine-fixture.sh <out dir> [Ardia.app]   (default /Applications/Ardia.app)
set -euo pipefail
OUT="${1:?usage: scripts/engine-fixture.sh <out dir> [Ardia.app]}"
SRC="${2:-/Applications/Ardia.app}"
FW="Contents/Frameworks/Chromium Framework.framework"
UB="Contents/Resources/Extensions/ublock"
[ -d "$SRC/$FW" ] || { echo "error: no $FW in $SRC" >&2; exit 1; }
mkdir -p "$OUT"
WORK="$(mktemp -d "$OUT/.fixture.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

stage() {   # $1: folder that gets Ardia.app with only the two parts
  mkdir -p "$1/Ardia.app/Contents/Frameworks" "$1/Ardia.app/Contents/Resources/Extensions"
  cp -c -R "$SRC/$FW" "$1/Ardia.app/$FW" 2>/dev/null || cp -R "$SRC/$FW" "$1/Ardia.app/$FW"
  if [ -d "$SRC/$UB" ]; then cp -c -R "$SRC/$UB" "$1/Ardia.app/$UB" 2>/dev/null || cp -R "$SRC/$UB" "$1/Ardia.app/$UB"; fi
}

stage "$WORK/good"
rm -f "$OUT/ardia-fixture.zip"
ditto -c -k --keepParent "$WORK/good/Ardia.app" "$OUT/ardia-fixture.zip"

stage "$WORK/bad"
codesign --force --sign - "$WORK/bad/Ardia.app/$FW" 2>/dev/null
rm -f "$OUT/ardia-tampered.zip"
ditto -c -k --keepParent "$WORK/bad/Ardia.app" "$OUT/ardia-tampered.zip"

ls -l "$OUT/ardia-fixture.zip" "$OUT/ardia-tampered.zip"
