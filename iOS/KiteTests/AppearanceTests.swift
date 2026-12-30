import XCTest
@testable import Kite

/// System / Light / Dark applied to every window.
@MainActor
final class AppearanceTests: XCTestCase {
    func testAppearanceAppliesToEveryWindow() async throws {
        _ = try await TestBrowser.browser()
        defer { Preferences.shared.appearance = .system }
        let windows = { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows) }
        Preferences.shared.appearance = .dark
        XCTAssertTrue(windows().allSatisfy { $0.overrideUserInterfaceStyle == .dark })
        Preferences.shared.appearance = .light
        XCTAssertTrue(windows().allSatisfy { $0.overrideUserInterfaceStyle == .light })
        Preferences.shared.appearance = .system
        XCTAssertTrue(windows().allSatisfy { $0.overrideUserInterfaceStyle == .unspecified })
    }
}
