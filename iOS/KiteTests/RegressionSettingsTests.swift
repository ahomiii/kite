import XCTest
@testable import Kite

/// Bugs fixed in Settings, the library, Clear History, the start page's lists, the payment
/// card editor and Kite's own animations.
@MainActor
final class RegressionSettingsTests: RegressionWindowTestCase {
    private func texts(_ view: UIView) -> [String] { Look.views(UILabel.self, in: view).compactMap(\.text) }

    /// A changed footer was applied from inside another table update: it came late, or its
    /// section was rebuilt and the footer jumped.
    func testAFootersNewTextComesWithTheRows() async throws {
        var on = false
        let page = SettingsViewController(title: "Test") {
            [SettingsRegistry.Section(title: nil, footer: on ? "The new text" : "The old text",
                                      rows: [.info(title: "One", detail: { "1" })] + (on ? [.info(title: "Two", detail: { "2" })] : []))]
        }
        try host(UINavigationController(rootViewController: page), size: Self.phoneSize)
        await spin(0.1)
        let footer = try XCTUnwrap(page.tableView.footerView(forSection: 0))
        XCTAssertEqual(texts(footer), ["The old text"])
        on = true
        NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
        // One turn later (Settings gathers a burst of changes), not when the rows' animation ends.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(page.tableView.numberOfRows(inSection: 0), 2)
        let after = try XCTUnwrap(page.tableView.footerView(forSection: 0))
        XCTAssertTrue(after === footer, "the same footer stays")
        after.layoutIfNeeded()
        XCTAssertEqual(texts(after), ["The new text"])
    }

    /// A back swipe that was cancelled left a second 30 s timer behind.
    func testACancelledBackSwipeLeavesOneTimer() throws {
        let page = SettingsViewController(title: "Test") { [] }
        try host(UINavigationController(rootViewController: page), size: Self.phoneSize)
        let first = try XCTUnwrap(Look.stored("ticker", of: page, as: Timer.self))
        XCTAssertTrue(first.isValid)
        page.viewWillAppear(false)
        XCTAssertFalse(first.isValid, "the timer of the appearance before is stopped")
        let second = try XCTUnwrap(Look.stored("ticker", of: page, as: Timer.self))
        XCTAssertTrue(second.isValid)
        page.viewDidDisappear(false)
        XCTAssertFalse(second.isValid)
    }

    /// Editing the library showed two Done buttons: the sheet's and the one that ends editing.
    func testOneDoneButtonWhileEditingTheLibrary() throws {
        let library = LibraryViewController(mode: .bookmarks)
        try host(UINavigationController(rootViewController: library), size: Self.phoneSize)
        let sheetDone = try XCTUnwrap(library.navigationItem.rightBarButtonItem)
        XCTAssertFalse(sheetDone.isHidden)
        library.setEditing(true, animated: false)
        XCTAssertTrue(sheetDone.isHidden)
        XCTAssertFalse(library.toolbarItems?.isEmpty ?? true, "the toolbar's Done ends editing")
        library.setEditing(false, animated: false)
        XCTAssertFalse(sheetDone.isHidden)
    }

    /// Clear History for all time kept the sites the privacy report had recorded.
    func testClearingAllHistoryClearsThePrivacyReport() async throws {
        let report = PrivacyReportStore.shared
        report.record(blockedHost: "tracker.example", pageHost: "visited.example")
        await report.settle()
        XCTAssertTrue(report.model.days.values.contains { $0.sites.keys.contains("visited.example") })
        await withCheckedContinuation { done in
            BrowsingDataCleaner.clear([.history], since: .distantPast, closeTabs: false) { done.resume() }
        }
        XCTAssertFalse(report.model.days.values.contains { $0.sites.keys.contains("visited.example") })
    }

    /// The start page on screen kept the favorites it had when it was made.
    func testTheStartPageFollowsItsFavorites() async throws {
        let (favorites, frequent, reading) = (DataSources.favorites, DataSources.frequentlyVisited, DataSources.readingList)
        defer { (DataSources.favorites, DataSources.frequentlyVisited, DataSources.readingList) = (favorites, frequent, reading) }
        var sites = [SiteItem(title: "One", url: URL(string: "https://one.example/")!)]
        DataSources.favorites = { sites }
        DataSources.frequentlyVisited = { [] }
        DataSources.readingList = { [] }
        let browser = try makeBrowser()
        let page = StartPageController(browser: browser)
        try host(page, size: Self.phoneSize)
        XCTAssertEqual(page.collectionView.numberOfItems(inSection: 0), 1)
        sites.append(SiteItem(title: "Two", url: URL(string: "https://two.example/")!))
        BrowserData.changed()   // what every store calls after a change
        let followed = await TestBrowser.wait(timeout: 1) { page.collectionView.numberOfItems(inSection: 0) == 2 }
        XCTAssertTrue(followed)
    }

    private func expiry(_ card: SavedCard?) throws -> PickerField {
        let editor = CardEditViewController(card: card)
        try host(UINavigationController(rootViewController: editor), size: Self.phoneSize)
        editor.view.layoutIfNeeded()
        return try XCTUnwrap(Look.stored("expiry", of: editor, as: PickerField.self))
    }

    /// The empty expiry wheel opened on January, which then counted as chosen.
    func testANewCardsExpiryOpensOnThisMonth() async throws {
        let field = try expiry(nil)
        await spin(0.1)
        XCTAssertTrue(field.becomeFirstResponder())
        let today = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: Date())
        XCTAssertEqual(field.values, [String(try XCTUnwrap(today.month)), String(try XCTUnwrap(today.year))])
        field.resignFirstResponder()
    }

    /// iPad: undo and paste sat in a bar above the expiry wheel, where nothing is typed.
    func testNoShortcutsAboveTheExpiryWheel() throws {
        let field = try expiry(nil)
        XCTAssertTrue(field.inputAssistantItem.leadingBarButtonGroups.isEmpty)
        XCTAssertTrue(field.inputAssistantItem.trailingBarButtonGroups.isEmpty)
    }

    /// Kite's own animations ran at 60 Hz on 120 Hz displays.
    func testOwnAnimationsAskForTheFullFrameRate() async throws {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool, true)
        let browser = try makeBrowser()
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "no pop with Reduce Motion")
        browser.store.open(URL(string: "about:blank#background"), select: false)   // the tabs button pops
        let animations = Look.all(in: browser.view).flatMap { view in
            (view.layer.animationKeys() ?? []).compactMap { view.layer.animation(forKey: $0) as? CASpringAnimation }
        }
        XCTAssertFalse(animations.isEmpty, "the tabs button's pop; \(Look.all(in: browser.view).flatMap { $0.layer.animationKeys() ?? [] }) window \(String(describing: Look.find("tabsButton", in: browser.view)?.window))")
        for animation in animations {
            XCTAssertEqual(animation.preferredFrameRateRange.maximum, 120)
            XCTAssertGreaterThanOrEqual(animation.preferredFrameRateRange.minimum, 80)
        }
    }
}
