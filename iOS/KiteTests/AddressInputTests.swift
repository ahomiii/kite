import XCTest
@testable import Kite

final class AddressInputTests: XCTestCase {
    func testURLs() {
        XCTAssertEqual(AddressInput.directURL("apple.com")?.absoluteString, "https://apple.com")
        XCTAssertEqual(AddressInput.directURL("https://x.org/a?b")?.absoluteString, "https://x.org/a?b")
        XCTAssertEqual(AddressInput.directURL("localhost:8080")?.absoluteString, "http://localhost:8080")
        XCTAssertEqual(AddressInput.directURL("192.168.1.1")?.absoluteString, "http://192.168.1.1")
        XCTAssertNil(AddressInput.directURL("hello world"))
        XCTAssertNil(AddressInput.directURL("swift"))
        XCTAssertNil(AddressInput.directURL("file.txt1"))
    }

    func testSearch() {
        XCTAssertEqual(AddressInput.url(for: "kite browser", engine: .duckDuckGo)?.host, "duckduckgo.com")
    }
}
