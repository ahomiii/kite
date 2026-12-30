#!/bin/bash
# Every measurement on the website, in one go (about an hour, on screen, hands off the Mac).
#   ./run-all.sh <out dir>
# Quits Kite, Safari, Chrome and Brave first; each browser then runs alone, one at a time.
set -u
OUT="$1"; mkdir -p "$OUT"
cd "$(dirname "$0")"
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT/run.log"; }
for app in "com.arturberkovics.kite" "com.apple.Safari" "com.google.Chrome" "com.brave.Browser"; do
  osascript -e "tell application id \"$app\" to quit" >/dev/null 2>&1 || true
done
sleep 6
log "start  $(sysctl -n hw.model) $(sysctl -n machdep.cpu.brand_string) macOS $(sw_vers -productVersion) $(pmset -g batt | head -1)"
log "sizes" ; du -sk /Applications/Kite.app "/Applications/Google Chrome.app" "/Applications/Brave Browser.app" /System/Cryptexes/App/System/Applications/Safari.app | tee -a "$OUT/sizes.txt"
log "prep";   BROWSERS="${PREP_BROWSERS:-kite,safari,chrome,brave}" node bench.mjs prep "$OUT" >> "$OUT/run.log" 2>&1
log "launch"; node bench.mjs launch "$OUT" 4 >> "$OUT/run.log" 2>&1
log "links";  node bench.mjs links  "$OUT" 3 >> "$OUT/run.log" 2>&1
log "sites";  node bench.mjs sites  "$OUT" 3 >> "$OUT/run.log" 2>&1
for b in kite safari chrome brave; do
  log "ads $b"
  node ads.mjs "$b" "$OUT/ads" https://edition.cnn.com/ https://www.yahoo.com/ https://harrypotter.fandom.com/wiki/Harry_Potter https://www.speedtest.net/ >> "$OUT/run.log" 2>&1
  sleep 4
done
log "done"
