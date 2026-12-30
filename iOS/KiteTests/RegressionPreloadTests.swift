import WebKit
import XCTest
@testable import Kite

/// Bugs fixed in predicting and preloading on iOS.
@MainActor
final class RegressionPreloadTests: PredictTestCase {
    private static let expensive = Predict.Conditions(lowPower: false, thermal: .nominal, background: false, network: (false, true))

    /// Learning put off in Low Power Mode never happened.
    func testLearningPutOffInLowPowerModeHappensLater() {
        var learned = 0
        Predict.conditionsForTesting = .init(lowPower: true, thermal: .nominal, background: false, network: (false, false))
        XCTAssertFalse(Predict.mayTrain)
        Predict.afterLowPower("regression") { learned += 1 }
        XCTAssertEqual(learned, 0)
        Predict.conditionsForTesting = Self.allowedConditions
        XCTAssertEqual(learned, 1, "once Low Power Mode is off")
        Predict.conditionsForTesting = Self.allowedConditions
        XCTAssertEqual(learned, 1, "once only")
    }

    /// What the new tab page is likely to open was loaded ahead of time on cellular too.
    func testNewTabsLoadNothingAheadOnAnExpensiveNetwork() async throws {
        server.html("/usual", "<p>usual</p>")
        let usual = server.url("/usual")
        NewTabPredictor.shared.setOpeningsForTesting((0..<12).map { (usual, Date().addingTimeInterval(-86_400 * Double($0 + 1))) })
        defer { NewTabPredictor.shared.setOpeningsForTesting([]) }
        Predict.conditionsForTesting = Self.expensive
        _ = newTab()
        Predict.conditionsForTesting = Self.allowedConditions
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(preloader.pageForTesting(usual), "a new tab on cellular asks for no guess")

        let tab = newTab()
        let loaded = await TestBrowser.wait(timeout: 10) { self.preloader.pageForTesting(usual) != nil }
        XCTAssertTrue(loaded, "on Wi-Fi it is")
        TestBrowser.close(tab)
        preloader.dropAll()
    }

    /// An edit reported while preloading was off was forgotten: once it was on again, a preloaded
    /// page could replace the one with text in it.
    func testAnEditReportedAsTheModeChangesCounts() async throws {
        server.html("/form", "<textarea id=t></textarea><a id=a href='/next'>next</a>")
        server.html("/next", "<p>next</p>")
        let tab = try await tab(showing: "/form")
        let webView = try XCTUnwrap(tab.webView)
        // The page's report comes in after the switch: the handler is asked in Efficiency.
        final class Late: NSObject, WKScriptMessageHandler {
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                LinkPreload.shared.userContentController(controller, didReceive: message)
            }
        }
        let controller = webView.configuration.userContentController
        controller.add(Late(), contentWorld: FeatureWorld.world, name: "lateReport")
        defer { controller.removeScriptMessageHandler(forName: "lateReport", contentWorld: FeatureWorld.world) }
        Preferences.shared.performanceMode = .efficiency
        _ = try await webView.callAsyncJavaScript("webkit.messageHandlers.lateReport.postMessage({ k: 'edited' }); return 1", contentWorld: FeatureWorld.world)
        try await Task.sleep(for: .milliseconds(100))
        Preferences.shared.performanceMode = .performance
        let next = server.url("/next")
        preloader.pressLink(next, in: webView, of: tab)
        let page = await started(next)
        XCTAssertNil(page)
    }
}
