import AppKit
import WebKit

/// Passkeys for pages through Google Chrome (docs/passkey-relay.md), off by default (Settings, Passwords:
/// "Passkeys through Google Chrome", `passkeyRelay`). Without Apple's browser passkey entitlement WebKit refuses
/// navigator.credentials, so PasskeyScript hands publicKey requests to Kite, which runs them in a helper Chrome
/// (PasskeyHelper) at the same origin, behind a cover that shows only the system passkey sheet (PasskeyCover).
/// Once Kite has the entitlement, this whole folder goes (the doc says how).
///
/// Nothing the page sends is trusted. The origin comes from WebKit (the frame's security origin and the web
/// view's address), only https is served, a frame of another origin than the top page is refused, the relying
/// party ID must be the frame's host or a parent domain of it (Chrome then applies the public suffix list), each
/// request needs a fresh click or key press in that very page (Kite sees the event, the page cannot fake it),
/// one request runs at a time, for at most five minutes, and tabs an AI agent drives, agents' hidden windows and
/// pages loading ahead of time (Preloader) get nothing.
///
/// Speed: the helper stays between requests beside the user's own Chrome, or while Chrome is not the default browser
/// (PasskeyHelper says why only then), and
/// a page that shows it will use passkeys (a field marked for passkey autofill gets focus, it asks for a passkey
/// autofill, or it is on a site that used one before) has its site's document loaded in Chrome ahead, starting
/// Chrome if needed, without any WebAuthn call, so the click only brings Chrome forward and runs the call. A page
/// that only asks what the browser can do (a platform authenticator, autofill, capabilities) is prepared only in a
/// helper already running: in a survey of 25 common sites those checks ran at load on 6 sign-in pages and nowhere
/// else, but they are a weaker sign than a passkey field. Private tabs are never prepared.
@MainActor final class PasskeyRelay: NSObject, WKScriptMessageHandlerWithReply, PageMessageReceiver {
    static let shared = PasskeyRelay()

    /// The setting. Off: no script in new pages, and pages that still have it (opened while it was on) are refused.
    static var enabled: Bool { Preferences.shared.passkeyRelay }

    private lazy var script = WKUserScript(source: PasskeyScript.source, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false, in: .page)
    /// Chromium tabs with the setting off: Chromium's own WebAuthn would run (its dialog belongs to a hidden engine
    /// window), so publicKey requests are refused as WebKit refuses them without the entitlement.
    private lazy var refusing = WKUserScript(source: PasskeyScript.refusingSource, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: false, in: .page)
    private let installed = NSHashTable<WKUserContentController>.weakObjects()
    private let helper = PasskeyHelper()
    private var monitor: Any?
    /// The page the user last clicked or typed in, and when (system uptime).
    private weak var gesturePage: WKWebView?
    private var gestureAt: TimeInterval = 0
    private var active: Request?
    /// True while a passkey request is actively running (used by `EdgeFullScreen` so it yields `coverLevel`).
    var isActive: Bool { active != nil }
    /// When each origin was last prepared or tried, so a page asking again and again loads nothing more, and when a
    /// preparation of it was last left out (logged once in 30 s).
    private var preparedAt: [String: TimeInterval] = [:]
    private var skippedAt: [String: TimeInterval] = [:]
    /// When the user was last told, per host, why a request of that site did nothing (at most once a minute).
    private var toldAt: [String: TimeInterval] = [:]
    /// Signs that a page will use passkeys, which start the helper; the other reasons only use a running one.
    static let strongReasons: Set = ["autofill field", "autofill request", "used before"]
    /// In background test runs preparations are decided and logged but never run, so no Chrome starts on a test
    /// Mac that has it. Requests never start one there either: the app is never active, so no gesture counts.
    static let dryRun = AppDelegate.isTestBackground
    /// Test runs only: the virtual authenticator's credentials, carried from one helper window to the next.
    private var virtualCredentials: [[String: Any]] = []

