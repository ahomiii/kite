import LoginSyncKit
import WebKit
import XCTest
@testable import Kite

/// Settings: the registered sections, the Performance choice, the list's search and diffing,
/// and the iCloud Sync page in each state.
@MainActor
final class SettingsTests: XCTestCase {
    private var savedMode: String?

    override func setUp() async throws {
        Features.installAll()
        savedMode = UserDefaults.standard.string(forKey: PerformanceMode.defaultsKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedMode, forKey: PerformanceMode.defaultsKey)
    }

    private var sections: [(order: Int, section: SettingsRegistry.Section)] {
        SettingsRegistry.sections.map { ($0.order, $0.make()) }
    }

    private func rows(_ title: String) -> [SettingsRegistry.Row] {
        sections.flatMap(\.section.rows).filter { $0.title == title }
    }

    func testPerformanceModeReplacesPreloadTopHit() {
        XCTAssertTrue(rows("Preload Top Hit").isEmpty)
        let performance = sections.first { $0.section.title == "Performance" }
        XCTAssertEqual(performance?.section.rows.map(\.title), ["Efficiency", "Performance"])
        XCTAssertTrue(performance?.section.footer?.contains("Never in private tabs") == true)
        XCTAssertFalse(performance?.section.footer?.contains("stays on this") == true, "shared telemetry includes trained models")
    }

    func testChoosingAMode() throws {
        UserDefaults.standard.removeObject(forKey: PerformanceMode.defaultsKey)
        XCTAssertEqual(Preferences.shared.performanceMode, .efficiency, "Efficiency by default")
        let posted = expectation(forNotification: .performanceModeDidChange, object: nil)
        guard case .option(_, let subtitle, let selected, let select) = try XCTUnwrap(rows("Performance").first) else {
            return XCTFail("Performance is an option row")
        }
        XCTAssertFalse(selected())
        XCTAssertEqual(subtitle, GeneralSettings.explanation(of: .performance))
        select()
        wait(for: [posted], timeout: 1)
        XCTAssertEqual(Preferences.shared.performanceMode, .performance)
        XCTAssertTrue(selected())
    }

    func testForgetIsAlwaysOffered() {
        XCTAssertEqual(rows("Forget What Kite Learned").count, 1)
    }

    func testSleepOptionsMatchTheMac() {
        XCTAssertEqual(GeneralSettings.sleepMinutes, [30, 60, 180, 360, 720, 1440, 0])
        XCTAssertEqual(GeneralSettings.sleepTitles.count, GeneralSettings.sleepMinutes.count)
        XCTAssertEqual(GeneralSettings.sleepIndex(360), 3)
        XCTAssertEqual(GeneralSettings.sleepIndex(0), 6)
        XCTAssertEqual(GeneralSettings.sleepIndex(-5), 6)
        XCTAssertEqual(GeneralSettings.sleepIndex(200), 2, "a value set elsewhere shows as the nearest")
        XCTAssertEqual(rows("Sleep Inactive Tabs").count, 1)
    }

    func testRowTitlesAreUniquePerSection() {
        for group in SettingsViewController.rootGroups() {
            let titles = group.section.rows.map(\.title)
            XCTAssertEqual(titles.count, Set(titles).count, "group \(group.section.title ?? "\(group.key)")")
        }
    }

    // MARK: Structure

    /// Safari's order, one group per subject: features' rows join their group.
    func testGroupsFollowSafarisOrder() {
        let groups = SettingsViewController.rootGroups().filter { !$0.section.rows.isEmpty }
        let titled = groups.compactMap(\.section.title)
        XCTAssertEqual(titled, ["Search", "AutoFill", "Tabs", "Start Page", "Privacy", "Settings for Websites", "Performance", "Bookmarks", "Advanced"])
        func rows(_ title: String) -> [String] { groups.first { $0.section.title == title }?.section.rows.map(\.title) ?? [] }
        XCTAssertEqual(groups.first?.section.rows.map(\.title), ["Default Browser App", "Appearance"])
        XCTAssertEqual(rows("AutoFill"), ["Passwords", "Addresses", "Payment Cards"])
        var tabs = ["Show Full Website Address", "Close Tabs", "Sleep Inactive Tabs", "Restore Tabs on Launch"]
        if !GeneralSettings.isPad { tabs.insert("Address Bar", at: 0) }
        XCTAssertEqual(rows("Tabs"), tabs)
        XCTAssertEqual(rows("Privacy"), ["Block Ads & Trackers", "Hide Cookie Notices", "Block Disguised Trackers", "Block Pop-ups",
                                         "Link Tracking Protection", "Advanced Tracking Protection", "Use HTTPS When Available", "Send Global Privacy Control",
                                         "Require \(PrivateLock.shared.methodName) to Unlock Private Browsing"])
        let all = groups.flatMap(\.section.rows).map(\.title)
        XCTAssertEqual(Set(all).count, all.count, "nothing twice")
        for title in ["Privacy Report", "Cookies and Site Data", "Clear History and Website Data", "iCloud Sync", "About Kite"] {
            XCTAssertTrue(all.contains(title), title)
        }
        XCTAssertEqual(all.last, "About Kite")
    }

