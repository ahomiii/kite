import UIKit
import WebKit

/// A tab. Its web view exists only while needed: a restored or slept tab is a record
/// (URL, title, WebKit's `interactionState` for back/forward and scroll position, a
/// snapshot for the tab overview) until it is shown, so a cold launch with 100 tabs
/// costs no web content processes.
@MainActor
final class Tab: NSObject {
    let id: UUID
    let isPrivate: Bool
    /// The page's URL (the last committed one; for a record, the URL to restore).
    var url: URL? { didSet { if url != oldValue { changed(.url) } } }
    var title: String = "" { didSet { if title != oldValue { changed(.title) } } }
    var favicon: UIImage? { didSet { changed(.favicon) } }
    /// Last time the tab was on screen (stamped when it leaves the screen, too).
    var lastActive = Date()
    /// What the tab looked like (tab overview), taken when it leaves the screen. Kept
    /// downscaled and compressed (disk; private tabs: memory only) with a small decoded
    /// cache (`SnapshotStore`), not one full-screen bitmap per tab.
    var snapshot: UIImage? {
        get { SnapshotStore.shared.image(for: id, isPrivate: isPrivate) }
        set { SnapshotStore.shared.store(newValue, for: id, isPrivate: isPrivate); changed(.snapshot) }
    }
    /// WebKit's session (back/forward list, scroll, form state), saved for records.
    var interactionState: Data?
    /// Pinned (Safari): first in its list, a compact tile, kept by Close All and Close
    /// Other Tabs. Saved with the session.
    var isPinned = false
    /// The tab group it belongs to (nil: the window's ungrouped tabs). Private tabs never
    /// have one. The store keeps it in step with the lists.
    var groupID: UUID?
    /// The page is muted (the mute belongs to the tab: a web view made later starts muted).
    private(set) var isMuted = false
    /// WebKit says the page is playing audio (`_isPlayingAudio`, KVO-compliant on iOS too).
    private(set) var isAudible = false {
        didSet {
            guard isAudible != oldValue else { return }
            if oldValue { audibleEndedAt = ProcessInfo.processInfo.systemUptime }
            changed(.audio)
        }
    }

    // MARK: What a reload would lose (TabLifecycle.protection, the Mac's rules)

    /// When the page last stopped playing sound (uptime): a tab heard a moment ago is not slept
    /// (paused between two tracks).
    private(set) var audibleEndedAt: TimeInterval?
    /// The user typed into the page (a trusted `input` event in any frame, from the autofill
    /// loader script), until the next main-frame commit or same-document URL change.
    var hadUserEdits = false
    /// Slept with text typed into it: the page that comes back (its form state restored) is still protected.
    private var editsSurviveNextCommit = false
    /// A video of the page plays in picture in picture (WebKit's UI delegate tells).
    var isInPictureInPicture = false
    /// The main frame shows a PDF (its scroll position is lost on reload).
    private(set) var showsPDF = false
    /// The MIME type of the main-frame response the policy just allowed (becomes `showsPDF` at commit).
    var pendingMainFrameMIMEType: String?
    /// When the current main-frame load started (uptime): a page loading for minutes is not "loading".
    private(set) var loadStartedAt: TimeInterval = 0
    /// The URL of the last commit (a later URL change without a load is a same-document navigation).
    private var committedURL: URL?

    #if DEBUG
    func setAudibleEndedForTesting(secondsAgo: TimeInterval) { audibleEndedAt = ProcessInfo.processInfo.systemUptime - secondsAgo }
    func setShowsPDFForTesting(_ pdf: Bool) { showsPDF = pdf }
    func setLoadStartedForTesting(secondsAgo: TimeInterval) { loadStartedAt = ProcessInfo.processInfo.systemUptime - secondsAgo }
    #endif
    /// The tab that opened this one (closing returns to it, like Safari).
    weak var opener: Tab?
    /// Owner, for closing itself (popups the blocker stopped, `window.close()`).
    weak var store: TabStore?

