#!/bin/bash
# Real sites (needs the network), one per launch: web content / UI / GPU memory and
# idle CPU + wakeups after load, Kite against a plain WKWebView (Safari's engine with
# nothing added, scripts/bench/plainweb.swift) and optionally other Kite builds.
#
#   scripts/bench-pages.sh [reps]                     default 3
#   BENCH_SITES="https://a https://b" …               other sites
#   BENCH_ARGS="--kite old=/a/Kite.app" …             A/B
# Run it in the machine-wide bench pool:
#   KITE_SLOT_POOL=bench KITE_BUILD_SLOTS=1 scripts/build-slot.sh scripts/bench-pages.sh
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
PLAIN="$SCRATCH/plainweb"
if [ ! -x "$PLAIN" ] || [ "$ROOT/scripts/bench/plainweb.swift" -nt "$PLAIN" ]; then
  swiftc -O "$ROOT/scripts/bench/plainweb.swift" -o "$PLAIN"
fi
SITES="${BENCH_SITES:-https://www.youtube.com/watch?v=jNQXAC9IVRw https://github.com/apple/swift https://en.wikipedia.org/wiki/Web_browser https://www.bbc.com/news https://www.google.com/search?q=weather https://www.reddit.com/r/apple/}"
# shellcheck disable=SC2086
python3 "$ROOT/scripts/bench/pages.py" --tool "$TOOL" --plain "$PLAIN" --kite "kite=$APP" ${BENCH_ARGS:-} \
  --reps "${1:-3}" --sites "$SITES" --json "$OUT/pages-$(date +%Y%m%d-%H%M%S).json"
