import AppKit
import WebKit

/// Lightweight error page rendered into the failing tab.
@MainActor
enum ErrorPage {
    /// `proceedToken`: a certificate error the user may click through. The page's
    /// "Visit this website anyway" link carries it (TabWebDelegate checks it).
    static func show(_ error: NSError, url: URL?, in webView: WKWebView, proceedToken: String? = nil) {
        let title: String
        switch error.code {
        case NSURLErrorNotConnectedToInternet: title = "You’re not connected to the internet"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: title = "This site can’t be reached"
        case NSURLErrorTimedOut: title = "The connection timed out"
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorSecureConnectionFailed: title = "Your connection isn’t private"
        default: title = "This page couldn’t load"
        }
        let host = url?.host ?? ""
        let message = escape(error.localizedDescription)
        let html = """
        <!doctype html><meta charset=utf-8><meta name=color-scheme content="light dark"><title>\(escape(host))</title>
        <style>body{font:14px -apple-system,system-ui;display:grid;place-items:center;height:90vh;margin:0;color:#555}
        @media(prefers-color-scheme:dark){body{color:#aaa;background:#1e1f22}}main{max-width:480px}
        h1{font-size:22px;font-weight:600;color:CanvasText}button{font:inherit;padding:6px 16px;border-radius:8px;border:0;background:#3b6df2;color:#fff}</style>
        <main><h1>\(escape(title))</h1><p><b>\(escape(host))</b> — \(message)</p>
        \(proceedToken.map { proceedHTML(host: host, token: $0, canGoBack: webView.canGoBack) } ?? "<button onclick=\"location.reload()\">Try again</button>")</main>
        """
        webView.loadSimulatedRequest(URLRequest(url: url ?? URL(string: "about:blank")!), responseHTML: html)
    }

    #if DEBUG
    /// Self-test: answers the "Visit anyway?" warning instead of a sheet.
    static var confirmHook: ((String) -> Bool)?
    #endif

    /// The URL scheme of the "Visit this website anyway" link (never loaded: the
    /// navigation policy catches it).
    static let proceedScheme = "kite-proceed"

    private static func proceedHTML(host: String, token: String, canGoBack: Bool) -> String {
        """
        <style>.warn{color:#c2410c}@media(prefers-color-scheme:dark){.warn{color:#fb923c}}
        .row{display:flex;align-items:center;gap:18px;margin-top:20px}a{color:inherit}</style>
        <p class=warn>Someone could be pretending to be this site to steal what you send, like passwords, messages or card details.</p>
        <div class=row><button onclick="\(canGoBack ? "history.back()" : "location.reload()")">\(canGoBack ? "Go Back" : "Try again")</button>
        <a href="\(proceedScheme):\(escape(token))">Visit this website anyway</a></div>
        """
    }