    private(set) var webView: KiteWebView?
    private(set) var isLoading = false { didSet { if isLoading != oldValue { changed(.loading) } } }
    private(set) var progress: Double = 0 { didSet { changed(.progress) } }
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// Ad-blocker count for the current page.
    var blockedCount = 0 { didSet { if blockedCount != oldValue { changed(.blocked) } } }
    /// The page has a certificate the system trusts (https, no mixed content).
    private(set) var isSecure = false

    lazy var webDelegate = TabWebDelegate(tab: self)
    private var observations: [NSKeyValueObservation] = []
    private var audioObserver: TabAudioObserver?

    init(id: UUID = UUID(), url: URL?, title: String = "", isPrivate: Bool) {
        self.id = id
        self.url = url
        self.title = title
        self.isPrivate = isPrivate
    }

    // MARK: Change notifications

    enum Change { case url, title, favicon, loading, progress, navigation, snapshot, blocked, webView, audio }

    private var observers: [UUID: (Tab, Change) -> Void] = [:]

    @discardableResult
    func observe(_ body: @escaping (Tab, Change) -> Void) -> UUID {
        let token = UUID()
        observers[token] = body
        return token
    }

    func removeObserver(_ token: UUID?) { if let token { observers[token] = nil } }

    /// Notifies observers (features call it with `.navigation` when page state they own,
    /// like Reader availability, changes).
    func changed(_ change: Change) {
        for observer in observers.values { observer(self, change) }
        store?.tabChanged(self, change)
    }

    // MARK: Web view

    var hasWebView: Bool { webView != nil }

    /// The tab's web view, made (and its page restored or loaded) on first use.
    @discardableResult
    func ensureWebView() -> KiteWebView {
        if let webView { return webView }
        let webView = WebEngine.shared.takeSpareWebView(isPrivate: isPrivate)
            ?? KiteWebView(frame: .zero, configuration: WebEngine.shared.makeConfiguration(isPrivate: isPrivate))
        install(webView)
        Launch.mark("webViewCreated")
        // The connection starts while WebKit launches the page's process (Preconnect).
        if !isPrivate { Preconnect.hint(url, webView: webView) }
        if let state = interactionState {
            webView.interactionState = state
            interactionState = nil
        } else if let url {
            Self.startLoad(url, in: webView)
        }
        Launch.mark("firstLoadCalled")
        return webView
    }

    /// Adopts a web view WebKit made (window.open): its configuration is the opener's.
    func adopt(_ webView: KiteWebView) {
        install(webView)
    }

