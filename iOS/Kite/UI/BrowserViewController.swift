import UIKit
import WebKit

/// The root of a browser window. It owns the tab store and the page area (the selected
/// tab's web view, or the start page for a blank tab), and hosts a *chrome*: the bars
/// around the page. The chrome depends on the window's size, never the device, like Safari:
/// portrait and narrow windows (iPhone, the iPhone Duo's outer display, a narrow iPad
/// window) → `PhoneChrome` (address bar at the bottom, tab overview grid); regular width
/// or a window on its side (iPad, any iPhone in landscape, the Duo's inner display) →
/// `PadChrome` (toolbar and tab bar at the top). It switches live (rotation, folding,
/// resizing) with a cross-fade, keeping the tabs, the page, sheets and a focused address.
///
/// Web content fills the whole view and scrolls under the glass bars; the chrome sets
/// `additionalSafeAreaInsets` so the page's content insets clear them.
@MainActor
final class BrowserViewController: UIViewController {
    let store: TabStore
    /// Holds the web view on screen (or the start page).
    let pageContainer = UIView()
    private(set) var chrome: (UIViewController & BrowserChrome)?
    private(set) var startPage: UIViewController?
    private weak var shownWebView: KiteWebView?
    private var storeObserver: UUID?

    private static let browsers = NSMapTable<TabStore, BrowserViewController>.weakToWeakObjects()
    static func forStore(_ store: TabStore) -> BrowserViewController? { browsers.object(forKey: store) }
    static var all: [BrowserViewController] { browsers.objectEnumerator()?.allObjects.compactMap { $0 as? BrowserViewController } ?? [] }