    /// Footers only where they say something needed before choosing.
    func testOnlyNeededFooters() {
        let footers = SettingsViewController.rootGroups().filter { !$0.section.rows.isEmpty }.compactMap(\.section.footer)
        XCTAssertEqual(footers.count, 2, "\(footers)")
        XCTAssertTrue(footers.contains { $0.hasPrefix("In Performance mode") })
        XCTAssertTrue(footers.contains { $0.contains("disguised trackers") })
    }

    func testNoDashesInSettings() {
        var texts: [String] = []
        func walk(_ sections: [SettingsRegistry.Section], depth: Int = 0) {
            for section in sections {
                texts += [section.title, section.footer].compactMap { $0 }
                for row in section.rows {
                    texts.append(row.title)
                    if case .page(_, _, _, _, let sub) = row, depth < 3 { walk(sub(), depth: depth + 1) }
                    if case .option(_, let subtitle?, _, _) = row { texts.append(subtitle) }
                }
            }
        }
        walk(SettingsViewController.rootGroups().map(\.section))
        for text in texts { XCTAssertFalse(text.contains("—") || text.contains("–"), text) }
    }

    /// Search finds every row of every group, rows on sub-pages too.
    func testSearchFindsEveryRow() {
        let groups = SettingsViewController.rootGroups()
        var titles: [String] = []
        func walk(_ rows: [SettingsRegistry.Row], depth: Int = 0) {
            for row in rows {
                titles.append(row.title)
                if case .page(_, _, _, _, let sections) = row, depth < 3 { walk(sections().flatMap(\.rows), depth: depth + 1) }
            }
        }
        walk(groups.flatMap(\.section.rows))
        XCTAssertTrue(titles.contains("Share Anonymous Telemetry"), "About's rows are walked")
        XCTAssertTrue(titles.contains("Sync Logins with iCloud"), "iCloud Sync's rows are walked")
        for title in titles {
            let found = SettingsViewController.search(groups, query: title).flatMap(\.section.rows).map(\.title)
            XCTAssertTrue(found.contains(title), "“\(title)” isn't found by search")
        }
    }

    // MARK: Clear History

    func testClearHistoryFinishes() {
        XCTAssertFalse(BrowsingDataCleaner.clearedTypes.contains("WKWebsiteDataTypeScreenTime"), "a request with it never returns (iOS 27.1)")
        XCTAssertTrue(BrowsingDataCleaner.clearedTypes.contains(WKWebsiteDataTypeCookies))
        let done = expectation(description: "cleared")
        BrowsingDataCleaner.clear(Set(BrowsingDataCleaner.Kind.allCases).subtracting([.siteSettings]),
                                  since: Date().addingTimeInterval(-60), closeTabs: false) { done.fulfill() }
        wait(for: [done], timeout: 20)
    }

    /// The Mac's categories: cookies and site data is everything a site stores but its caches.
    func testClearHistoryCategories() {
        let cookies = BrowsingDataCleaner.websiteDataTypes(for: [.cookies])
        let cache = BrowsingDataCleaner.websiteDataTypes(for: [.cache])
        XCTAssertTrue(cookies.contains(WKWebsiteDataTypeCookies))
        XCTAssertTrue(cookies.contains(WKWebsiteDataTypeLocalStorage))
        XCTAssertFalse(cookies.contains(WKWebsiteDataTypeDiskCache))
        XCTAssertTrue(cache.contains(WKWebsiteDataTypeDiskCache))
        XCTAssertFalse(cache.contains(WKWebsiteDataTypeCookies))
        XCTAssertEqual(cookies.union(cache), BrowsingDataCleaner.clearedTypes)
        XCTAssertTrue(BrowsingDataCleaner.websiteDataTypes(for: [.history, .downloads, .learned, .siteSettings]).isEmpty)
        XCTAssertEqual(ClearHistoryViewController.Timeframe.allCases.map(\.title), ["Last Hour", "Last 24 Hours", "Last 7 Days", "Last 4 Weeks", "All Time"])
        let now = Date()
        XCTAssertEqual(ClearHistoryViewController.Timeframe.lastWeek.start(now: now), now.addingTimeInterval(-7 * 86_400))
    }

