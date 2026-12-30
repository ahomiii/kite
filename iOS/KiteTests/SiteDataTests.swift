import XCTest
import WebKit
@testable import Kite

/// Cookies and site data (a non-persistent store standing in for the default one) and
/// Reset All Permissions.
@MainActor
final class SiteDataTests: XCTestCase {
    override func tearDown() async throws {
        SiteData.store = .default()
    }

    private func cookie(_ domain: String) -> HTTPCookie {
        HTTPCookie(properties: [.domain: domain, .path: "/", .name: "k", .value: "v", .expires: Date().addingTimeInterval(3600)])!
    }

    func testListAndRemoveOneThenAll() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        SiteData.store = store
        for domain in ["alpha.example", "beta.example", "gamma.example"] { await store.httpCookieStore.setCookie(cookie(domain)) }
        var sites = await SiteData.sites()
        XCTAssertEqual(sites.map(\.name), ["alpha.example", "beta.example", "gamma.example"])
        XCTAssertEqual(sites.first?.kinds, ["Cookies"])

        let removed = await SiteData.remove(["beta.example"])
        XCTAssertEqual(removed, 1)
        sites = await SiteData.sites()
        XCTAssertEqual(sites.map(\.name), ["alpha.example", "gamma.example"])

        await SiteData.remove(nil)
        sites = await SiteData.sites()
        XCTAssertTrue(sites.isEmpty)
    }

    /// The default store never answers a request that includes Screen Time's data (iOS 27.1
    /// simulator); the list and Remove leave it out.
    func testTypesLeaveOutScreenTime() {
        XCTAssertFalse(SiteData.types.contains("WKWebsiteDataTypeScreenTime"))
        XCTAssertTrue(SiteData.types.isSuperset(of: [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeDiskCache]))
    }

    func testKinds() {
        XCTAssertEqual(SiteData.kinds([WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeDiskCache]),
                       ["Cookies", "Storage", "Cache"])
        XCTAssertEqual(SiteData.kinds(["Something"]), ["Other Data"])
    }

    func testRowRegistered() {
        let section = SettingsRegistry.sections.first { $0.order == SettingsRegistry.Order.privacyPages + 5 }?.make()
        guard case .link(let title, _, _, let open) = section?.rows.first else { return XCTFail("no link") }
        XCTAssertEqual(title, "Cookies and Site Data")
        XCTAssertTrue(open() is SiteDataViewController)
    }

    func testResetAllPermissions() {
        SitePermissions.set(.allow, .camera, site: "reset.example", isPrivate: false)
        SitePermissions.set(.deny, .location, site: "reset2.example", isPrivate: false)
        SitePermissions.set(.allow, .microphone, site: "reset3.example", isPrivate: true)
        SitePermissions.resetAll()
        XCTAssertEqual(SitePermissions.decision(.camera, site: "reset.example", isPrivate: false), .ask)
        XCTAssertEqual(SitePermissions.decision(.location, site: "reset2.example", isPrivate: false), .ask)
        XCTAssertEqual(SitePermissions.decision(.microphone, site: "reset3.example", isPrivate: true), .ask)
        XCTAssertTrue(SitePermissions.sites.isEmpty)
    }
}
