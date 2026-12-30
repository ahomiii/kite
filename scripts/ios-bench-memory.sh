#!/bin/bash
# Kite for iPhone / iPad: memory and idle CPU, through the test runner (KitePerfTests on the
# Bench configuration, a simulator). Prints medians of:
#   memory<N>.<phase>.app / .web / .gpu / .network   MB of phys_footprint: the app process,
#        the tabs' web content processes together, WebKit's GPU and networking processes;
#        N tabs of local pages (KITE_PERF_TABS, default 5), each shown once (tab overview
#        snapshots); phases: start, loaded, warning (after a memory warning), secondWarning,
#        slept (hidden tabs slept)
#   idle.page.* / idle.startPage.*   CPU ms and wakeups over 10 s at rest: a page on screen
#        with two background tabs, then the start page; lifecycleTimer = a timer is scheduled
#   xctest.Memory_Physical_kB / CPU …   XCTMemoryMetric / XCTCPUMetric of a launch
# (On the simulator WebKit's processes are Mac processes: the app reads them with
# proc_pid_rusage, see App/Bench.swift. Absolute numbers differ from a device; compare builds.)
# Usage: scripts/ios-bench-memory.sh [--no-idle] [--no-metric]; environment: ios-bench-common.sh
source "$(dirname "$0")/ios-bench-common.sh"
TESTS=(testMemory testIdle testLaunchMemoryMetric)
for arg in "$@"; do
  case "$arg" in
    --no-idle) TESTS=("${TESTS[@]/testIdle}") ;;
    --no-metric) TESTS=("${TESTS[@]/testLaunchMemoryMetric}") ;;
  esac
done
# KITE_PERF_TESTS="testA testB": run only these.
run_tests ${KITE_PERF_TESTS:-${TESTS[@]}}
