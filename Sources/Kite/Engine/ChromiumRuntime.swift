import AppKit
import ChromiumShims

/// The running Chromium engine (docs/chromium-engine.md): boots it from main.swift, owns its profiles and
/// the hidden engine windows tabs live in, and lets features hook in once it has started.
///
/// Only one exists, and only when `EngineMode.running != .webkit`.
@MainActor
final class ChromiumRuntime: NSObject {
    static let shared = ChromiumRuntime()

    /// True once the engine reported `engineDidStart` (its profiles exist; tabs can open).
    private(set) var isStarted = false
    private var startHandlers: [@MainActor (ChromiumRuntime) -> Void] = []

    /// The engine itself (nil until started).
    var engine: ACEngine? { ArdiaCore.engine }

    /// The profile of this Kite profile's normal windows.
    private(set) var defaultProfile: ACProfile?

    /// Runs `body` once the engine has started (now, if it already has). Features use this to load their
    /// component extensions and set up profiles. Never runs in WebKit mode.
    func whenStarted(_ body: @escaping @MainActor (ChromiumRuntime) -> Void) {
        if isStarted { body(self) } else { startHandlers.append(body) }
    }

    /// Called from the engine delegate when Chromium is up.
    func didStart() {
        guard !isStarted else { return }
        defaultProfile = engine?.defaultProfile
        isStarted = true
        let handlers = startHandlers
        startHandlers.removeAll()
        for handler in handlers { handler(self) }
    }

    // MARK: Hidden windows

    /// The engine window that holds tabs no Kite window shows: preloaded pages, extension pages Kite drives
    /// (the ad blocker's), agents' hidden pages. Its NSWindow is never on screen.
    private(set) lazy var hiddenWindow: ACWindow? = makeEngineWindow(isInternal: true)
    /// Every engine window made, kept alive for the life of the app (closing one is explicit).
    private var engineWindows: [NSObject] = []

    /// A new engine window, never shown: Kite puts the page views of its tabs into its own windows
    /// and keeps one engine window per Kite window for Chromium's per-window state (tab strip, focus).
    func makeEngineWindow(isInternal: Bool = false) -> ACWindow? {
        guard isStarted, let made = KiteMakeEngineWindow(NSRect(x: -32000, y: -32000, width: 1280, height: 800)),
              let window: ACWindow = ArdiaCore.cast(made) else { return nil }
        engineWindows.append(made)
        if isInternal { ArdiaCore.set(made, "internal", true) }
        if let ns = window.window {
            ns.alphaValue = 0
            ns.ignoresMouseEvents = true
            ns.setFrameOrigin(NSPoint(x: -32000, y: -32000))
        }
        return window
    }

    // MARK: Profiles and the windows tabs live in

    /// The off-the-record profile of the user's private windows (made with the first private Chromium tab).
    private(set) var privateProfile: ACProfile?
    private var tabsWindows: [Bool: ACWindow] = [:]
    private var tabsWindowObjects: [Bool: NSObject] = [:]
    let windowDelegate = ChromiumWindowDelegate()

    func profile(isPrivate: Bool) -> ACProfile? {
        guard isPrivate else { return defaultProfile }
        if let privateProfile { return privateProfile }
        guard let engine, let base = defaultProfile, let make = engine.offTheRecordProfile else { return nil }
        // The engine answers at once for an existing profile; the private tab waits for it otherwise.
        var made: ACProfile?
        make(base) { profile, _ in made = profile }
        privateProfile = made
        ChromiumLogins.configure(made)
        return made
    }

    /// The engine window every Chromium tab of a normal (or private) Kite window belongs to. Its NSWindow is
    /// never shown: the tabs' page views live in Kite's windows.
    func tabsWindow(isPrivate: Bool) -> ACWindow? {
        if let window = tabsWindows[isPrivate] { return window }
        guard let window = makeEngineWindow(), let object = engineWindows.last else { return nil }
        if let profile = profile(isPrivate: isPrivate) {
            window.prepareProfile?(profile)
            ArdiaCore.set(object, "activeProfile", profile)
        }
        ArdiaCore.set(object, "delegate", windowDelegate)
        tabsWindows[isPrivate] = window
        tabsWindowObjects[isPrivate] = object
        return window
    }

    /// Opens `url` in a hidden tab of `profile` (default: the normal profile), for pages Kite drives
    /// itself (an extension's page, a probe). The tab never shows; close it with `tab.close?()`.
    func openHiddenTab(_ url: String, profile: ACProfile? = nil) -> ACTab? {
        guard let window = hiddenWindow, let profile = profile ?? defaultProfile else { return nil }
        let tab = openingOwnTab { window.openTab?(url, profile: profile, foreground: false) ?? nil }
        if let tab { hiddenTabs.append(tab as AnyObject) }
        return tab
    }

    // MARK: The tab the user sees

    /// The page each engine window has in front (`ChromiumWebView.activateInEngine`).
    private var frontPages: [ObjectIdentifier: WeakView] = [:]
    private final class WeakView { weak var view: ChromiumWebView?; init(_ view: ChromiumWebView) { self.view = view } }
    private var keyObserver: NSObjectProtocol?

