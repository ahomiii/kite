#!/bin/bash
# Speedometer 3.1, JetStream and MotionMark for two Kite builds and a plain WKWebView (the same WebKit
# with nothing added), interleaved, off-screen and muted, on a local copy of each benchmark:
#
#   scripts/bench-scores.sh <base Kite.app> [<new Kite.app>]      new: default, a bench build of this checkout
#
#   SCORE_ROUNDS="12 6 6"   launches per variant of Speedometer, JetStream, MotionMark (about 2 hours)
#   SCORE_INTERVAL=20       seconds per MotionMark test. Its own default, 30, takes longer than the 5 minutes a test
#                           browser may live, so compare these scores with each other, not with published ones
#   SCORE_HOST=bench.localtest.me   an ordinary site (a public name for 127.0.0.1, needs DNS). The default, speed.localhost, has
#                           the same filter-list exception as browserbench.org: no generic element hiding
#                           (An http page on that name runs Speedometer at half speed in plain WebKit too, and some
#                           launches stalled: use it to compare browsers, not for published scores.)
#   BENCH_QUEUE="<cmd>"     every launch runs through it (a shared machine's queue)
#   SCORE_ANYWAY=1          also on battery or while other test browsers or builds run
#
# Both builds need `-DKITE_BENCH` and `-KiteBenchActive` (App/Bench.swift); the table says so if one has not. Ends with one table; per-suite times and
# raw rows are next to it. `scripts/bench/webbench.py --scores <json>…` prints the table again.
BASE="${1:?usage: scripts/bench-scores.sh <base Kite.app> [<new Kite.app>]}"
BASE="$(cd "$BASE" && pwd)"
[ -n "${2:-}" ] && KITE_APP="$(cd "$2" && pwd)"
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
if [ -z "${SCORE_ANYWAY:-}" ]; then
  [[ "$(pmset -g batt)" == *"AC Power"* ]] || { echo "on battery: connect the power adapter" >&2; exit 1; }
  if pgrep -f 'MacOS/Kite .*-KiteBackground|/swift-build |scripts/build-app.sh' >/dev/null; then echo "other test browsers or builds are running" >&2; exit 1; fi
fi
PLAIN="$SCRATCH/plainweb"
if [ ! -x "$PLAIN" ] || [ "$ROOT/scripts/bench/plainweb.swift" -nt "$PLAIN" ]; then
  swiftc -O "$ROOT/scripts/bench/plainweb.swift" -o "$PLAIN"
fi
PAGES="${BENCH_WEB_PAGES:-$SCRATCH/web-benchmarks}"
mkdir -p "$PAGES"
fetch() { [ -d "$PAGES/$1" ] || git clone --quiet --depth 1 ${2:+-b "$2"} "https://github.com/WebKit/$1.git" "$PAGES/$1"; }
fetch Speedometer release/3.1; fetch JetStream; fetch MotionMark
RESULTS="$OUT/scores-$(date +%Y%m%d-%H%M%S)" WORK="$(mktemp -d)"
mkdir -p "$RESULTS"
trap 'rm -rf "$WORK"' EXIT
read -r SPEEDOMETER JETSTREAM MOTIONMARK <<<"${SCORE_ROUNDS:-12 6 6}"
run() {   # <benchmark> <rounds> [webbench.py options]
  local name="$1" rounds="$2"; shift 2
  [ "$rounds" -gt 0 ] || return 0
  echo "== $name, $rounds rounds, $(date +%H:%M)"
  python3 -u "$ROOT/scripts/bench/webbench.py" --tool "$TOOL" --plain "$PLAIN" --root "$PAGES" --work "$WORK" --benchmark "$name" \
    --rounds "$rounds" --retry --pause 3 --host "${SCORE_HOST:-speed.localhost}" ${BENCH_QUEUE:+--queue "$BENCH_QUEUE"} --json "$RESULTS/$name.json" "$@" \
    --variant "plain|plain|active" --variant "base|$BASE|-KiteBenchActive YES" --variant "new|$APP|-KiteBenchActive YES" | tee "$RESULTS/$name.txt"
}
run speedometer "$SPEEDOMETER" --iterations 10
run jetstream "$JETSTREAM"
run motionmark "$MOTIONMARK" --query "interval=${SCORE_INTERVAL:-20}"
python3 "$ROOT/scripts/bench/webbench.py" --scores "$RESULTS"/*.json | tee "$RESULTS/scores.md"
echo "Results: $RESULTS"
