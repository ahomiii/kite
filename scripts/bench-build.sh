#!/bin/bash
# Compares compiler/linker flag variants by stripped binary size, and launch
# time when --launch is given. The shipping configuration is the first one.
#
#   scripts/bench-build.sh [--launch]
source "$(dirname "$0")/bench/common.sh"
# The shipping configuration: -Osize for the Kite target (Package.swift), -O for BlockerKit and
# the vendored engine, WMO, dead_strip. (To compare against -O for the app target, remove
# "-Osize" from Package.swift for that build: measured 2026-12-01, 6.11 MB vs 5.10 MB.)
VARIANTS=(
  "default|"
  "Osize-all|-Xswiftc -Osize"                       # BlockerKit and the engine at -Osize too
  "lto|--experimental-lto-mode=full"
)
printf "| Variant | Flags | Stripped binary (bytes) |\n|---|---|---|\n"
KITES=()
for v in "${VARIANTS[@]}"; do
  name="${v%%|*}"; flags="${v#*|}"
  app="$SCRATCH/apps/flags-$name/Kite.app"
  KITE_SCRATCH_PATH="$SCRATCH" KITE_BUILD_FLAGS="$flags" KITE_APP_OUT="$app" \
    bash "$ROOT/scripts/build-app.sh" > "$SCRATCH/build-$name.log" 2>&1 || { echo "| $name | $flags | build failed |"; continue; }
  printf "| %s | %s | %s |\n" "$name" "${flags:-(default)}" "$(stat -f %z "$app/Contents/MacOS/Kite")"
  KITES+=(--kite "$name=$app")
done
# Leave the default configuration built last-but-not-stale for other scripts.
KITE_SCRATCH_PATH="$SCRATCH" bash "$ROOT/scripts/build-app.sh" > /dev/null 2>&1 || true
if [ "${1:-}" = "--launch" ]; then harness launch "${KITES[@]}" --runs 7; fi