    private func install(_ webView: KiteWebView) {
        self.webView = webView
        webView.tab = self
        webView.navigationDelegate = webDelegate
        webView.uiDelegate = webDelegate
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        WebInspector.apply(to: webView)   // off unless Settings ▸ Advanced ▸ Web Inspector
        webView.backgroundColor = Design.pageBackground
        webView.isOpaque = false
        webView.scrollView.backgroundColor = Design.pageBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .always
        WebKitPrivate.observeRenderingProgress(webView, WebKitPrivate.firstVisuallyNonEmptyLayout)
        observations = [
            webView.observe(\.title) { [weak self] web, _ in MainActor.assumeIsolated { if let t = web.title, !t.isEmpty { self?.title = t } } },
            webView.observe(\.url) { [weak self] web, _ in
                MainActor.assumeIsolated {
                    guard let self, let u = web.url else { return }
                    self.url = u
                    // A single-page app moved on (sent the message, saved the form) without a load:
                    // what was typed before is no longer unsaved.
                    if !web.isLoading, let committed = self.committedURL, u != committed {
                        self.hadUserEdits = false
                        self.committedURL = u
                    }
                }
            },
            webView.observe(\.isLoading) { [weak self] web, _ in MainActor.assumeIsolated { self?.isLoading = web.isLoading } },
            webView.observe(\.estimatedProgress) { [weak self] web, _ in MainActor.assumeIsolated { self?.progress = web.estimatedProgress } },
            webView.observe(\.canGoBack) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoBack = web.canGoBack; self?.changed(.navigation) } },
            webView.observe(\.canGoForward) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoForward = web.canGoForward; self?.changed(.navigation) } },
            webView.observe(\.hasOnlySecureContent) { [weak self] web, _ in MainActor.assumeIsolated { self?.isSecure = web.hasOnlySecureContent && web.url?.scheme == "https" } },
        ]
        audioObserver = TabAudioObserver(webView: webView) { [weak self] playing in self?.isAudible = playing }
        isAudible = WebKitPrivate.isPlayingAudio(webView)
        if isMuted { WebKitPrivate.setPageMuted(webView, true) }
        changed(.webView)
    }

    /// Drops the web view (sleep, memory pressure): the tab becomes a record again and
    /// reloads where it was when next shown.
    /// Its page is closed explicitly (`WebKitPrivate.closePage`): the web content process
    /// exits even if something still holds the web view.
    func sleep() {
        guard let webView else { return }
        interactionState = webView.interactionState as? Data
        observations = []
        audioObserver = nil
        isAudible = false
        isInPictureInPicture = false
        // Typed text comes back with WebKit's form state when the tab is shown again: still protected then.
        editsSurviveNextCommit = hadUserEdits
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        self.webView = nil
        isLoading = false
        WebKitPrivate.closePage(webView)
        changed(.webView)
    }

    /// Preloader: the tab shows `webView` (a page loaded hidden, now on its way to `url`) from
    /// now on. Returns the web view it showed until now (the Preloader keeps it on screen until
    /// the new page paints).
    func takeOver(_ webView: KiteWebView, url: URL) -> KiteWebView? {
        let previous = self.webView
        if let previous {
            observations = []
            audioObserver = nil
            previous.navigationDelegate = nil
            previous.uiDelegate = nil
            previous.tab = nil
        }
        interactionState = nil
        hadUserEdits = false
        editsSurviveNextCommit = false
        isInPictureInPicture = false
        // The web view first: the URL's change notification shows the page, and without one
        // the browser would make (and load) a web view of its own.
        install(webView)
        self.url = webView.url ?? url
        if let title = webView.title, !title.isEmpty { self.title = title }
        isLoading = webView.isLoading
        progress = webView.estimatedProgress
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isSecure = webView.hasOnlySecureContent && webView.url?.scheme == "https"
        changed(.navigation)
        return previous
    }

    // MARK: Navigation

    func load(_ url: URL) {
        if Preloader.adopt(url, into: self) {   // loaded hidden ahead of time (Performance mode)
            // The Preloader unmutes the page it hands over; the tab's own mute stays.
            if isMuted, let webView { WebKitPrivate.setPageMuted(webView, true) }
            return
        }
        let url = WebHooks.shared.rewriteUserURL?(self, url) ?? url   // Link Tracking Protection
        self.url = url
        let webView = self.webView ?? { interactionState = nil; return ensureWebView() }()
        if webView.url != nil || webView.isLoading || webView.backForwardList.currentItem != nil {
            Self.startLoad(url, in: webView)
        }
    }

    /// Mutes or unmutes the page (WebKit's page muting: the page itself can't tell).
    func setMuted(_ muted: Bool) {
        guard muted != isMuted else { return }
        isMuted = muted
        if let webView { WebKitPrivate.setPageMuted(webView, muted) }
        changed(.audio)
    }

    /// Restored from the session (no web view yet).
    func restoreMuted(_ muted: Bool) { isMuted = muted }

    /// The speaker a tab shows: playing (tap mutes), muted (tap unmutes), or none.
    var audioSymbol: String? {
        if isMuted { return "speaker.slash.fill" }
        return isAudible ? "speaker.wave.2.fill" : nil
    }

    /// Loads `url` in `webView`; a file (one another app handed over, a download) with read
    /// access to nothing but itself, or its own folder when that holds only it (`OpenFiles`).
    /// Its scripts are off (`TabWebDelegate`).
    static func startLoad(_ url: URL, in webView: WKWebView) {
        if url.isFileURL { webView.loadFileURL(url, allowingReadAccessTo: OpenFiles.readAccess(for: url)) }
        else { webView.load(URLRequest(url: url)) }
    }

    func reload() {
        if let webView { webView.reload() } else { ensureWebView() }
    }
    func stop() { webView?.stopLoading() }
    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    // Called by TabWebDelegate.
    func loadStarted() { loadStartedAt = ProcessInfo.processInfo.systemUptime }

    func didCommit() {
        showsPDF = pendingMainFrameMIMEType?.lowercased() == "application/pdf"
        pendingMainFrameMIMEType = nil
        // A new document: nothing typed into it yet, unless it is the page a sleep took away coming back.
        hadUserEdits = editsSurviveNextCommit
        editsSurviveNextCommit = false
        committedURL = webView?.url
        changed(.navigation)
    }

    func didFinish() {
        progress = 1
    }

    /// The text the address field shows when not editing: Safari shows the host
    /// ("apple.com") unless "Show full website address" is on.
    var displayHost: String { Self.addressText(for: url, fullURL: Preferences.shared.showFullURL) }

    /// What both chromes (the iPhone pill, the iPad field and its collapsed host) and the tab bar
    /// show as a page's address: never anything the page chose (its title), always short.
    /// - http, https: the host without "www." (the whole URL with "Show full website address");
    /// - blob: the host of the page that made it (its origin is inside the blob URL);
    /// - data: a fixed label (the URL is the page itself, often a long base64 tail);
    /// - file: the file's name;
    /// - about: (about:blank?x, about:srcdoc): nothing, as a blank tab.
    static func addressText(for url: URL?, fullURL: Bool) -> String {
        guard let url, let scheme = url.scheme?.lowercased() else { return "" }
        func site(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
        switch scheme {
        case "http", "https":
            if fullURL { return url.absoluteString }
            return url.host.map(site) ?? ""
        case "blob":
            let inner = URL(string: String(url.absoluteString.dropFirst("blob:".count)))
            guard let host = inner?.host, !host.isEmpty, ["http", "https"].contains(inner?.scheme?.lowercased()) else { return dataLabel }
            return site(host)
        case "data": return dataLabel
        case "file": return url.lastPathComponent.isEmpty ? "File" : url.lastPathComponent
        case "about": return ""
        default: return scheme + ":"
        }
    }

    /// The address shown for a page with no site of its own (a data: URL, a blob: of one).
    static let dataLabel = "Data URL"

    var isBlank: Bool { url == nil || url?.absoluteString == "about:blank" }
}

/// Watches WebKit's KVO-compliant `_isPlayingAudio` (the Mac app's AudioObserver). WebKit
/// sends the change notifications from code shared by macOS and iOS; nil when this WebKit
/// has no such property.
private final class TabAudioObserver: NSObject {
    private weak var webView: WKWebView?
    private let handler: @MainActor (Bool) -> Void
    private static let key = "_isPlayingAudio"

    @MainActor
    init?(webView: WKWebView, handler: @escaping @MainActor (Bool) -> Void) {
        guard webView.responds(to: NSSelectorFromString(Self.key)) else { return nil }
        self.webView = webView
        self.handler = handler
        super.init()
        webView.addObserver(self, forKeyPath: Self.key, options: [.new], context: nil)
    }

    deinit { webView?.removeObserver(self, forKeyPath: Self.key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let playing = (change?[.newKey] as? Bool) ?? false
        if Thread.isMainThread { MainActor.assumeIsolated { handler(playing) } }
        else { DispatchQueue.main.async { MainActor.assumeIsolated { self.handler(playing) } } }
    }
}

/// The app's web view: remembers its tab, and keeps WebKit's input accessory and
/// menus Safari-like.
final class KiteWebView: WKWebView {
    weak var tab: Tab?
}
