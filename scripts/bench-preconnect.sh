#!/bin/bash
# Effect of Kite's connection warming (Web/Preconnect.swift) on real sites (needs the
# network): each site is loaded once per launch after no hint, a preconnect, or a
# DNS-only hint; three launches rotate the assignment.
#
#   scripts/bench-preconnect.sh [launches]
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
SITES="${BENCH_SITES:-https://www.wikipedia.org/ https://www.apple.com/ https://github.com/ https://www.bbc.com/ https://www.amazon.com/ https://www.reddit.com/ https://stackoverflow.com/ https://www.cnn.com/ https://www.nytimes.com/ https://www.theguardian.com/ https://www.microsoft.com/ https://www.mozilla.org/ https://news.ycombinator.com/ https://www.imdb.com/ https://www.booking.com/ https://www.spiegel.de/ https://www.lemonde.fr/ https://www.nasa.gov/}"
# shellcheck disable=SC2086
harness preconnect --kite "kite=$APP" ${BENCH_ARGS:-} --reps "${1:-3}" --sites "$SITES" \
  --json "$OUT/preconnect-$(date +%Y%m%d-%H%M%S).json"
