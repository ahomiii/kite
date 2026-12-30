import XCTest
import WebKit
@testable import Kite

/// A running download holds a background task; when iOS ends the background time it stops
/// with its resume data as Paused, and Resume starts it again.
@MainActor
final class DownloadsBackgroundTests: XCTestCase {
    func testBackgroundTaskAndPause() async throws {
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        server.file("/big.bin", Data(repeating: 7, count: 256 * 1024), stall: true)
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        Downloads.shared.start(URL(string: server.base + "/big.bin")!, in: tab)
        let started = await TestBrowser.wait {
            Downloads.shared.items.contains { $0.source?.path == "/big.bin" && $0.isActive && $0.received > 0 }
        }
        XCTAssertTrue(started, "download running")
        let item = try XCTUnwrap(Downloads.shared.items.last { $0.source?.path == "/big.bin" })
        defer { Downloads.shared.remove(item, deleteFile: true) }
        XCTAssertTrue(Downloads.shared.holdsBackgroundTask, "a background task while it runs")

        Downloads.shared.backgroundTimeEnded()
        let paused = await TestBrowser.wait { item.state == .paused }
        XCTAssertTrue(paused, "stopped as Paused, not failed")
        XCTAssertFalse(Downloads.shared.holdsBackgroundTask, "the task ends with it")

        let cell = DownloadCell(style: .default, reuseIdentifier: nil)
        cell.show(item)
        let button = cell.contentView.subviews.first?.subviews.compactMap { $0 as? UIButton }.first
        XCTAssertEqual(button?.accessibilityLabel, "Resume download")

        Downloads.shared.retry(item)
        let resumed = await TestBrowser.wait {
            Downloads.shared.items.contains { $0.source?.path == "/big.bin" && $0.isActive }
        }
        XCTAssertTrue(resumed, "Resume starts it again")
        for running in Downloads.shared.items where running.source?.path == "/big.bin" && running.isActive {
            Downloads.shared.cancel(running)
        }
        await TestBrowser.wait { !Downloads.shared.items.contains { $0.isActive } }
        for leftover in Downloads.shared.items where leftover.source?.path == "/big.bin" { Downloads.shared.remove(leftover, deleteFile: true) }
    }
}
