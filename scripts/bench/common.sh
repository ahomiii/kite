# Shared setup for scripts/bench-*.sh (sourced).
# Everything runs in the background: Kite with -KiteBackground YES (never
# focused, window off-screen), Chromium browsers hidden (open -g -j), no
# AppleScript, no synthetic input, no system settings touched.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH="${KITE_SCRATCH_PATH:-$ROOT/.build-perf}"
OUT="${BENCH_OUT:-$ROOT/build/bench}"
mkdir -p "$SCRATCH" "$OUT"
TOOL="$SCRATCH/benchtool"
if [ ! -x "$TOOL" ] || [ "$ROOT/scripts/bench/benchtool.c" -nt "$TOOL" ]; then
  clang -O2 -Wall -framework CoreGraphics -framework CoreFoundation "$ROOT/scripts/bench/benchtool.c" -o "$TOOL"
fi

# Builds the app under test unless KITE_APP points at an existing bundle.
bench_app() {
  if [ -n "${KITE_APP:-}" ]; then echo "$KITE_APP"; return; fi
  # -DKITE_BENCH: the in-process scenarios (App/BenchScenario.swift) are not in the shipping build.
  KITE_TIMESTAMP=0 KITE_SCRATCH_PATH="$SCRATCH" KITE_APP_OUT="$SCRATCH/apps/bench/Kite.app" \
    KITE_BUILD_FLAGS="-Xswiftc -DKITE_BENCH ${KITE_BUILD_FLAGS:-}" bash "$ROOT/scripts/build-app.sh" >&2
  echo "$SCRATCH/apps/bench/Kite.app"
}

harness() {
  python3 "$ROOT/scripts/bench/harness.py" --tool "$TOOL" "$@"
}