    /// The warning before visiting a site with an invalid certificate. "Go Back" is the default.
    static func confirmProceed(host: String, in window: NSWindow, completion: @escaping @MainActor (Bool) -> Void) {
        #if DEBUG
        if let confirmHook { completion(confirmHook(host)); return }
        #endif
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Visit “\(host)” anyway?"
        alert.informativeText = "Its certificate isn’t valid, so Kite can’t confirm this is the real \(host). Someone on your network could read or change what you send. Don’t enter passwords or payment details here.\n\nKite allows this certificate until you quit."
        alert.addButton(withTitle: "Go Back")
        let visit = alert.addButton(withTitle: "Visit Website")
        visit.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in completion(response == .alertSecondButtonReturn) }
    }

    /// The URL scheme of the blocked-page screen's "Visit anyway" link (never loaded: the
    /// navigation policy catches it).
    static let unblockScheme = "kite-unblock"

    /// Kite's ad blocker stopped a whole page (a `||host^` rule matched the page itself, e.g. an
    /// ad shortener behind a YouTube description link): said so, with Go Back (or Close Tab for a
    /// tab with nothing to go back to) and "Visit anyway" (`token`: TabWebDelegate checks it).
    /// Like uBlock Origin's blocked-page screen, instead of a tab that does nothing or vanishes.
    static func showBlocked(url: URL, in webView: WKWebView, token: String) {
        let host = url.host ?? url.absoluteString
        let site = BlockerBridge.site(for: host)
        let html = """
        <!doctype html><meta charset=utf-8><meta name=color-scheme content="light dark"><title>\(escape(host))</title>
        <style>body{font:14px -apple-system,system-ui;display:grid;place-items:center;height:90vh;margin:0;color:#555}
        @media(prefers-color-scheme:dark){body{color:#aaa;background:#1e1f22}}main{max-width:480px}
        h1{font-size:22px;font-weight:600;color:CanvasText}button{font:inherit;padding:6px 16px;border-radius:8px;border:0;background:#3b6df2;color:#fff}
        .row{display:flex;align-items:center;gap:18px;margin-top:20px}a{color:inherit}code{font:12px ui-monospace,monospace;word-break:break-all}</style>
        <main><h1>Kite blocked this page</h1>
        <p><b>\(escape(host))</b> is on one of the ad and tracker lists Kite’s ad blocker uses, so Kite didn’t open it. Sites like this are often ad-funded link shorteners or redirect pages.</p>
        <p><code>\(escape(url.absoluteString))</code></p>
        <div class=row><button onclick="history.length > 1 ? history.back() : window.close()">\(webView.canGoBack ? "Go Back" : "Close Tab")</button>
        <a href="\(unblockScheme):\(escape(token))">Visit anyway</a></div>
        <p style="font-size:12px;margin-top:24px">“Visit anyway” turns the ad blocker off for \(escape(site)) until you quit Kite.</p></main>
        """
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
    }

    /// After the page's web content process crashed repeatedly (TabWebDelegate's
    /// back-off): no automatic reload, a Reload button instead.
    static func showCrashed(url: URL?, in webView: WKWebView) {
        let host = url?.host ?? ""
        // In Chromium this page is a `data:` document: reloading it would only show it again.
        let reload = webView.isChromium ? "location.replace(this.dataset.url)" : "location.reload()"
        let html = """
        <!doctype html><meta charset=utf-8><meta name=color-scheme content="light dark"><title>\(escape(host))</title>
        <style>body{font:14px -apple-system,system-ui;display:grid;place-items:center;height:90vh;margin:0;color:#555}
        @media(prefers-color-scheme:dark){body{color:#aaa;background:#1e1f22}}main{max-width:480px}
        h1{font-size:22px;font-weight:600;color:CanvasText}button{font:inherit;padding:6px 16px;border-radius:8px;border:0;background:#3b6df2;color:#fff}</style>
        <main><h1>This page crashed</h1><p><b>\(escape(host))</b> — the page stopped working several times in a row, so Kite didn’t reload it again.</p>
        <button data-url="\(escape(url?.absoluteString ?? "about:blank"))" onclick="\(reload)">Reload</button></main>
        """
        webView.loadSimulatedRequest(URLRequest(url: url ?? URL(string: "about:blank")!), responseHTML: html)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Safari's "Do you want to allow this page to open “App”?" for links to other
/// apps (mailto:, zoommtg:, …). Only called for links the user clicked; an allowed
/// site + scheme pair is remembered until Kite quits.
@MainActor
enum ExternalAppPrompt {
    private static var allowed: Set<String> = []
    private static var showing = false

    #if DEBUG
    /// Self-test: called instead of asking or opening anything.
    static var testHook: ((URL, String) -> Void)?
    #endif

    static func open(_ url: URL, site: String, in window: NSWindow?, isPrivate: Bool = false) {
        #if DEBUG
        if let testHook { testHook(url, site); return }
        #endif
        guard let scheme = url.scheme?.lowercased(), scheme != "file",
              let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        // An agent's off-screen window: nobody would see the question, and while it stayed up
        // (`showing`) every later link to another app, the user's own too, would do nothing.
        if AgentHeadless.isHiddenWindow(window) { return }
        let key = (!isPrivate && !site.isEmpty) ? (site.lowercased() + "|" + scheme) : nil
        if let key, allowed.contains(key) { NSWorkspace.shared.open(url); return }
        guard let window, window.attachedSheet == nil, !showing else { return }
        let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        let alert = NSAlert()
        alert.messageText = "Do you want to allow this page to open “\(name)”?"
        alert.informativeText = site.isEmpty ? "A web page wants to open another app." : "“\(site)” wants to open another app."
        alert.icon = NSWorkspace.shared.icon(forFile: app.path)
        // Cancel is the default button so accidental Return / Space cannot launch an external app.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Allow")
        showing = true
        alert.beginSheetModal(for: window) { response in
            showing = false
            guard response == .alertSecondButtonReturn else { return }
            if let key { allowed.insert(key) }
            NSWorkspace.shared.open(url)
        }
    }
}

/// JavaScript and HTTP auth dialogs as window sheets.
@MainActor
enum Dialogs {
    /// Dialogs a page showed in one web view, per host: from the second one on, the
    /// sheet offers to stop them, so a page can't hold the window with an endless
    /// `alert()` loop (a sheet blocks its window: no tab switch, no close).
    private final class History {
        var shown: [String: Int] = [:]
        var suppressed: Set<String> = []
    }
    private static let histories = NSMapTable<WKWebView, History>.weakToStrongObjects()

    private static func history(_ webView: WKWebView) -> History {
        if let history = histories.object(forKey: webView) { return history }
        let history = History()
        histories.setObject(history, forKey: webView)
        return history
    }

    /// The user ticked "Don’t allow … to show more dialogs" for `host` in this tab.
    static func isSuppressed(_ host: String, in webView: WKWebView?) -> Bool {
        webView.flatMap { histories.object(forKey: $0) }?.suppressed.contains(host.lowercased()) ?? false
    }

    static func suppress(_ host: String, in webView: WKWebView) { history(webView).suppressed.insert(host.lowercased()) }

    /// Counts a dialog; true when it should offer the "no more dialogs" checkbox.
    static func noteShown(_ host: String, in webView: WKWebView) -> Bool {
        let history = history(webView), key = host.lowercased()
        history.shown[key, default: 0] += 1
        return history.shown[key, default: 0] > 1
    }

    /// The longest page text a dialog shows: a page's `alert("x".repeat(1e7))` would
    /// otherwise lay out megabytes of text in the sheet on the main thread (every window
    /// frozen) and grow it past the screen.
    static let maxMessageLength = 4000

    private static func makeAlert(_ message: String, host: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = host.isEmpty ? "This page says" : "\(host) says"
        alert.informativeText = message.utf16.count > maxMessageLength ? String(message.prefix(maxMessageLength)) + "…" : message
        return alert
    }

    /// A sheet on the tab's window. A tab without a window (background, being
    /// closed) gets the dialog dismissed (Cancel) instead of an app-modal alert that
    /// would block every window, and so does a page whose dialogs the user turned off.
    private static func run(_ alert: NSAlert, host: String, for webView: WKWebView?,
                            completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard let webView, let window = webView.window, !isSuppressed(host, in: webView) else {
            completion(.alertSecondButtonReturn); return
        }
        if noteShown(host, in: webView) {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = host.isEmpty ? "Don’t allow this page to show more dialogs"
                                                          : "Don’t allow \(host) to show more dialogs"
        }
        alert.beginSheetModal(for: window) { [weak webView] response in
            if alert.suppressionButton?.state == .on, let webView { suppress(host, in: webView) }
            completion(response)
        }
    }

    static func alert(_ message: String, host: String, for webView: WKWebView?, completion: @escaping () -> Void) {
        let alert = makeAlert(message, host: host)
        alert.addButton(withTitle: "OK")
        run(alert, host: host, for: webView) { _ in completion() }
    }

    static func confirm(_ message: String, host: String, for webView: WKWebView?, completion: @escaping (Bool) -> Void) {
        let alert = makeAlert(message, host: host)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        run(alert, host: host, for: webView) { completion($0 == .alertFirstButtonReturn) }
    }

    static func prompt(_ message: String, defaultText: String?, host: String, for webView: WKWebView?,
                       completion: @escaping (String?) -> Void) {
        let alert = makeAlert(message, host: host)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        run(alert, host: host, for: webView) { completion($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    /// What the HTTP sign-in sheet says. The server names itself only through its
    /// address: the realm is the server's own text (shown as a quote, shortened), and a
    /// request from another server than the page's (an image, a frame) is called out,
    /// so a page can't pass a third party's password prompt off as its own.
    /// `pageHosts`: the hosts of the page on screen and of a load the user started.
    static func credentialsText(for space: URLProtectionSpace, pageHosts: [String]) -> (title: String, detail: String) {
        var server = URLDisplay.displayHost(space.host)
        let defaultPort = space.port == 0 || (space.protocol == "https" && space.port == 443) || (space.protocol == "http" && space.port == 80)
        if !defaultPort { server += ":\(space.port)" }
        var lines: [String] = []
        let title: String
        if space.isProxy() {
            title = "The proxy \(server) needs a user name and password"
        } else {
            title = "Sign in to \(server)"
            let hosts = pageHosts.map { $0.lowercased() }
            if !hosts.isEmpty, !hosts.contains(space.host.lowercased()) {
                lines.append("This request comes from \(server), not from the site in the address bar.")
            }
        }
        if !space.receivesCredentialSecurely { lines.append("Your password will be sent without encryption.") }
        if let realm = space.realm?.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces), !realm.isEmpty {
            lines.append("The server says: “\(realm.count > 80 ? String(realm.prefix(80)) + "…" : realm)”")
        }
        return (title, lines.joined(separator: "\n"))
    }

    #if DEBUG
    /// Self-tests: answers the sign-in sheet (by its title) instead of showing it.
    static var credentialsForTesting: ((String) -> URLCredential?)?
    #endif

    static func credentials(for space: URLProtectionSpace, pageHosts: [String] = [], in window: NSWindow,
                            completion: @escaping (URLCredential?) -> Void) {
        let text = credentialsText(for: space, pageHosts: pageHosts)
        #if DEBUG
        if let credentialsForTesting { completion(credentialsForTesting(text.title)); return }
        #endif
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.detail
        let user = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        user.placeholderString = "User name"
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        password.placeholderString = "Password"
        let stack = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        stack.addSubview(user)
        stack.addSubview(password)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = user
        alert.beginSheetModal(for: window) { response in
            completion(response == .alertFirstButtonReturn
                       ? URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession)
                       : nil)
        }
    }
}

/// User names and passwords given to HTTP sign-ins in this run, per data store (a private window's
/// own go with it). WebKit keeps them for pages itself but doesn't use them for downloads. Memory only.
@MainActor
enum SessionCredentials {
    private final class Saved { var bySpace: [URLProtectionSpace: URLCredential] = [:] }
    private static let stores = NSMapTable<WKWebsiteDataStore, Saved>.weakToStrongObjects()

    static func remember(_ credential: URLCredential, for space: URLProtectionSpace, in store: WKWebsiteDataStore?) {
        guard let store else { return }
        let saved = stores.object(forKey: store) ?? Saved()
        saved.bySpace[space] = credential
        stores.setObject(saved, forKey: store)
    }

    static func credential(for space: URLProtectionSpace, in store: WKWebsiteDataStore?) -> URLCredential? {
        store.flatMap { stores.object(forKey: $0) }?.bySpace[space]
    }

    static func forget(in store: WKWebsiteDataStore) { stores.removeObject(forKey: store) }
}

/// Whether Kite may put a question of its own (a sign-in, a print panel) on a window.
@MainActor
enum UserWindow {
    /// Open, not in the Dock, and one the user sees.
    static func canAsk(in window: NSWindow) -> Bool { !isNeverSeen(window) && window.isVisible }

    /// A test's, headless or an agent's off-screen window.
    static func isNeverSeen(_ window: NSWindow?) -> Bool {
        #if DEBUG
        if testWindowsCount { return AgentHeadless.isHidden || AgentHeadless.isHiddenWindow(window) }
        #endif
        return AppDelegate.isBackground || AgentHeadless.isHiddenWindow(window)
    }

    #if DEBUG
    /// Self-tests: their off-screen windows count as the user's (with the panels replaced by hooks).
    static var testWindowsCount = false
    #endif
}

/// URLs dropped on the tab strip, the sidebar or the address bar (each preset opens
/// them in a tab). A drag that started in a web page carries whatever the page put on
/// the pasteboard: it may only open web pages, never Kite's own pages or local files
/// (loads the app itself starts are allowed to reach those). Drags from other apps
/// (Finder, another browser) may also open files; Kite's own views anything loadable.
@MainActor
enum URLDrop {
    /// Where a drag started.
    enum Source {
        /// A web view showing this page (nil: no page yet).
        case page(URL?)
        /// One of Kite's own views (bookmarks bar, sidebar).
        case app
        /// Another app.
        case external
    }

    static func url(from info: NSDraggingInfo) -> URL? {
        guard let url = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil)?.first as? URL else { return nil }
        return allows(url, from: source(of: info)) ? url : nil
    }

    /// Whether a drag may open `url` (the omnibox resolves dropped text itself).
    static func allows(_ url: URL, from info: NSDraggingInfo) -> Bool { allows(url, from: source(of: info)) }

    static func allows(_ url: URL, from source: Source) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" { return true }
        switch source {
        case .page(let page): return scheme == InternalPages.scheme && page?.scheme?.lowercased() == InternalPages.scheme
        case .app: return scheme == InternalPages.scheme || scheme == "file"
        case .external: return scheme == "file"
        }
    }

    private static func source(of info: NSDraggingInfo) -> Source {
        guard let origin = info.draggingSource else { return .external }
        var view = origin as? NSView
        while let current = view {
            if let webView = current as? WKWebView { return .page(webView.url) }
            view = current.superview
        }
        return .app
    }
}

