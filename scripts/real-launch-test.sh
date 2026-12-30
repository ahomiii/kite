#!/bin/bash
# Real-launch test (debug build): Kite the way a user starts it, not the background
# test mode. Each run is a NORMAL launch (Dock icon, menu bar, windows on screen) started
# with `open -g -n` on a fresh data folder: never activated, never frontmost, no events
# outside Kite's own process (App/RealLaunchProbe.swift does the checking in-process).
# Per preset:
#   first   the real menu bar and every key of the preset's map, the welcome, the shortcuts
#           as real NSEvents through NSApp.sendEvent, Settings as a tab, F for video, the
#           Dock menu; leaves two windows + a private one, quits with ⌘Q (the process must end)
#   second  same folder: no welcome, windows / tabs / frames restored, private window gone,
#           a link from another app, hold-to-quit (Brave, Arc), quits with ⌘Q
#   url     a cold launch by `open -a Kite.app <url>` (LaunchServices): the page opens
# The script also watches that Kite never becomes the frontmost app.
#
# Usage: scripts/real-launch-test.sh [--presets brave,arc] [--full] [--compare] [--keep]
#   --full     every shortcut section (text fields, address field, find bar, command bar,
#              split view, Peek, private window, mouse): ~3x longer
#   --compare  runs the same probe with -KiteBackground YES too and lists every check whose
#              result differs between the two modes (what background self-tests can't see);
#              only the normal launches decide pass / fail
#   --keep     keep the data folders and logs (build/real-launch/)
# Prints a pass/fail summary; exit status 0 when everything passed. Checks that need a
# visible, active window (e.g. animations, which AppKit pauses for covered windows) are
# listed as "needs the owner".
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Kite.app"
PRESETS="brave,arc"; FULL=0; COMPARE=0; KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --presets) PRESETS="$2"; shift ;;
    --full) FULL=1 ;;
    --compare) COMPARE=1 ;;
    --keep) KEEP=1 ;;
    *) echo "usage: $0 [--presets brave,arc] [--full] [--compare] [--keep]"; exit 2 ;;
  esac
  shift
done
[ -x "$APP/Contents/MacOS/Kite" ] || { echo "no $APP: run scripts/build-app.sh debug"; exit 2; }
OUT="$ROOT/build/real-launch"; rm -rf "$OUT"; mkdir -p "$OUT"
WORK="$(mktemp -d)"
PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null; done
  [ $KEEP -eq 1 ] && echo "data folders: $WORK" || rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM   # cleanup runs on the way out

ROWS=(); FAILS=(); OWNER=(); STATUS=0

# run <preset> <phase> <mode normal|background> <data dir>
run() {
  local preset="$1" phase="$2" mode="$3" dir="$4"
  local log="$OUT/$preset-$phase-$mode.log" url="https://example.com/"
  mkdir -p "$dir"
  if [ ! -f "$dir/defaults.plist" ]; then
    defaults write "$dir/defaults" interface -string "$preset"
    defaults write "$dir/defaults" agentAPIEnabled -bool NO   # never shares the user's agent socket
  fi
  local env=(--env "KITE_REAL_LAUNCH_PROBE=$phase")
  [ $FULL -eq 1 ] && env+=(--env KITE_REAL_LAUNCH_SECTIONS=all)
  local args=(-KiteDataDir "$dir")
  [ "$phase" != url ] && args+=(-KiteOnboarding YES)   # the first-run rule, in a test folder
  [ "$mode" = background ] && args+=(-KiteBackground YES)
  if [ "$phase" = url ]; then
    args+=(-KiteRealLaunchURL "$url")
    open -g -n "${env[@]}" --stdout "$log" --stderr "$log.err" -a "$APP" "$url" --args "${args[@]}"
  else
    open -g -n "${env[@]}" --stdout "$log" --stderr "$log.err" "$APP" --args "${args[@]}"
  fi
  local pid="" i
  for i in $(seq 1 50); do pid="$(pgrep -f -- "-KiteDataDir $dir" | head -1)"; [ -n "$pid" ] && break; sleep 0.2; done
  local limit=$([ $FULL -eq 1 ] && echo 2400 || echo 900) focus="" quit="quit ok" waited=0
  if [ -z "$pid" ]; then quit="did not start"; else
    PIDS+=("$pid")
    while kill -0 "$pid" 2>/dev/null && [ $waited -lt $limit ]; do
      # Never frontmost (the user may switch apps meanwhile: compare pids, not "unchanged").
      local front; front="$(lsappinfo info -only pid "$(lsappinfo front)" 2>/dev/null | sed -n 's/.*"pid"=\([0-9]*\).*/\1/p')"
      [ "$front" = "$pid" ] && focus="TOOK FOCUS"
      sleep 1; waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null; quit="DID NOT QUIT"; fi
  fi
  local summary; summary="$(grep -m1 '^REAL LAUNCH ' "$log" 2>/dev/null)"
  [ -z "$summary" ] && [ "$quit" = "quit ok" ] && quit="NO RESULT (crashed? not a debug build?)"
  grep -q '⌘Q did not quit' "$log" 2>/dev/null && quit="⌘Q DID NOT QUIT"
  local passed failed skipped
  passed="$(echo "$summary" | sed -n 's/.*: \([0-9]*\) passed.*/\1/p')"; failed="$(echo "$summary" | sed -n 's/.* \([0-9]*\) failed.*/\1/p')"
  skipped="$(echo "$summary" | sed -n 's/.* \([0-9]*\) skipped.*/\1/p')"
  ROWS+=("$(printf '%-7s %-7s %-11s %4s passed %3s failed %2s skipped  %s %s' "$preset" "$phase" "$mode" "${passed:-?}" "${failed:-?}" "${skipped:-?}" "$quit" "$focus")")
  local ok=1
  # Background mode is the comparison: its checks may fail (that's the point); it must still run and quit.
  [ "${failed:-1}" != 0 ] && [ "$mode" = normal ] && ok=0
  [ "$quit" != "quit ok" ] && ok=0
  [ -n "$focus" ] && ok=0
  if [ $ok -eq 0 ]; then
    STATUS=1
    [ "$mode" = normal ] && while IFS= read -r line; do FAILS+=("$preset/$phase/$mode: ${line#  FAIL }"); done < <(grep '^  FAIL' "$log" 2>/dev/null)
    [ "$quit" != "quit ok" ] && FAILS+=("$preset/$phase/$mode: $quit (log: $log)")
    [ -n "$focus" ] && FAILS+=("$preset/$phase/$mode: Kite became the frontmost app")
  fi
  while IFS= read -r line; do OWNER+=("$preset/$phase/$mode: ${line#  skip }"); done < <(grep '^  skip' "$log" 2>/dev/null)
}

