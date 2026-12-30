#!/bin/bash
# Memory and idle cost: total phys_footprint of Kite + WebKit helpers with N
# tabs, idle CPU/wakeups/energy over 30 s, and after sleeping background tabs.
#
#   scripts/bench-memory.sh [tab counts, default 0,1,5,20] [competitors, e.g. brave,chrome]
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness memory --kite "kite=$APP" ${BENCH_ARGS:-} --tabs "${1:-0,1,5,20}" --competitors "${2:-}" \
  --json "$OUT/memory-$(date +%Y%m%d-%H%M%S).json"
