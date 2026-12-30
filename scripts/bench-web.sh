#!/bin/bash
# Speedometer 3.1, MotionMark or JetStream, off-screen and muted, from a local copy of the official
# pages: builds and configurations of Kite against a plain WKWebView, interleaved launch by launch,
# with every suite's time and the instructions and cycles of the web content and GPU processes
# (scripts/bench/webbench.py). The copies are cloned once into $SCRATCH/web-benchmarks.
#
#   scripts/bench-web.sh speedometer|motionmark|jetstream [rounds] [iterations] variant…
#
# Variants: "name|plain|active", "name|/path/Kite.app|-KiteBenchActive YES|-adBlocking NO|ENV=value",
# "…|dir=<name>" (share a data folder), "…|host=127.0.0.1". Without any: plain, Kite, Kite without its
# page scripts, without the ad blocker, and without both, all as the front window of a browser in use.
# The default host, speed.localhost, has an exception in the filter lists (`*localhost`: no generic element hiding), like
# 127.0.0.1 and browserbench.org. For what an ordinary site pays: BENCH_ARGS="--host bench.localtest.me" (a public
# name for 127.0.0.1, needs DNS).
# BENCH_QUEUE="<command>": every launch runs through it, so agents on one machine take turns (default: build-slot.sh's run pool).
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
PLAIN="$SCRATCH/plainweb"
if [ ! -x "$PLAIN" ] || [ "$ROOT/scripts/bench/plainweb.swift" -nt "$PLAIN" ]; then
  swiftc -O "$ROOT/scripts/bench/plainweb.swift" -o "$PLAIN"
fi
BENCHMARK="${1:-speedometer}" ROUNDS="${2:-4}" ITERATIONS="${3:-6}"
shift $(( $# < 3 ? $# : 3 ))
PAGES="${BENCH_WEB_PAGES:-$SCRATCH/web-benchmarks}"
mkdir -p "$PAGES"
fetch() { [ -d "$PAGES/$1" ] || git clone --quiet --depth 1 ${2:+-b "$2"} "https://github.com/WebKit/$1.git" "$PAGES/$1"; }
case "$BENCHMARK" in
  speedometer) fetch Speedometer release/3.1 ;;
  motionmark) fetch MotionMark ;;
  jetstream) fetch JetStream ;;
esac
VARIANTS=()
if [ $# -gt 0 ]; then
  for v in "$@"; do VARIANTS+=(--variant "$v"); done
else
  K="$APP|dir=kite|-KiteBenchActive YES"
  VARIANTS=(--variant "plain|plain|active" --variant "kite|$K" --variant "noscripts|$K|-KiteBenchNoPageScripts YES"
            --variant "noblocker|$K|-adBlocking NO" --variant "bare|$K|-adBlocking NO|-KiteBenchNoPageScripts YES")
fi
python3 -u "$ROOT/scripts/bench/webbench.py" --tool "$TOOL" --plain "$PLAIN" --root "$PAGES" --benchmark "$BENCHMARK" \
  --rounds "$ROUNDS" --iterations "$ITERATIONS" --queue "${BENCH_QUEUE:-env KITE_SLOT_POOL=run KITE_BUILD_SLOTS=1 '$ROOT/scripts/build-slot.sh'}" \
  --json "$OUT/web-$BENCHMARK-$(date +%Y%m%d-%H%M%S).json" ${BENCH_ARGS:-} "${VARIANTS[@]}"
