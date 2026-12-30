import AppKit
import BlockerKit

// Kite's launch switches, before anything (the Chromium engine later replaces the process's argument list).
LaunchArguments.capture()
// Test runs: their output line by line, so a run that is stopped still shows how far it got.
if LaunchArguments.bool("KiteBackground") { setvbuf(stdout, nil, _IOLBF, 0) }

// `Kite --kite-engine-probe <framework>`: checks a downloaded engine loads and starts (EngineProbe), then exits.
EngineProbe.runIfRequested()

// `Kite --blockerkit-worker …`: the ad blocker's short-lived worker (list compiles, filter
// updates); does its job and exits before any app state is touched (BlockerKit/RuleWorker.swift).
BlockerWorker.runIfRequested()

// A Chromium child process (renderer, GPU, network …) started from Kite's executable: Chromium only.
ChromiumBoot.runChildIfNeeded()

// Tests/benchmarks with their own data folder get their own user defaults.
IsolatedDefaults.installIfNeeded()

// `Kite --mcp-stdio`: stdio MCP bridge to the running browser (see docs/agent-api.md).
if CommandLine.arguments.dropFirst().first == "--mcp-stdio" { StdioBridge.run() }

// 0.1.6 moved Kite to a new bundle identifier: bring over its preferences and website data once.
MainActor.assumeIsolated { IdentifierMigration.runIfNeeded() }

// Symbol masks, the font list and a LaunchServices query, on another core while AppKit starts.
LaunchWarmup.start(headless: AgentHeadless.requested)
MainActor.assumeIsolated {
    // Read the session and bookmarks while AppKit starts.
    if !AgentHeadless.requested {
        SessionStore.prefetch()
        BookmarkStore.prefetch()
    }
    Bench.mark("main")
    Bench.pauseForProfilerIfRequested()
    if !AgentHeadless.requested { LaunchWarmup.startWebKit() }   // before AppKit's own start
    // Engine mode Chromium or Automatic with the engine installed: Chromium runs the app from here and never
    // returns (docs/chromium-engine.md, "Loading"); Kite's delegate takes over when the engine has started.
    ChromiumBoot.runIfNeeded { AppDelegate() }
    let app = KiteApplication.shared   // see App/KiteApplication.swift
    Bench.measureStallsIfRequested()
    let delegate = AppDelegate()
    app.delegate = delegate
    // Headless (`--headless`) and background test runs: no Dock icon or menu bar from the start.
    app.setActivationPolicy(AgentHeadless.requested || AppDelegate.isTestBackground ? .accessory : .regular)
    withExtendedLifetime(delegate) { app.run() }
}
