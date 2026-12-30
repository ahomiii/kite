import XCTest
import WebKit
@testable import Kite

/// View Page Source, Save as Web Archive, Copy Link as Markdown, Picture in Picture and the
/// reload options, on loopback pages in the app's window.
@MainActor
final class PageToolsTests: XCTestCase {
    private var server: HeaderServer!
    private var tabs: [Tab] = []

    override func setUp() async throws {
        server = try HeaderServer()
        try await server.start()
    }

    override func tearDown() async throws {
        tabs.forEach(TestBrowser.close)
        tabs = []
        server.stop()
    }

    private func open(_ path: String, _ html: String) async throws -> Tab {
        server.html(path, html)
        let tab = try await TestBrowser.openTab()
        tabs.append(tab)
        let loaded = await TestBrowser.load(tab, URL(string: server.base + path)!)
        XCTAssertTrue(loaded)
        return tab
    }

    func testSourceIsWhatTheServerSent() async throws {
        let html = "<!doctype html><title>src</title><p id=a>original</p><script>document.getElementById('a').textContent = 'changed by script'</script>"
        let tab = try await open("/source", html)
        let changed = await TestBrowser.js(tab, "return document.getElementById('a').textContent")
        XCTAssertEqual(changed, "changed by script")
        _ = await TestBrowser.js(tab, "document.cookie = 'kite=source'; return 1")
        let source = await withCheckedContinuation { done in PageSource.source(of: tab.webView!) { done.resume(returning: $0) } }
        XCTAssertEqual(source, html, "the HTML as sent, not the live document")
        XCTAssertEqual(server.requestCount("/source"), 2, "asked once more for the source")
        XCTAssertEqual(server.headers("/source")?["cookie"], "kite=source", "with the tab's cookies")
    }

    func testHighlightColoursTagsAndValues() {
        let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let text = "<a href=\"x\">hi</a><!-- note --><p>kite's line</p>"
        let styled = PageSource.highlighted(text, font: font)
        let plain = styled.attribute(.foregroundColor, at: (text as NSString).range(of: "hi").location, effectiveRange: nil) as? UIColor
        let tag = styled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        let value = styled.attribute(.foregroundColor, at: (text as NSString).range(of: "\"x\"").location, effectiveRange: nil) as? UIColor
        XCTAssertEqual(plain, .label)
        let apostrophe = styled.attribute(.foregroundColor, at: (text as NSString).range(of: "s line").location, effectiveRange: nil) as? UIColor
        XCTAssertEqual(apostrophe, .label, "an apostrophe in text starts no value")
        XCTAssertNotEqual(tag, .label)
        XCTAssertNotEqual(value, tag)
        XCTAssertEqual(styled.attribute(.font, at: 3, effectiveRange: nil) as? UIFont, font)
    }

    func testSourceViewerIsSelectableAndSearchable() {
        let viewer = PageSourceViewController(url: URL(string: "https://kite.test/"))
        viewer.loadViewIfNeeded()
        let textView = viewer.view.subviews.compactMap { $0 as? UITextView }.first
        XCTAssertNotNil(textView)
        XCTAssertEqual(textView?.isEditable, false)
        XCTAssertEqual(textView?.isSelectable, true)
        XCTAssertEqual(textView?.isFindInteractionEnabled, true)
    }

    func testSaveWebArchive() async throws {
        let tab = try await open("/archive", "<!doctype html><title>Archive Me</title><p>kept</p>")
        let file = await withCheckedContinuation { done in Share.saveWebArchive(tab, in: nil) { done.resume(returning: $0) } }
        let url = try XCTUnwrap(file)
        defer { if let item = Downloads.shared.items.first(where: { $0.fileURL == url }) { Downloads.shared.remove(item, deleteFile: true) } }
        XCTAssertEqual(url.pathExtension, "webarchive")
        XCTAssertEqual(url.deletingPathExtension().lastPathComponent, "Archive Me")
        let archive = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        let main = (archive?["WebMainResource"] as? [String: Any])?["WebResourceData"] as? Data
        XCTAssertTrue(String(decoding: main ?? Data(), as: UTF8.self).contains("<p>kept</p>"))
    }

    func testMarkdownLink() {
        let url = URL(string: "https://kite.test/a")!
        XCTAssertEqual(Share.markdownLink(title: "Kites [and] more", url: url), "[Kites \\[and\\] more](https://kite.test/a)")
        XCTAssertEqual(Share.markdownLink(title: "", url: url), "[kite.test](https://kite.test/a)")
    }

    func testPageMenuHasTheNewTools() async throws {
        let tab = try await open("/menu", "<!doctype html><title>Menu</title><p>hi</p>")
        let browser = try await TestBrowser.browser()
        func titles(_ element: UIMenuElement) -> [String] {
            if let menu = element as? UIMenu { return menu.children.flatMap(titles) }
            return [(element as? UIAction)?.title].compactMap { $0 }
        }
        let all = titles(PageMenu.menu(for: tab, in: browser))
        XCTAssertTrue(all.contains("View Page Source"), "\(all)")
        // Safari's place for saving and copying: the share sheet.
        let shared = Share.activities(for: tab, in: browser).compactMap(\.activityTitle)
        for title in ["Copy Link as Markdown", "Save as Web Archive", "Save as PDF", "Print"] {
            XCTAssertTrue(shared.contains(title), "\(title) in \(shared)")
            XCTAssertFalse(all.contains(title), "\(title) also in the page menu")
        }
        let reload = ReloadOptions.elements(for: tab).compactMap { ($0 as? UIAction)?.title }
        XCTAssertTrue(reload.contains("Reload From Origin"))
    }

    func testPictureInPictureOnlyWithVideo() async throws {
        let plain = try await open("/novideo", "<!doctype html><p>no video</p>")
        var state = await withCheckedContinuation { done in FeatureWorld.run(PagePictureInPicture.stateScript, in: plain.webView!) { done.resume(returning: $0 as? String) } }
        XCTAssertEqual(state, "none")
        let video = try await open("/video", "<!doctype html><video width=320 height=180 muted playsinline></video>")
        state = await withCheckedContinuation { done in FeatureWorld.run(PagePictureInPicture.stateScript, in: video.webView!) { done.resume(returning: $0 as? String) } }
        XCTAssertEqual(state, "inline")
    }

    func testReloadWithoutContentBlockersIsOneLoadOnly() async throws {
        let tab = try await open("/blocked", "<!doctype html><p>page</p>")
        server.html("/next", "<!doctype html><p>next</p>")
        let controller = tab.webView!.configuration.userContentController
        let withBlocker = controller.userScripts.count
        ReloadOptions.reloadWithoutBlockers(tab)
        XCTAssertTrue(ReloadOptions.isWithoutBlockers(tab))
        await TestBrowser.waitForLoad(tab, settle: 0.2) { $0?.path == "/blocked" }
        if Preferences.shared.adBlocking { XCTAssertLessThan(controller.userScripts.count, withBlocker, "the blocker's scripts are off for this load") }
        XCTAssertTrue(ReloadOptions.isWithoutBlockers(tab))
        await TestBrowser.load(tab, URL(string: server.base + "/next")!)
        XCTAssertFalse(ReloadOptions.isWithoutBlockers(tab), "the next page is blocked again")
        XCTAssertEqual(controller.userScripts.count, withBlocker)
    }
}
