#!/bin/bash
# Launch time: process start → window ordered in → first page load → first
# paint, plus Kite's internal milestones. Median of N runs (default 7).
#
#   scripts/bench-launch.sh [runs]
#   BENCH_ARGS="--kite old=/a/Kite.app" scripts/bench-launch.sh   # A/B
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness launch --kite "kite=$APP" ${BENCH_ARGS:-} --runs "${1:-7}" --json "$OUT/launch-$(date +%Y%m%d-%H%M%S).json"
