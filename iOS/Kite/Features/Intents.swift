import AppIntents
import UIKit

/// Shortcuts and Siri: Open URL in Kite, Search in Kite, New Private Tab. Each brings Kite
/// to the front and acts in its frontmost window (waiting for it on a cold launch).
struct OpenURLInKiteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open URL in Kite"
    static let description = IntentDescription("Opens a web page in a new tab.")
    static let openAppWhenRun = true

    @Parameter(title: "URL") var url: URL

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let browser = await KiteIntents.browser() else { return .result() }
        browser.open(external: url)
        return .result()
    }
}

struct SearchInKiteIntent: AppIntent {
    static let title: LocalizedStringResource = "Search in Kite"
    static let description = IntentDescription("Searches the web with your search engine in a new tab.")
    static let openAppWhenRun = true

    @Parameter(title: "Search Text")
    var text: String

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let browser = await KiteIntents.browser(), let url = AddressInput.url(for: text) else { return .result() }
        browser.store.open(url, isPrivate: browser.store.isPrivate)
        return .result()
    }
}

struct NewPrivateTabIntent: AppIntent {
    static let title: LocalizedStringResource = "New Private Tab"
    static let description = IntentDescription("Opens a private tab in Kite.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let browser = await KiteIntents.browser() else { return .result() }
        browser.newTab(focus: true, isPrivate: true)
        return .result()
    }
}

struct KiteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewPrivateTabIntent(), phrases: ["New private tab in \(.applicationName)", "Open a private tab in \(.applicationName)"],
                    shortTitle: "New Private Tab", systemImageName: "hand.raised")
        AppShortcut(intent: SearchInKiteIntent(), phrases: ["Search in \(.applicationName)", "Search the web with \(.applicationName)"],
                    shortTitle: "Search", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenURLInKiteIntent(), phrases: ["Open a page in \(.applicationName)"],
                    shortTitle: "Open URL", systemImageName: "safari")
    }
}

@MainActor
enum KiteIntents {
    /// The window in front (after a cold launch, once it is up).
    static func browser() async -> BrowserViewController? {
        for _ in 0..<60 {
            let browsers = BrowserViewController.all.filter { $0.isViewLoaded && $0.view.window != nil }
            if let front = browsers.first(where: { $0.view.window?.windowScene?.activationState == .foregroundActive }) ?? browsers.first {
                return front
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }
}
