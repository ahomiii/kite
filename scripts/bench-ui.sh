#!/bin/bash
# In-process UI timings: preset switch, new tab, new window, kite:// pages, a page
# load in a new tab (Bench scenario "ui"). Median over N launches (default 5).
#
#   scripts/bench-ui.sh [runs]
#   BENCH_ARGS="--kite old=/a/Kite.app" scripts/bench-ui.sh   # A/B
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness ui --kite "kite=$APP" ${BENCH_ARGS:-} --runs "${1:-5}" --json "$OUT/ui-$(date +%Y%m%d-%H%M%S).json"
