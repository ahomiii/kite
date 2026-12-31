#!/bin/bash
# The night's timed runs, one browser at a time: every browser does one row before the next row starts, and the
# three Speedometer rounds take turns, so drifting load or heat hits all alike.
#   night.sh <out dir> [stages]     (rows memory ads speed; default all)
cd "$(dirname "$0")"; OUT="$1"; shift; STAGES="${*:-rows memory ads speed}"
export DIA_OWN="${DIA_OWN:-}" KITE_APP="${KITE_APP:?the Kite to test}"   # DIA_OWN: ids of the tabs in Dia to leave alone
ALL="safari chrome brave firefox dia helium edge ardia zen"
log() { echo "[$(date +%T)] $*" | tee -a "$OUT/night.log"; }
calm() {   # until the Mac is quiet: under 18% of all cores busy for 5 s, or two minutes
  for i in $(seq 1 20); do
    idle=$(top -l 2 -n 0 -s 5 | awk '/CPU usage/ {v=$7} END {print int(v)}')
    [ "${idle:-0}" -ge 82 ] && break; sleep 1
  done; echo "$(date +%T) idle $idle% $(pmset -g batt | grep -oE "[0-9]+%; [a-z ]+" | head -1) $(pmset -g therm 2>/dev/null | grep -oE "CPU_Speed_Limit.*")" >> "$OUT/calm.log"
}
have() {   # a Speedometer round that is already there: a stopped night goes on where it was
  node -e 'const [f,b,r,e]=process.argv.slice(1);let l=[];try{l=require("fs").readFileSync(f,"utf8").trim().split("\n").map(JSON.parse)}catch(x){}
    process.exit(l.some(x=>x.browser===b&&x.round==r&&x.score&&(!e||x.engine===e))?0:1)' "$OUT/speedo.jsonl" "$1" "$ROUND" "$KITE_ENGINE"; }
run() { [ "$2" = speedo ] && have "$1" && return; calm; log "$*"; node suite.mjs "$1" "$OUT" "$2" >> "$OUT/night-lines.log" 2>&1; }
kite() {
  export KITE_ENGINE=$1; run kite "$2"; unset KITE_ENGINE
  if pgrep -f '^/Applications/Kite.app/Contents/MacOS/Kite$' >/dev/null; then log "STOPPED: the owner's own Kite is running"; exit 1; fi
}
for s in $STAGES; do case $s in
  rows)   for p in launch links; do kite webkit $p; kite chromium $p; for b in $ALL; do run $b $p; done; done;;
  memory) kite webkit sites; for b in $ALL; do run $b sites; done;;
  ads)    kite webkit ads; for b in $ALL; do run $b ads; done;;
  speed)  for ROUND in 1 2 3; do export ROUND; kite chromium speedo; for b in $ALL; do run $b speedo; done; kite webkit speedo; done;;
esac; done
log "done: $STAGES"
