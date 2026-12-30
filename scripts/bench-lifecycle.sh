#!/bin/bash
# Real sites opened one after another as tabs the user looked at (needs the network): which
# process belongs to what, what each holds over time, how soon closed tabs' processes exit.
#   KITE_SLOT_POOL=run KITE_BUILD_SLOTS=1 scripts/build-slot.sh scripts/bench-lifecycle.sh "<steps>" [runs]
# Steps: see App/BenchLifecycle.swift. BENCH_ARGS="--kite other=/path/Kite.app::-arg::value" for A/B.
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
# shellcheck disable=SC2086
python3 "$ROOT/scripts/bench/lifecycle.py" --tool "$TOOL" --kite "kite=$APP" ${BENCH_ARGS:-} \
  --steps "$1" --runs "${2:-1}" --json "$OUT/lifecycle-$(date +%Y%m%d-%H%M%S).json"
