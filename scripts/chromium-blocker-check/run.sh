#!/bin/bash
# Checks ChromiumBlocker (docs/chromium-engine.md, "Ad blocking") against the real engine and uBlock Origin, headless:
# no window on screen, no Dock icon, muted, its own temporary profile; nothing of the user's is read or written.
#
#   scripts/chromium-blocker-check/run.sh [ENGINE]
#
# ENGINE: an installed engine version (<Support>/Engine/versions/<v>, with "Chromium Framework.framework" and
# Extensions/ublock) or an Ardia.app (default /Applications/Ardia.app). Both are only read: the framework is cloned
# (APFS, no extra disk) into a temporary app bundle, as Chromium's sandbox wants it inside one.
# Needs the network (uBlock Origin downloads the lists it doesn't ship). ~1 minute.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SRC="${1:-/Applications/Ardia.app}"
if [ -d "$SRC/Contents/Frameworks/Chromium Framework.framework" ]; then
  FW="$SRC/Contents/Frameworks/Chromium Framework.framework"; UBO="$SRC/Contents/Resources/Extensions/ublock"
else
  FW="$SRC/Chromium Framework.framework"; UBO="$SRC/Extensions/ublock"
fi
[ -d "$FW" ] && [ -f "$UBO/manifest.json" ] || { echo "no engine at $SRC" >&2; exit 2; }

WORK="$(mktemp -d)"
HTTP=""
cleanup() {
  [ -n "$HTTP" ] && { kill "$HTTP" 2>/dev/null; wait "$HTTP" 2>/dev/null; } || true
  pkill -f "$WORK/Check.app" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "Building Kite (debug) for the configuration dump…"
(cd "$ROOT" && swift build -c debug --product Kite >/dev/null)
mkdir "$WORK/kite"
"$ROOT/.build/debug/Kite" -KiteBackground YES -KiteDataDir "$WORK/kite" -restoreSession NO -agentAPIEnabled NO \
  -KitePasswordStore memory -KiteMuteAll YES -KiteChromiumBlockerDump "$WORK/want.json" | grep "DUMP"

APP="$WORK/Check.app/Contents"
mkdir -p "$APP/MacOS" "$APP/Frameworks" "$WORK/www"
cp -cR "$FW" "$APP/Frameworks/"
cp -cR "$UBO" "$WORK/ublock"
cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.kite.blockercheck</string><key>CFBundleExecutable</key><string>Check</string><key>CFBundleName</key><string>Check</string><key>CFBundlePackageType</key><string>APPL</string><key>NSPrincipalClass</key><string>NSApplication</string><key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
clang -fobjc-arc -framework AppKit -o "$APP/MacOS/Check" "$HERE/host.m"
codesign -s - -f "$APP/MacOS/Check" 2>/dev/null

cp "$HERE/page.html" "$WORK/www/page.html"
echo '<!doctype html><title>dest</title>dest' > "$WORK/www/dest.html"
python3 -I -c "import base64,sys;open(sys.argv[1],'wb').write(base64.b64decode('R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw=='))" "$WORK/www/ok.png"
PORT="$(python3 -I -c "import socket;s=socket.socket();s.bind(('127.0.0.1',0));print(s.getsockname()[1])")"
ID="$(python3 -I -c "import json,hashlib,base64,sys;k=json.load(open(sys.argv[1]))['key'];print(''.join(chr(97+int(c,16)) for c in hashlib.sha256(base64.b64decode(k)).hexdigest()[:32]))" "$UBO/manifest.json")"
python3 -I "$HERE/prep.py" "$WORK/want.json" "$WORK/js" "$ID" "$PORT"
python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/www" >/dev/null 2>&1 &
HTTP=$!

echo "Running the engine (extension $ID)…"
mkdir "$WORK/data"
SPIKE_FRAMEWORK="$APP/Frameworks/Chromium Framework.framework" SPIKE_DATA="$WORK/data" SPIKE_EXT="$WORK/ublock" \
SPIKE_SCRIPTS="$WORK/js" SPIKE_PORT="$PORT" SPIKE_ID="$ID" timeout 240 "$APP/MacOS/Check" > "$WORK/run.log" 2>&1 || true
python3 -I "$HERE/check.py" "$WORK/run.log"
