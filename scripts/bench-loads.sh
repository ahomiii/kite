#!/bin/bash
# Everyday page loads on local test pages (no network noise): a typed address (same
# site / another site), a link click, back, forward, reload, a new tab with a typed
# address. Each timed to the first visually non-empty layout (Kite: WebKit's rendering
# milestone; Chromium: firstContentfulPaint) and to `load`. Median over rounds × launches.
#
#   scripts/bench-loads.sh [competitors] [launches]          e.g. scripts/bench-loads.sh brave 3
#   BENCH_ARGS="--kite plain=$APP::-KiteBenchPlain::YES" …   + WebKit's defaults (the Safari reference)
#   BENCH_ARGS="--kite old=/a/Kite.app" …                    A/B
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
harness loads --kite "kite=$APP" ${BENCH_ARGS:-} --competitors "${1:-}" --runs "${2:-3}" \
  --json "$OUT/loads-$(date +%Y%m%d-%H%M%S).json"