    private final class Request {
        let page: WKWebView
        let host: String
        let started = ProcessInfo.processInfo.systemUptime
        var reply: ((Any?, String?) -> Void)?
        var cover: PasskeyCover?
        var tab: PasskeyHelper.Tab?
        var origin: String?
        var limit: DispatchWorkItem?
        /// What had the keyboard in Kite's window, given back afterwards.
        weak var responder: NSResponder?
        /// Whether the user has seen anything of the request (the sheet, a prompt, Chrome's window).
        var shown = false
        init(page: WKWebView, host: String, reply: @escaping (Any?, String?) -> Void) { self.page = page; self.host = host; self.reply = reply }
        var elapsed: String { String(format: "%.2fs", ProcessInfo.processInfo.systemUptime - started) }
    }

    /// WebEngine.configureFresh, for every new page's controller: the script and its handler, when the setting is on.
    func install(on controller: WKUserContentController) {
        if !Self.enabled, ChromiumScripts.building { controller.addUserScript(refusing); return }
        guard Self.enabled, !installed.contains(controller) else { return }
        installed.add(controller)
        helper.yieldsToUsersChrome = true
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown]) { [weak self] event in
                self?.note(event)
                return event
            }
        }
        // The override must live in the page's world, where pages call navigator.credentials.
        controller.addScriptMessageHandler(self, contentWorld: .page, name: PasskeyScript.handlerName)
        controller.addUserScript(script)
    }

    /// The setting changed: turned on, open tabs get the script from their next page on; turned off, the helper
    /// quits and every request is refused.
    func settingChanged(tabs: [WKWebView]) {
        if Self.enabled {
            for page in tabs { install(on: page.configuration.userContentController) }
        } else {
            if let active { finish(active, error: "NotAllowedError") }
            helper.stop("passkeys through Chrome turned off: the helper quits")
        }
    }

    /// History cleared: the sites where a passkey was used are history too.
    static func forgetSites() {
        UserDefaults.standard.removeObject(forKey: rememberedKey)
        PasskeyLog.clear()
    }

    /// Remembers a real click or key press in a page (including clicks inside a child
    /// autofill/password panel owned by the browser window). Agents' clicks go straight
    /// to the view and never pass here.
    private func note(_ event: NSEvent) {
        guard let window = event.window else { return }
        var page: WKWebView?
        if let content = window.contentView {
            var view: NSView?
            if event.type == .leftMouseDown || event.type == .leftMouseUp {
                view = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
            } else if !event.isARepeat {
                view = window.firstResponder as? NSView
            }
            while let current = view, !(current is WKWebView) { view = current.superview }
            page = view as? WKWebView
        }
        // Clicking an autofill/password suggestion in a child panel submits or advances
        // the form in the parent browser window's selected tab.
        if page == nil, let parent = window.parent as? BrowserWindow,
           let controller = parent.windowController as? BrowserWindowController {
            page = controller.targetTab?.webView
        }
        guard let page else { return }
        gesturePage = page
        gestureAt = event.timestamp
    }

    /// True once per click or key press in `page` during the last fifteen seconds
    /// (enough for multi-step login redirects such as Gmail's Next -> passkey challenge).
    private func takeGesture(for page: WKWebView) -> Bool {
        guard hasGesture(page) else { return false }
        gesturePage = nil
        return true
    }

    private func hasGesture(_ page: WKWebView) -> Bool {
        let windowActive = page.window?.isKeyWindow == true || page.window?.isMainWindow == true
        return gesturePage === page && ProcessInfo.processInfo.systemUptime - gestureAt < 15 && NSApp.isActive && windowActive
    }

    /// Tells the user why a request did nothing they could see, when they are looking at that page: Kite is
    /// active, the page's window is key. Once a minute per site, since a page may ask again and again.
    private func tell(_ page: WKWebView, host: String, _ text: String) {
        guard NSApp.isActive, page.window?.isKeyWindow == true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = toldAt[host], now - last < 60 { return }
        toldAt[host] = now
        PasskeyMessage.show(in: page.window, text)
    }

    /// A page of a private window: its window's own ephemeral store, not the profile's (which is ephemeral too in
    /// background test runs).
    static func isPrivate(_ page: WKWebView) -> Bool {
        let store = page.configuration.websiteDataStore
        return WebEngine.shared.privateGroup(of: store) != nil
            || (!store.isPersistent && store !== WebEngine.shared.dataStore(isPrivate: false))
    }

    /// Pages the relay never serves: an AI agent drives the tab, it is in an agent's hidden window, or it is a page
    /// loading ahead of time that nobody has opened yet.
    static func isOffLimits(_ page: WKWebView) -> Bool {
        AgentHooks.isDriving(page) || AgentHeadless.isHiddenWindow(page.window) || Preloader.isHidden(page)
    }

    // MARK: Messages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        handle(PageMessage(message), reply: replyHandler)
    }

    /// A Chromium tab's message (the page-world PasskeyScript, through the engine's page channel; its origin is the
    /// one the browser reports for the frame).
    func receive(_ message: PageMessage) async throws -> Any? {
        try await PageMessage.awaitReply { handle(message, reply: $0) }
    }

    private func handle(_ message: PageMessage, reply replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String, let page = message.webView else {
            return replyHandler(["error": "NotAllowedError"], nil)
        }
        // An opaque origin (none reported) passes no origin check below.
        let frame = message.origin ?? PageOrigin(scheme: "", host: "", port: 0)
        let usable = Self.enabled && !Self.isOffLimits(page)
        switch op {
        case "cancel":
            if let active, active.page === page {
                PasskeyHelper.trace("page aborted after \(active.elapsed)")
                finish(active, error: "AbortError")
            }
            replyHandler(nil, nil)
        case "create", "get":
            guard usable else {
                PasskeyHelper.trace("\(op) \(Self.isPrivate(page) ? "private" : frame.host.lowercased()): refused, "
                                    + (Self.enabled ? "an agent's or a hidden page" : "the setting is off"))
                return replyHandler(["error": "NotAllowedError"], nil)
            }
            guard let text = body["options"] as? String else { return replyHandler(["error": "TypeError"], nil) }
            start(op, options: text, frame: frame, page: page, reply: replyHandler)
        case "prepare":
            // The reason goes to the log, so only PasskeyScript's own words pass.
            let reasons: Set = ["platform check", "autofill check", "capabilities", "autofill field", "autofill request"]
            let reason = (body["reason"] as? String).flatMap { reasons.contains($0) ? $0 : nil } ?? "page"
            if usable { prepare(frame: frame, page: page, reason: reason) }
            replyHandler(nil, nil)
        case "visit":
            if usable, let origin = Self.topOrigin(of: page.url), Self.remembered().contains(origin) {
                prepare(frame: frame, page: page, reason: "used before")
            }
            replyHandler(nil, nil)
        default:
            replyHandler(["error": "NotAllowedError"], nil)
        }
    }

    // MARK: Checks (pure, so the self-test covers them without a page of every kind)

    struct Refusal: Error, Equatable { let name: String; init(_ name: String) { self.name = name } }

    /// The origin a request may act for, or the error the page gets. `scheme`, `host` and `port` are the frame's
    /// security origin as WebKit reports it, `pageURL` the address of the page the web view shows.
    static func check(_ kind: String, options: [String: Any], scheme: String, host: String, port: Int,
                      pageURL: URL?) -> Result<String, Refusal> {
        guard let frameOrigin = sameOrigin(scheme: scheme, host: host, port: port, pageURL: pageURL) else {
            return .failure(Refusal("NotAllowedError"))
        }
        let host = host.lowercased()
        let given = kind == "create" ? (options["rp"] as? [String: Any])?["id"] : options["rpId"]
        if given != nil, !(given is String) { return .failure(Refusal("TypeError")) }
        let rpId = (given as? String)?.lowercased() ?? host
        guard rpId == host || (host.hasSuffix("." + rpId) && rpId.contains(".") && !rpId.hasPrefix(".")) else {
            return .failure(Refusal("SecurityError"))
        }
        return .success(frameOrigin)
    }

    /// The frame's https origin when it is the top page's too, or nil. The helper loads the frame's origin as a
    /// top-level page, which is not how a site embedding another one would have it.
    static func sameOrigin(scheme: String, host: String, port: Int, pageURL: URL?) -> String? {
        let host = host.lowercased()
        guard scheme.lowercased() == "https", !host.isEmpty else { return nil }
        let frameOrigin = "https://\(host)" + (port == 0 || port == 443 ? "" : ":\(port)")
        return topOrigin(of: pageURL) == frameOrigin ? frameOrigin : nil
    }

    private static func committedURL(_ page: WKWebView) -> URL? {
        guard let document = PasswordManager.shared.document(of: page)?.origin else { return nil }
        return URL(string: document.string)
    }

    static func sameOrigin(frame: WKFrameInfo, page: WKWebView) -> String? {
        sameOrigin(frame: PageOrigin(frame.securityOrigin), page: page)
    }

    /// `frame`: the frame's origin as the engine reports it (WebKit's security origin, Chromium's frame origin).
    static func sameOrigin(frame origin: PageOrigin, page: WKWebView) -> String? {
        sameOrigin(scheme: origin.scheme, host: origin.host, port: origin.port, pageURL: Self.committedURL(page))
    }

    /// The https origin of an address, or nil.
    static func topOrigin(of url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "https://\(host)" + (url.port.map { $0 == 443 ? "" : ":\($0)" } ?? "")
    }

    /// The path (percent-encoded, no query or fragment) of the page the web view shows, for the helper's last
    /// document choice.
    static func pagePath(of page: WKWebView) -> String? {
        page.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath }
    }

    // MARK: Sites that used passkeys before

    /// Origins where a passkey request started in a normal tab, most recent last (at most 50), so a later visit
    /// prepares the document at once. Kept in Kite's defaults; private tabs never add to it; Clear History empties it.
    static let rememberedKey = "passkeyRelaySites"
    static func remembered() -> [String] { UserDefaults.standard.stringArray(forKey: rememberedKey) ?? [] }

    private static func remember(_ origin: String) {
        var list = remembered().filter { $0 != origin }
        list.append(origin)
        UserDefaults.standard.set(Array(list.suffix(50)), forKey: rememberedKey)
    }

    // MARK: Preparing ahead

    /// Whether `window` covers its whole display: macOS full screen, edge-to-edge full screen,
    /// or a page's element full screen.
    static func isFullScreen(_ window: NSWindow, screen: NSScreen) -> Bool {
        (window as? BrowserWindow)?.inFullScreenSpace == true || window.styleMask.contains(.fullScreen) || window.frame == screen.frame
    }

    /// Where Chrome's window goes for `window`: its smallest normal size, centred on the window, or on the display
    /// in full screen. Screen points, top left origin.
    private static func placement(for window: NSWindow, screen: NSScreen) -> CGRect {
        let fullScreen = isFullScreen(window, screen: screen)
        let size = NSSize(width: 500, height: 400)
        let area = fullScreen ? screen.frame : window.frame
        var chrome = NSRect(x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded(),
                            width: size.width, height: size.height)
        let visible = fullScreen ? screen.frame : screen.visibleFrame
        chrome.origin.x = min(max(chrome.minX, visible.minX), visible.maxX - size.width)
        chrome.origin.y = min(max(chrome.minY, visible.minY), visible.maxY - size.height)
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        return CGRect(x: chrome.minX, y: top - chrome.maxY, width: size.width, height: size.height)
    }

    /// Loads the page's site document into the helper Chrome, starting Chrome if needed (for a strong reason and
    /// beside the user's own Chrome), so a request from this page skips both. No WebAuthn call runs and nothing is
    /// shown: Chrome stays hidden, its window behind Kite's. Only for a top page (or a frame of its own origin)
    /// over https in a normal tab, once per origin in 30 seconds; the site sees one request for its /robots.txt.
    private func prepare(frame: PageOrigin, page: WKWebView, reason: String) {
        guard active == nil, !Self.isPrivate(page),
              let origin = Self.sameOrigin(frame: frame, page: page), !helper.hasTab(for: origin),
              let window = page.window, let screen = window.screen ?? NSScreen.main
        else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = preparedAt[origin], now - last < 30 { return }
        let host = frame.host.lowercased()
        // A background test run has no Chrome of the user's to check for; it decides as if one were open.
        let skip = !helper.available && !Self.strongReasons.contains(reason) ? "only a passkey field or a site used before starts Chrome"
            : !helper.available && !Self.dryRun && !helper.usersChromeOpen() && !PasskeyHelper.mayRunAlone
                ? "Google Chrome is the default browser and not open"
            : nil
        if let skip {
            if let last = skippedAt[origin], now - last < 30 { return }
            skippedAt[origin] = now
            return PasskeyHelper.trace("prepare \(host) (\(reason)) skipped: \(skip)")
        }
        preparedAt[origin] = now
        if Self.dryRun { return PasskeyHelper.trace("prepare \(host) (\(reason)), dry run") }
        guard let executable = PasskeyHelper.executable else { return }
        let placement = Self.placement(for: window, screen: screen)
        let wasRunning = helper.running
        PasskeyHelper.trace("prepare \(host) (\(reason)), Chrome \(wasRunning ? "running" : "starting")")
        helper.hold()
        Task {
            defer { helper.release() }
            do {
                try await helper.ensureRunning(executable, frame: placement)
                if !wasRunning {
                    PasskeyHelper.trace("Chrome started (\(helper.version ?? "?")) after \(String(format: "%.2fs", ProcessInfo.processInfo.systemUptime - now)), "
                                        + "profile \(helper.profileWasNew ? "new" : "kept")")
                }
                _ = try await helper.tab(for: origin, pagePath: Self.pagePath(of: page))
                PasskeyHelper.trace("prepared \(host) after \(String(format: "%.2fs", ProcessInfo.processInfo.systemUptime - now))")
            } catch {
                PasskeyHelper.trace("prepare \(host) failed: \((error as? PasskeyHelper.Failure)?.message ?? "\(error)")")
            }
        }
    }

    // MARK: Running a request

    private func start(_ kind: String, options text: String, frame securityOrigin: PageOrigin, page: WKWebView,
                       reply: @escaping (Any?, String?) -> Void) {
        guard text.utf8.count < 256 << 10,
              let options = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return reply(["error": "TypeError"], nil)
        }
        let origin: String
        let host = securityOrigin.host.lowercased()
        let logHost = Self.isPrivate(page) ? "private" : host
        switch Self.check(kind, options: options, scheme: securityOrigin.scheme, host: securityOrigin.host,
                          port: securityOrigin.port, pageURL: Self.committedURL(page)) {
        case .failure(let refusal):
            PasskeyHelper.trace("\(kind) \(logHost): refused, \(refusal.name)")
            // A sign-in frame of another site (an embedded login) after the user's click: say why nothing opens.
            if refusal.name == "NotAllowedError", securityOrigin.scheme.lowercased() == "https", hasGesture(page) {
                tell(page, host: host, "Passkeys in another site's sign-in frame don't work through Chrome yet")
            }
            return reply(["error": refusal.name], nil)
        case .success(let value): origin = value
        }
        if let current = active {
            let stale = current.page.window == nil || Self.topOrigin(of: Self.committedURL(current.page)) != current.origin
            let retryOnSamePage = current.page === page && hasGesture(page)
            if stale || retryOnSamePage {
                PasskeyHelper.trace("replacing \(stale ? "stale" : "previous") passkey request after \(current.elapsed)")
                finish(current, error: "AbortError", stopHelper: false)
            } else {
                PasskeyHelper.trace("\(kind) \(logHost): refused, another request is running")
                return reply(["error": "NotAllowedError"], nil)
            }
        }
        guard takeGesture(for: page) else {
            PasskeyHelper.trace("\(kind) \(logHost): refused, no click or key press in the page just before")
            // Sites often ask right as their page opens; the user's click on the site's passkey button then works.
            tell(page, host: host, "To use a passkey here, click the site's passkey button")
            return reply(["error": "NotAllowedError"], nil)
        }
        guard let executable = PasskeyHelper.executable else {
            PasskeyHelper.trace("\(kind) \(logHost): Google Chrome is not installed or not signed by Google")
            PasskeyMessage.show(in: page.window, "Passkeys need Google Chrome, which is not installed")
            return reply(["error": "NotAllowedError"], nil)
        }
        guard let window = page.window, let screen = window.screen ?? NSScreen.main else { return reply(["error": "NotAllowedError"], nil) }
        let request = Request(page: page, host: host, reply: reply)
        request.origin = origin
        request.responder = window.firstResponder
        active = request
        EdgeFullScreen.syncPresentation()
        if !Self.isPrivate(page) { Self.remember(origin) }
        // Chrome ends the request at the site's timeout; this is the ceiling if Chrome stops answering.
        let timeout = min(max((options["timeout"] as? Double ?? 300_000) / 1000, 30), 300) + 10
        let limit = DispatchWorkItem { [weak self, weak request] in
            guard let self, let request, self.active === request else { return }
            PasskeyHelper.trace("ran out of time after \(request.elapsed), Chrome stopped")
            self.helper.kill()
            self.finish(request, error: "NotAllowedError", message: "The passkey request timed out")
        }
        request.limit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: limit)
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: options)) ?? Data("{}".utf8), as: UTF8.self)
        helper.hold()
        Task { await run(request, kind: kind, options: json, origin: origin, executable: executable, window: window, screen: screen) }
    }

    private func run(_ request: Request, kind: String, options: String, origin: String, executable: String,
                     window: NSWindow, screen: NSScreen) async {
        let fullScreen = Self.isFullScreen(window, screen: screen)
        let chrome = Self.placement(for: window, screen: screen)
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let chromeRect = NSRect(x: chrome.minX, y: top - chrome.maxY, width: chrome.width, height: chrome.height)
        // In a window the cover lies over all of Kite's window, so it keeps its active look while Chrome is the
        // active app; a margin around Chrome's window hides its shadow. In full screen it fills the display.
        let coverFrame = fullScreen ? screen.frame : window.frame.union(chromeRect.insetBy(dx: -40, dy: -40))
        let ready = helper.running && helper.hasTab(for: origin)
        PasskeyHelper.trace("\(kind) \(Self.isPrivate(request.page) ? "private" : request.host): start, full screen \(fullScreen ? "yes" : "no"), Chrome "
                            + "\(helper.running ? (helper.frozen ? "stopped" : "running") : "starting"), document \(ready ? "ready" : "to load"), "
                            + "display \(Int(screen.frame.width))x\(Int(screen.frame.height))")
        // Starting Chrome and loading the site takes a second or more: the user sees at once that something happens.
        if !helper.running || !ready { PasskeyMessage.show(in: window, "Opening Google Chrome for the passkey…", for: 45) }
        do {
            // Everything that takes time happens before anything changes on screen: Chrome starts hidden and loads
            // the document in a tab of its parked window.
            if !helper.running || !ready {
                let wasRunning = helper.running
                try await helper.ensureRunning(executable, frame: chrome)
                if !wasRunning { PasskeyHelper.trace("Chrome started (\(helper.version ?? "?")), profile \(helper.profileWasNew ? "new" : "kept")") }
            }
            guard active === request else { return }
            var tab = try await helper.tab(for: origin, pagePath: Self.pagePath(of: request.page))
            guard active === request else { return }
            helper.inUse = tab.session
            request.tab = tab
            if !ready { PasskeyHelper.trace("document loaded after \(request.elapsed)") }
            PasskeyMessage.hide()
            let snapshot = await PasskeyCover.snapshot(of: window)
            guard active === request else { return }
            let cover = PasskeyCover(frame: coverFrame, fullScreen: fullScreen, snapshot: snapshot, kiteFrame: window.frame,
                                     background: request.page.underPageBackgroundColor ?? .windowBackgroundColor) { [weak self, weak request] in
                guard let self, let request, self.active === request else { return }
                PasskeyHelper.trace("click outside after \(request.elapsed): cancelled")
                self.finish(request, error: "NotAllowedError")
            }
            cover.onVisible = { [weak request] what, rect in
                guard let request else { return }
                request.shown = true
                PasskeyHelper.trace("visible after \(request.elapsed): \(what) \(Int(rect.width))x\(Int(rect.height))")
            }
            request.cover = cover
            await cover.show()
            PasskeyHelper.trace("cover up after \(request.elapsed)")
            guard active === request else { return }
            var focused: Bool
            do {
                focused = try await helper.present(tab, frame: chrome, fullScreen: fullScreen)
            } catch let failure as PasskeyHelper.Failure where failure.message.hasSuffix("the document changed") {
                // Something replaced the site's document after it was checked: loaded once more, then it counts.
                PasskeyHelper.trace("document changed before the call: loading it again")
                helper.forget(tab)
                guard active === request else { return }
                tab = try await helper.tab(for: origin, pagePath: Self.pagePath(of: request.page))
                guard active === request else { return }
                helper.inUse = tab.session
                request.tab = tab
                focused = try await helper.present(tab, frame: chrome, fullScreen: fullScreen)
            }
            PasskeyHelper.trace("Chrome in front after \(request.elapsed), page focus \(focused ? "yes" : "no")")
            guard active === request else { return }
            cover.track(pid: helper.pid, chrome: chrome)
            var authenticator: String?
            if PasskeyHelper.test.contains("virtual") { authenticator = try await addVirtualAuthenticator(tab.session) }
            guard active === request else { return }
            // If nothing has shown within two seconds, Chrome is showing something of its own in its window (or
            // nothing at all): the cover opens over the whole window so the user sees it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak request, weak cover] in
                guard let self, let request, let cover, self.active === request, !cover.visible else { return }
                PasskeyHelper.trace("nothing shown after \(request.elapsed): showing Chrome's window")
                request.shown = true
                cover.reveal()
            }
            // The tab stays for the next request, so a request Kite ends (a click outside, the page's own abort)
            // aborts the call instead of closing the tab.
            let expression = """
                (async () => {
                  const o = \(options);
                  const abort = new AbortController();
                  globalThis.__kiteAbort = abort;
                  try {
                    const PKC = PublicKeyCredential;
                    const publicKey = \(kind == "create" ? "PKC.parseCreationOptionsFromJSON(o)" : "PKC.parseRequestOptionsFromJSON(o)");
                    const c = await navigator.credentials.\(kind)({ publicKey, signal: abort.signal });
                    return { credential: JSON.stringify(c.toJSON()) };
                  } catch (e) { return { error: String((e && e.name) || 'NotAllowedError'), message: String((e && e.message) || '') }; }
                })()
                """
            let result = try await helper.call("Runtime.evaluate", ["expression": expression, "awaitPromise": true,
                                                                    "userGesture": true, "returnByValue": true], session: tab.session)
            let value = (result["result"] as? [String: Any])?["value"] as? [String: Any] ?? [:]
            if let authenticator, let saved = try? await helper.call("WebAuthn.getCredentials", ["authenticatorId": authenticator], session: tab.session) {
                virtualCredentials = saved["credentials"] as? [[String: Any]] ?? virtualCredentials
                _ = try? await helper.call("WebAuthn.removeVirtualAuthenticator", ["authenticatorId": authenticator], session: tab.session)
            }
            // A page that navigated away meanwhile gets nothing.
            if let credential = value["credential"] as? String, Self.topOrigin(of: Self.committedURL(request.page)) == origin {
                PasskeyHelper.trace("done after \(request.elapsed): credential returned")
                finish(request, credential: credential)
            } else {
                let allowed: Set = ["NotAllowedError", "AbortError", "InvalidStateError", "NotSupportedError", "SecurityError",
                                    "ConstraintError", "TypeError"]
                let name = value["error"] as? String ?? "NotAllowedError"
                // Use the diagnostic locally. It may name the site.
                let said = (value["message"] as? String).map { String($0.prefix(160)) } ?? (result["exceptionDetails"] != nil ? "exception" : "")
                PasskeyHelper.trace("done after \(request.elapsed): \(allowed.contains(name) ? name : "NotAllowedError")")
                finish(request, error: allowed.contains(name) ? name : "NotAllowedError", message: Self.explain(name, said, shown: request.shown))
            }
        } catch {
            // A request that already ended (cancelled, timed out) leaves its call behind until Chrome quits.
            guard active === request else { return }
            let failure = (error as? PasskeyHelper.Failure)?.message ?? "\(error)"
            PasskeyHelper.trace("failed after \(request.elapsed)")
            if let tab = request.tab { helper.forget(tab) }
            let message = failure.hasPrefix("unreachable") ? "Chrome could not open \(request.host) for the passkey"
                : failure.contains("quit") || failure.contains("running") ? "Chrome quit before the passkey was ready"
                : "Chrome could not start the passkey request"
            finish(request, error: "NotAllowedError", message: message)
        }
    }

    /// What the user reads in Kite after a request that ended without a passkey, or nil when they ended it
    /// themselves in the sheet they saw.
    static func explain(_ name: String, _ said: String, shown: Bool) -> String? {
        if said.contains("TLS certificate") { return "Chrome refused the passkey: the site's certificate is not valid" }
        if said.contains("not focused") || said.contains("does not have focus") { return "Chrome refused the passkey because its window was not in front" }
        if shown { return nil }
        switch name {
        case "InvalidStateError": return "A passkey for this account is already saved"
        case "NotSupportedError", "ConstraintError": return "No passkey provider can do what this site asks"
        case "SecurityError": return "Chrome refused the passkey for this site's address"
        default: return "Chrome ended the passkey request before showing anything"
        }
    }

    private func finish(_ request: Request, credential: String? = nil, error: String? = nil, message: String? = nil,
                        stopHelper: Bool = true) {
        guard active === request else { return }
        active = nil
        request.limit?.cancel()
        request.reply?(credential.map { ["credential": $0] } ?? ["error": error ?? "NotAllowedError"], nil)
        request.reply = nil
        let tab = request.tab
        // A call still running (Kite ended the request) is aborted, which takes Chrome's sheet away. A private
        // tab's site is not kept ready afterwards.
        if let tab {
            let keep = !Self.isPrivate(request.page)
            Task { await helper.abort(tab); if !keep { helper.forget(tab) } }
        }
        helper.inUse = nil
        // Kite takes the front back (Chrome, the active app, has not offered it, hence ignoring other apps; from
        // full screen macOS slides back to its Space behind the cover, which stays until Kite's window is shown
        // again), its window gets the keyboard back where it was, and Chrome, no longer in front, is hidden.
        if let window = request.page.window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if let responder = request.responder, window.firstResponder !== responder { window.makeFirstResponder(responder) }
        }
        helper.park()
        request.cover?.dismiss(window: request.page.window)
        request.cover = nil
        EdgeFullScreen.syncPresentation()
        if let message { PasskeyMessage.show(in: request.page.window, message) } else { PasskeyMessage.hide() }
        Task {
            if let origin = request.origin { await helper.clearSiteData(origin) }
            helper.release()
            if stopHelper {
                helper.stopIfIdle("passkey finished: the helper quits")
            }
        }
    }

    // MARK: Test runs

    #if DEBUG
    /// Self-test: whether the helper Chrome runs (it never should in a background run).
    var helperRunning: Bool { helper.running }
    #endif

    /// A CTAP2 platform authenticator inside Chrome that says yes at once, for runs without Touch ID. Chrome skips
    /// its certificate check for a page with one, so a test with it proves the round trip, not the real path.
    private func addVirtualAuthenticator(_ session: String) async throws -> String? {
        try await helper.call("WebAuthn.enable", ["enableUI": false], session: session)
        let added = try await helper.call("WebAuthn.addVirtualAuthenticator", ["options": [
            "protocol": "ctap2", "transport": "internal", "hasResidentKey": true, "hasUserVerification": true,
            "isUserVerified": true, "automaticPresenceSimulation": true]], session: session)
        guard let id = added["authenticatorId"] as? String else { return nil }
        for credential in virtualCredentials {
            _ = try? await helper.call("WebAuthn.addCredential", ["authenticatorId": id, "credential": credential], session: session)
        }
        return id
    }
}

