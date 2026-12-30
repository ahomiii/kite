#!/bin/bash
# Real-site page loads (needs the network): each site loaded in one tab, a cold pass
# (fresh website data) then a warm one; repetitions interleave the browsers.
#
#   scripts/bench-sites.sh [competitors] [reps]     e.g. scripts/bench-sites.sh brave 3
#   BENCH_SITES="https://a https://b" …             other sites
#   BENCH_ARGS="--kite old=/a/Kite.app" …           A/B
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
SITES="${BENCH_SITES:-https://en.wikipedia.org/wiki/Web_browser https://www.apple.com/ https://github.com/ https://www.bbc.com/news https://www.amazon.com/ https://www.reddit.com/ https://www.youtube.com/ https://stackoverflow.com/questions https://www.cnn.com/}"
# shellcheck disable=SC2086
harness sites --kite "kite=$APP" ${BENCH_ARGS:-} --competitors "${1:-}" --reps "${2:-3}" --sites "$SITES" \
  --json "$OUT/sites-$(date +%Y%m%d-%H%M%S).json"
