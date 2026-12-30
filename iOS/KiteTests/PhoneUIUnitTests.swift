import XCTest
@testable import Kite

@MainActor
final class PhoneUIUnitTests: XCTestCase {
    func testInlineCompletion() {
        let apple = URL(string: "https://www.apple.com/")!
        XCTAssertEqual(PhoneAddressPill.completion(for: "app", url: apple), "le.com")
        XCTAssertEqual(PhoneAddressPill.completion(for: "www.ap", url: apple), "ple.com")
        XCTAssertEqual(PhoneAddressPill.completion(for: "APP", url: apple), "le.com")
        XCTAssertNil(PhoneAddressPill.completion(for: "apple.com", url: apple), "nothing left to complete")
        XCTAssertNil(PhoneAddressPill.completion(for: "goo", url: apple))
        XCTAssertNil(PhoneAddressPill.completion(for: "app store", url: apple), "searches are not completed")
        // Typing into the path completes the path.
        let docs = URL(string: "https://developer.apple.com/documentation")!
        XCTAssertEqual(PhoneAddressPill.completion(for: "developer.apple.com/do", url: docs), "cumentation")
        XCTAssertEqual(PhoneAddressPill.completion(for: "dev", url: docs), "eloper.apple.com")
    }

    func testTileColorsAreStable() {
        XCTAssertEqual(SiteIconView.colorIndex(for: "apple.com"), SiteIconView.colorIndex(for: "www.apple.com"))
        XCTAssertEqual(SiteIconView.colorIndex(for: "Apple.com"), SiteIconView.colorIndex(for: "apple.com"))
        XCTAssertTrue((0..<SiteIconView.palette.count).contains(SiteIconView.colorIndex(for: "example.org")))
    }

    func testDisplayName() {
        XCTAssertEqual(SiteIconView.displayName(url: URL(string: "https://www.bbc.com/news"), title: "BBC"), "bbc.com")
        XCTAssertEqual(SiteIconView.displayName(url: URL(string: "https://m.youtube.com"), title: ""), "youtube.com")
        XCTAssertEqual(SiteIconView.displayName(url: nil, title: "Start"), "Start")
    }

    /// The page moves as a card with the display's own corners (the tab overview's zoom, the
    /// tab swipe); a window smaller than the screen falls back to the estimate.
    func testPageCornerRadiusIsTheDisplays() throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let radius = Design.pageCornerRadius(in: window)
        if UIDevice.current.userInterfaceIdiom == .phone, window.safeAreaInsets.bottom > 0 {
            XCTAssertGreaterThan(radius, 38, "the display's radius (an iPhone 17 Pro: 62 pt), not the old 38 pt estimate")
        }
        XCTAssertEqual(Design.pageCornerRadius(in: nil), 0)
    }

    func testOverviewColumns() {
        XCTAssertEqual(TabOverviewController.columns(for: 402), 2)   // iPhone portrait
        XCTAssertEqual(TabOverviewController.columns(for: 874), 4)   // iPhone landscape
        XCTAssertEqual(TabOverviewController.columns(for: 834), 4)   // iPad 11" portrait
        XCTAssertEqual(TabOverviewController.columns(for: 1194), 5)  // iPad landscape
        XCTAssertEqual(TabOverviewController.columns(for: 600), 3)   // iPad split
    }

    func testSuggestionHighlight() {
        let search = SuggestionCell.highlight("kite browser", typed: "kite", bold: true)
        XCTAssertEqual(search.string, "kite browser")
        let typedFont = search.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        let restFont = search.attribute(.font, at: 6, effectiveRange: nil) as? UIFont
        XCTAssertNotEqual(typedFont, restFont, "the completion part is bold")
    }

    func testKiteMarkImage() {
        let image = StartPageMark.image(size: 30)
        XCTAssertEqual(image.size, CGSize(width: 30, height: 30))
        XCTAssertEqual(image.renderingMode, .alwaysTemplate)
    }
}
