#!/bin/bash
# Input → committed frame latency (Bench scenario "input"): tab switching, ⌘T/⌘W,
# ⌘L + typing, command bar, sidebar, back/forward, in every preset. Events are
# synthesized inside Kite (its own off-screen window); nothing is sent to other apps.
#
#   scripts/bench-input.sh [runs]
#   BENCH_ARGS="--kite old=/a/Kite.app" scripts/bench-input.sh   # A/B
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness input --kite "kite=$APP" ${BENCH_ARGS:-} --runs "${1:-3}" --json "$OUT/input-$(date +%Y%m%d-%H%M%S).json"