/// Change handlers tied to an owner object: a handler is dropped as soon as its
/// owner (a view, a panel) is freed, so stores don't accumulate dead closures.
@MainActor
final class ObserverList {
    private var entries: [(owner: WeakBox<AnyObject>, handler: () -> Void)] = []

    func add(_ owner: AnyObject, _ handler: @escaping () -> Void) {
        entries.removeAll { $0.owner.value == nil }
        entries.append((WeakBox(owner), handler))
    }

    func notify() {
        entries.removeAll { $0.owner.value == nil }
        for entry in entries { entry.handler() }
    }
}

/// Saves WKDownloads to ~/Downloads and publishes their progress.
@MainActor
final class DownloadManager: NSObject, WKDownloadDelegate {
    static let shared = DownloadManager()

    @MainActor
    final class Item {
        /// Stable id for kite://downloads (a list index shifts as downloads start or are removed).
        let serial: Int
        private static var nextSerial = 1
        /// Replaced by a new WKDownload when a paused download resumes.
        var download: WKDownload?
        var sourceURL: URL? { request?.url ?? chromium?.url ?? videoPage }
        /// A Chromium tab's download (ChromiumDownloads): Chromium transfers it, Kite lists and controls it.
        var chromium: ChromiumDownloads.Handle?
        /// Pause and resume apply (a WebKit or Chromium transfer, not a video save).
        var isPausable: Bool { download != nil || chromium != nil }
        /// What the download asked for (a resumed WKDownload no longer knows).
        let request: URLRequest?
        var videoPage: URL?
        var videoTask: Task<Void, Never>?
        var failureMessage: String?
        /// Processing stage while finalizing/converting a video download (e.g. "Converting… 42%").
        var statusDetail: String?
        /// Explicit 0...1 fraction during local conversion.
        var conversionFraction: Double?
        private lazy var videoProgress = Progress(totalUnitCount: -1)
        var filename = ""
        var destination: URL?
        // The user-visible filename never holds an incomplete WebKit download.
        var partial: URL?
        var replacing: FileIdentity?
        var resuming = false
        /// The size the server announced (0: it didn't).
        var expectedBytes: Int64 = 0
        /// Continued from resume data: WebKit then shows nobody the server's answer (`downloadDidFinish`).
        var continued = false
        /// The web view it was last resumed in.
        weak var resumeView: WKWebView?
        deinit { if let partial { PartialDownloads.shared.discard(partial) } }

