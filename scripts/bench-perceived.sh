#!/bin/bash
# What the user sees after everyday navigations, from the window server's frames of Kite's
# (off-screen) window: action → first change (window / page), first content, visually
# complete, blank and white-flash time. Typed address, link click, back/forward (with and
# without the back/forward cache), reload, switching to a ⌘-clicked tab, to a slept tab, to
# a live tab, and a new tab. Local pages; each document is delayed (default 80 ms) to stand
# in for the network.
#
#   scripts/bench-perceived.sh [launches] [rounds]
#   BENCH_ARGS="--kite old=/a/Kite.app" …                       A/B (interleaved launch by launch)
#   BENCH_ARGS="--kite dark=$APP::-KiteAppearance::dark --page-query delay=80&scheme=auto" …   dark mode, dark pages
#   KITE_BENCH_ACTIONS="back|select slept tab" …                only these actions
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness perceived --kite "kite=$APP" ${BENCH_ARGS:-} --runs "${1:-3}" --rounds "${2:-4}" \
  --json "$OUT/perceived-$(date +%Y%m%d-%H%M%S).json"
