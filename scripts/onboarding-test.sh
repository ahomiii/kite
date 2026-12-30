#!/bin/bash
# Onboarding self-test (debug build): the welcome walk with the import fixtures and a
# stubbed default-browser call, then a second launch on the same data folder (it must
# not open again), light and dark. Screenshots of every step go to build/design/onboarding/.
# Exercises consent, browser-specific folder grants, profile import and both setup layouts.
# Never touches real browser data, the Keychain, the system's default browser, the pasteboard
# or any AI client's config (those go to a private pasteboard and a temporary home folder).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
K="${KITE_ONBOARDING_APP:-$ROOT/build/Kite.app}/Contents/MacOS/Kite"
SHOTS="${KITE_ONBOARDING_SHOTS:-$ROOT/build/design/onboarding}"
mkdir -p "$SHOTS"
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
COMMON=(-KiteBackground YES -KitePasswordStore memory -restoreSession NO -agentAPIEnabled NO -KiteOnboarding YES -KiteMuteAll YES
        -KiteOnboardingSelfTest YES -KiteImportFixtures "$ROOT/Tests/Fixtures/Import" -KiteOnboardingScreenshots "$SHOTS")
status=0
run() { "$K" "$@" 2>&1 | grep -v '^20[0-9][0-9]-' ; return "${PIPESTATUS[0]}"; }
echo "== first launch (light)";  run "${COMMON[@]}" -KiteDataDir "$D/light" -KiteAppearance light || status=1
echo "== second launch";         run "${COMMON[@]}" -KiteDataDir "$D/light" -KiteAppearance light -KiteOnboardingSecondLaunch YES || status=1
echo "== first launch (dark)";   run "${COMMON[@]}" -KiteDataDir "$D/dark" -KiteAppearance dark || status=1
[ $status -eq 0 ] && echo "ONBOARDING TEST: all passed" || echo "ONBOARDING TEST: FAILED"
exit $status