        /// When the download started (Clear Browsing Data's time range).
        let started = Date()
        /// When the download finished or failed (keeps the sidebar card visible briefly).
        var completedAt: Date?
        var finished = false
        var failed = false
        /// Started from a private window.
        let isPrivate: Bool
        /// Agents may see it (list_downloads): not from the user's private windows.
        let agentVisible: Bool
        /// True for agent-initiated downloads so they never block on an interactive Save dialog.
        let skipPrompt: Bool
        /// The server may ask the user for a password (never for a download an agent started).
        let asksForSignIn: Bool
        /// The browser window the download began in (for attaching Save sheets even if an empty popup tab closes).
        weak var hostWindow: NSWindow?
        /// The private group (user / agent) of a private download's data store.
        let privateGroup: PrivateGroup?
        /// The data store the download started in: resume and restart must use it
        /// (cookies, credentials). Weak, so a private store still goes away with its windows.
        private(set) weak var dataStore: WKWebsiteDataStore?
        var progress: Progress { download?.progress ?? videoProgress }
        init(download: WKDownload?, isPrivate: Bool, agentVisible: Bool, privateGroup: PrivateGroup? = nil,
             dataStore: WKWebsiteDataStore? = nil, hostWindow: NSWindow? = nil, skipPrompt: Bool = false,
             asksForSignIn: Bool = true) {
            self.download = download
            request = download?.originalRequest
            self.isPrivate = isPrivate
            self.agentVisible = agentVisible
            self.privateGroup = isPrivate ? (privateGroup ?? .user) : nil
            self.dataStore = dataStore
            self.hostWindow = hostWindow
            self.skipPrompt = skipPrompt
            self.asksForSignIn = asksForSignIn && !skipPrompt
            serial = Self.nextSerial
            Self.nextSerial += 1
        }

        /// Whether a window's UI (downloads bubble, toolbar button) may show it:
        /// normal windows see normal downloads, private windows those of their own group.
        func isVisible(in model: BrowserModel) -> Bool {
            Self.isVisible(isPrivate: isPrivate, group: privateGroup, in: model)
        }

        static func isVisible(isPrivate: Bool, group: PrivateGroup?, in model: BrowserModel) -> Bool {
            isPrivate == model.isPrivate && (!isPrivate || (group ?? .user) == model.privateGroup)
        }
        /// Paused: the WKDownload was cancelled keeping `resumeData`.
        var isPaused = false
        var resumeData: Data?
        /// Bytes received when paused (the next WKDownload's progress restarts).
        var pausedBytes: Int64 = 0
        var pausedTotal: Int64 = 0
        /// Smoothed transfer rate, updated by `sample()`.
        private(set) var bytesPerSecond: Double = 0
        private var lastSample: (time: TimeInterval, bytes: Int64)?

        var completedBytes: Int64 { isPaused ? pausedBytes : max(0, progress.completedUnitCount) }
        var totalBytes: Int64 { isPaused ? pausedTotal : max(0, progress.totalUnitCount) }

        /// Unified 0...1 fraction across download and local conversion (nil when indeterminate).
        var displayFraction: Double? {
            if statusDetail != nil { return conversionFraction.map { min(1, max(0, $0)) } }
            let total = totalBytes
            guard total > 0 else { return nil }
            return min(1, max(0, Double(completedBytes) / Double(total)))
        }

        /// Updates the speed estimate (call at most a few times a second).
        func sample(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            let bytes = completedBytes
            defer { lastSample = (now, bytes) }
            guard let last = lastSample, now > last.time, !isPaused else { if isPaused { bytesPerSecond = 0 }; return }
            let rate = Double(max(0, bytes - last.bytes)) / (now - last.time)
            bytesPerSecond = bytesPerSecond == 0 ? rate : bytesPerSecond * 0.6 + rate * 0.4
        }

