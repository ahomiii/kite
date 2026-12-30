#!/bin/bash
# Media parity between Kite and Safari on this Mac (docs/streaming.md).
#
#   scripts/media-probe.sh                   capability probe (Tests/MediaProbe/probe.html):
#                                            ~280 EME/FairPlay, codec, MSE, HDR, player and
#                                            identity checks, then a key-by-key diff
#   scripts/media-probe.sh --page streams    plays public test streams (network): Apple's 4K
#                                            Dolby Vision/Atmos HLS, hls.js/MSE, FairPlay
#                                            (EZDRM demo), YouTube's quality list
#   --no-safari    Kite only           --query 'only=fairplay-ezdrm&seconds=20'   page options
#
# Results: $OUT/safari.json and $OUT/kite.json (OUT: a temp dir unless set; printed).
# Safari: opens one new window on the page and closes it again, never touching other
# windows. Kite: build/Kite.app (KITE_APP to override) with a fresh -KiteDataDir in
# background mode, stopped by PID.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${KITE_APP:-$ROOT/build/Kite.app}"
OUT="${OUT:-$(mktemp -d)}"
SAFARI=1; PAGE=probe; QUERY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-safari) SAFARI=0 ;;
    --page) PAGE="$2"; shift ;;
    --query) QUERY="&$2"; shift ;;
  esac
  shift
done
LIMIT=60; [ "$PAGE" != probe ] && LIMIT=900   # streams: 7 tests, each capped at seconds + 40
PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 "$ROOT/scripts/media-probe/server.py" "$PORT" "$OUT" &
SERVER=$!
KITE=""; DATA=""
cleanup() {
  [ -n "$KITE" ] && kill "$KITE" 2>/dev/null
  [ -n "$DATA" ] && rm -rf "$DATA"
  kill "$SERVER" 2>/dev/null
}
trap cleanup EXIT
sleep 0.5
BASE="http://127.0.0.1:$PORT/$PAGE.html"

wait_for() {  # file, seconds
  for _ in $(seq 1 $(($2 * 2))); do [ -s "$1" ] && return 0; sleep 0.5; done
  return 1
}

if [ "$SAFARI" = 1 ]; then
  URL="$BASE?who=safari&report=http://127.0.0.1:$PORT/report%3Fwho%3Dsafari$QUERY"
  osascript -e "tell application \"Safari\" to make new document with properties {URL:\"$URL\"}" >/dev/null
  wait_for "$OUT/safari.json" $LIMIT || echo "Safari: no report"
  # Close only the window we opened.
  osascript -e "tell application \"Safari\" to close (every window whose URL of current tab starts with \"http://127.0.0.1:$PORT/\")" >/dev/null 2>&1
fi

URL="$BASE?who=kite&report=http://127.0.0.1:$PORT/report%3Fwho%3Dkite$QUERY"
DATA="$(mktemp -d)"
"$APP/Contents/MacOS/Kite" -KiteBackground YES -KiteDataDir "$DATA" -restoreSession NO -agentAPIEnabled NO "$URL" >/dev/null 2>&1 &
KITE=$!
wait_for "$OUT/kite.json" $LIMIT || echo "Kite: no report"
kill "$KITE" 2>/dev/null; wait "$KITE" 2>/dev/null; KITE=""

echo "Reports in $OUT"
if [ -s "$OUT/safari.json" ] && [ -s "$OUT/kite.json" ]; then
  python3 "$ROOT/scripts/media-probe/diff.py" "$OUT/safari.json" "$OUT/kite.json"
elif [ -s "$OUT/kite.json" ]; then
  cat "$OUT/kite.json"
fi
