import AppKit
import WebKit

/// Receives the engine windows' delegate calls (ArdiaCoreWindowDelegate): tabs a page opens (popups,
/// target=_blank links), tabs the engine closes, full screen, and keys a page didn't use.
@MainActor
final class ChromiumWindowDelegate: NSObject {
    /// A page opened a tab. `disposition`: Chromium's WindowOpenDisposition name ("new_foreground_tab",
    /// "new_background_tab", "new_popup", "new_window", …).
    @objc(window:didInsertTab:opener:disposition:)
    func window(_ window: AnyObject, didInsertTab tab: AnyObject, opener: AnyObject?, disposition: String) {
        // Kite's own openTab/restoreTab: the tab is wrapped once the call returns.
        guard ChromiumRuntime.shared.openingOwnTabs == 0 else { return }
        guard let page: ACTab = ArdiaCore.cast(tab), let tabId = page.tabId,
              ChromiumWebView.find(tabId: tabId) == nil else { return }   // one of Kite's own
        // A page loaded ahead of time opened a window: dropped, as PreloaderGuard drops a WebKit one (the popup
        // closes below).
        if let openerView = opener.flatMap(ChromiumWebView.find(page:)), let openerTab = openerView.kiteTab, Preloader.isHidden(openerTab) {
            _ = Preloader.cancels(openerTab, .window)
        }
        guard let openerView = opener.flatMap(ChromiumWebView.find(page:)), let openerTab = openerView.kiteTab,
              let model = openerTab.owner else {
            // Nothing to attach it to (an extension's page, a stray window): the engine keeps it hidden. Closed
            // on the next turn unless Kite took it by then (never inside the engine's insert notification).
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if ChromiumWebView.find(tabId: tabId) == nil, !ChromiumRuntime.shared.isEngineOwned(page) { page.close?() }
                }
            }
            return
        }
        let lowered = disposition.lowercased()
        let background = lowered.contains("background")
        let configuration = WebEngine.shared.makeChromiumConfiguration(isPrivate: openerTab.isPrivate, group: model.privateGroup)
        let view = ChromiumWebView(page: page, window: window as? NSObject, configuration: configuration, isPrivate: openerTab.isPrivate)
        let child = Tab(chromiumWebView: view, isPrivate: openerTab.isPrivate)
        child.openedByScript = lowered.contains("popup") || lowered.contains("window")
        model.insert(child, after: openerTab, select: !background)
        child.makeWebView(size: background ? openerView.bounds.size : nil)
        if AgentHooks.isControlled(openerView) {
            AgentHooks.markControlled(view)
            AgentHooks.propagateScripted(from: openerView, to: view)
        }
    }

    @objc(window:didRemoveTab:)
    func window(_ window: AnyObject, didRemoveTab tab: AnyObject) {
        guard let view = ChromiumWebView.find(page: tab) else { return }
        ChromiumRuntime.shared.duringTabChange { view.onClose?() }
    }

    /// The engine opened or closed a tab's developer tools (`showDevTools`, the page menu's Inspect): their view
    /// shows in a window of its own (in the engine's hidden window nobody saw it).
    @objc(window:devToolsDidChangeForTab:view:)
    func window(_ window: AnyObject, devToolsDidChangeForTab tab: AnyObject, view: NSView?) {
        guard let page = ChromiumWebView.find(page: tab) else { return }
        ChromiumDevTools.engineChanged(page, view: view)
    }

    @objc(window:tab:didChangeFullscreen:)
    func window(_ window: AnyObject, tab: AnyObject, didChangeFullscreen fullscreen: Bool) {
        ChromiumRuntime.shared.duringTabChange { ChromiumWebView.find(page: tab)?.onFullscreen?(fullscreen) }
    }

    /// The engine's own save-password and save-address/card prompts: Kite's password manager and autofill serve
    /// Chromium tabs, and the engine's are off (ChromiumLogins); one that comes anyway is dismissed unseen.
    @objc(window:passwordPrompt:forTab:)
    func window(_ window: AnyObject, passwordPrompt prompt: NSDictionary, forTab tab: AnyObject) {
        ChromiumLogins.dismissPasswordPrompt(prompt as? [String: Any] ?? [:], tab: tab)
    }

    @objc(window:autofillPrompt:forTab:)
    func window(_ window: AnyObject, autofillPrompt prompt: NSDictionary, forTab tab: AnyObject) {
        ChromiumLogins.dismissAutofillPrompt(prompt as? [String: Any] ?? [:], tab: tab)
    }

    @objc(window:showRequestedActive:)
    func window(_ window: AnyObject, showRequestedActive active: Bool) {}   // engine windows are never shown

    @objc(windowShouldClose:)
    func windowShouldClose(_ window: AnyObject) -> Bool { false }

    /// Before the page sees a key: Kite's reserved browser shortcuts (⌘T, ⌘W, ⌃Tab …) go straight to the menu
    /// bar, as `KiteWebView.performKeyEquivalent` does for WebKit pages.
    @objc(window:preHandleKeyEvent:)
    func window(_ window: AnyObject, preHandleKeyEvent event: NSEvent) -> Bool {
        guard KiteWebView.isReservedShortcut(event) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// A key the page didn't use: Kite's menu shortcuts get it.
    @objc(window:handleKeyEvent:)
    func window(_ window: AnyObject, handleKeyEvent event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.modifierFlags.intersection([.command, .control]).isEmpty else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// The engine asks for the window a new browser of `profile` goes in (a page's new window): the tabs window.
    func windowForNewBrowser(isPrivate: Bool) -> AnyObject? {
        ChromiumRuntime.shared.tabsWindow(isPrivate: isPrivate) as AnyObject?
    }
}

/// Developer tools of Chromium tabs (⌥⌘I, ⌥⌘C, ⌥⌘J, the page menu's Inspect): the engine's own DevTools, in a window
/// of their own next to the page's window. Closing that window closes them.
@MainActor
enum ChromiumDevTools {
    private static var windows: [Int32: NSWindow] = [:]
    private static var closing: Set<Int32> = []

    /// Shown by Kite (the engine's `devToolsView` stays non-nil once made).
    static func isOpen(_ view: ChromiumWebView) -> Bool { view.page.tabId.map { windows[$0] != nil } ?? false }

    static func toggle(_ view: ChromiumWebView) {
        if isOpen(view) {
            view.page.closeDevTools?()
            engineChanged(view, view: nil)
        } else {
            view.page.showDevTools?()
            adopt(view)
        }
    }

    static func show(_ view: ChromiumWebView, panel: String) {
        if let open = view.page.showDevToolsPanel { open(panel) } else { view.page.showDevTools?() }
        adopt(view)
    }

    /// The engine docks the tools in the tab's (hidden) engine window and doesn't always say so: their view is taken
    /// as soon as it exists.
    private static func adopt(_ view: ChromiumWebView, attempt: Int = 0) {
        if let tools = view.page.devToolsView { engineChanged(view, view: tools); return }
        guard attempt < 40 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak view] in
            MainActor.assumeIsolated { if let view { adopt(view, attempt: attempt + 1) } }
        }
    }

    static func engineChanged(_ view: ChromiumWebView, view tools: NSView?) {
        guard let id = view.page.tabId else { return }
        guard let tools else {
            if let window = windows.removeValue(forKey: id) { closing.insert(id); window.close(); closing.remove(id) }
            return
        }
        let window = windows[id] ?? makeWindow(for: view, id: id)
        if tools.superview !== window.contentView {
            tools.removeFromSuperview()
            tools.frame = window.contentView?.bounds ?? .zero
            tools.autoresizingMask = [.width, .height]
            tools.isHidden = false
            window.contentView?.addSubview(tools)
        }
        window.title = "Developer Tools – \(view.title?.isEmpty == false ? view.title! : view.url?.host ?? "")"
        if AppDelegate.isBackground { window.orderBack(nil) } else { window.makeKeyAndOrderFront(nil) }
    }

    private static func makeWindow(for view: ChromiumWebView, id: Int32) -> NSWindow {
        var frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        if let page = view.window?.frame { frame.origin = NSPoint(x: page.midX - frame.width / 2, y: page.minY + 40) }
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 400, height: 240)
        windows[id] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak view] _ in
            MainActor.assumeIsolated {
                guard !closing.contains(id) else { return }
                windows[id] = nil
                view?.page.closeDevTools?()
            }
        }
        return window
    }
}