        /// Seconds left at the current rate (nil when unknown).
        var secondsRemaining: Double? {
            let total = totalBytes
            guard total > 0, bytesPerSecond > 1, !isPaused else { return nil }
            return Double(total - completedBytes) / bytesPerSecond
        }
    }

    private(set) var items: [Item] = []
    /// Downloads agents may list.
    var agentItems: [Item] { items.filter(\.agentVisible) }
    /// Called whenever a download starts, finishes or fails.
    var onChange: [() -> Void] = []
    private let observers = ObserverList()

    /// Calls `handler` on every change while `owner` is alive.
    func observe(_ owner: AnyObject, _ handler: @escaping () -> Void) { observers.add(owner, handler) }

    func track(_ download: WKDownload, isPrivate: Bool = false, agentVisible: Bool? = nil,
               webView: WKWebView? = nil, skipPrompt: Bool = false, asksForSignIn: Bool = true) {
        download.delegate = self
        let view = download.webView ?? webView
        let store = view?.configuration.websiteDataStore
        let group = isPrivate ? (WebEngine.shared.privateGroup(of: store) ?? .user) : nil
        items.insert(Item(download: download, isPrivate: isPrivate, agentVisible: agentVisible ?? !isPrivate,
                          privateGroup: group, dataStore: store, hostWindow: view?.window, skipPrompt: skipPrompt,
                          asksForSignIn: asksForSignIn), at: 0)
        trimHistory()
        changed()
    }

    /// A download another engine transfers (ChromiumDownloads), put in front like a new one.
    func adoptExternal(_ item: Item) {
        items.insert(item, at: 0)
        trimHistory()
        changed()
    }

    /// An external download's state changed.
    func externalChanged() { changed() }

    #if DEBUG
    /// Self-tests: a list entry without a WKDownload (put in front, like a new download).
    func insertForTesting(_ item: Item) { items.insert(item, at: 0); changed() }
    #endif

    private func trimHistory() {
        while items.count > 20, let index = items.lastIndex(where: { $0.finished || $0.failed }) {
            items.remove(at: index)
        }
    }

