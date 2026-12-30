#!/bin/bash
# Every everyday interaction in the owner's setup (20 tabs, 8 loaded, 4 colour-coded
# groups, 2 spaces), in both layouts (Bench scenario "interact"): tab clicks, ⌘1–9,
# ⌃Tab, lazy tabs, ⌘T, ⌘W, typing, group collapse, menus, spaces, find, sidebar,
# resize, new window, kite:// pages. Builds interleaved launch by launch.
#
#   scripts/bench-interact.sh [runs]
#   BENCH_ARGS="--kite old=/a/Kite.app" scripts/bench-interact.sh   # A/B
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness interact --kite "kite=$APP" ${BENCH_ARGS:-} --runs "${1:-5}" --json "$OUT/interact-$(date +%Y%m%d-%H%M%S).json"
