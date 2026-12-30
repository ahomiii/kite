import AppKit

/// What AI agents did in this run of Kite: the last tool calls (agent, tool, the
/// site it was about, when), shown in Settings ▸ AI agents ▸ Recent activity.
/// Kept in memory only, never saved; typed text, scripts and form values are
/// never recorded, only the tool's name and the site of a URL it was given.
@MainActor
enum AgentActivity {
    struct Entry {
        let time: Date
        let client: String
        let tool: String
        let site: String
        let failed: Bool
    }

    static let limit = 200
    private(set) static var entries: [Entry] = []

    static func record(client: String, tool: String, arguments: [String: Any], failed: Bool) {
        let site = (arguments["url"] as? String).flatMap { URL(string: $0)?.host } ?? ""
        entries.append(Entry(time: Date(), client: AgentHub.displayName(client), tool: tool, site: site, failed: failed))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    /// Newest first, for the settings page.
    static func json() -> [[String: Any]] {
        entries.reversed().map {
            ["time": $0.time.timeIntervalSince1970 * 1000, "client": $0.client, "tool": $0.tool,
             "site": $0.site, "failed": $0.failed]
        }
    }

    /// Settings ▸ AI agents, scrolled to the activity list.
    static func showPage(from controller: BrowserWindowController?) {
        Settings.open(section: "agents", from: controller ?? Features.frontController)
    }

    /// "AI agents" submenu (Brave's ☰ menu and the Window menu): agents' tabs,
    /// activity, the notice bar, Stop.
    static func menu(controller: BrowserWindowController?) -> NSMenu {
        let menu = NSMenu(title: "AI agents")
        menu.autoenablesItems = false
        let prefs = Preferences.shared
        let tabs = ClosureMenuItem("Show agents’ tabs") { prefs.agentTabsVisible.toggle() }
        tabs.state = prefs.agentTabsVisible ? .on : .off
        tabs.toolTip = "In a group named after the agent, which never comes to the front"
        menu.addItem(tabs)
        menu.addItem(ClosureMenuItem("Agent activity") { [weak controller] in showPage(from: controller) })
        let notice = ClosureMenuItem("Show a bar while agents work") { prefs.agentNotice.toggle() }
        notice.state = prefs.agentNotice ? .on : .off
        menu.addItem(notice)
        menu.addItem(.separator())
        let stop = ClosureMenuItem("Stop all agents") { AgentHub.shared.stopAll() }
        stop.isEnabled = AgentHub.shared.isActive
        menu.addItem(stop)
        return menu
    }
}