# Check name → result, without the parts that vary between runs (values in parentheses / brackets).
results() {
  sed -n -e 's/^  ok   \(.*\)$/ok|\1/p' -e 's/^  FAIL \[[a-z]*\] \(.*\)$/FAIL|\1/p' "$1" 2>/dev/null \
    | sed -e 's/ ([^()]*)$//' -e 's/ \[[^]]*\]$//' -e 's/ ([^()]*)$//' | awk -F'|' '!seen[$2]++ { print $2 "|" $1 }' | sort
}

echo "Real-launch test: presets $PRESETS$([ $FULL -eq 1 ] && echo ', all sections')$([ $COMPARE -eq 1 ] && echo ', compared with background mode')"
IFS=',' read -r -a LIST <<< "$PRESETS"
MODES=(normal); [ $COMPARE -eq 1 ] && MODES+=(background)
for preset in "${LIST[@]}"; do
  for mode in "${MODES[@]}"; do
    echo "== $preset ($mode)"
    run "$preset" first "$mode" "$WORK/$preset-$mode"
    run "$preset" second "$mode" "$WORK/$preset-$mode"
    run "$preset" url "$mode" "$WORK/$preset-$mode-url"
  done
done

echo
echo "REAL LAUNCH TEST SUMMARY (logs: build/real-launch/)"
printf '  %s\n' "${ROWS[@]}"
if [ $COMPARE -eq 1 ]; then
  echo
  echo "Checks whose result differs between a normal launch and -KiteBackground YES:"
  for preset in "${LIST[@]}"; do
    for phase in first second url; do
      join -t'|' -a1 -a2 -e missing -o 0,1.2,2.2 \
        <(results "$OUT/$preset-$phase-normal.log") <(results "$OUT/$preset-$phase-background.log") \
        | awk -F'|' -v p="$preset/$phase" '$2 != $3 { printf "  %s: %s  normal %s, background %s\n", p, $1, $2, $3 }'
    done
  done
fi
if [ ${#OWNER[@]} -gt 0 ]; then
  echo
  echo "Needs the owner (a visible, active Kite):"
  printf '%s\n' "${OWNER[@]}" | sed 's/^\([^/]*\)\/[^:]*: /\1: /' | sort -u | sed 's/^/  /'
fi
if [ ${#FAILS[@]} -gt 0 ]; then
  echo
  echo "FAILURES:"
  printf '  %s\n' "${FAILS[@]}"
fi
echo
[ $STATUS -eq 0 ] && echo "REAL LAUNCH TEST: all passed" || echo "REAL LAUNCH TEST: FAILED"
exit $STATUS
