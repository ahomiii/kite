import XCTest
@testable import Kite

@MainActor
final class FaviconStoreTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = temporaryFolder()
        StubURLProtocol.reset()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testDownscalesAndRejectsTrackingPixels() throws {
        let big = try XCTUnwrap(FaviconStore.downscaledPNG(pngData(size: 512), maxPixels: 120))
        let image = try XCTUnwrap(UIImage(data: big))
        XCTAssertEqual(image.size.width * image.scale, 120)
        let small = try XCTUnwrap(FaviconStore.downscaledPNG(pngData(size: 32), maxPixels: 120))
        XCTAssertEqual(UIImage(data: small)!.size.width, 32, "small icons are never scaled up")
        XCTAssertNil(FaviconStore.downscaledPNG(pngData(size: 1), maxPixels: 120))
        XCTAssertNil(FaviconStore.downscaledPNG(Data("<html>".utf8), maxPixels: 120))
    }

    func testFileHost() {
        XCTAssertEqual(FaviconStore.fileHost(URL(string: "https://www.Apple.com/x")), "apple.com")
        XCTAssertNil(FaviconStore.fileHost(URL(string: "file:///etc/passwd")))
        XCTAssertNil(FaviconStore.fileHost(URL(string: "about:blank")))
    }

    func testDiskCacheThenMemory() throws {
        let store = FaviconStore(folder: folder, session: StubURLProtocol.session())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(FaviconStore.downscaledPNG(pngData(size: 64), maxPixels: 120)).write(to: folder.appendingPathComponent("disk.example.png"))
        let loaded = expectation(description: "disk")
        store.icon(for: URL(string: "https://www.disk.example/page")!, fetch: false) { image in
            XCTAssertNotNil(image)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
        // Now in memory: answered synchronously.
        XCTAssertNotNil(store.cachedIcon(for: URL(string: "https://disk.example/other")))
        var sync = false
        store.icon(for: URL(string: "https://disk.example/")!) { _ in sync = true }
        XCTAssertTrue(sync)
        XCTAssertTrue(StubURLProtocol.requested.isEmpty)
    }

    func testNetworkFallbackOncePerHostAndStored() throws {
        let store = FaviconStore(folder: folder, session: StubURLProtocol.session())
        StubURLProtocol.set("https://net.example/favicon.ico", data: pngData(size: 48))   // touch icon 404s, .ico works
        let fetched = expectation(description: "network")
        store.icon(for: URL(string: "https://net.example/a/b")!) { image in
            XCTAssertNotNil(image)
            fetched.fulfill()
        }
        wait(for: [fetched], timeout: 5)
        XCTAssertEqual(StubURLProtocol.requested.map(\.path), ["/apple-touch-icon.png", "/favicon.ico"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("net.example.png").path))

        // A host without icons is tried once per session.
        let none = expectation(description: "none")
        store.icon(for: URL(string: "https://none.example/")!) { image in XCTAssertNil(image); none.fulfill() }
        wait(for: [none], timeout: 5)
        let count = StubURLProtocol.requested.count
        let again = expectation(description: "again")
        store.icon(for: URL(string: "https://none.example/")!) { image in XCTAssertNil(image); again.fulfill() }
        wait(for: [again], timeout: 5)
        XCTAssertEqual(StubURLProtocol.requested.count, count)

        store.clear()
        store.flush()
        XCTAssertNil(store.cachedIcon(for: URL(string: "https://net.example/")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("net.example.png").path))
    }

    func testIconScriptPicksTouchIcons() async throws {
        let webView = WKWebViewHarness.make()
        let html = """
        <link rel="icon" href="/small.png" sizes="16x16">
        <link rel="apple-touch-icon" href="/touch.png">
        <link rel="icon" href="/vector.svg" type="image/svg+xml">
        <link rel="icon" href="data:image/png;base64,AAAA">
        """
        try await WKWebViewHarness.load(html, baseURL: URL(string: "https://icons.example/")!, in: webView)
        let result = try await webView.evaluateJavaScript(FaviconStore.iconScript, in: nil, contentWorld: .defaultClient) as? [String]
        XCTAssertEqual(result, ["https://icons.example/touch.png", "https://icons.example/small.png"])
    }
}
