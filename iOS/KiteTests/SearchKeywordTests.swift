import XCTest
@testable import Kite

/// The Mac's search keywords in the address field, and Kagi as a search engine.
final class SearchKeywordTests: XCTestCase {
    func testKeywordsOpenTheirEngine() {
        XCTAssertEqual(AddressInput.url(for: ":g cats", engine: .duckDuckGo)?.absoluteString, "https://www.google.com/search?q=cats")
        XCTAssertEqual(AddressInput.url(for: ":w Ada Lovelace")?.absoluteString,
                       "https://en.wikipedia.org/wiki/Special:Search?search=Ada%20Lovelace")
        XCTAssertEqual(AddressInput.url(for: ":d a&b")?.absoluteString, "https://duckduckgo.com/?q=a%26b")
        XCTAssertEqual(AddressInput.url(for: "  :K kite  ")?.host, "kagi.com", "keyword is case-insensitive, text trimmed")
        XCTAssertEqual(AddressInput.url(for: ":yt wind")?.host, "www.youtube.com")
    }

    func testNotAKeyword() {
        // Unknown keyword, no query, no colon: an ordinary search.
        XCTAssertEqual(AddressInput.url(for: ":zz cats", engine: .bing)?.host, "www.bing.com")
        XCTAssertEqual(AddressInput.url(for: ":g", engine: .bing)?.host, "www.bing.com")
        XCTAssertEqual(AddressInput.url(for: "g cats", engine: .bing)?.host, "www.bing.com")
        XCTAssertEqual(AddressInput.url(for: "apple.com")?.absoluteString, "https://apple.com")
    }

    func testKagi() {
        XCTAssertTrue(SearchEngine.allCases.contains(.kagi))
        XCTAssertEqual(SearchEngine.kagi.name, "Kagi")
        XCTAssertEqual(SearchEngine.kagi.searchURL(for: "kite fly").absoluteString, "https://kagi.com/search?q=kite%20fly")
        XCTAssertEqual(SearchEngine.kagi.suggestURL(for: "kite")?.absoluteString, "https://kagi.com/api/autosuggest?q=kite")
    }
}