    /// `view`'s page is now its engine window's active tab. The engine anchors the page's own dialogs (alert,
    /// confirm, prompt, sign-in, leave-page) and bubbles to its window, so that invisible window follows the page:
    /// a transparent child window of the Kite window, exactly over the page, that never takes the mouse. Chromium's
    /// dialog then shows at the top of the page as in Chrome (in its hidden window, nobody saw it and the page hung).
    func noteFront(_ view: ChromiumWebView, in engineWindow: ACWindow) {
        guard let object = engineWindow as? NSObject else { return }
        frontPages[ObjectIdentifier(object)] = WeakView(view)
        follow(view, engineWindow)
        if keyObserver == nil {
            // Another Kite window came to the front: its selected Chromium tab is the one the user works in.
            keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let window = note.object as? NSWindow,
                          let controller = window.windowController as? BrowserWindowController,
                          let view = controller.model.selectedTab?.webView as? ChromiumWebView else { return }
                    view.activateInEngine()
                }
            }
            // A Kite window closing takes its child windows with it: an engine window (and every tab in it) never goes.
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let window = note.object as? NSWindow else { return }
                    for ns in ChromiumRuntime.shared.engineNSWindows where ns.parent === window {
                        window.removeChildWindow(ns)
                        ns.orderOut(nil)
                    }
                }
            }
        }
    }

    private var closeObserver: NSObjectProtocol?
    var engineNSWindows: [NSWindow] { engineWindows.compactMap { ArdiaCore.cast($0, to: ACWindow.self)?.window } }

    /// Keeps the engine window over the page it shows in front (the page moved, resized or changed windows).
    func pageMoved(_ view: ChromiumWebView, in engineWindow: ACWindow) {
        guard let object = engineWindow as? NSObject, frontPages[ObjectIdentifier(object)]?.view === view else { return }
        follow(view, engineWindow)
    }

    /// The page left its Kite window: the engine window leaves it too (never closed along with a Kite window).
    /// Checked on the next turn: switching tabs puts the next page of the same engine window in front first, and
    /// then the engine window stays where it is (taking it off and adding it back costs the switch ~15 ms).
    func pageLeft(_ view: ChromiumWebView, window: NSWindow, in engineWindow: ACWindow) {
        guard let object = engineWindow as? NSObject else { return }
        DispatchQueue.main.async { [weak self, weak view, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window, let ns = engineWindow.window, ns.parent === window else { return }
                let front = self.frontPages[ObjectIdentifier(object)]?.view
                guard front == nil || front === view, view?.window !== window else { return }
                window.removeChildWindow(ns)
                ns.orderOut(nil)
            }
        }
    }

    /// Chromium makes its window the key window when a page in it goes full screen (`makeKeyAndOrderFront:`, just after
    /// Kite put the page in its own): every key then went to this invisible window until the user clicked. It can't
    /// become key or main any more. The engine's dialogs and bubbles are windows of their own and still can.
    private static var silenced = NSHashTable<NSWindow>.weakObjects()
    private static var silencedClasses: Set<ObjectIdentifier> = []

    private static func keepFromKeyboard(_ ns: NSWindow) {
        silenced.add(ns)
        guard let cls = object_getClass(ns), silencedClasses.insert(ObjectIdentifier(cls)).inserted else { return }
        for selector in [#selector(getter: NSWindow.canBecomeKey), #selector(getter: NSWindow.canBecomeMain)] {
            var original: IMP?
            original = KiteSwizzle(cls, selector, { (window: NSWindow) in
                if MainActor.assumeIsolated({ silenced.contains(window) }) { return false }
                typealias Getter = @convention(c) (NSWindow, Selector) -> Bool
                return original.map { unsafeBitCast($0, to: Getter.self)(window, selector) } ?? false
            } as @convention(block) (NSWindow) -> Bool)
        }
    }

    private func follow(_ view: ChromiumWebView, _ engineWindow: ACWindow) {
        guard let ns = engineWindow.window, let host = view.window, ns !== host else { return }
        Self.keepFromKeyboard(ns)
        ns.alphaValue = 0
        ns.ignoresMouseEvents = true
        ns.hasShadow = false
        ns.isExcludedFromWindowsMenu = true
        ns.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let page = host.convertToScreen(view.convert(view.bounds, to: nil))
        let frame = ns.frameRect(forContentRect: page)
        if ns.frame != frame { ns.setFrame(frame, display: false) }
        if ns.parent !== host {
            ns.parent?.removeChildWindow(ns)
            host.addChildWindow(ns, ordered: .above)
        }
    }

    /// Runs what Kite does about the engine's own tab change (a tab left full screen or closed). The engine is still in the
    /// middle of it: asked to activate a tab then, it stops the whole app (TabStripModel's reentrancy check).
    /// `ChromiumWebView.activateInEngine` waits for the next turn meanwhile.
    private(set) var isChangingTabs = false
    func duringTabChange(_ body: () -> Void) {
        let outer = isChangingTabs
        isChangingTabs = true
        defer { isChangingTabs = outer }
        body()
    }

    /// Kite is opening a tab itself (openTab, restoreTab, duplicateTab): the window delegate leaves it alone.
    private(set) var openingOwnTabs = 0
    func openingOwnTab<T>(_ body: () -> T) -> T {
        openingOwnTabs += 1
        defer { openingOwnTabs -= 1 }
        return body()
    }

    /// Hidden tabs Kite opened (bridge pages, the ad blocker's): never closed as strays.
    private var hiddenTabs: [AnyObject] = []
    func isEngineOwned(_ tab: ACTab) -> Bool {
        hiddenTabs.removeAll { (ArdiaCore.cast($0, to: ACTab.self)?.closed ?? true) }
        return hiddenTabs.contains { ArdiaCore.cast($0, to: ACTab.self)?.tabId == tab.tabId }
    }
}
