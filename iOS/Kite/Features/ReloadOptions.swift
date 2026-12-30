import UIKit
import WebKit

/// The reload button's long-press menu (Safari): Reload Without Content Blockers (this
/// load only: the next page the tab opens is blocked again) and Reload From Origin (the
/// Mac's hard reload, no cache). Chromes attach it with `ReloadOptions.attach(to:in:)`.
@MainActor
enum ReloadOptions {
    /// Gives `button` the menu on long press (a tap still reloads).
    static func attach(to button: UIButton, in browser: BrowserViewController) {
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak browser] completion in
            completion(browser?.store.selected.map(elements) ?? [])
        }])
    }

    static func elements(for tab: Tab) -> [UIMenuElement] {
        guard tab.hasWebView, !tab.isBlank else { return [] }
        var items: [UIMenuElement] = []
        if SiteBlocking.isOn(for: tab) {
            let action = UIAction(title: "Reload Without Content Blockers", image: UIImage(systemName: "shield.slash")) { [weak tab] _ in
                if let tab { reloadWithoutBlockers(tab) }
            }
            action.accessibilityIdentifier = "reload.withoutBlockers"
            items.append(action)
        }
        let origin = UIAction(title: "Reload From Origin", image: UIImage(systemName: "arrow.clockwise")) { [weak tab] _ in
            tab?.webView?.reloadFromOrigin()
        }
        origin.accessibilityIdentifier = "reload.fromOrigin"
        items.append(origin)
        return items
    }

    // MARK: Without content blockers

    private enum State { case reloading, off }
    private static let states = NSMapTable<Tab, Box>.weakToStrongObjects()
    private final class Box { var state: State; init(_ state: State) { self.state = state } }

    static func install() {
        // After WebKit asked about the next main-frame load: the reload itself goes through
        // without the blocker; the load after it gets the blocker back.
        WebHooks.shared.pagePreferences.append { tab, url, _ in
            guard let box = states.object(forKey: tab) else { return }
            switch box.state {
            case .reloading:
                box.state = .off
            case .off:
                states.removeObject(forKey: tab)
                guard let controller = tab.webView?.configuration.userContentController, Preferences.shared.adBlocking else { return }
                WebEngine.shared.blocker.attach(to: controller, isPrivate: tab.isPrivate)
                WebEngine.shared.blocker.prepareMainFrame(url: url, in: controller)
            }
        }
    }

    /// Whether the tab's page was loaded without the blocker (tests).
    static func isWithoutBlockers(_ tab: Tab) -> Bool { states.object(forKey: tab) != nil }

    static func reloadWithoutBlockers(_ tab: Tab) {
        guard let webView = tab.webView else { return }
        WebEngine.shared.blocker.detach(from: webView.configuration.userContentController)
        states.setObject(Box(.reloading), forKey: tab)
        tab.blockedCount = 0
        webView.reload()
    }
}