    func testClearingSiteSettingsIgnoresTheRange() {
        let site = "cleared-\(UUID().uuidString.prefix(6)).test"
        SitePermissions.set(.allow, .camera, site: site, isPrivate: false)
        let done = expectation(description: "cleared")
        BrowsingDataCleaner.clear([.siteSettings], since: Date(), closeTabs: false) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(SitePermissions.decision(.camera, site: site, isPrivate: false), .ask, "site settings: all of them, whatever the range")
    }

    // MARK: The list

    func testListShowsEverySectionAndSearches() throws {
        let settings = SettingsViewController()
        let navigation = UINavigationController(rootViewController: settings)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settings.loadViewIfNeeded()
        let table = settings.tableView!
        let groups = SettingsViewController.rootGroups().filter { !$0.section.rows.isEmpty }.count
        XCTAssertEqual(table.numberOfSections, groups)
        XCTAssertNil(table.tableHeaderView, "no app header on the main list")

        let search = try XCTUnwrap(settings.navigationItem.searchController)
        search.searchBar.text = "sleep"
        settings.updateSearchResults(for: search)
        XCTAssertEqual(table.numberOfSections, 1)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)

        search.searchBar.text = "telemetry"
        settings.updateSearchResults(for: search)
        XCTAssertEqual(table.numberOfSections, 1, "About's switch is found on its page")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)

        search.searchBar.text = "zzqx"
        settings.updateSearchResults(for: search)
        XCTAssertEqual(table.numberOfSections, 0)
        XCTAssertNotNil(settings.contentUnavailableConfiguration)

        search.searchBar.text = ""
        settings.updateSearchResults(for: search)
        XCTAssertNil(settings.contentUnavailableConfiguration)
        XCTAssertEqual(table.numberOfSections, groups)
    }

    func testSubPageHidesEmptySectionsAndShowsNewRows() {
        var showSecond = false
        let page = SettingsViewController(title: "Test") {
            [SettingsRegistry.Section(title: "A", footer: "Footer", rows: [.info(title: "One", detail: { "1" })]),
             SettingsRegistry.Section(title: nil, footer: nil, rows: showSecond ? [.info(title: "Two", detail: { "2" })] : [])]
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.loadViewIfNeeded()
        XCTAssertEqual(page.tableView.numberOfSections, 1)
        showSecond = true
        NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(page.tableView.numberOfSections, 2)
    }

    // MARK: iCloud Sync

    private func page(_ state: LoginSync.SettingsState) -> [SettingsRegistry.Section] {
        LoginSync.pageSections(state).filter { !$0.rows.isEmpty }
    }

    private func titles(_ state: LoginSync.SettingsState) -> [String] {
        page(state).flatMap(\.rows).map(\.title)
    }

    private func status(_ state: LoginSync.SettingsState) -> String? {
        for row in page(state).flatMap(\.rows) { if case .info("Status", let detail) = row { return detail() } }
        return nil
    }

    func testSyncUnsupportedBuild() {
        let state = LoginSync.SettingsState(supported: false, enabled: false, status: nil)
        XCTAssertEqual(titles(state), ["Sync Logins with iCloud", "Status"])
        guard case .disabled = page(state)[0].rows[0] else { return XCTFail("the switch is dimmed") }
        XCTAssertEqual(status(state), "Needs a copy of Kite signed for iCloud")
        XCTAssertEqual(state.shortStatus, "Unavailable")
    }

    func testSyncOff() {
        let state = LoginSync.SettingsState(supported: true, enabled: false, status: nil)
        XCTAssertEqual(titles(state), ["Sync Logins with iCloud", "Remove Synced Data from iCloud"])
        XCTAssertEqual(state.shortStatus, "Off")
    }

    func testSyncOnAndIdle() {
        let state = LoginSync.SettingsState(supported: true, enabled: true, status: .synced(Date().addingTimeInterval(-120)))
        // Passwords (on by default) and its status sit under the logins switch.
        XCTAssertEqual(titles(state), ["Sync Logins with iCloud", "Status", "Passwords", "Passwords Status", "Sync Now", "Sites That Don’t Sync", "Remove Synced Data from iCloud"])
        XCTAssertEqual(status(state), "Synced 2 min ago")
        XCTAssertEqual(state.shortStatus, "On")
        XCTAssertNil(page(state)[1].footer, "Sync Now needs no explanation")
        XCTAssertTrue(page(state)[0].footer?.contains("end-to-end encrypted") == true)
        XCTAssertTrue(page(state).last?.footer?.contains("sign-ins and passwords") == true, "removing takes the passwords' zone too")
    }

    func testSyncing() {
        let state = LoginSync.SettingsState(supported: true, enabled: true, status: .syncing)
        XCTAssertEqual(status(state), "Syncing…")
        guard case .disabled(.action("Sync Now", _, _, _)) = page(state)[1].rows[0] else { return XCTFail("Sync Now waits") }
    }

    func testSyncNeedsTheUser() {
        for status in [LoginSyncStatus.noAccount, .encryptionUnavailable, .accountChanged] {
            let state = LoginSync.SettingsState(supported: true, enabled: true, status: status)
            XCTAssertFalse(titles(state).contains("Sync Now"), "\(status)")
            XCTAssertEqual(self.status(state), status.text())
            XCTAssertEqual(state.shortStatus, "Not Syncing")
        }
        let notSetUp = LoginSync.SettingsState(supported: true, enabled: true, status: .error("iCloud isn’t set up for Kite yet (schema not deployed)"))
        XCTAssertEqual(status(notSetUp), "Not synced: iCloud isn’t set up for Kite yet (schema not deployed)")
        XCTAssertEqual(notSetUp.shortStatus, "Not Syncing")
    }

    func testSyncRemovedElsewhere() {
        let state = LoginSync.SettingsState(supported: true, enabled: true, status: nil, removedRemotely: true)
        XCTAssertEqual(status(state), LoginSyncStatus.removedRemotely.text())
        XCTAssertEqual(state.shortStatus, "Off")
        guard case .toggle(_, _, let get, _) = page(state)[0].rows[0] else { return XCTFail() }
        XCTAssertFalse(get(), "the switch shows off until turned on again")
    }

    func testSyncListsSites() {
        let state = LoginSync.SettingsState(supported: true, enabled: true, status: .synced(Date()),
                                            excluded: ["bank.example"], rejected: ["google.com", "classroom.example"])
        let links = page(state)[2].rows
        XCTAssertEqual(links.map(\.title), ["Sites That Don’t Sync", "Asked to Sign In Again"])
        guard case .link(_, _, let excluded, _) = links[0], case .link(_, _, let rejected, _) = links[1] else { return XCTFail() }
        XCTAssertEqual(excluded(), "1")
        XCTAssertEqual(rejected(), "2")
    }

    func testSiteFromText() {
        XCTAssertEqual(LoginSync.site(from: " https://Mail.Google.com/inbox "), "google.com")
        XCTAssertEqual(LoginSync.site(from: "www.example.co.uk"), "example.co.uk")
        XCTAssertNil(LoginSync.site(from: "localhost"))
        XCTAssertNil(LoginSync.site(from: ""))
    }

    func testMainRowOpensTheSyncPage() {
        guard case .page(_, let symbol, _, _, let sections) = rows("iCloud Sync").first else { return XCTFail("one row in the main list") }
        XCTAssertEqual(symbol, "icloud")
        XCTAssertTrue(sections().flatMap(\.rows).contains { $0.title == "Sync Logins with iCloud" })
    }

    // MARK: About

    func testAbout() throws {
        guard case .page(_, _, _, let header, let sections) = rows("About Kite").first else { return XCTFail("About is a page") }
        XCTAssertTrue(header, "the Kite mark, name and version are on About")
        let titles = sections().flatMap(\.rows).map(\.title)
        XCTAssertFalse(titles.contains("Version"), "the version is in the header, not twice")
        for title in ["WebKit", "Share Anonymous Telemetry", "Terms of Use and Privacy Notice", "Support Kite", "Acknowledgements"] {
            XCTAssertTrue(titles.contains(title), title)
        }
        XCTAssertNotNil(TermsViewController.pageURL, "terms.html is bundled")
        XCTAssertNotNil(AboutKite.webKitVersion.range(of: #"^\d{3}\.\d+"#, options: .regularExpression), AboutKite.webKitVersion)
        let improve = sections().first { $0.title == "Help Improve Kite" }
        XCTAssertTrue(improve?.footer?.contains("Never the pages you visit") == true)
    }
}