    init(store: TabStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        Self.browsers.setObject(self, forKey: store)
        TabLifecycle.shared.register(store)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Design.pageBackground
        pageContainer.frame = view.bounds
        pageContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pageContainer.backgroundColor = Design.pageBackground
        view.addSubview(pageContainer)
        installChrome(size: view.bounds.size, animated: false)
        Launch.mark("chromeInstalled")
        foldFocus = FoldFocus(root: view) { [weak self] field in
            // The address field moves with the chrome; page fields are WebKit's; a locked
            // private window keeps its fields closed.
            guard let self else { return true }
            return (self.store.isPrivate && PrivateLock.shared.isLocked)
                || self.chrome.map { field.isDescendant(of: $0.view) } == true
                || sequence(first: field, next: \.superview).contains { $0 is WKWebView }
        }
        storeObserver = store.observe { [weak self] event in self?.handle(event) }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (self: BrowserViewController, previous: UITraitCollection) in
            if self.traitCollection.horizontalSizeClass != previous.horizontalSizeClass {
                self.installChrome(size: self.view.bounds.size, animated: self.view.window != nil)
            }
        }
        if store.visibleTabs.isEmpty { store.open(nil) } else { showSelected() }
        Launch.mark("browserViewLoaded")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Launch.mark("viewDidAppear")
        // The frame is committed at the end of this run-loop turn.
        // (Making the selected tab's web view only after this frame was measured: first frame
        // −105 ms, first paint +530 ms; not done. docs/ios-performance.md)
        DispatchQueue.main.async {
            Launch.mark("firstFrame")
            WebEngine.shared.start()   // a launch to the start page: WebKit after its first frame
        }
    }

    // MARK: Chrome

    /// Regular width (without a window size to go by).
    static func usesPadChrome(_ traits: UITraitCollection) -> Bool { traits.horizontalSizeClass == .regular }

    /// Safari's choice: its tab bar layout at regular width and in any window on its side
    /// wide enough for a tab bar (every iPhone in landscape, the Duo's inner display turned);
    /// the bottom bar in portrait and narrow windows (the Duo's inner display upright is a
    /// tall 669 pt window: the bottom bar, with wider limits).
    static func usesPadChrome(_ traits: UITraitCollection, size: CGSize) -> Bool {
        if traits.horizontalSizeClass == .regular, size.width >= minimumTabBarWidth { return true }
        return size.width > size.height && size.width >= minimumTabBarWidth
    }

    /// Below this a toolbar with a tab bar doesn't fit (narrow iPad windows keep the phone chrome).
    static let minimumTabBarWidth: CGFloat = 600

    /// The chrome on screen is the tab bar layout.
    var showsPadChrome: Bool { chrome is PadChrome }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.installChrome(size: size, animated: true)
        }, completion: { [weak self] _ in
            guard let self else { return }
            // UIKit can refuse a new first responder while it rotates the keyboard.
            self.restoreTyping()
            self.pendingTyping = nil
            // The overview's picture of the page at its new size.
            if let tab = self.store.selected { TabSnapshots.capture(tab) }
        })
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A resize that came without a transition (a scene moved to another display).
        installChrome(size: view.bounds.size, animated: view.window != nil)
        PasswordUI.browserDidLayout(self)
        if view.bounds.size != laidOutSize {
            let resized = laidOutSize != .zero
            laidOutSize = view.bounds.size
            if resized { windowResized() }
            // Folding moves the scene without a size transition: the overview's picture of
            // the page is retaken once the page has drawn at its new size.
            if resized, transitionCoordinator == nil {
                foldFocus?.windowResized()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    if let tab = self?.store.selected { TabSnapshots.capture(tab) }
                }
            }
        }
    }

    private var laidOutSize = CGSize.zero

    // MARK: Find on Page across a fold

    /// Folding or unfolding moves the window to the other display: the keyboard goes, and
    /// WebKit's find bar with it. A find bar that left within a moment of a resize (either
    /// order) comes back with its text.
    private var findLeft: (query: String, time: Date)?
    private var lastResize = Date.distantPast

    @objc private func keyboardWillHide() {
        guard let interaction = shownWebView?.findInteraction, interaction.isFindNavigatorVisible else { return }
        findLeft = (interaction.searchText ?? "", Date())
        if Date().timeIntervalSince(lastResize) < 1 { restoreFind() }
    }

    private func windowResized() {
        lastResize = Date()
        if let findLeft, Date().timeIntervalSince(findLeft.time) < 1 { restoreFind() }
    }

    /// Other text fields (sheets, alerts) typed in across a fold.
    private var foldFocus: FoldFocus?

    private func restoreFind() {
        guard let query = findLeft?.query else { return }
        findLeft = nil
        // Once the new chrome is in place and the window took the keyboard back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.shownWebView?.findInteraction?.isFindNavigatorVisible == false else { return }
            FindOnPage.present(in: self, query: query)
        }
    }

    /// Set while a chrome is being swapped in: loading its view lays out this one (the
    /// iPad chrome's tab bar), which must not start another swap (a fold during a tab swipe
    /// recursed until the stack ran out). A swap asked for meanwhile is checked again once
    /// this one is done, at the size the view has by then.
    private var installingChrome = false
    private var chromeRecheck = false

    private func installChrome(size: CGSize, animated: Bool) {
        let wantsPad = Self.usesPadChrome(traitCollection, size: size)
        if let chrome, (chrome is PadChrome) == wantsPad { return }
        guard !installingChrome else { chromeRecheck = true; return }
        installingChrome = true
        defer {
            installingChrome = false
            if chromeRecheck {
                chromeRecheck = false
                installChrome(size: view.bounds.size, animated: false)
            }
        }
        // A focused address field moves to the new chrome with what was typed.
        let typing = chrome.flatMap { Self.focusedField(in: $0.view) }.map { $0.text ?? "" } ?? pendingTyping
        let old = chrome
        old?.willMove(toParent: nil)
        old?.removeFromParent()
        let new: UIViewController & BrowserChrome = wantsPad ? PadChrome(browser: self) : PhoneChrome(browser: self)
        addChild(new)
        new.view.frame = view.bounds
        new.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if let old { view.insertSubview(new.view, aboveSubview: old.view) } else { view.addSubview(new.view) }
        new.didMove(toParent: self)
        chrome = new
        new.selectedTabDidChange(store.selected)
        new.view.layoutIfNeeded()
        if let typing {
            pendingTyping = typing
            new.focusAddressBar()
            DispatchQueue.main.async { [weak self] in self?.restoreTyping() }
        }
        guard let old else { return }
        if animated, UIView.areAnimationsEnabled, view.window != nil {
            new.view.alpha = 0
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                new.view.alpha = 1
                old.view.alpha = 0
            } completion: { _ in
                old.view.removeFromSuperview()
            }
        } else {
            old.view.removeFromSuperview()
        }
    }

    /// What was typed in the chrome that was replaced, until the new one has it.
    private var pendingTyping: String?

    private func restoreTyping() {
        guard let typing = pendingTyping, let chrome else { return }
        if Self.focusedField(in: chrome.view) == nil { chrome.focusAddressBar() }
        guard let field = Self.focusedField(in: chrome.view) else { return }
        pendingTyping = nil
        field.text = typing
        field.sendActions(for: .editingChanged)
        field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
    }

    private static func focusedField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isFirstResponder { return field }
        for subview in view.subviews { if let found = focusedField(in: subview) { return found } }
        return nil
    }

    // MARK: Store events

    private func handle(_ event: TabStore.Event) {
        switch event {
        case .selected, .reset, .modeChanged:
            showSelected()
        case .tab(let tab, let change):
            if tab === store.selected {
                if change == .webView || change == .url { showPageOrStart() }
                chrome?.selectedTab(tab, changed: change)
            }
        case .removed:
            if store.visibleTabs.isEmpty, !store.isPrivate { store.open(nil) }
        default: break
        }
        chrome?.storeDidChange(event)
    }

    /// Puts the selected tab on screen (its web view, made now if it is a record).
    func showSelected() {
        guard isViewLoaded else { return }
        let tab = store.selected
        if let shown = shownWebView, shown.tab !== tab {
            // Leaving the screen: a snapshot for the tab overview, then out of the view tree
            // (WebKit suspends hidden pages: no timers, no rendering). It stays in the window,
            // under the new page, until WebKit has taken the snapshot (a page already out of
            // the window snapshots blank).
            shownWebView = nil
            if let leaving = shown.tab {
                pageContainer.sendSubviewToBack(shown)
                TabSnapshots.capture(leaving) { [weak self, weak shown] in
                    guard let shown, shown !== self?.shownWebView else { return }
                    shown.removeFromSuperview()
                }
            } else {
                shown.removeFromSuperview()
            }
        }
        showPageOrStart()
        chrome?.selectedTabDidChange(tab)
    }

    private func showPageOrStart() {
        guard let tab = store.selected else { showStartPage(true); return }
        if tab.isBlank && !tab.hasWebView {
            PageCover.clear(self)
            showStartPage(true)
            Preloader.newTabShown(tab, in: store)
            return
        }
        let webView = tab.ensureWebView()
        if webView.superview !== pageContainer {
            shownWebView?.removeFromSuperview()
            webView.frame = pageContainer.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            pageContainer.addSubview(webView)
            shownWebView = webView
        } else if shownWebView !== webView {
            // Back to a page still waiting for its leaving snapshot.
            pageContainer.bringSubviewToFront(webView)
            shownWebView = webView
        }
        PageCover.update(self, tab: tab, webView: webView)
    }

    func showStartPage(_ show: Bool) {
        if show {
            if startPage == nil {
                let page = StartPageFactory.make(self)
                addChild(page)
                page.view.frame = pageContainer.bounds
                page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                pageContainer.addSubview(page.view)
                page.didMove(toParent: self)
                startPage = page
            }
            if let startPage { pageContainer.bringSubviewToFront(startPage.view) }
        } else if let page = startPage {
            page.willMove(toParent: nil)
            page.view.removeFromSuperview()
            page.removeFromParent()
            startPage = nil
        }
    }

    // MARK: Navigation

    /// Opens what the user typed: a URL, or a search with the chosen engine.
    func navigate(_ input: String, in tab: Tab? = nil) {
        guard let url = AddressInput.url(for: input) else { return }
        let tab = tab ?? store.selected ?? store.open(nil)
        AddressBarPrediction.willOpen(input, in: store)
        tab.load(url)
        showPageOrStart()
    }

    /// A link from another app, Shortcuts, Spotlight or Handoff: web pages only (http, https),
    /// never data:, file:, blob: or javascript: (another app must not choose what a tab runs).
    func open(external url: URL) {
        guard let url = Self.externalWebURL(url) else { return }
        openInTab(url)
    }

    /// `url` unwrapped from kite://open?url=… and kites:// (https) / kite:// (http), if it is a web page.
    static func externalWebURL(_ url: URL) -> URL? {
        var url = url
        if url.scheme == "kites" || url.scheme == "kite" {
            if let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
               let decoded = URL(string: target) { url = decoded }
            else if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.scheme = url.scheme == "kites" ? "https" : "http"
                guard let converted = components.url else { return nil }
                url = converted
            }
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// A file another app handed over, once `OpenFiles` made Kite's own copy.
    func open(file url: URL) {
        guard url.isFileURL else { return }
        openInTab(url)
    }

    /// In the blank tab on screen, else a new tab.
    func openInTab(_ url: URL) {
        if let tab = store.selected, tab.isBlank, !tab.hasWebView { tab.load(url); showPageOrStart() }
        else { store.open(url, isPrivate: false) }
    }

    func handle(shortcut: UIApplicationShortcutItem) {
        switch shortcut.type {
        case "newTab": store.open(nil, isPrivate: false); chrome?.focusAddressBar()
        case "newPrivateTab": store.open(nil, isPrivate: true); chrome?.focusAddressBar()
        default: break
        }
    }

    func newTab(focus: Bool = true, isPrivate: Bool? = nil) {
        store.open(nil, isPrivate: isPrivate)
        if focus { chrome?.focusAddressBar() }
    }

    // MARK: Presentation

    /// Presents over whatever is on top (a sheet, the tab overview…).
    func presentOnTop(_ controller: UIViewController, animated: Bool = true) {
        var top: UIViewController = self
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        top.present(controller, animated: animated)
    }

    func sceneWillResignActive() {
        if let tab = store.selected { TabSnapshots.capture(tab) }
    }

    func sceneDidBecomeActive() {}

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }
    /// The start page's picture wants light status bar text.
    override var childForStatusBarStyle: UIViewController? { startPage }

    /// iOS 27: an open UIMenu routes typing to its type-select through the window's first
    /// responder when a hardware keyboard is available, and a first responder that doesn't
    /// answer `isEditable` with false is taken to need the keyboard: the software keyboard
    /// slid up under every menu wherever it isn't minimized (the simulator). Safari's first
    /// responder (WKContentView) answers it; the browser, which holds the key commands, does
    /// too now.
    @objc var isEditable: Bool { false }
    override var keyCommands: [UIKeyCommand]? { KeyCommands.commands(for: self) }
}

