#!/bin/bash
# Launches build/Kite.app invisibly (off-screen, never focused) and screenshots
# its window. Usage: scripts/test-launch.sh [light|dark] [url] [out.png] [seconds]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-light}"; URL="${2:-}"; OUT="${3:-$ROOT/build/shot.png}"; WAIT="${4:-4}"
# (No pkill of earlier runs: this script only ever signals the pid it prints below.)
# Always on its own data folder: without -KiteDataDir this would open the user's real
# profile (session, history) or hand the URL over to their running Kite.
case " ${KITE_ARGS:-} " in *" -KiteDataDir "*) DATA=() ;; *) DATA=(-KiteDataDir "$(mktemp -d -t kite-test-launch)") ;; esac
ARGS=(-KiteBackground YES -KiteCapturable YES "${DATA[@]}" -KiteAppearance "$MODE" ${KITE_ARGS:-})
"$ROOT/build/Kite.app/Contents/MacOS/Kite" "${ARGS[@]}" ${URL:+"$URL"} >/dev/null 2>&1 &
PID=$!
sleep "$WAIT"
WID=$(swift -e 'import CoreGraphics; let pid = Int32(CommandLine.arguments[1])!; let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]; let w = list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }.max { (($0[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) < (($1[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) }; print(w?[kCGWindowNumber as String] as? Int ?? 0)' "$PID" 2>/dev/null || echo 0)
if [ "$WID" != 0 ]; then screencapture -x -o -l"$WID" "$OUT" && echo "screenshot: $OUT"; else echo "no window found"; fi
echo "pid: $PID (kill it when done: kill $PID)"
