#!/bin/bash
# Real-site ad-blocker benchmark (NETWORK, ~45 minutes for the default 39 sites):
# loads each site in Kite with the blocker on and off and reports, per site, blocked
# requests, ad/tracker requests that still loaded (matched against Disconnect's list,
# which Kite does not use), visible ad elements, cookie banners, breakage signals,
# load time and web content memory. See scripts/blocker-compare/bench.py.
#
#   bash scripts/blocker-bench.sh [--out DIR] [--label NAME] [--only on|off] [URL...]
#   KITE_APP=/path/Kite.app bash scripts/blocker-bench.sh --out build/blocker-bench/before --label before
#   python3 -I scripts/blocker-compare/bench.py report before=DIR after=DIR      # side by side
#
# Everything runs in the background: Kite with -KiteBackground YES (never focused, its
# window off-screen) and its own -KiteDataDir, so the user's profile, lists and
# settings are never touched. One Kite at a time; holds a `run` slot.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARGS=("$@")
case " ${ARGS[*]:-} " in *" --out "*) ;; *) ARGS=(--out "$ROOT/build/blocker-bench/$(date +%Y%m%d-%H%M%S)" "${ARGS[@]:-}") ;; esac
[ -d "${KITE_APP:-$ROOT/build/Kite.app}" ] || { echo "build the app first: scripts/build-slot.sh scripts/build-app.sh debug"; exit 1; }
KITE_SLOT_POOL=run exec "$ROOT/scripts/build-slot.sh" python3 -I "$ROOT/scripts/blocker-compare/bench.py" run ${ARGS[@]+"${ARGS[@]}"}