/// What a chrome (the bars around the page) implements.
@MainActor
protocol BrowserChrome: AnyObject {
    init(browser: BrowserViewController)
    /// A different tab is on screen (or none).
    func selectedTabDidChange(_ tab: Tab?)
    /// The tab on screen changed (title, URL, progress…).
    func selectedTab(_ tab: Tab, changed: Tab.Change)
    /// Any store event (tabs added, moved, closed; private mode).
    func storeDidChange(_ event: TabStore.Event)
    func focusAddressBar()
    /// Tab overview (all tabs as a grid).
    func showTabOverview()
}

/// The start page shown for a blank tab. Replaced by the full start page (favorites,
/// frequently visited, privacy report) where it is built.
@MainActor
enum StartPageFactory {
    static var make: (BrowserViewController) -> UIViewController = { _ in
        let controller = UIViewController()
        controller.view.backgroundColor = Design.pageBackground
        return controller
    }
}

/// Snapshots of tabs for the tab overview (and the tab swipe, and the cover a tab shows
/// until its page paints). Taken when a tab leaves the screen, when the overview opens, when
/// the app leaves the screen, and once a page on screen has loaded (so a tab left mid-load
/// or never left still has its picture). Stored by `SnapshotStore`.
@MainActor
enum TabSnapshots {
    static func install() {
        WebHooks.shared.didFinish.append { tab in scheduleRefresh(tab) }
    }

