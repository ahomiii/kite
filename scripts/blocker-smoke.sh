#!/bin/bash
# Builds BlockerKit + its WebKit smoke test in release and runs it against a fresh
# Application Support folder: first launch (compiles the lists), warm launch (looks
# them up), then three scenarios in their own folders: downloaded lists older than the
# bundled ones, a downloaded list with a rule WebKit refuses, and a compiled list left
# by an earlier rule set (it must block while the new ones compile). Offline except one
# harmless allowed request (cdn.segment.com 404) whose block decision is checked.
# `--update` (NETWORK) adds a run that downloads every catalog list, converts,
# hot-swaps and re-checks them (~500 MB peak RAM), and a launch on the downloads.
#
#   bash scripts/blocker-smoke.sh [--update]
#
# Headless: the test app uses the .prohibited activation policy and never puts a
# web view in a window, so nothing appears on screen.
# Uses its own package (.build-blocker/pkg, symlinks to Sources/ThirdParty/Tests)
# and scratch path (.build-blocker/build), so it never touches the root
# Package.swift or other builds. Heavy: run it on its own.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/blocker-package.sh"

echo "== Building BlockerKitSmoke (release)"
BIN="$(blocker_build BlockerKitSmoke)"
[ -x "$BIN" ] || { echo "build failed"; exit 1; }

SUPPORT="$(mktemp -d)"
trap 'rm -rf "$SUPPORT"' EXIT
status=0
echo "== Run 1: first launch"
"$BIN" --support "$SUPPORT" --resources "$ROOT/Resources/Blocker" || status=1
echo "== Run 2: warm launch"
"$BIN" --support "$SUPPORT" --resources "$ROOT/Resources/Blocker" || status=1
echo "== Run 2b: first launch without the worker process (in-process fallback)"
"$BIN" --support "$SUPPORT/no-worker" --resources "$ROOT/Resources/Blocker" --no-worker || status=1
for scenario in stale-download bad-rule previous-lists; do
    echo "== Scenario: $scenario"
    "$BIN" --support "$SUPPORT/$scenario" --resources "$ROOT/Resources/Blocker" --scenario "$scenario" || status=1
done
if [ "${1:-}" = "--update" ]; then
    echo "== Run 3: online update"
    "$BIN" --support "$SUPPORT" --resources "$ROOT/Resources/Blocker" --update || status=1
    echo "== Run 4: launch with downloaded lists"
    "$BIN" --support "$SUPPORT" --resources "$ROOT/Resources/Blocker" || status=1
fi
exit $status
