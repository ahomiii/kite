import XCTest
@testable import Kite

/// The blocker's start in this run of the app (the test host): on a fresh install the
/// lists compile in the app process (iOS has no worker process); later runs only look
/// them up. Prints `KITE_BLOCKER_MEASURE` lines (docs/ios-blocker.md). Runs first
/// (alphabetical order after AddressInputTests), so a first launch is still compiling.
@MainActor
final class BlockerLaunchTests: XCTestCase {
    private func report(_ name: String, _ value: Double, _ unit: String = "ms") {
        print(String(format: "KITE_BLOCKER_MEASURE %@ %.1f %@", name, value, unit))
    }

    /// A page loads while the lists compile (first launch): nothing waits for the blocker.
    func test1PageLoadsWhileListsCompile() async throws {
        let blocker = WebEngine.shared.blocker
        guard !blocker.isReady else {
            print("KITE_BLOCKER_MEASURE note warm launch: lists were ready before the first test")
            return
        }
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        let started = Date()
        let loaded = await TestBrowser.load(tab, html: "<!doctype html><title>first</title><p id=p>hello</p>",
                                            as: "https://first-launch.kite-test.example/", settle: 0)
        let milliseconds = Date().timeIntervalSince(started) * 1000
        report("first-launch page load while compiling", milliseconds)
        XCTAssertTrue(loaded, "a page loads while the lists compile")
        XCTAssertFalse(blocker.isReady && milliseconds > 3000, "the page did not wait for the compile")
    }

    func test2StartMetrics() async throws {
        let blocker = WebEngine.shared.blocker
        await blocker.whenSettled()
        // Let the relief after a compile run and log.
        let firstLaunch = blocker.metrics.compiledNativeLists > 0
        if firstLaunch || blocker.metrics.engineBuilt {
            await TestBrowser.wait(timeout: 10) { blocker.memory.last("startup-after-relief") != nil }
        }
        let metrics = blocker.metrics
        print("KITE_BLOCKER_MEASURE launch \(firstLaunch ? "first (compiled \(metrics.compiledNativeLists) lists)" : "warm (looked up)")")
        report("native lists ready after start()", metrics.nativeReadyMilliseconds)
        report("first list ready after start()", metrics.firstListReadyMilliseconds)
        report("advanced engine ready after start()", metrics.advancedReadyMilliseconds)
        report("native lookup total", metrics.nativeLookupMilliseconds)
        report("native decompress total", metrics.nativeDecompressMilliseconds)
        report("native compile total", metrics.nativeCompileMilliseconds)
        report("engine open", metrics.engineOpenMilliseconds)
        report("rules", Double(metrics.nativeRuleCount), "rules")
        report("lists", Double(metrics.nativeListCount), "lists")
        report("main thread max stall during start", blocker.startupMaxStallMilliseconds)
        report("main thread stall samples", Double(blocker.startupStallSamples), "samples")
        for entry in blocker.memory.entries {
            print(String(format: "KITE_BLOCKER_MEASURE memory %@ %.1f MB (peak %.1f MB)%@", entry.label, entry.footprint, entry.peak,
                         entry.note.map { " \($0)" } ?? ""))
        }
        for entry in blocker.reliefLog {
            print(String(format: "KITE_BLOCKER_MEASURE relief %@ %.1f → %.1f MB", entry.label, entry.before, entry.after))
        }
        XCTAssertTrue(blocker.isReady)
        XCTAssertGreaterThanOrEqual(metrics.nativeListCount, 3, "ads shards + cookie list")
        XCTAssertGreaterThan(metrics.nativeRuleCount, 150_000)
        if !firstLaunch {
            XCTAssertEqual(metrics.compiledNativeLists, 0, "a warm launch only looks the lists up")
            XCTAssertLessThan(metrics.nativeReadyMilliseconds, 3000, "(~0.5 s on the simulator; generous for a loaded machine)")
        }
        // While the lists compiled, the main thread kept running (debug builds measure it).
        if firstLaunch, blocker.startupStallSamples > 20 {
            XCTAssertLessThan(blocker.startupMaxStallMilliseconds, 400, "the compile never blocks the main thread for long")
        }
    }

    /// Warm path costs once everything is in place.
    func test3LookupCosts() async throws {
        let blocker = WebEngine.shared.blocker
        await blocker.whenSettled()
        var start = Date()
        for index in 0..<200 {
            _ = blocker.shouldAllowPopup(url: URL(string: "https://site\(index).example.com/p")!, opener: URL(string: "https://www.example.org/")!)
        }
        report("shouldAllowPopup avg", Date().timeIntervalSince(start) * 1_000_000 / 200, "µs")
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        let controller = tab.webView!.configuration.userContentController
        start = Date()
        for index in 0..<100 {
            blocker.prepareMainFrame(url: URL(string: "https://news\(index).example.com/article")!, in: controller)
        }
        report("prepareMainFrame avg (new sites)", Date().timeIntervalSince(start) * 1000 / 100)
        start = Date()
        for _ in 0..<100 {
            blocker.prepareMainFrame(url: URL(string: "https://www.youtube.com/watch?v=x")!, in: controller)
        }
        report("prepareMainFrame avg (revisit)", Date().timeIntervalSince(start) * 1000 / 100)
    }
}
