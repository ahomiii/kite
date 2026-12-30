import AppKit

/// Where an AI agent's own tabs live while Kite runs as the normal app.
///
/// - By default the user never sees them: each agent (by client name) gets an
///   off-screen window, placed like a headless window (AgentHeadless.place: it renders,
///   counts as key for its pages, stays out of the Window menu, ⌘` and the session).
/// - Settings ▸ AI agents ▸ Show agents' tabs: they appear in the user's front window,
///   in a tab group named after the agent (Model/AgentTabs.swift),
///   clickable like other tabs but never selected or brought forward by Kite.
/// - Headless Kite: every window is off-screen already; agents use them as before.
///
/// `new_tab(for_user: true)` is the exception: the user asked to see a page, so it
/// opens as a normal tab of theirs (AgentTools.openForUser).
///
/// Turning the setting on or off moves the agents' open tabs between the two places;
/// switching the layout (Arc ⇄ Brave) turns groups into folders and back.
/// Nothing here exists until an agent opens a tab: no cost at launch.
@MainActor
final class AgentWorkspace {
    static let shared = AgentWorkspace()

    /// Each agent's off-screen window (by client name).
    private var hidden: [String: WeakBox<BrowserWindowController>] = [:]
    /// Each agent's current tab: tools without `tab` act there.
    private var current: [String: WeakBox<Tab>] = [:]
    private var shown = Preferences.shared.agentTabsVisible
    private var app: AppDelegate? { NSApp.delegate as? AppDelegate }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentWorkspace.shared.preferencesChanged() }
        }
        center.addObserver(forName: .interfaceDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentWorkspace.shared.interfaceChanged() }
        }
    }

    /// Agents' tabs go to the user's window (the setting, and Kite runs normally).
    var showsTabs: Bool { shown && !AgentHeadless.isHidden }

    // MARK: Windows

    /// A window of the user's: on screen, not private, not an agent's.
    func isUserWindow(_ controller: BrowserWindowController) -> Bool {
        !controller.model.isPrivate && !AgentHeadless.isHiddenWindow(controller.window) && !AgentHeadless.isAgentModel(controller.model)
    }

    /// The user's front window (key window first, then window order).
    var userController: BrowserWindowController? {
        guard let app else { return nil }
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController, isUserWindow(key),
           app.windows.contains(where: { $0 === key }) { return key }
        let ordered = NSApp.orderedWindows.compactMap { $0.windowController as? BrowserWindowController }
        return ordered.first { isUserWindow($0) && app.windows.contains($0) } ?? app.windows.last(where: isUserWindow)
    }

    /// `client`'s off-screen window, opened when `create` and needed.
    func hiddenWindow(for client: String, create: Bool) -> BrowserWindowController? {
        if let controller = hidden[client]?.value, app?.windows.contains(where: { $0 === controller }) == true { return controller }
        guard create, let app else { return nil }
        let controller = app.openWindow(model: BrowserModel(isPrivate: false), hidden: true)
        hidden[client] = WeakBox(controller)
        return controller
    }

    // MARK: Tabs

    /// A new tab of `client`'s own, never selected in the user's window. Nil while
    /// headless (the caller keeps using the agent's windows there).
    func newTab(client: String, url: URL?) -> (tab: Tab, window: BrowserWindowController)? {
        guard !AgentHeadless.isHidden else { return nil }
        let tab = Tab(url: url, isPrivate: false)
        return open(tab, client: client).map { (tab, $0) }
    }

    /// Puts `tab` (in no window yet) where `client`'s own tabs go; the window it is in now.
    func open(_ tab: Tab, client: String) -> BrowserWindowController? {
        guard !AgentHeadless.isHidden else { return nil }
        tab.agentClient = client
        if showsTabs, let user = userController {
            user.model.insertAgentTab(tab, client: client)
            setCurrent(tab, client: client)
            return user
        }
        guard let window = hiddenWindow(for: client, create: true) else { return nil }
        window.model.insert(tab, select: true)
        setCurrent(tab, client: client)
        return window
    }

    func setCurrent(_ tab: Tab, client: String) { current[client] = WeakBox(tab) }

    /// The tab `client`'s tools act on without `tab`. In an agent's own window that is
    /// the window's selected tab (a page may have opened and selected another).
    func currentTab(for client: String) -> Tab? {
        guard let tab = current[client]?.value, let owner = tab.owner, owner.allTabs.contains(tab) else { return nil }
        if AgentHeadless.isAgentModel(owner), let selected = owner.selectedTab { return selected }
        return tab
    }

    /// A tab the agent opened (in its window, group or folder), not one of the user's.
    static func isAgentOwned(_ tab: Tab) -> Bool {
        tab.agentClient != nil || tab.owner.map(AgentHeadless.isAgentModel) == true
    }

    /// A tab of `client`'s shown in a user's window: tools never select it there.
    func isShownToUser(_ tab: Tab) -> Bool {
        guard let owner = tab.owner else { return false }
        return owner.isAgentTab(tab)
    }

    // MARK: Moving between the two places

    private func preferencesChanged() {
        let now = Preferences.shared.agentTabsVisible
        guard now != shown else { return }
        shown = now
        guard !AgentHeadless.isHidden else { return }
        if now { showAll() } else { hideAll() }
    }

    /// Setting on: each agent's off-screen tabs move into its tab group.
    private func showAll() {
        guard let user = userController else { return }
        for (client, box) in hidden {
            guard let window = box.value else { continue }
            for tab in window.model.allTabs {
                window.model.releaseAgentTab(tab)
                user.model.insertAgentTab(tab, client: tab.agentClient ?? client)
            }
            window.close()
        }
        hidden.removeAll()
    }

    /// Setting off: the agents' groups move back off-screen.
    private func hideAll() {
        guard let app else { return }
        for controller in app.windows where isUserWindow(controller) {
            for tab in controller.model.agentTabs() {
                guard let client = tab.agentClient, let window = hiddenWindow(for: client, create: true) else { continue }
                controller.model.releaseAgentTab(tab)
                window.model.insert(tab, select: true)
            }
        }
        for (client, box) in hidden {
            guard let window = box.value, let tab = current[client]?.value, tab.owner === window.model else { continue }
            window.model.select(tab)
        }
    }

    private func interfaceChanged() {
        guard let app else { return }
        for controller in app.windows where isUserWindow(controller) { controller.model.relayoutAgentTabs() }
    }
}
