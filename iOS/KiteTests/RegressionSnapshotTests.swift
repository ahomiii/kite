import WebKit
import XCTest
@testable import Kite

/// Bugs fixed in the pictures of pages (tab overview, tab swipe) and in what covers a page
/// until it has painted.
@MainActor
final class RegressionSnapshotTests: RegressionWindowTestCase {
    private let red = "<title>Red</title><body style='background:#ff0000'><p>red"
    private let blue = "<title>Blue</title><body style='background:#0000ff'><p>blue"

    /// The colour in the middle of `tab`'s picture (nil: no picture).
    private func color(_ tab: Tab) -> [CGFloat]? {
        guard let image = tab.snapshot?.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        return pixel.prefix(3).map { CGFloat($0) / 255 }
    }

    private func pictured(_ tab: Tab, _ wanted: [CGFloat], within timeout: TimeInterval) async -> Bool {
        await TestBrowser.wait(timeout: timeout) { self.color(tab).map { zip($0, wanted).allSatisfy { abs($0 - $1) < 0.15 } } ?? false }
    }

    /// `tab`'s page is drawn on screen: a picture taken now has its colour.
    private func drawn(_ tab: Tab, _ wanted: [CGFloat]) async -> Bool {
        for _ in 0..<40 {
            await withCheckedContinuation { done in TabSnapshots.capture(tab) { done.resume() } }
            if await pictured(tab, wanted, within: 0.1) { return true }
        }
        return false
    }

    private func server() async throws -> PredictServer {
        let server = try PredictServer()
        try await server.start()
        addTeardownBlock { server.stop() }
        return server
    }

    /// A page out of the window snapshots blank: it has to stay until its picture is taken.
    func testAPageJustLeftHasItsPicture() async throws {
        let browser = try makeBrowser()
        let tab = await show(red, in: browser)
        let onScreen = await drawn(tab, [1, 0, 0])
        XCTAssertTrue(onScreen)
        tab.snapshot = nil
        browser.store.open(URL(string: "about:blank#next"), select: true)
        let taken = await pictured(tab, [1, 0, 0], within: 10)
        XCTAssertTrue(taken, "\(String(describing: color(tab)))")
        let gone = await TestBrowser.wait(timeout: 8) { tab.webView?.superview == nil }
        XCTAssertTrue(gone, "then the page leaves the window")
    }

    /// Slow pages (an ad that never comes) had no picture: only finished ones were taken.
    func testAPaintedPageStillLoadingHasItsPicture() async throws {
        let server = try await server()
        server.html("/slow", "<body style='background:#ff0000'>text<img src='/never'>")
        server.html("/never", "", delay: 20)
        let browser = try makeBrowser()
        let tab = browser.store.open(server.url("/slow"), select: true)
        let painted = await TestBrowser.wait(timeout: 15) { tab.webView.map { PageCover.hasPainted($0) } ?? false }
        XCTAssertTrue(painted)
        XCTAssertTrue(tab.isLoading)
        XCTAssertTrue(tab.title.isEmpty)
        await spin(0.8)   // its first layout is on screen
        browser.store.open(URL(string: "about:blank#next"), select: true)
        let taken = await pictured(tab, [1, 0, 0], within: 10)
        XCTAssertTrue(taken, "\(String(describing: color(tab)))")
    }

    /// A page left before it drew anything had a blank card instead of its site's tile.
    func testAPageThatHasNotPaintedHasNoPicture() async throws {
        let server = try await server()
        // WebKit draws nothing before the style sheet is there.
        server.html("/late", "<link rel=stylesheet href='/style'><body style='background:#ff0000'><p>late")
        server.html("/style", "", delay: 20)
        let browser = try makeBrowser()
        let tab = browser.store.open(server.url("/late"), select: true)
        let asked = await TestBrowser.wait(timeout: 15) { server.hits("/style") == 1 && tab.isLoading }
        XCTAssertTrue(asked)
        await spin(0.3)
        XCTAssertEqual(tab.webView.map { PageCover.hasPainted($0) }, false)
        browser.store.open(URL(string: "about:blank#next"), select: true)
        await spin(0.5)
        XCTAssertNil(tab.snapshot)
    }

    /// The page on screen kept no picture, or the one of the page before.
    func testThePageOnScreenIsPicturedAfterEachLoad() async throws {
        let browser = try makeBrowser()
        let tab = await show(red, in: browser)
        for (html, color) in [(red, [1, 0, 0]), (blue, [0, 0, 1])] as [(String, [CGFloat])] {
            // On a busy Mac the page may be drawn after its picture's moment: the next load's then.
            var taken = false
            for attempt in 0..<4 where !taken {
                await TestBrowser.load(tab, html: html, as: "https://page.example/\(attempt)", settle: 0)
                taken = await pictured(tab, color, within: 2.5)
            }
            XCTAssertTrue(taken, "after it loaded: \(String(describing: self.color(tab)))")
        }
    }

    /// Folding left the picture in the old display's shape.
    func testAFoldTakesTheCurrentPagesPictureAgain() async throws {
        let browser = try makeBrowser(Self.phoneSize)
        let tab = await show(red, in: browser)
        let onScreen = await drawn(tab, [1, 0, 0])
        XCTAssertTrue(onScreen)
        await spin(0.7)   // the picture after the load is taken too
        XCTAssertGreaterThan(tab.snapshot?.size.height ?? 0, tab.snapshot?.size.width ?? 0)
        resize(browser, to: Self.wideSize)
        let retaken = await TestBrowser.wait(timeout: 8) { (tab.snapshot?.size.width ?? 0) > (tab.snapshot?.size.height ?? 0) }
        XCTAssertTrue(retaken, "\(tab.snapshot?.size ?? .zero)")
    }

    /// A typed address left a blank page until the first paint; the start page stays over it.
    func testTheStartPageStaysUntilTheFirstPaint() async throws {
        let server = try await server()
        server.html("/page", red, delay: 0.6)
        let browser = try makeBrowser()
        let tab = try XCTUnwrap(browser.store.selected)
        XCTAssertNotNil(browser.startPage)
        browser.navigate(server.url("/page").absoluteString)
        XCTAssertNotNil(tab.webView)
        XCTAssertTrue(browser.pageContainer.subviews.last === browser.startPage?.view, "over the page that hasn't painted")
        await spin(0.3)
        XCTAssertNotNil(browser.startPage)
        let uncovered = await TestBrowser.wait(timeout: 10) { browser.startPage == nil }
        XCTAssertTrue(uncovered, "gone once it paints")
    }

    /// The same for a restored tab: its picture covers the page until it paints.
    func testARestoredTabShowsItsPictureUntilTheFirstPaint() async throws {
        let server = try await server()
        server.html("/restored", blue, delay: 0.6)
        let browser = try makeBrowser()
        let tab = browser.store.open(server.url("/restored"), select: false)
        XCTAssertFalse(tab.hasWebView, "a record only, as after a launch")
        tab.snapshot = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 400)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 400))
        }
        browser.showStartPage(false)
        browser.store.select(tab)
        XCTAssertTrue(browser.pageContainer.subviews.last is UIImageView, "its picture over the page")
        let uncovered = await TestBrowser.wait(timeout: 10) { !browser.pageContainer.subviews.contains { $0 is UIImageView } }
        XCTAssertTrue(uncovered)
    }
}
