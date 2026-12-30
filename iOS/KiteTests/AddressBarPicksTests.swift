import XCTest
@testable import Kite

/// The live path on iOS: a pick made through the address field's predictor glue is counted in
/// the shared statistics (the Mac's file), persisted, and orders the next rows; the search
/// connections are warmed when the field takes focus.
@MainActor
final class AddressBarPicksTests: PredictTestCase {
    private var savedSites = SearchPredictor.historySites

    override func setUp() async throws {
        try await super.setUp()
        Predict.forget()
        let predictor = SearchPredictor.shared
        predictor.environment.preloadPages = { _, _, _, _ in }
        predictor.environment.typingEnded = { _ in }
        predictor.environment.committed = { _ in }
        predictor.learning.automatic = false
        savedSites = SearchPredictor.historySites
        SearchPredictor.historySites = { done in done([]) }
        SuggestionEngine.shared.resetWarmUpForTesting()
    }

    override func tearDown() async throws {
        let predictor = SearchPredictor.shared
        predictor.environment = .live
        predictor.learning = .init()
        SearchPredictor.historySites = savedSites
        SuggestionEngine.shared.warmTransport = nil
        SuggestionEngine.shared.resetWarmUpForTesting()
        Predict.forget()
        try await super.tearDown()
    }

    private let often = URL(string: "https://kite.example/often")!
    private let picked = URL(string: "https://kite.example/docs/start")!

    private func suggestions() -> [Suggestion] {
        [Suggestion(kind: .history, title: "Kite often", url: often, visits: 30, lastVisit: Date()),
         Suggestion(kind: .history, title: "Kite docs", url: picked, visits: 1, lastVisit: Date())]
    }

