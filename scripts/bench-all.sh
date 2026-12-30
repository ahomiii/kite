#!/bin/bash
# Full benchmark: launch, memory (0/1/5/20 tabs, before/after tab sleep), idle
# CPU/wakeups/energy, size. Prints a Markdown table and writes build/bench/.
#
#   scripts/bench-all.sh                     # Kite only
#   scripts/bench-all.sh brave,chrome        # + one hidden session per browser
#   KITE_APP=/path/Kite.app scripts/bench-all.sh   # measure an existing bundle
#   BENCH_ARGS="--kite old=/a/Kite.app" ...  # extra harness args (A/B runs)
#
# Takes ~6 min for Kite plus ~2.5 min per competitor. Uses ~1.5 GB RAM at the
# 20-tab step; run nothing else heavy meanwhile.
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
STAMP="$(date +%Y%m%d-%H%M%S)"
# shellcheck disable=SC2086
harness launch memory size --kite "kite=$APP" ${BENCH_ARGS:-} --competitors "${1:-}" \
  --json "$OUT/all-$STAMP.json" | tee "$OUT/all-$STAMP.md"
