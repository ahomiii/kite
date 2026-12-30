#!/bin/bash
# Owner-operated test. This intentionally opens an isolated, muted browser window.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
layout=${1:-brave}
case "$layout" in brave|arc) ;; *) echo "Usage: $0 [brave|arc]" >&2; exit 2 ;; esac
scratch=$(mktemp -d)
bundle_id="local.kite.fullscreen-verify.$(uuidgen | tr '[:upper:]' '[:lower:]')"
pid=
server=
cleanup() {
  trap - EXIT INT TERM
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  if [[ -n "$server" ]] && kill -0 "$server" 2>/dev/null; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi
  defaults delete "$bundle_id" >/dev/null 2>&1 || true
  rm -rf "$scratch" "$HOME/Library/Caches/$bundle_id" "$HOME/Library/WebKit/$bundle_id" "$HOME/Library/Saved Application State/$bundle_id.savedState"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$scratch/src" "$scratch/user"
git -C "$root" archive HEAD | tar -x -C "$scratch/src"
cd "$scratch/src"
KITE_BUILD_FLAGS='-j 4' scripts/build-slot.sh scripts/build-app.sh debug
app="$scratch/src/build/Kite.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$app/Contents/Info.plist"
codesign --force --sign - --entitlements Resources/Kite.entitlements "$app"
python3 - "$scratch" "$PWD/Tests/Fullscreen" <<'PY' &
import functools, http.server, pathlib, sys
scratch, fixtures = sys.argv[1:]
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=fixtures)
with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    pathlib.Path(scratch, "port").write_text(str(server.server_port))
    server.serve_forever()
PY
server=$!
while [[ ! -s "$scratch/port" ]]; do kill -0 "$server"; sleep 0.05; done
base="http://127.0.0.1:$(cat "$scratch/port")/player.html"
echo "The test window is muted. Press F, Space, F. Try the Fullscreen button and Esc."
echo "Use $base?layout=youtube&play=1 for the normal player, layout=theater for theater, or layout=plain for native controls."
echo "Quit this test window's app with Command-Q to remove its temporary data."
CFFIXED_USER_HOME="$scratch/user" "$app/Contents/MacOS/Kite" -KiteDataDir "$scratch/profile" -KiteMuteVerificationPages YES \
  -KitePasswordStore memory -KiteOnboarding NO -restoreSession NO -agentAPIEnabled NO \
  -interface "$layout" "$base?layout=netflix&play=1" &
pid=$!
wait "$pid"
pid=
