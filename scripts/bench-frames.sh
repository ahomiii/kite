#!/bin/bash
# What each of Kite's page scripts adds to a web content process: instructions, CPU and memory
# over a bare web view, on local pages (a trivial one, a heavy DOM, one with 30 frames).
# Nothing here has a window (scripts/bench/frameprobe.swift).
#
#   scripts/bench-frames.sh label=dump.json [label2=dump2.json …] [-- frames.py options]
#
# A dump is what a bench build writes with KITE_BENCH=1 KITE_BENCH_DUMP_SCRIPTS=<file> once a page
# has finished. Options: --each (every script alone), --without (all but one), --pages, --reps, --idle <s>.
# Run it in the machine-wide run pool:
#   KITE_SLOT_POOL=run KITE_BUILD_SLOTS=1 scripts/build-slot.sh scripts/bench-frames.sh …
source "$(dirname "$0")/bench/common.sh"
PROBE="$SCRATCH/frameprobe"
if [ ! -x "$PROBE" ] || [ "$ROOT/scripts/bench/frameprobe.swift" -nt "$PROBE" ]; then
  swiftc -O "$ROOT/scripts/bench/frameprobe.swift" -o "$PROBE"
fi
DUMPS=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do DUMPS+=(--dump "$1"); shift; done
[ $# -gt 0 ] && shift
python3 "$ROOT/scripts/bench/frames.py" --probe "$PROBE" "${DUMPS[@]}" "$@"
