#!/bin/bash
# Real sites as many tabs at once (needs the network): memory of every Kite process,
# A/B between builds, interleaved runs. Run it in the machine-wide bench pool:
#   KITE_SLOT_POOL=bench KITE_BUILD_SLOTS=1 scripts/build-slot.sh scripts/bench-tabs.sh [runs]
#   BENCH_SITES="https://a https://b" …     other sites (default: six news / portal sites)
#   BENCH_ARGS="--kite old=/a/Kite.app" …   A/B; --later S, --settle S, --pressure
source "$(dirname "$0")/bench/common.sh"
APP="$(bench_app)"
SITES="${BENCH_SITES:-https://edition.cnn.com/ https://www.yahoo.com/ https://harrypotter.fandom.com/wiki/Main_Page https://www.speedtest.net/ https://www.theverge.com/ https://www.forbes.com/}"
# shellcheck disable=SC2086
python3 "$ROOT/scripts/bench/tabs.py" --tool "$TOOL" --kite "kite=$APP" ${BENCH_ARGS:-} \
  --runs "${1:-5}" --sites "$SITES" --json "$OUT/tabs-$(date +%Y%m%d-%H%M%S).json"
