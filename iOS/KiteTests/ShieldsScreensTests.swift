import XCTest
@testable import Kite

/// Renders the ad blocker's own screens (Settings ▸ Exceptions, Filter Lists, Privacy
/// Report) in light and dark to $KITE_SHOTS for design review. The Settings list itself
/// belongs to the settings screen (SettingsRegistry); its rows are checked here.
@MainActor
final class ShieldsScreensTests: XCTestCase {
    static var shots: URL {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func shoot(_ controller: UIViewController, _ name: String) async throws {
        let browser = try await TestBrowser.browser()
        let window = try XCTUnwrap(browser.view.window)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let navigation = UINavigationController(rootViewController: controller)
            navigation.navigationBar.prefersLargeTitles = false
            navigation.overrideUserInterfaceStyle = style
            navigation.modalPresentationStyle = .fullScreen
            browser.present(navigation, animated: false)
            try await Task.sleep(for: .milliseconds(700))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try image.pngData()?.write(to: Self.shots.appendingPathComponent("blocker-\(name)-\(style == .dark ? "dark" : "light").png"))
            navigation.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(200))
            navigation.viewControllers = []
        }
    }

    func testScreens() async throws {
        await WebEngine.shared.blocker.whenSettled()
        WebEngine.shared.blocker.setEnabled(false, for: "example.com", persistent: true)
        WebEngine.shared.blocker.setEnabled(false, for: "bbc.co.uk", persistent: true)
        defer {
            WebEngine.shared.blocker.setEnabled(true, for: "example.com", persistent: true)
            WebEngine.shared.blocker.setEnabled(true, for: "bbc.co.uk", persistent: true)
        }
        let report = PrivacyReportStore.shared
        for (host, count) in [("securepubads.g.doubleclick.net", 14), ("www.google-analytics.com", 9), ("connect.facebook.net", 5)] {
            for _ in 0..<count { report.record(blockedHost: host, pageHost: "www.theguardian.com") }
        }
        await report.settle()
        try await shoot(ShieldsExceptionsViewController(), "exceptions")
        try await shoot(ShieldsFilterListsViewController(), "filter-lists")
        try await shoot(PrivacyReportViewController(), "privacy-report")

        // The Settings sections this feature registers.
        let order = SettingsRegistry.Order.self
        let sections = SettingsRegistry.sections.filter { [order.privacy, order.privacyPages].contains($0.order) }.map { $0.make() }
        XCTAssertEqual(sections.map(\.title), ["Privacy", nil])
        let titles = sections.flatMap(\.rows).map(\.title)
        XCTAssertEqual(titles, ["Block Ads & Trackers", "Hide Cookie Notices", "Block Disguised Trackers", "Block Pop-ups", "Link Tracking Protection",
                                "Privacy Report", "Ad Blocker Exceptions", "Filter Lists"])
        if case .link(_, _, let detail, _) = sections[1].rows[1] { XCTAssertEqual(detail(), "2") }
    }
}