    static func capture(_ tab: Tab, completion: (() -> Void)? = nil) {
        guard let webView = tab.webView, webView.window != nil, webView.bounds.width > 0 else { completion?(); return }
        // A page that hasn't drawn anything yet would snapshot blank: the overview's
        // placeholder (the site's tile) reads better. Once it has painted, a page still
        // loading (a slow ad, a page without a title) is worth a picture.
        if tab.isLoading, !PageCover.hasPainted(webView), tab.title.isEmpty { completion?(); return }
        refreshes[tab.id]?.cancel()
        refreshes[tab.id] = nil
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        // At most SnapshotStore.maxPixelWidth pixels wide (WebKit renders it at that size).
        let scale = webView.window?.screen.scale ?? 2
        let width = snapshotWidth(for: webView.bounds.width, scale: scale)
        configuration.snapshotWidth = NSNumber(value: Double(width))
        // The app may be leaving the screen (`sceneWillResignActive`): WebKit's answer and
        // the store come before it is suspended.
        let finished = SnapshotStore.backgroundTask()
        webView.takeSnapshot(with: configuration) { [weak webView] image, _ in
            MainActor.assumeIsolated {
                if let image = image ?? webView.flatMap({ drawn($0, width: width) }) { tab.snapshot = image }
                completion?()
                finished()
            }
        }
    }