    func testPicksAreCountedPersistedAndOrderTheRows() async throws {
        // Load the statistics (as the field's focus does).
        SearchPredictor.barOpened(in: store)
        let loaded = await TestBrowser.wait(timeout: 5) { SearchPredictor.pickStats(in: self.store) != nil }
        XCTAssertTrue(loaded, "statistics load at bar open")
        // Two typing sessions that end in the docs page.
        for _ in 0..<2 {
            for typed in ["k", "ki", "kit"] {
                SearchPredictor.barChanged(AddressBarPrediction.rows(for: suggestions(), typed: typed), typed: typed, in: store)
            }
            let rows = AddressBarPrediction.rows(for: suggestions(), typed: "kit")
            SearchPredictor.barCommitted(rows.first { $0.url == picked }, in: store)
        }
        let stats = try XCTUnwrap(SearchPredictor.pickStats(in: store))
        let picks = try XCTUnwrap(SuggestionPicks(typed: "kit", stats: stats))
        XCTAssertEqual(picks.picks(picked), 2, accuracy: 0.01)
        XCTAssertEqual(picks.picks(often), 0)
        XCTAssertEqual(try XCTUnwrap(SuggestionPicks(typed: "k", stats: stats)).picks(picked), 2, accuracy: 0.01, "each prefix typed")

        // The next rows: the picked page first, then as the Top Hit with its full address.
        let engine = SuggestionEngine()
        engine.remoteEnabled = { false }
        engine.savedItems = { _ in [] }
        let (often, picked) = (often, picked)
        engine.historySearch = { _, _, done in
            DispatchQueue.global().async {
                done([HistoryStore.Entry(url: often, title: "Kite often", visits: 30, lastVisit: Date()),
                      HistoryStore.Entry(url: picked, title: "Kite docs", visits: 1, lastVisit: Date())])
            }
        }
        var rows: [Suggestion] = []
        let done = expectation(description: "history")
        engine.query("kit", store: store) { result in
            rows = result
            if result.contains(where: { $0.kind == .history }) { done.fulfill() }
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(rows.first?.kind, .topHit)
        XCTAssertEqual(rows.first?.url, picked)
        XCTAssertEqual(PhoneAddressPill.completion(for: "kit", url: picked, page: (rows.first?.picks ?? 0) >= SuggestionPicks.inlinePicks),
                       "e.example/docs/start")

        // Persisted in the predictor's statistics file, as on the Mac.
        SearchPredictor.shared.flushStatsForTesting()
        SearchPredictor.shared.filesForTesting.drainForTesting()
        let reread = expectation(description: "file")
        var fromFile: SearchPredictorStats?
        SearchPredictorFiles(directory: Predict.directory).loadStats { stats in fromFile = stats; reread.fulfill() }
        await fulfillment(of: [reread], timeout: 5)
        let saved = try XCTUnwrap(SuggestionPicks(typed: "kit", stats: fromFile))
        XCTAssertEqual(saved.picks(picked), 2, accuracy: 0.01)

        // Never for private windows; nothing in Efficiency.
        let privateTab = newTab(isPrivate: true)
        XCTAssertTrue(privateTab.isPrivate && store.isPrivate)
        XCTAssertNil(SearchPredictor.pickStats(in: store))
        store.setPrivate(false)
        Preferences.shared.performanceMode = .efficiency
        XCTAssertNil(SearchPredictor.pickStats(in: store))
        Preferences.shared.performanceMode = .performance
    }

    func testFocusWarmsTheSearchConnections() async throws {
        var preconnects: [URL] = []
        var heads: [URLRequest] = []
        let engine = SuggestionEngine.shared
        engine.warmTransport = .init(preconnect: { url, _ in preconnects.append(url) }, head: { heads.append($0) })
        let savedSuggest = Preferences.shared.searchSuggestions
        defer { Preferences.shared.searchSuggestions = savedSuggest }
        Preferences.shared.searchSuggestions = true

        // The field's focus, as either chrome's address field posts it.
        let field = UITextField()
        field.accessibilityIdentifier = "addressField"
        try XCTUnwrap(browser.view.window).addSubview(field)
        defer { field.removeFromSuperview() }
        NotificationCenter.default.post(name: UITextField.textDidBeginEditingNotification, object: field)
        let warmed = await TestBrowser.wait(timeout: 2) { !heads.isEmpty }
        XCTAssertTrue(warmed)
        let searchEngine = Preferences.shared.searchEngine
        XCTAssertEqual(preconnects.first?.host, searchEngine.searchURL(for: "").host)
        XCTAssertEqual(heads.first?.httpMethod, "HEAD")
        XCTAssertEqual(heads.first?.url, searchEngine.suggestURL(for: ""), "nothing typed is sent")
        XCTAssertEqual(heads.first?.timeoutInterval, 1)
        let loaded = await TestBrowser.wait(timeout: 5) { SearchPredictor.pickStats(in: self.store) != nil }
        XCTAssertTrue(loaded, "the typing statistics load at focus")

        // At most one HEAD per 30 s; another field (not the address field) does nothing.
        engine.barOpened(in: store)
        XCTAssertEqual(heads.count, 1)
        let other = UITextField()
        browser.view.window?.addSubview(other)
        defer { other.removeFromSuperview() }
        engine.resetWarmUpForTesting()
        NotificationCenter.default.post(name: UITextField.textDidBeginEditingNotification, object: other)
        XCTAssertEqual(heads.count, 1)

        // Search suggestions off: the preconnect only.
        Preferences.shared.searchSuggestions = false
        engine.barOpened(in: store)
        XCTAssertEqual(heads.count, 1)
        XCTAssertEqual(preconnects.count, 3)

        // Nothing in private windows, in Efficiency, or when preloading isn't allowed (Low Power).
        Preferences.shared.searchSuggestions = true
        let counts = (preconnects.count, heads.count)
        _ = newTab(isPrivate: true)
        engine.barOpened(in: store)
        store.setPrivate(false)
        Predict.conditionsForTesting = Predict.Conditions(lowPower: true, thermal: .nominal, background: false, network: (false, false))
        engine.barOpened(in: store)
        Predict.conditionsForTesting = Self.allowedConditions
        Preferences.shared.performanceMode = .efficiency
        engine.barOpened(in: store)
        Preferences.shared.performanceMode = .performance
        XCTAssertEqual(preconnects.count, counts.0)
        XCTAssertEqual(heads.count, counts.1)
    }
}
