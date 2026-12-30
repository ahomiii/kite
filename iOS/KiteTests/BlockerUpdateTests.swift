import XCTest
@testable import Kite

/// NETWORK: a real filter-list update in the app process (download, conversion, compile,
/// swap), with its memory before / after / after relief. Skipped unless the test runner
/// gets `KITE_NETWORK_TESTS=1` (`TEST_RUNNER_KITE_NETWORK_TESTS=1 scripts/ios-build.sh test …`).
@MainActor
final class BlockerUpdateTests: XCTestCase {
    func testOnlineUpdateInProcess() async throws {
        guard ProcessInfo.processInfo.environment["KITE_NETWORK_TESTS"] == "1" else {
            throw XCTSkip("network test (KITE_NETWORK_TESTS=1)")
        }
        let blocker = WebEngine.shared.blocker
        await blocker.whenSettled()
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        await TestBrowser.load(tab, html: BlockerPageTests.adPage, as: "https://www.kite-update-test.example/")
        let before = BlockerBridge.footprint()
        let started = Date()
        // Pages keep their lists while the update compiles: count blocks during it.
        var blockedDuring = 0
        let probe = Task { @MainActor in
            while !Task.isCancelled {
                await TestBrowser.load(tab, html: BlockerPageTests.adPage, as: "https://www.kite-update-test.example/?\(UUID().uuidString)", settle: 0.2)
                blockedDuring = max(blockedDuring, tab.blockedCount)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let outcome = await blocker.checkForUpdates(force: true)
        probe.cancel()
        let seconds = Date().timeIntervalSince(started)
        await TestBrowser.wait(timeout: 10) { blocker.memory.last("update-\(BlockerBridge.describe(outcome))-after-relief") != nil }
        let after = BlockerBridge.footprint()
        print(String(format: "KITE_BLOCKER_MEASURE update outcome %@ in %.1f s", BlockerBridge.describe(outcome), seconds))
        print(String(format: "KITE_BLOCKER_MEASURE update footprint before %.1f MB, after %.1f MB, peak %.1f MB", before.current, after.current, after.peak))
        for entry in blocker.memory.entries where entry.label.hasPrefix("update") {
            print(String(format: "KITE_BLOCKER_MEASURE memory %@ %.1f MB (peak %.1f MB)%@", entry.label, entry.footprint, entry.peak,
                         entry.note.map { " \($0)" } ?? ""))
        }
        for entry in blocker.reliefLog where entry.label.hasPrefix("update") || entry.label.hasPrefix("compiled") || entry.label.hasPrefix("engine") {
            print(String(format: "KITE_BLOCKER_MEASURE relief %@ %.1f → %.1f MB", entry.label, entry.before, entry.after))
        }
        print("KITE_BLOCKER_MEASURE blocked on the probe page during the update: \(blockedDuring)")
        if case .failed(let message) = outcome { XCTFail("update failed: \(message)") }
        XCTAssertGreaterThanOrEqual(blockedDuring, 3, "the previous lists kept blocking while the update ran")
        await TestBrowser.load(tab, html: BlockerPageTests.adPage, as: "https://www.kite-update-test.example/after")
        XCTAssertGreaterThanOrEqual(tab.blockedCount, 3, "and the new lists block")
    }
}
