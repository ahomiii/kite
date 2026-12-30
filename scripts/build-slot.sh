#!/bin/bash
# Runs a command while holding one of N shared build slots (default 3), so
# parallel agents/worktrees don't run more heavy builds at once than RAM allows.
# Usage: scripts/build-slot.sh scripts/build-app.sh debug
# KITE_SLOT_POOL=run KITE_BUILD_SLOTS=4 scripts/build-slot.sh <test cmd>  # separate pool for test runs
SLOTS="${KITE_BUILD_SLOTS:-3}"
DIR="$HOME/Library/Caches/kite-build-slots${KITE_SLOT_POOL:+-$KITE_SLOT_POOL}"; mkdir -p "$DIR"
while true; do
  for i in $(seq 1 "$SLOTS"); do
    # lockf -t 0: fail immediately if the slot is busy.
    if lockf -t 0 "$DIR/slot$i" "$@"; then exit 0; else rc=$?; [ $rc -ne 75 ] && exit $rc; fi
  done
  sleep 3
done
