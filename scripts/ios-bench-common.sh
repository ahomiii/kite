#!/bin/bash
# Shared by scripts/ios-bench-launch.sh and ios-bench-memory.sh: builds the KitePerf scheme
# (Bench configuration: Release flags + bench hooks) and runs KitePerfTests on a simulator,
# one or several builds interleaved round by round, then prints medians per build.
#
# Environment:
#   KITE_SIM_SPEC     xcodebuild destination fragment (default: a simulator named "Kite-bench",
#                     created on first use; never the main session's simulators)
#   KITE_PERF_BUILDS  "label=/path/to/Build/Products;label2=…"; "label=/path@KEY=VALUE,KEY2=V"
#                     also passes bench switches to the app (e.g. KITE_BENCH_NO_COVER=1): compare saved builds instead of
#                     building this tree (save one with KITE_PERF_SAVE=<label>)
#   KITE_PERF_SAVE    after building this tree, keep its products as build/ios-perf-builds/<label>
#   KITE_PERF_ROUNDS  rounds (each build once per round; default 1)
#   KITE_PERF_RUNS    launches / repetitions per test and round (default 5)
#   KITE_PERF_TESTS   only these KitePerfTests methods (space-separated)
#   KITE_DERIVED      DerivedData for the build (default build/ios-dd-perf)
# Every build and test session holds a build slot (scripts/build-slot.sh); the simulator is
# shut down afterwards.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DD="${KITE_DERIVED:-$ROOT/build/ios-dd-perf}"
OUT="$ROOT/build/ios-perf/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"

simulator() {
  if [ -n "${KITE_SIM_SPEC:-}" ]; then echo "$KITE_SIM_SPEC"; return; fi
  local udid
  udid=$(xcrun simctl list devices available | awk -F'[()]' '/Kite-bench \(/ {print $2; exit}')
  [ -n "$udid" ] || udid=$(xcrun simctl create "Kite-bench" "iPhone 17 Pro")
  echo "id=$udid"
}

build_products() {
  (cd "$ROOT/iOS" && xcodegen --spec project.yml --quiet)
  "$ROOT/scripts/build-slot.sh" xcodebuild -project "$ROOT/iOS/Kite.xcodeproj" -scheme KitePerf -configuration Bench \
    -derivedDataPath "$DD" -destination "platform=iOS Simulator,$(simulator)" -jobs "${KITE_JOBS:-4}" \
    -skipPackagePluginValidation build-for-testing > "$OUT/build.log" 2>&1 \
    || { echo "build failed: $OUT/build.log" >&2; grep -E "error:" "$OUT/build.log" | head -20 >&2; exit 1; }
  if [ -n "${KITE_PERF_SAVE:-}" ]; then
    mkdir -p "$ROOT/build/ios-perf-builds"
    rm -rf "$ROOT/build/ios-perf-builds/$KITE_PERF_SAVE"
    cp -R "$DD/Build/Products" "$ROOT/build/ios-perf-builds/$KITE_PERF_SAVE"
    echo "saved build as $ROOT/build/ios-perf-builds/$KITE_PERF_SAVE"
  fi
}

# run_tests <test names…>: every build, KITE_PERF_ROUNDS rounds, interleaved.
run_tests() {
  local builds="${KITE_PERF_BUILDS:-}"
  if [ -z "$builds" ]; then build_products; builds="kite=$DD/Build/Products"; fi
  local only=()
  for test in "$@"; do only+=("-only-testing:KitePerfTests/PerfTests/$test"); done
  local spec; spec=$(simulator)
  local udid="${spec#id=}"
  for round in $(seq 1 "${KITE_PERF_ROUNDS:-1}"); do
    local IFS_SAVED="$IFS"; IFS=';'; local entries=($builds); IFS="$IFS_SAVED"
    for entry in "${entries[@]}"; do
      local label="${entry%%=*}" products="${entry#*=}" appenv=""
      case "$products" in *@*) appenv="${products#*@}"; products="${products%%@*}" ;; esac
      local xctestrun; xctestrun=$(ls "$products"/*.xctestrun | head -1)
      echo "round $round: $label"
      TEST_RUNNER_KITE_PERF_APP_ENV="$appenv" TEST_RUNNER_KITE_PERF_LABEL="$label" TEST_RUNNER_KITE_PERF_RUNS="${KITE_PERF_RUNS:-5}" \
      TEST_RUNNER_KITE_PERF_OUT="$OUT/summary.txt" TEST_RUNNER_KITE_PERF_TABS="${KITE_PERF_TABS:-5}" \
        "$ROOT/scripts/build-slot.sh" xcodebuild test-without-building -xctestrun "$xctestrun" \
        -destination "platform=iOS Simulator,$spec" "${only[@]}" > "$OUT/test-$label-$round.log" 2>&1 \
        || echo "  (some tests failed: $OUT/test-$label-$round.log)"
      # XCTest's own metrics (launch duration, memory, CPU): "measured [Name, unit] … values: […]".
      grep -o "measured \[[^]]*\] average: [^,]*, relative standard deviation: [^,]*, values: \[[^]]*\]" \
        "$OUT/test-$label-$round.log" | while read -r line; do
          local name values
          name=$(echo "$line" | sed -E 's/measured \[([^]]*)\].*/\1/' | tr ' ,()' '_' | tr -s '_')
          values=$(echo "$line" | sed -E 's/.*values: \[([^]]*)\].*/\1/' | tr ',' ' ')
          for v in $values; do echo "KITE_PERF_RAW $label xctest.$name $v" >> "$OUT/summary.txt"; done
        done || true   # no XCTest metric in this run
    done
  done
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  python3 -I "$ROOT/scripts/ios-bench-summary.py" "$OUT/summary.txt" | tee "$OUT/report.txt"
  echo "raw: $OUT"
}
