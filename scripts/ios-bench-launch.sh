#!/bin/bash
# Kite for iPhone / iPad: launch and page-load speed, through the test runner (KitePerfTests on
# the Bench configuration, a simulator). Prints medians [quartiles] of:
#   launch.start.*     launch to the start page: didFinishLaunching, featuresInstalled,
#                      engineStarted, windowVisible, viewDidAppear, firstFrame (ms since the
#                      process was created, so dyld counts)
#   launch.restored.*  launch into a restored 10-tab window, the selected tab a local page:
#                      + firstCommit, firstPaint (first visually non-empty layout), firstFinish
#   xctest.Duration_AppLaunch_s   XCTApplicationLaunchMetric (process start → responsive)
#   loads.*            (with --loads) typed address in a new tab with/without the spare web
#                      view, another site, same site, back, reload, a slept tab: ms to first
#                      paint / didFinish; pages delayed 80 ms by the test's server
# Usage: scripts/ios-bench-launch.sh [--loads] [--no-launch]
#   A/B: KITE_PERF_SAVE=base scripts/ios-bench-launch.sh   (on the old tree), then
#        KITE_PERF_BUILDS="base=$PWD/build/ios-perf-builds/base;kite=$PWD/build/ios-perf-builds/kite" KITE_PERF_ROUNDS=3 …
# See scripts/ios-bench-common.sh for the environment.
source "$(dirname "$0")/ios-bench-common.sh"
TESTS=(testLaunchStartPage testLaunchRestored testLaunchMetric)
for arg in "$@"; do
  case "$arg" in
    --loads) TESTS+=(testPageLoads) ;;
    --no-launch) TESTS=("${TESTS[@]/testLaunch*}") ;;
  esac
done
# KITE_PERF_TESTS="testA testB": run only these.
run_tests ${KITE_PERF_TESTS:-${TESTS[@]}}
