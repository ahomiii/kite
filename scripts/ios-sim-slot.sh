#!/bin/bash
# One agent at a time per simulator: parallel agents share the three simulators this Mac
# may use, and two builds of Kite installed on one simulator overwrite each other.
# Usage: scripts/ios-sim-slot.sh acquire <phone|duo|pad> <owner>   # waits, prints the UDID; again by the same owner: keeps it
#        scripts/ios-sim-slot.sh release <phone|duo|pad> <owner>
#        scripts/ios-sim-slot.sh status
# A slot not acquired again for 30 minutes counts as abandoned and is taken over.
set -euo pipefail
DIR="$HOME/Library/Caches/kite-sim-slots"; mkdir -p "$DIR"
udid() {
  case "$1" in
    phone) echo D444BCE0-0D34-46AA-BA85-E22997F63BA0 ;;   # iPhone 17 Pro
    duo)   echo FAD2D50A-31EE-448D-8CAF-32C2ECF98756 ;;   # iPhone Duo
    pad)   echo 78A9A30D-88E3-4480-8DA8-56B688C707BB ;;   # iPad Pro 11-inch (M5)
    *) echo "unknown simulator $1 (phone, duo or pad)" >&2; exit 64 ;;
  esac
}
CMD="${1:-status}"
if [ "$CMD" = status ]; then
  for name in phone duo pad; do
    if [ -d "$DIR/$name" ]; then echo "$name: $(cat "$DIR/$name/owner" 2>/dev/null) ($(( $(date +%s) - $(stat -f %m "$DIR/$name") )) s ago)"; else echo "$name: free"; fi
  done
  exit 0
fi
NAME="${2:?simulator}"; OWNER="${3:?owner}"; ID="$(udid "$NAME")"; LOCK="$DIR/$NAME"
case "$CMD" in
  acquire)
    while true; do
      if mkdir "$LOCK" 2>/dev/null; then echo "$OWNER" > "$LOCK/owner"; break; fi
      if [ "$(cat "$LOCK/owner" 2>/dev/null)" = "$OWNER" ]; then touch "$LOCK"; break; fi
      if [ $(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || echo 0) )) -gt 1800 ]; then rm -rf "$LOCK"; continue; fi
      sleep 5
    done
    echo "$ID" ;;
  release)
    if [ "$(cat "$LOCK/owner" 2>/dev/null)" = "$OWNER" ]; then rm -rf "$LOCK"; fi ;;
  *) echo "unknown command $CMD" >&2; exit 64 ;;
esac
