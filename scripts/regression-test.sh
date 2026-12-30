#!/bin/bash
# Runs the regression tests: one case per fixed bug (docs/regression-tests.md, Sources/Kite/Regression).
#
#   scripts/regression-test.sh [--no-build] [--case <part of an id>] [--engine webkit|chromium|both] [group …]
#
# Builds the debug app once, then runs each group as its own invisible, muted Kite with a throwaway profile, on WebKit
# and on Chromium (scripts/chromium-test.sh; skipped with a note when no engine is installed), KITE_TEST_JOBS (3) at a time.
# KITE_TEST_DIR: keep the built app there and reuse it with --no-build. Exits 0 only when every case passed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD=1; CASE=""; ENGINE=both; GROUPS_=()
while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) BUILD=0 ;;
    --case) CASE="$2"; shift ;;
    --engine) ENGINE="$2"; shift ;;
    *) GROUPS_+=("$1") ;;
  esac
  shift
done
[ ${#GROUPS_[@]} -gt 0 ] || GROUPS_=(agent privacy security performance credentials blocker window tabs media)
KEEP=0; [ -n "${KITE_TEST_DIR:-}" ] && KEEP=1
DIR="${KITE_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/kite-regression.XXXXXX")}"
mkdir -p "$DIR"; DIR="$(cd "$DIR" && pwd -P)"; APP="$DIR/Kite.app"
RUNS="$(mktemp -d "$DIR/runs.XXXXXX")"
trap 'rm -rf "${RUNS:?}"; [ "$KEEP" = 1 ] || rm -rf "${DIR:?}"' EXIT
if [ "$BUILD" = 1 ] || [ ! -d "$APP" ]; then
  (cd "$ROOT" && KITE_APP_OUT="$APP" scripts/build-slot.sh scripts/build-app.sh debug > "$DIR/build.log" 2>&1) \
    || { grep -E "error:" "$DIR/build.log" | head -20; tail -5 "$DIR/build.log"; exit 2; }
fi
if [ "$ENGINE" != webkit ] && [ ! -d "${KITE_TEST_ENGINE:-/Applications/Ardia.app}/Contents/Frameworks/Chromium Framework.framework" ]; then
  echo "note: no Chromium engine here, only WebKit is tested"; ENGINE=webkit
fi
run_one() { # group engine
  local run="$RUNS/$1-$2" extra=() code=0
  mkdir -p "$run/data"
  [ -n "$CASE" ] && extra=(-KiteRegressionCase "$CASE")
  if [ "$2" = webkit ]; then
    perl -e 'alarm shift; exec @ARGV' "${KITE_TEST_TIMEOUT:-300}" "$APP/Contents/MacOS/Kite" -KiteBackground YES -KiteDataDir "$run/data" \
      -restoreSession NO -agentAPIEnabled NO -KitePasswordStore memory -KiteMuteAll YES \
      -KiteRegressionSelfTest "$1" ${extra[@]+"${extra[@]}"} > "$run/log" 2>&1 || code=$?
  else
    cp -c -R "$APP" "$run/Kite.app"
    KITE_TEST_TIMEOUT="${KITE_TEST_TIMEOUT:-300}" KITE_TEST_DIR="$run" "$ROOT/scripts/chromium-test.sh" --no-build --keep \
      -KiteRegressionSelfTest "$1" ${extra[@]+"${extra[@]}"} > "$run/log" 2>&1 || code=$?
  fi
  grep -q "SELFTEST:" "$run/log" || { echo "  FAIL no result (exit $code)"; tail -5 "$run/log"; } >> "$run/log.end"
  cat "$run/log.end" >> "$run/log" 2>/dev/null || true
}
JOBS="${KITE_TEST_JOBS:-3}"
[ "$ENGINE" = both ] && ENGINES="webkit chromium" || ENGINES="$ENGINE"
for group in "${GROUPS_[@]}"; do for engine in $ENGINES; do
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 0.2; done
  run_one "$group" "$engine" &
done; done
wait
STATUS=0
for group in "${GROUPS_[@]}"; do for engine in $ENGINES; do
  log="$RUNS/$group-$engine/log"
  echo "== $group ($engine)"
  grep -E "^ +FAIL|SELFTEST:" "$log" || true
  [ -n "$CASE" ] && { grep -E "^ +ok" "$log" || true; }
  grep -qE "SELFTEST:.* 0 failed" "$log" || STATUS=1
done; done
exit $STATUS