    /// WebKit gave no picture: the web view's layers as on screen, drawn at the snapshot's size.
    private static func drawn(_ webView: WKWebView, width: CGFloat) -> UIImage? {
        guard webView.window != nil, webView.bounds.width > 0 else { return nil }
        let factor = width / webView.bounds.width
        let size = CGSize(width: width, height: (webView.bounds.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = webView.window?.screen.scale ?? 2
        format.opaque = true
        var drewSomething = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            drewSomething = webView.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: false)
        }
        return drewSomething ? image : nil
    }

    // MARK: After a load

    private static var refreshes: [UUID: DispatchWorkItem] = [:]

    /// A page finished loading in the tab on screen: its picture, a moment later (web fonts,
    /// images decoding), unless the finger is on the page then (it comes when it lifts, or
    /// when the tab leaves the screen).
    private static func scheduleRefresh(_ tab: Tab, attempt: Int = 0) {
        refreshes[tab.id]?.cancel()
        let work = DispatchWorkItem { [weak tab] in
            MainActor.assumeIsolated {
                guard let tab else { return }
                refreshes[tab.id] = nil
                guard let store = tab.store, store.selected === tab, let webView = tab.webView, webView.window != nil,
                      UIApplication.shared.applicationState == .active else { return }
                let scrolling = webView.scrollView.isTracking || webView.scrollView.isDecelerating
                if scrolling {
                    if attempt < 4 { scheduleRefresh(tab, attempt: attempt + 1) }
                    return
                }
                capture(tab)
            }
        }
        refreshes[tab.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.6 : 1.0), execute: work)
    }
}