    func saveVideo(_ asset: VideoAsset, tracks: VideoTracks, quality: Int?, format: VideoFormat, page: URL, cookies: String,
                   httpCookies: [HTTPCookie] = [], referer: URL? = nil, model: BrowserModel, hostWindow: NSWindow? = nil) {
        let ext = asset.predictedExtension(for: tracks, quality: quality, format: format)
        let base = DownloadManager.safeFilename(asset.title.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: ":", with: " "))
        let defaultFilename = ext.isEmpty ? base : "\(base).\(ext)"
        if Preferences.shared.shouldAskDownloadLocation {
            let panel = NSSavePanel()
            panel.directoryURL = Preferences.shared.resolvedDownloadFolder
            panel.nameFieldStringValue = defaultFilename
            panel.canCreateDirectories = true
            let startWithPanel: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self, response == .OK, let chosen = panel.url else { return }
                Preferences.shared.recordLastAskFolder(chosen.deletingLastPathComponent())
                self.startVideoSave(asset, tracks: tracks, quality: quality, format: format, page: page, cookies: cookies,
                                    httpCookies: httpCookies, referer: referer, model: model, defaultFilename: chosen.lastPathComponent,
                                    destinationFolder: chosen.deletingLastPathComponent(), exactDestination: chosen)
            }
            if let window = hostWindow ?? NSApp.keyWindow {
                panel.beginSheetModal(for: window, completionHandler: startWithPanel)
            } else {
                startWithPanel(panel.runModal())
            }
            return
        }
        startVideoSave(asset, tracks: tracks, quality: quality, format: format, page: page, cookies: cookies,
                       httpCookies: httpCookies, referer: referer, model: model, defaultFilename: defaultFilename,
                       destinationFolder: Preferences.shared.resolvedDownloadFolder, exactDestination: nil)
    }

    private func startVideoSave(_ asset: VideoAsset, tracks: VideoTracks, quality: Int?, format: VideoFormat, page: URL, cookies: String,
                                httpCookies: [HTTPCookie], referer: URL?, model: BrowserModel, defaultFilename: String,
                                destinationFolder: URL, exactDestination: URL?) {
        let estimate = asset.downloadEstimateBytes(for: tracks, quality: quality, format: format)
        let item = Item(download: nil, isPrivate: model.isPrivate, agentVisible: !model.isPrivate || AgentTools.isAccessible(model),
                        privateGroup: model.privateGroup)
        item.videoPage = page
        item.filename = defaultFilename
        if estimate > 0 { item.progress.totalUnitCount = estimate }
        items.insert(item, at: 0)
        trimHistory()
        item.videoTask = Task {
            defer { item.videoTask = nil; trimHistory(); changed() }
            do {
                let transfer = try VideoTransfer(page: page, cookies: cookies, httpCookies: httpCookies, referer: referer)
                defer { transfer.clean() }
                let url = try await transfer.save(asset, tracks: tracks, quality: quality, format: format, isPrivate: item.isPrivate,
                                                  destinationFolder: destinationFolder, exactDestination: exactDestination) { update in
                    switch update {
                    case .downloading(let bytes, let total):
                        item.statusDetail = nil
                        item.conversionFraction = nil
                        item.progress.totalUnitCount = total > 0 ? total : -1
                        item.progress.completedUnitCount = bytes
                    case .processing(let stage, let fraction):
                        item.statusDetail = stage
                        item.conversionFraction = fraction
                    }
                    DownloadProgressMonitor.shared.noteProgress()
                }
                item.statusDetail = nil
                item.conversionFraction = nil
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    item.progress.totalUnitCount = Int64(size)
                    item.progress.completedUnitCount = Int64(size)
                }
                item.filename = url.lastPathComponent
                item.destination = url
                item.finished = true
                item.completedAt = Date()
                if !item.isPrivate {
                    DistributedNotificationCenter.default().post(name: Notification.Name("com.apple.DownloadFileFinished"), object: url.path)
                }
            } catch {
                item.statusDetail = nil
                item.conversionFraction = nil
                item.failed = true
                item.completedAt = Date()
                item.failureMessage = Task.isCancelled ? "Canceled" : error.localizedDescription
            }
        }
        changed()
    }

    private func item(_ download: WKDownload) -> Item? { items.first { $0.download === download } }
    private func changed() { onChange.forEach { $0() }; observers.notify() }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard let currentItem = item(download) else { completionHandler(nil); return }
        // An error page is not the file: nothing is saved, as in Chrome.
        if let status = (response as? HTTPURLResponse)?.statusCode, let reason = Self.failureReason(status: status) {
            if currentItem.filename.isEmpty { currentItem.filename = Self.safeFilename(suggestedFilename) }
            fail(currentItem, reason)
            completionHandler(nil)
            return
        }
        currentItem.expectedBytes = max(0, response.expectedContentLength)
        currentItem.continued = false
        currentItem.failureMessage = nil
        /// Still wanted (not cancelled, paused or removed while a panel or the disk was asked).
        func isWanted() -> Bool { item(download) === currentItem && !currentItem.failed && !currentItem.isPaused }
        func stage(_ destination: URL) {
            guard isWanted() else { completionHandler(nil); return }
            discardPartial(of: currentItem)
            let partial = destination.deletingLastPathComponent().appendingPathComponent(".kite-\(UUID().uuidString).download")
            reservedDestinations.insert(destination.path)
            currentItem.filename = destination.lastPathComponent
            currentItem.destination = destination
            currentItem.partial = partial
            changed()
            PartialDownloads.shared.add(partial) {
                completionHandler(isWanted() && currentItem.partial == partial ? partial : nil)
            }
        }
        // A restart is identified by the actual WKDownload, never just by URL.
        if let destination = currentItem.destination { stage(destination); return }
        if Preferences.shared.shouldAskDownloadLocation, !currentItem.skipPrompt {
            let panel = NSSavePanel()
            panel.directoryURL = Preferences.shared.resolvedDownloadFolder
            panel.nameFieldStringValue = Self.safeFilename(suggestedFilename)
            panel.canCreateDirectories = true
            let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self else { completionHandler(nil); return }
                guard response == .OK, let destination = panel.url else {
                    currentItem.failed = true
                    currentItem.failureMessage = "Canceled"
                    currentItem.completedAt = Date()
                    self.changed()
                    completionHandler(nil)
                    return
                }
                Preferences.shared.recordLastAskFolder(destination.deletingLastPathComponent())
                currentItem.replacing = FileIdentity(destination)
                stage(destination)
            }
            if let window = currentItem.hostWindow ?? download.webView?.window ?? NSApp.keyWindow {
                panel.beginSheetModal(for: window, completionHandler: handleResponse)
            } else {
                handleResponse(panel.runModal())
            }
            return
        }
        let folder = Preferences.shared.resolvedDownloadFolder
        let taken = reservedDestinations
        Task { @MainActor in
            // Off the main thread: the first access to ~/Downloads can wait on macOS's
            // privacy prompt, which must not freeze the browser. Once it is answered,
            // WebKit's own access (after completionHandler) doesn't wait again.
            var destination = await Task.detached(priority: .userInitiated) {
                _ = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
                return DownloadManager.uniqueDestination(in: folder, for: suggestedFilename, avoiding: taken)
            }.value
            // Another download of the same name was given this path while the folder was
            // read (its file may not exist yet): two downloads must never share a file.
            if reservedDestinations.contains(destination.path) {
                destination = Self.uniqueDestination(in: folder, for: suggestedFilename, avoiding: reservedDestinations)
            }
            stage(destination)
        }
    }

    /// Why an HTTP status is not a file (nil: it is one), in the words of the download list.
    nonisolated static func failureReason(status: Int) -> String? {
        switch status {
        case ..<200: nil   // not a web server's answer (data:, blob:)
        case 204, 205, 404, 410: "The server has no such file (\(status))"
        case 200..<300: nil
        case 401, 407: "The server needs a sign-in (\(status))"
        case 403: "The server refused access (\(status))"
        case 500...: "The server has a problem (\(status))"
        default: "The server refused the download (\(status))"
        }
    }

    /// The download is over for good: nothing of it stays on disk.
    private func fail(_ item: Item, _ reason: String?) {
        item.failed = true
        item.failureMessage = reason
        item.completedAt = Date()
        item.resumeData = nil
        if let destination = item.destination { reservedDestinations.remove(destination.path) }
        discardPartial(of: item)
        changed()
    }

    private func discardPartial(of item: Item) {
        if let partial = item.partial { PartialDownloads.shared.discard(partial) }
        item.partial = nil
    }

    /// HTTP sign-in. WebKit asks here also when the user already signed in to the site (its own
    /// saved credentials are for pages only), so those come first; then the sheet pages use.
    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard let item = item(download),
              space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic || space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest else {
            completionHandler(.performDefaultHandling, nil); return
        }
        let store = download.webView?.configuration.websiteDataStore ?? item.dataStore
        if challenge.previousFailureCount == 0, let saved = SessionCredentials.credential(for: space, in: store) {
            completionHandler(.useCredential, saved); return
        }
        // Without an answer the server's 401 ends the download (`decideDestinationUsing`);
        // the reason is set here too, for a server that just hangs up.
        let refuse = {
            item.failureMessage = Self.failureReason(status: space.isProxy() ? 407 : 401)
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
        guard item.asksForSignIn, let window = item.hostWindow, UserWindow.canAsk(in: window) else { refuse(); return }
        // The address bar the user sees now, which the sheet compares the server with.
        let page = (window.windowController as? BrowserWindowController)?.targetTab?.committedURL?.host
        Dialogs.credentials(for: space, pageHosts: page.map { [$0] } ?? [], in: window) { credential in
            guard let credential else { refuse(); return }
            SessionCredentials.remember(credential, for: space, in: store)
            completionHandler(.useCredential, credential)
        }
    }

    /// Save panel replacement consent applies only to the original file.
    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let modified: Date
        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }
    }

    /// Finalize in the same folder. A file created while downloading gets
    /// its own name, even if the transfer was paused and retried.
    static func finishFile(_ partial: URL, to destination: URL, replacing original: FileIdentity?,
                           source: URL?, isPrivate: Bool, avoiding taken: Set<String>) throws -> URL {
        guard FileIdentity(partial) != nil else { throw CocoaError(.fileNoSuchFile) }
        quarantine(partial, source: source, isPrivate: isPrivate)
        if let original, original == FileIdentity(destination) {
            guard rename(partial.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return destination
        }
        var result = destination
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            result = uniqueDestination(in: destination.deletingLastPathComponent(), for: destination.lastPathComponent, avoiding: taken)
        }
        try FileManager.default.moveItem(at: partial, to: result)
        return result
    }

    /// Paths given to downloads still being written (released when they finish or fail).
    private(set) var reservedDestinations = Set<String>()

    /// A free path for `suggested` in `folder`: "name 2.ext", "name 3.ext"… when the name
    /// is on disk (lstat: a dangling symlink counts and is never overwritten) or `taken`.
    nonisolated static func uniqueDestination(in folder: URL, for suggested: String, avoiding taken: Set<String>) -> URL {
        var destination = folder.appendingPathComponent(safeFilename(suggested))
        let base = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension
        var n = 1
        func isTaken(_ path: String) -> Bool {
            var st = stat()
            return taken.contains(path) || lstat(path, &st) == 0
        }
        while isTaken(destination.path) {
            n += 1
            destination = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
        }
        return destination
    }

    /// The server's (or the page's `<a download>`) file name as a plain name inside the
    /// downloads folder: the last path component only, no leading dots (hidden files),
    /// no control or invisible direction characters (they can disguise the extension),
    /// never empty, at most 200 bytes with the extension kept.
    nonisolated static func safeFilename(_ suggested: String) -> String {
        let parts = suggested.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" })
        var name = String(String.UnicodeScalarView((parts.last.map(String.init) ?? "").unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
                && !CharacterSet.illegalCharacters.contains($0)
                && $0.properties.generalCategory != .format
                && !$0.properties.isBidiControl
        })).trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "download" }
        if name.utf8.count > 200 {
            let ext = (name as NSString).pathExtension
            var base = (name as NSString).deletingPathExtension
            let suffix = ext.isEmpty || ext.utf8.count > 20 ? "" : "." + ext
            let room = 200 - suffix.utf8.count
            base = String(base.prefix(room))
            while base.utf8.count > room { base.removeLast() }
            name = (base.isEmpty ? "download" : base) + suffix
        }
        return name
    }

    /// Marks a finished download as coming from the web (`com.apple.quarantine`), so
    /// Gatekeeper checks it the first time it is opened, like a Safari or Chrome
    /// download. Kite isn't sandboxed and doesn't set LSFileQuarantineEnabled (that
    /// would mark every file it writes), so nothing else is certain to do it.
    /// Private downloads don't record where they came from.
    nonisolated static func quarantine(_ file: URL, source: URL?, isPrivate: Bool) {
        var file = file
        var properties = (try? file.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties ?? [:]
        properties[kLSQuarantineTypeKey as String] = kLSQuarantineTypeWebDownload
        properties[kLSQuarantineAgentNameKey as String] = AppInfo.name
        if let bundleID = Bundle.main.bundleIdentifier { properties[kLSQuarantineAgentBundleIdentifierKey as String] = bundleID }
        if !isPrivate, let source, source.scheme == "http" || source.scheme == "https" {
            properties[kLSQuarantineDataURLKey as String] = source
        }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        try? file.setResourceValues(values)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(download) else { return }
        // Continued from resume data, WebKit puts whatever the server answered in the file, also
        // an error page. The file isn't what was asked for unless it has the announced size: start over.
        if item.continued, let partial = item.partial, !Self.isWhole(partial, expected: item.expectedBytes, counted: download.progress.completedUnitCount) {
            startOver(item, after: download)
            return
        }
        item.completedAt = Date()
        if let destination = item.destination { reservedDestinations.remove(destination.path) }
        do {
            guard let partial = item.partial, let requested = item.destination else { throw CocoaError(.fileNoSuchFile) }
            let destination = try Self.finishFile(partial, to: requested, replacing: item.replacing,
                                                  source: item.sourceURL, isPrivate: item.isPrivate,
                                                  avoiding: reservedDestinations)
            PartialDownloads.shared.finished(partial)
            item.partial = nil
            item.destination = destination
            item.filename = destination.lastPathComponent
            item.finished = true
            // Bounce the Downloads stack in the Dock, like Safari — never broadcast private paths.
            if !item.isPrivate {
                DistributedNotificationCenter.default().post(
                    name: Notification.Name("com.apple.DownloadFileFinished"), object: destination.path)
            }
        } catch {
            fail(item, error.localizedDescription)
            return
        }
        changed()
    }

    /// Whether a download continued from resume data has the whole file: the announced size, or
    /// without one, every byte counted (an answer from the start replaces the bytes before it).
    nonisolated static func isWhole(_ file: URL, expected: Int64, counted: Int64) -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return false }
        return Int64(info.st_size) == (expected > 0 ? expected : counted)
    }

    /// Asks for the file again from its first byte, where the server's answer is checked.
    private func startOver(_ item: Item, after download: WKDownload) {
        discardPartial(of: item)
        guard let request = item.request, let url = request.url, (request.httpMethod ?? "GET").uppercased() == "GET",
              let webView = download.webView ?? item.resumeView, canResume(item, using: webView) else {
            fail(item, "The server could not continue the download")
            return
        }
        item.continued = false
        item.resuming = true
        webView.startDownload(using: URLRequest(url: url)) { [weak self] in self?.adopt($0, for: item) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        // Already over: cancelled, or the server's answer was an error.
        guard let item = item(download), !item.failed else { return }
        if let destination = item.destination { reservedDestinations.remove(destination.path) }
        if item.isPaused {
            if let resumeData { item.resumeData = resumeData }
        } else {
            item.failed = true
            item.completedAt = Date()
            item.resumeData = resumeData
            if resumeData == nil { discardPartial(of: item) }
            let code = (error as NSError).code
            if code != NSURLErrorCancelled { HealthMonitor.shared.recordDownloadFailure(errorCode: code) }
        }
        changed()
    }

    /// Pause = cancel keeping the resume data (Chrome's pause).
    func pause(_ item: Item) {
        if item.chromium != nil { ChromiumDownloads.shared.pause(item); return }
        guard let download = item.download, !item.finished, !item.failed, !item.isPaused else { return }
        item.pausedBytes = max(0, item.progress.completedUnitCount)
        item.pausedTotal = max(0, item.progress.totalUnitCount)
        item.isPaused = true
        item.sample()
        changed()
        download.cancel { [weak self] data in
            MainActor.assumeIsolated {
                // Ignore late answers once the download was resumed or cancelled.
                if item.download === download, item.isPaused {
                    if let data { item.resumeData = data }
                    // It can only start again from the beginning.
                    else if item.resumeData == nil { self?.discardPartial(of: item) }
                }
                self?.changed()
            }
        }
    }

    /// Items a window's UI shows (see `Item.isVisible(in:)`).
    func items(visibleIn model: BrowserModel) -> [Item] { items.filter { $0.isVisible(in: model) } }

    /// Resumes a paused (or interrupted) download in `webView`, which must use the
    /// download's own data store (see `canResume(_:using:)`).
    func resume(_ item: Item, using webView: WKWebView) {
        if item.chromium != nil { ChromiumDownloads.shared.resume(item); return }
        guard !item.finished, (item.isPaused || item.failed), !item.resuming, canResume(item, using: webView) else { return }
        let start: @MainActor (WKDownload) -> Void = { [weak self] in self?.adopt($0, for: item) }
        item.resumeView = webView
        if let data = item.resumeData {
            item.resuming = true
            item.continued = true
            webView.resumeDownload(fromResumeData: data, completionHandler: start)
        } else if let url = item.sourceURL {
            item.resuming = true
            webView.startDownload(using: URLRequest(url: url), completionHandler: start)
        }
    }

    /// The WKDownload that carries on with `item`, unless it was cancelled or removed meanwhile.
    private func adopt(_ download: WKDownload, for item: Item) {
        guard item.resuming, items.contains(where: { $0 === item }) else {
            download.cancel { _ in }
            return
        }
        item.resuming = false
        item.download = download
        item.isPaused = false
        item.failed = false
        item.failureMessage = nil
        item.resumeData = nil
        item.pausedBytes = 0
        download.delegate = self
        changed()
    }

    /// A web view may resume or restart `item` only in the item's original data store
    /// (a private download never continues in a normal or another private store).
    func canResume(_ item: Item, using webView: WKWebView) -> Bool {
        if item.chromium != nil { return true }   // Chromium continues it in its own profile, whichever view asks
        guard item.download != nil else { return false }
        let store = webView.configuration.websiteDataStore
        if let original = item.dataStore { return original === store }
        // Store unknown (or gone): only a persistent store of a normal download.
        return !item.isPrivate && store.isPersistent
    }

    /// Cancels an active or paused download for good.
    func cancel(_ item: Item) {
        guard !item.finished, !item.failed || item.resumeData != nil || item.resuming else { return }
        item.resuming = false
        if let task = item.videoTask { task.cancel(); return }
        stopTransfer(item)
        item.isPaused = false
        fail(item, "Canceled")
    }

    /// Ends what WebKit still does for `item`, and deletes its partial file once WebKit let go of it.
    private func stopTransfer(_ item: Item) {
        if item.chromium != nil { ChromiumDownloads.shared.cancel(item); return }
        guard !item.finished, !item.failed, !item.isPaused, let download = item.download else { return }
        let partial = item.partial
        item.partial = nil
        download.cancel { _ in if let partial { PartialDownloads.shared.discard(partial) } }
    }

    func remove(_ item: Item) {
        item.videoTask?.cancel()
        // A transfer still running ends with its row: left alone, its completion would find
        // no item to quarantine the file for or to release the destination reservation of.
        item.resuming = false
        if !item.finished, !item.failed {
            stopTransfer(item)
            if let destination = item.destination { reservedDestinations.remove(destination.path) }
        }
        items.removeAll { $0 === item }
        changed()
    }

    /// Drops the finished and failed downloads started at or after `since` that `matching` accepts.
    func clearFinished(since: Date = .distantPast, where matching: (Item) -> Bool = { _ in true }) {
        items.removeAll { ($0.finished || $0.failed) && $0.started >= since && matching($0) }
        changed()
    }

    /// Drops download records (and cancels any still in flight) when a private group's last window closes.
    func forgetPrivate(group: PrivateGroup) {
        let doomed = items.filter { $0.isPrivate && ($0.privateGroup ?? .user) == group }
        guard !doomed.isEmpty else { return }
        for item in doomed where !item.finished && !item.failed && !item.isPaused { cancel(item) }
        items.removeAll { $0.isPrivate && ($0.privateGroup ?? .user) == group }
        changed()
    }

    /// Kite quits. The list isn't kept, so nothing would ever continue or delete what is unfinished.
    func willTerminate() {
        ChromiumDownloads.shared.willTerminate()
        for item in items where !item.finished && !item.failed && !item.isPaused { item.download?.cancel { _ in } }
        PartialDownloads.shared.discardAllBeforeQuit()
    }

    var activeCount: Int { items.filter { !$0.finished && !$0.failed }.count }

    func reveal(_ item: Item) {
        if let destination = item.destination { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
    }
}
