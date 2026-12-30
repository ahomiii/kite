import XCTest
@testable import Kite

/// Files from other apps: the declared types; copied into Kite and opened in a tab.
@MainActor
final class OpenFilesTests: XCTestCase {
    func testFileIsCopiedAndOpens() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Flight Notes.html")
        try "<!doctype html><title>Flight Notes</title><p>from Files</p>".write(to: file, atomically: true, encoding: .utf8)

        let copy = try XCTUnwrap(OpenFiles.openable(file))
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        XCTAssertNotEqual(copy, file)
        XCTAssertTrue(copy.path.hasPrefix(OpenFiles.folder.path))
        XCTAssertEqual(copy.lastPathComponent, "Flight Notes.html")
        XCTAssertEqual(OpenFiles.openable(URL(string: "https://kite.test/")!), URL(string: "https://kite.test/")!)

        let browser = try await TestBrowser.browser()
        browser.open(file: copy)
        let tab = try XCTUnwrap(browser.store.visibleTabs.last { $0.url == copy })
        defer { TestBrowser.close(tab) }
        let titled = await TestBrowser.wait { tab.title == "Flight Notes" }
        XCTAssertTrue(titled, "the file's page shows")
    }

    func testDeclaredDocumentTypes() {
        let info = Bundle.main.infoDictionary ?? [:]
        let types = (info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        for type in ["public.html", "com.apple.webarchive", "com.adobe.pdf", "public.plain-text", "public.image"] {
            XCTAssertTrue(types.contains(type), type)
        }
    }
}
