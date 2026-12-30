import XCTest
@testable import Kite

final class LinkTrackingTests: XCTestCase {
    private func clean(_ string: String) -> String? {
        LinkTrackingProtection.cleaned(URL(string: string)!)?.absoluteString
    }

    func testStripsKnownParameters() {
        XCTAssertEqual(clean("https://example.com/a?utm_source=x&utm_medium=y&utm_campaign=z"), "https://example.com/a")
        XCTAssertEqual(clean("https://example.com/?fbclid=IwAR0abc"), "https://example.com/")
        XCTAssertEqual(clean("https://shop.example/p?id=7&gclid=Cj0K&color=red"), "https://shop.example/p?id=7&color=red")
        XCTAssertEqual(clean("https://news.example/story?mc_eid=123&mc_cid=456"), "https://news.example/story")
        XCTAssertEqual(clean("https://example.com/?msclkid=1&dclid=2&gbraid=3&wbraid=4&yclid=5&twclid=6&ttclid=7"), "https://example.com/")
        XCTAssertEqual(clean("https://example.com/?_hsenc=a&_hsmi=b&__hstc=c&__hssc=d&__hsfp=e&mkt_tok=f"), "https://example.com/")
        XCTAssertEqual(clean("https://www.instagram.com/p/x/?igshid=abc"), "https://www.instagram.com/p/x/")
    }

    /// The Mac's additions (Brave's list, 2026-12), HubSpot's camelCase name, and the two
    /// subscriber ids kept where an unsubscribe or e-mail view page needs them.
    func testNewerParametersAndUnsubscribePages() {
        XCTAssertEqual(clean("https://example.com/?_gl=1*abc*_ga*MTI&id=4"), "https://example.com/?id=4")
        XCTAssertEqual(clean("https://example.com/?hsCtaTracking=a%7Cb&x=1"), "https://example.com/?x=1")
        XCTAssertEqual(clean("https://example.com/?ysclid=1&ymclid=2&irclickid=3&mtm_cid=4&sfmc_id=5&_branch_match_id=6"), "https://example.com/")
        XCTAssertEqual(clean("https://example.com/news?mkt_tok=abc&ck_subscriber_id=9"), "https://example.com/news")
        XCTAssertNil(clean("https://info.example.com/UnSubscribePage.html?mkt_tok=abc"), "an unsubscribe page keeps its token")
        XCTAssertEqual(clean("https://app.example.com/unsubscribe?ck_subscriber_id=9&utm_source=mail"),
                       "https://app.example.com/unsubscribe?ck_subscriber_id=9", "other trackers still go")
        XCTAssertNil(clean("https://mail.example.com/emailWebview?mkt_tok=abc"))
    }

    func testKeepsEverythingElse() {
        // Order, encoding, empty values and the fragment stay as they were.
        XCTAssertEqual(clean("https://example.com/s?q=a%20b&utm_term=x&lang=en&flag#section"),
                       "https://example.com/s?q=a%20b&lang=en&flag#section")
        XCTAssertEqual(clean("https://example.com/s?q=caf%C3%A9&fbclid=1&empty="), "https://example.com/s?q=caf%C3%A9&empty=")
        XCTAssertEqual(clean("https://example.com/?utm_source=a#top"), "https://example.com/#top")
        // Nothing to strip: nil (the navigation goes ahead untouched).
        XCTAssertNil(clean("https://example.com/?q=utm_source&id=fbclid"))
        XCTAssertNil(clean("https://example.com/path"))
        XCTAssertNil(clean("https://example.com/?utm_=1"), "the bare prefix is not a campaign tag")
        XCTAssertNil(clean("https://example.com/?myfbclid=1&gclid_x=2"), "names must match exactly")
    }

    func testCaseAndEncodingOfNames() {
        XCTAssertEqual(clean("https://example.com/?UTM_Source=x&FBCLID=y&a=1"), "https://example.com/?a=1")
        XCTAssertEqual(clean("https://example.com/?utm%5Fsource=x&a=1"), "https://example.com/?a=1", "a percent-encoded name")
    }

    func testOnlyWebURLs() {
        XCTAssertNil(clean("kite://settings?utm_source=x"))
        XCTAssertNil(clean("mailto:a@b.c?utm_source=x"))
        XCTAssertEqual(clean("http://example.com/?gclid=1&x=2"), "http://example.com/?x=2")
    }

    @MainActor
    func testModes() {
        let saved = LinkTrackingProtection.mode
        defer { LinkTrackingProtection.mode = saved }
        LinkTrackingProtection.mode = .off
        XCTAssertFalse(LinkTrackingProtection.applies(isPrivate: true))
        LinkTrackingProtection.mode = .privateBrowsing
        XCTAssertTrue(LinkTrackingProtection.applies(isPrivate: true))
        XCTAssertFalse(LinkTrackingProtection.applies(isPrivate: false))
        LinkTrackingProtection.mode = .allBrowsing
        XCTAssertTrue(LinkTrackingProtection.applies(isPrivate: false))
    }
}