/// A short message at the top of a window's page area, for a passkey request that ended without one (Chrome
/// missing, the site unreachable, a timeout), why a request did nothing, or that Chrome is being opened for one.
/// Gone after six seconds (or the time given), or when the next one replaces it. Background test runs only log it.
@MainActor enum PasskeyMessage {
    private static var shown: (panel: NSPanel, work: DispatchWorkItem)?

    static func show(in window: NSWindow?, _ text: String, for seconds: TimeInterval = 6) {
        guard let window, window.isVisible, !AppDelegate.isBackground else { return PasskeyHelper.trace("passkey message") }
        hide()
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        let size = label.fittingSize
        let width = min(size.width + 32, window.frame.width - 40), height: CGFloat = 36
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .popover
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        label.frame = NSRect(x: 16, y: (height - size.height) / 2, width: width - 32, height: size.height)
        effect.addSubview(label)
        let panel = NSPanel(contentRect: NSRect(x: window.frame.midX - width / 2, y: window.frame.maxY - 72 - height,
                                                width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = effect
        window.addChildWindow(panel, ordered: .above)
        let work = DispatchWorkItem { hide() }
        shown = (panel, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        PasskeyHelper.trace("passkey message")
    }

    static func hide() {
        guard let shown else { return }
        self.shown = nil
        shown.work.cancel()
        shown.panel.parent?.removeChildWindow(shown.panel)
        shown.panel.orderOut(nil)
    }
}
