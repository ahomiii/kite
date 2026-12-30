#!/bin/bash
# Kite for iPhone / iPad. Usage:
#   scripts/ios-build.sh                 # debug build for the iOS Simulator
#   scripts/ios-build.sh release         # release build for the Simulator (size/perf checks)
#   scripts/ios-build.sh device          # release build for devices (signed; KITE_TEAM=<team id>)
#   scripts/ios-build.sh test [-only-testing:KiteTests/Foo]  # unit + UI tests on a simulator
#                                        # (KITE_SIM=<name> or KITE_SIM_SPEC='id=<udid>'; UI test
#                                        # screenshots go to KITE_SHOTS, default /tmp/kite-shots)
# Environment: KITE_DERIVED (DerivedData path, default build/ios-dd), KITE_TEAM, KITE_BUNDLE_ID, KITE_DEVICE, KITE_SIM,
#              KITE_JOBS (parallel compile jobs, default 4: this Mac is shared by several builds).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-debug}"
DD="${KITE_DERIVED:-$ROOT/build/ios-dd}"
JOBS="${KITE_JOBS:-4}"
cd "$ROOT/iOS"
KITE_TEAM="${KITE_TEAM:-}" xcodegen --spec project.yml --quiet
COMMON=(-project Kite.xcodeproj -scheme Kite -derivedDataPath "$DD" -jobs "$JOBS" -skipPackagePluginValidation)
case "$MODE" in
  debug)   xcodebuild "${COMMON[@]}" -configuration Debug -destination 'generic/platform=iOS Simulator' build ;;
  release) xcodebuild "${COMMON[@]}" -configuration Release -destination 'generic/platform=iOS Simulator' build ;;
  device)  # Without KITE_TEAM: an unsigned build (compiles and measures; can't be installed).
           # Signed: under the Mac app's identifier (KITE_BUNDLE_ID), the one the team has registered
           # with the iCloud container; the simulator's placeholder id can't be registered.
           if [ -n "${KITE_TEAM:-}" ]; then SIGN=(-allowProvisioningUpdates KITE_ICLOUD=YES CODE_SIGN_ENTITLEMENTS=Config/Kite-iCloud.entitlements "PRODUCT_BUNDLE_IDENTIFIER=${KITE_BUNDLE_ID:-com.arturberkovics.kite}"); else SIGN=(CODE_SIGNING_ALLOWED=NO); fi
           # KITE_DEVICE=<udid>: build for that connected device and register it with the team if needed.
           if [ -n "${KITE_DEVICE:-}" ]; then DEST="id=$KITE_DEVICE"; SIGN+=(-allowProvisioningDeviceRegistration); else DEST='generic/platform=iOS'; fi
           xcodebuild "${COMMON[@]}" -configuration Release -destination "$DEST" "${SIGN[@]}" build ;;
  test)    shift; TEST_RUNNER_KITE_SHOTS="${KITE_SHOTS:-/tmp/kite-shots}" xcodebuild "${COMMON[@]}" -configuration Debug \
             -destination "platform=iOS Simulator,${KITE_SIM_SPEC:-name=${KITE_SIM:-iPhone 17 Pro}}" test "$@" ;;
  *) echo "unknown mode $MODE" >&2; exit 64 ;;
esac
