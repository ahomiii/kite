import UIKit

/// The page menu's ad-blocker entries (in the site group, after Website Settings): the per-site
/// switch, and Privacy Report with this page's count, only when something was blocked here
/// (nothing is shown to say nothing was). In a private tab the switch lasts for the private
/// session only.
@MainActor
enum ShieldsMenu {
    static func register() {
        PageMenu.register(order: 160) { tab, browser in items(for: tab, browser: browser) }
    }

    static func items(for tab: Tab, browser: BrowserViewController) -> [UIMenuElement] {
        let state = Shields.state(for: tab)
        guard state.available, let site = state.site else { return [] }
        var items: [UIMenuElement] = []
        let toggle = UIAction(title: state.enabled ? "Turn Off Ad Blocker" : "Turn On Ad Blocker",
                              image: UIImage(systemName: state.enabled ? "shield.slash" : "shield.lefthalf.filled")) { [weak tab] _ in
            guard let tab else { return }
            SiteBlocking.toggle(for: tab)
        }
        toggle.subtitle = tab.isPrivate ? "For \(site) in this private session" : "For \(site)"
        toggle.accessibilityIdentifier = "shields.toggle"
        toggle.accessibilityLabel = "\(state.enabled ? "Turn off" : "Turn on") ad blocker for \(site)"
        items.append(toggle)
        if state.enabled, state.blockedCount > 0 {
            let report = UIAction(title: "Privacy Report", subtitle: Shields.countSentence(state.blockedCount),
                                  image: UIImage(systemName: "chart.bar.xaxis")) { [weak browser] _ in
                guard let browser else { return }
                let controller = PrivacyReportViewController()
                controller.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak controller] _ in
                    controller?.dismiss(animated: true)
                })
                let navigation = UINavigationController(rootViewController: controller)
                navigation.view.tintColor = Design.accent
                SettingsViewController.sheetStyle(navigation)
                browser.presentOnTop(navigation)
            }
            report.accessibilityIdentifier = "shields.report"
            items.append(report)
        }
        return items
    }
}
