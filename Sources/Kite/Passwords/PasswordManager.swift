import AppKit
import WebKit
import LocalAuthentication

/// A login the user may want to save, waiting for its "Save password?" bubble.
@MainActor
final class PasswordSaveRequest {
    enum Mode { case save, update, saved }
    let origin: SiteOrigin
    var username: String
    var password: String
    var mode: Mode
    /// For `.update`: the saved login being changed.
    var existing: Login?
    weak var webView: WKWebView?

    init(origin: SiteOrigin, username: String, password: String, mode: Mode, existing: Login? = nil, webView: WKWebView?) {
        self.origin = origin
        self.username = username
        self.password = password
        self.mode = mode
        self.existing = existing
        self.webView = webView
    }
}

/// Password settings (UserDefaults, `passwords.*`).
@MainActor
enum PasswordSettings {
    private static let defaults: UserDefaults = {
        UserDefaults.standard.register(defaults: ["passwords.offerToSave": true, "passwords.autofillOnLoad": true,
                                                  "passwords.requireAuth": true, "passwords.privateAutofill": true])
        return .standard
    }()
    static let keys = ["offerToSave", "autofillOnLoad", "requireAuth", "privateAutofill"]
    static func value(_ key: String) -> Bool { defaults.bool(forKey: "passwords." + key) }
    static func set(_ key: String, _ value: Bool) { if keys.contains(key) { defaults.set(value, forKey: "passwords." + key) } }
    static var offerToSave: Bool { value("offerToSave") }
    /// Chrome's behavior: fill on page load when exactly one login matches.
    static var autofillOnLoad: Bool { value("autofillOnLoad") }
    /// Touch ID / login password before showing, copying, editing or exporting passwords.
    static var requireAuth: Bool { value("requireAuth") }
    /// Private windows never save; whether they may fill saved logins (Chrome: yes).
    static var privateAutofill: Bool { value("privateAutofill") }
}

/// Native side of the password manager: installs the content script, receives its
/// messages, decides what may be filled where, and drives the save bubble and the
/// autofill dropdown.
@MainActor
final class PasswordManager: NSObject, WKScriptMessageHandlerWithReply, PageMessageReceiver {
    static let shared = PasswordManager()
    /// Kite's isolated world (shared with its other scripts; pages can't reach it).
    static var world: WKContentWorld { FeatureWorld.world }
    static let handlerName = "kitePasswords"

    /// Background test runs of a debug build only (`-KiteBackground YES -KitePasswordTest YES`).
    /// Release builds have no test mode: its hooks run scripts in pages (kite://passwords
    /// included) and press Save, which no launch argument may do with the real keychain.
    #if DEBUG
    let testMode = AppDelegate.isBackground && LaunchArguments.bool("KitePasswordTest")
    #else
    let testMode = false
    #endif
    private var scripts: [Bool: WKUserScript] = [:]
    private var started = false

    private struct Pending {
        let request: PasswordSaveRequest
        var observations: [NSKeyValueObservation]
        let time: Date
    }
    private var pending: [ObjectIdentifier: Pending] = [:]
    /// Last offer per web view, so the omnibox key icon can show it again. Keys are
    /// web view identities, which get reused once a web view is freed: every lookup
    /// also checks the entry's weak reference (`request.webView`), and entries are
    /// dropped when their page leaves the site or the tab closes.
    private var offers: [ObjectIdentifier: PasswordSaveRequest] = [:]
    /// Strong passwords suggested per web view, saved automatically on submit.
    private var generated: [ObjectIdentifier: (webView: WeakBox<WKWebView>, origin: SiteOrigin, password: String)] = [:]
    /// The 60 s authentication grace period, per requesting page (the settings
    /// web view): it ends when that page navigates or closes.
    private var authGrace: [ObjectIdentifier: (webView: WeakBox<WKWebView>, time: Date, context: LAContext)] = [:]
    private let automaticFillRequested = NSHashTable<WKWebView>.weakObjects()
    private let authenticatingFill = NSHashTable<WKWebView>.weakObjects()

    // MARK: Install

    /// Called for every tab's content controller (WebEngine.makeConfiguration).
    func install(on controller: WKUserContentController, isPrivate: Bool) {
        start()
        let capture = !isPrivate
        if !capture && !PasswordSettings.privateAutofill { return }
        let script = scripts[capture] ?? WKUserScript(source: PasswordScript.source(capture: capture, test: testMode && PasswordStore.shared.isMemory),
                                                      injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: Self.world)
        scripts[capture] = script
        controller.addUserScript(script)
        controller.addScriptMessageHandler(self, contentWorld: Self.world, name: Self.handlerName)
    }

    #if DEBUG
    /// PasswordSelfTest: what the first page's `install` starts, for a test run that opens no page.
    func startForTests() { start() }
    #endif

    private func start() {
        guard !started else { return }
        started = true
        PasswordStore.shared.whenLoaded { if !AppDelegate.isBackground { PasswordStore.shared.copyReadableLegacyLoginsOnce() } }
        #if DEBUG
        if AppDelegate.isBackground { PasswordTesting.start() }
        #endif
    }

    // MARK: Messages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        // Only our isolated world can post here.
        guard message.world == Self.world else { replyHandler(nil, nil); return }
        handle(PageMessage(message), reply: replyHandler)
    }

    /// A Chromium tab's message (ChromiumWebView routes only Kite's isolated world's to this handler).
    func receive(_ message: PageMessage) async throws -> Any? {
        try await PageMessage.awaitReply { handle(message, reply: $0) }
    }

    /// Both engines: only the frame's real origin counts (WebKit's or the browser's report, never the page's).
    private func handle(_ message: PageMessage, reply replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let webView = message.webView,
              let body = message.body as? [String: Any], let type = body["t"] as? String,
              let origin = SiteOrigin(message.origin) else { replyHandler(nil, nil); return }
        let frame = FrameContext(webView: webView, frame: message.frame, isMainFrame: message.isMainFrame, origin: origin)
        PasswordStore.shared.whenLoaded { [self] in
            switch type {
            case "init":
                if frame.isMainFrame, body["v"] as? Bool == true, body["login"] as? Bool == true {
                    LoginSync.shared.signInFormShown(in: webView, host: origin.host)
                }
                handleInit(frame, body, reply: replyHandler)
            case "focus": replyHandler(showSuggestions(frame, body), nil)
            case "key": replyHandler(PasswordUI.dropdownKey(body["k"] as? String ?? ""), nil)
            case "hide": PasswordUI.hideDropdown(); replyHandler(nil, nil)
            case "submit":
                LoginSync.shared.passwordSubmitted(in: webView, host: origin.host)
                handleSubmit(frame, body); replyHandler(nil, nil)
            case "done":
                LoginSync.shared.signIns.pageChanged(in: webView)
                presentPending(for: webView); replyHandler(nil, nil)
            default: replyHandler(nil, nil)
            }
        }
    }

    @MainActor struct FrameContext {
        let webView: WKWebView
        let frame: PageFrame
        let isMainFrame: Bool
        let origin: SiteOrigin
        /// Not simply "in memory": the profile's own store is too where WebKit can't keep a second one
        /// (Ventura before Safari 17, `kiteStore(forIdentifier:)`) and in background test runs.
        /// A Chromium tab of a private window is in the engine's off-the-record profile.
        var isPrivate: Bool {
            if let chromium = webView as? ChromiumWebView, chromium.isPrivatePage { return true }
            let store = webView.configuration.websiteDataStore
            return !store.isPersistent && store !== WebEngine.shared.dataStore(isPrivate: false)
        }
        /// Main frame, or a frame of the same origin as the main frame. Anything else
        /// (cross-origin iframes) is never filled.
        /// The main frame's origin is the committed document's: `webView.url` already
        /// names the next page while a navigation is on its way, which would let a page
        /// pass off a framed login form of that site as same-origin.
        var isFillable: Bool {
            isMainFrame || PasswordManager.isFillable(subframe: origin, in: webView)
        }
        var canSave: Bool {
            !isPrivate && PasswordManager.savesHere && PasswordSettings.offerToSave && !PasswordStore.shared.isNeverSaved(origin)
                && !CertificateExceptions.isBypassed(host: origin.host, isPrivate: isPrivate)
        }
        /// Never on a site the user visited despite an invalid certificate (it may not be the real one).
        var canFill: Bool {
            isFillable && (!isPrivate || PasswordSettings.privateAutofill)
                && !CertificateExceptions.isBypassed(host: origin.host, isPrivate: isPrivate)
        }
    }

    /// Background test runs save nothing, except a debug build's with the memory store (`PasswordSelfTest`).
    private static let savesHere: Bool = {
        #if DEBUG
        return !AppDelegate.isTestBackground || PasswordStore.shared.isMemory
        #else
        return !AppDelegate.isTestBackground
        #endif
    }()

    /// The origin of the document each web view shows (set at every main-frame commit).
    private var committedOrigins = NSMapTable<WKWebView, SiteOriginBox>.weakToStrongObjects()
    private final class SiteOriginBox { let origin: SiteOrigin?; init(_ origin: SiteOrigin?) { self.origin = origin } }

    /// A subframe is filled only when it has the origin of the page's committed main document.
    static func isFillable(subframe origin: SiteOrigin, in webView: WKWebView) -> Bool {
        shared.committedOrigins.object(forKey: webView)?.origin == origin
    }

    private func handleInit(_ frame: FrameContext, _ body: [String: Any], reply: @escaping @MainActor (Any?, String?) -> Void) {
        if testMode, frame.isMainFrame { PasswordTesting.pageReady(frame.webView) }
        // Chrome-style fill on load: one exact match, a visible login form, a secure
        // origin (never over plain http without a click), main or same-origin frame.
        // On top of Chrome's rules, the page must either have had a user gesture
        // (the form appeared after the user interacted, e.g. an SPA's "Sign in"), or
        // the form must be the only visible login form of a top-level page. That
        // keeps Chrome's convenience on ordinary login pages while a page can't
        // harvest the password silently through a hidden or extra (iframe/duplicate)
        // form on load: those are only filled from the dropdown, after a click.
        let exact = PasswordStore.shared.matches(for: frame.origin).exact
        let gesture = body["g"] as? Bool == true
        let onlyForm = body["one"] as? Bool == true && frame.isMainFrame
        guard PasswordSettings.autofillOnLoad, frame.canFill, frame.origin.isSecure, exact.count == 1,
              body["v"] as? Bool == true, body["login"] as? Bool == true, gesture || onlyForm else { reply([:], nil); return }
        // A tab an AI agent is driving gets saved logins only through its fill_saved_login
        // tool, which asks the user; and never a page an agent script ran in (it could
        // read the field). Wherever a password is filled, agents' scripts are then off
        // (AgentHooks.DocumentMark).
        let webView = frame.webView
        guard !AgentHooks.isDriving(webView) else { reply([:], nil); return }
        // A page loading ahead of time is nobody's page yet: asked again when a tab adopts it.
        guard !Preloader.isHidden(webView) else { reply([:], nil); return }
        let login = exact[0]
        guard !automaticFillRequested.contains(webView) else { reply([:], nil); return }
        automaticFillRequested.add(webView)
        readForFill(login, frame: frame) { password in
            guard let password else { reply([:], nil); return }
            reply(["f": [login.username, password]], nil)
        }
    }

    private func showSuggestions(_ frame: FrameContext, _ body: [String: Any]) -> Bool {
        guard frame.canFill, !AgentHooks.isDriving(frame.webView),   // an agent's keys could pick a login
              let kind = body["k"] as? String, let box = body["r"] as? [Double], box.count == 4 else { return false }
        var items: [PasswordUI.Suggestion] = []
        if kind == "new" {
            guard frame.canSave else { return false }
            items.append(.generate(PasswordStore.generatePassword()))
        } else {
            let (exact, related) = PasswordStore.shared.matches(for: frame.origin)
            items = exact.map { .login($0, related: false) } + related.map { .login($0, related: true) }
            if items.isEmpty { return false }
        }
        let rect = NSRect(x: box[0], y: box[1], width: box[2], height: box[3])
        return PasswordUI.showDropdown(items, fieldRect: rect, in: frame.webView) { [weak self] choice in
            self?.choose(choice, frame)
        }
    }

    private func choose(_ choice: PasswordUI.Suggestion, _ frame: FrameContext) {
        switch choice {
        case .login(let login, _):
            guard !AgentHooks.isDriving(frame.webView) else { return }
            readForFill(login, frame: frame, userSelected: true) { [weak self] password in
                guard let password else { return }
                self?.fill(frame, username: login.username, password: password, mode: "click")
            }
        case .generate(let password):
            guard !AgentHooks.isDriving(frame.webView) else { return }
            AgentHooks.unlessScripted(frame.webView) { [weak self] in
                guard let self else { return }
                AgentHooks.markSecret(frame.webView)
                self.generated[ObjectIdentifier(frame.webView)] = (WeakBox(frame.webView), frame.origin, password)
                self.fill(frame, username: "", password: password, mode: "gen")
            }
        case .manage:
            openManager()
        case .address, .card:   // AutofillManager's
            break
        }
    }

    /// The page the user is looking at (test runs: the memory store only).
    static func isInFront(_ view: WKWebView) -> Bool {
        if AppDelegate.isBackground { return PasswordStore.shared.isMemory }
        guard NSApp.isActive, let (controller, tab) = locate(view) else { return false }
        return controller.model.selectedTab === tab && controller.window?.isKeyWindow == true
    }

    /// The document a web view shows: its origin, and an identity that changes with every main-frame commit.
    func document(of view: WKWebView) -> (origin: SiteOrigin?, id: ObjectIdentifier)? {
        committedOrigins.object(forKey: view).map { ($0.origin, ObjectIdentifier($0)) }
    }

    private func readForFill(_ login: Login, frame: FrameContext, userSelected: Bool = false, done: @escaping @MainActor (String?) -> Void) {
        let view = frame.webView
        let document = committedOrigins.object(forKey: view)
        func stillEligible() -> Bool {
            guard frame.canFill, !AgentHooks.isDriving(view), !Preloader.isHidden(view),
                  committedOrigins.object(forKey: view) === document else { return false }
            return Self.isInFront(view)
        }
        guard stillEligible(), !authenticatingFill.contains(view) else { done(nil); return }
        AgentHooks.unlessScripted(view, refused: { done(nil) }) {
            guard stillEligible(), !self.authenticatingFill.contains(view) else { done(nil); return }
            self.authenticatingFill.add(view)
            PasswordStore.shared.password(for: login) { password in
                self.authenticatingFill.remove(view)
                guard stillEligible() else { done(nil); return }
                guard let password else {
                    if userSelected, !AppDelegate.isBackground, let window = view.window {
                        let alert = NSAlert()
                        alert.messageText = "Kite couldn’t unlock this saved login"
                        alert.informativeText = PasswordStore.shared.usesProtectedGroup
                            ? "You can enter your password on the site or check the saved entry in Kite → Passwords."
                            : "Open Kite → Passwords and choose Unlock saved passwords to approve this copy of Kite in your login keychain."
                        alert.beginSheetModal(for: window)
                    }
                    done(nil)
                    return
                }
                AgentHooks.unlessScripted(view, refused: { done(nil) }) {
                    guard stillEligible() else { done(nil); return }
                    PasswordStore.shared.markUsed(login)
                    AgentHooks.markSecret(view)
                    done(password)
                }
            }
        }
    }

    /// The same evaluated context unlocks the protected Keychain item. Cancelling
    /// or lacking an enrolled fingerprint leaves the website's fields untouched.
    func authenticateLogin(_ reason: String, done: @escaping @MainActor (Bool, LAContext?) -> Void) {
        if AppDelegate.isBackground {
            #if DEBUG
            done(PasswordStore.shared.isMemory && !LaunchArguments.bool("KitePasswordDenyTouchID"), nil)
            #else
            done(false, nil)
            #endif
            return
        }
        let context = LAContext()
        context.localizedReason = reason
        // Touch ID whenever the Mac can use it (no password fallback offered). Legacy
        // items only, when it can't (lid closed, no sensor, locked out): the login
        // password, so saved logins never become unusable. Protected items need Touch ID.
        let biometric = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let policy: LAPolicy = biometric || PasswordStore.shared.usesBiometricItems ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        if policy == .deviceOwnerAuthenticationWithBiometrics { context.localizedFallbackTitle = "" }
        guard context.canEvaluatePolicy(policy, error: nil) else { done(false, nil); return }
        context.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
            Task { @MainActor in done(ok, ok ? context : nil) }
        }
    }

    func managerContext(for view: WKWebView?) -> LAContext? {
        guard let view, let grace = authGrace[ObjectIdentifier(view)], grace.webView.value === view,
              Date().timeIntervalSince(grace.time) < 60 else { return nil }
        return grace.context
    }

    private func fill(_ frame: FrameContext, username: String, password: String, mode: String) {
        // The script re-checks location.origin against the origin we verified.
        let view = frame.webView, target = frame.frame, origin = frame.origin.string
        Task { @MainActor in
            _ = try? await view.kiteCallAsync("return window.__kitePw ? window.__kitePw.fill(o, u, p, m) : false",
                                              arguments: ["o": origin, "u": username, "p": password, "m": mode],
                                              frame: target, world: PageWorld(Self.world))
        }
    }

    // MARK: Saving

    private func handleSubmit(_ frame: FrameContext, _ body: [String: Any]) {
        guard PasswordStore.shared.loaded, frame.canSave, let password = body["p"] as? String, !password.isEmpty, password.count < 500 else { return }
        let username = (body["u"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let old = body["old"] as? String ?? ""
        let isNew = body["n"] as? Bool ?? false
        let webView = frame.webView, key = ObjectIdentifier(webView)
        let exact = PasswordStore.shared.matches(for: frame.origin).exact.filter { $0.origin == frame.origin }
        let request = PasswordSaveRequest(origin: frame.origin, username: username, password: password, mode: .save, webView: webView)

        // A suggested strong password is saved right away (Chrome does the same).
        if let entry = generated[key], entry.webView.value === webView, entry.origin == frame.origin, entry.password == password {
            generated[key] = nil
            // Only new accounts can be saved automatically. Replacing a
            // password needs an explicit Update, since deletion cannot undo it.
            if let same = exact.first(where: { $0.username == username }) {
                request.existing = same
                request.mode = .update
                stash(request, for: webView)
                return
            }
            PasswordStore.shared.save([(Login(origin: frame.origin, username: username), password)]) { [weak self] saved in
                request.mode = saved ? .saved : .save
                self?.stash(request, for: webView)
            }
            return
        }

        // Saved logins this submission may change: the one with the same username, or,
        // for a change-password form without a username field, the one whose password
        // was the "current" one (or the only one).
        let candidates = username.isEmpty ? exact : exact.filter { $0.username == username }
        PasswordStore.shared.passwords(for: candidates) { [weak self] secrets in
            guard let self else { return }
            if secrets.values.contains(password) { return }                // already saved as is
            let match: Login?
            if !username.isEmpty { match = candidates.first }
            else if !old.isEmpty, let hit = candidates.first(where: { secrets[$0] == old }) { match = hit }
            else if isNew && candidates.count == 1 { match = candidates.first }
            else { match = nil }
            if let match {
                request.mode = .update
                request.existing = match
                request.username = match.username
            }
            self.stash(request, for: webView)
        }
    }

    /// Waits for a sign that the login went through (navigation, URL change, or the
    /// script's "done") before offering to save, like Chrome.
    private func stash(_ request: PasswordSaveRequest, for webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        let present: (WKWebView) -> Void = { [weak self] webView in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.presentPending(for: webView) } }
        }
        let observations = [
            webView.observe(\.url, options: [.new]) { webView, _ in present(webView) },
            webView.observe(\.isLoading, options: [.new]) { webView, _ in if !webView.isLoading { present(webView) } },
        ]
        pending[key] = Pending(request: request, observations: observations, time: Date())
        if request.mode == .saved { presentPending(for: webView) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self, weak webView] in
            MainActor.assumeIsolated {
                guard let self, let webView, let entry = self.pending[ObjectIdentifier(webView)], entry.request === request else { return }
                self.pending[ObjectIdentifier(webView)] = nil
            }
        }
    }

    private func presentPending(for webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        guard let entry = pending[key], entry.request.webView === webView else { return }
        pending[key] = nil
        offers[key] = entry.request
        NotificationCenter.default.post(name: .passwordOfferDidChange, object: webView)
        guard let (controller, tab) = Self.locate(webView), tab === controller.model.selectedTab else { return }
        PasswordUI.showSavePrompt(entry.request, controller: controller)
    }

    /// The save/update offer of a tab, for the omnibox key icon (nil when none).
    func offer(for tab: Tab) -> PasswordSaveRequest? {
        guard let webView = tab.webView, let offer = offers[ObjectIdentifier(webView)], offer.webView === webView else { return nil }
        return offer
    }

    /// A web view committed a new page: offers and suggested passwords for another
    /// site are dropped (they hold plaintext passwords), and so is the page's
    /// authentication grace period.
    func webViewDidCommit(_ webView: WKWebView) {
        automaticFillRequested.remove(webView)
        let key = ObjectIdentifier(webView)
        authGrace[key] = nil
        let page = SiteOrigin(url: webView.url)
        committedOrigins.setObject(SiteOriginBox(page), forKey: webView)
        if let offer = offers[key], offer.webView !== webView || page.map({ $0.site != offer.origin.site }) ?? true {
            offers[key] = nil
            NotificationCenter.default.post(name: .passwordOfferDidChange, object: webView)
        }
        if let entry = generated[key], entry.webView.value !== webView || page != entry.origin { generated[key] = nil }
    }

    /// Preloader.didAdopt: a page that loaded ahead of time (hidden) is now a tab's page. Its
    /// fill on load was refused while nobody could see it (`readForFill`: not the selected
    /// tab of the key window); its script asks again, under the same rules as any page.
    func webViewDidAdopt(_ webView: WKWebView) {
        automaticFillRequested.remove(webView)
        webView.callAsyncJavaScript("if (window.__kitePw && window.__kitePw.reinit) window.__kitePw.reinit()",
                                    arguments: [:], in: nil, in: Self.world) { _ in }
    }

    /// The tab closed (or discarded its web view): forget everything about it.
    func webViewDidClose(_ webView: WKWebView) {
        automaticFillRequested.remove(webView)
        let key = ObjectIdentifier(webView)
        committedOrigins.removeObject(forKey: webView)
        authGrace[key] = nil
        offers[key] = nil
        generated[key] = nil
        pending[key] = nil
        AutofillManager.shared.webViewDidClose(webView)
    }

    /// Bubble buttons.
    func accept(_ request: PasswordSaveRequest, username: String, password: String) {
        let login = Login(origin: request.origin, username: username)
        let replacing = request.mode == .update ? request.existing : nil
        PasswordStore.shared.save([(login, password)], replacing: replacing == login ? nil : replacing)
        finish(request)
    }

    func neverSave(_ request: PasswordSaveRequest) {
        PasswordStore.shared.setNeverSave(request.origin.string, true)
        finish(request)
    }

    func finish(_ request: PasswordSaveRequest) {
        if let webView = request.webView, offers[ObjectIdentifier(webView)] === request {
            offers[ObjectIdentifier(webView)] = nil
            NotificationCenter.default.post(name: .passwordOfferDidChange, object: webView)
        }
    }

    static func locate(_ webView: WKWebView) -> (BrowserWindowController, Tab)? {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            if let tab = controller.model.allTabs.first(where: { $0.webView === webView }) { return (controller, tab) }
        }
        return nil
    }

    // MARK: Manager

    @objc func openManager() {
        Settings.open(section: "passwords")
    }

    /// Touch ID or the login password, at most once a minute per requesting page
    /// (Chrome's grace period; it ends when that page navigates or closes). `force`
    /// always asks, even with "require authentication" off and within the grace
    /// period: for changes that weaken the protection itself.
    /// Background test runs never show the system prompt: allowed with the memory
    /// store, refused with the real keychain.
    func authenticate(_ reason: String, for webView: WKWebView?, force: Bool = false, _ done: @escaping @MainActor (Bool) -> Void) {
        if !force {
            guard PasswordSettings.requireAuth || PasswordStore.shared.usesBiometricItems else { done(true); return }
            if let webView, let grace = authGrace[ObjectIdentifier(webView)], grace.webView.value === webView,
               Date().timeIntervalSince(grace.time) < 60 { done(true); return }
        }
        if AppDelegate.isBackground { done(PasswordStore.shared.isMemory); return }
        let context = LAContext()
        var error: NSError?
        let policy: LAPolicy = PasswordStore.shared.usesBiometricItems ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        if policy == .deviceOwnerAuthenticationWithBiometrics { context.localizedFallbackTitle = "" }
        guard context.canEvaluatePolicy(policy, error: &error) else { done(false); return }
        let box = webView.map(WeakBox.init)
        let document = webView.flatMap { committedOrigins.object(forKey: $0) }
        context.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let box {
                        guard let view = box.value, self.committedOrigins.object(forKey: view) === document else { done(false); return }
                        if ok { self.authGrace[ObjectIdentifier(view)] = (WeakBox(view), Date(), context) }
                    }
                    done(ok)
                }
            }
        }
    }
}

extension Notification.Name {
    /// A tab's save/update offer appeared or went away (object: the WKWebView).
    static let passwordOfferDidChange = Notification.Name("KitePasswordOfferDidChange")
}

extension AppDelegate {
    /// Menu: Kite ▸ Passwords (⌥⌘A).
    @objc func showPasswords(_ sender: Any?) { PasswordManager.shared.openManager() }
}

/// Hooks for automated background runs of debug builds only (never active in normal
/// use; release builds never start them):
/// `-KitePasswordTest YES` enables them, `-KitePasswordStore memory` keeps secrets
/// in memory, `-KitePasswordAutoSave <s>` presses Save after s seconds,
/// `-KitePasswordTestJS <js>` runs page-world JS once a login form is found,
/// `-KitePasswordStats <s>` prints the script's cost per tab after s seconds,
/// `-KitePasswordPurge <host>` deletes Kite's keychain items for a host at launch,
/// `-KitePasswordMigrationSelfTest YES` (memory store) runs the keychain migration checks and quits:
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KiteMuteAll YES -KitePasswordStore memory \
///        -KitePasswordTest YES -KitePasswordMigrationSelfTest YES   (exit 0 and "migration checks passed")
@MainActor
enum PasswordTesting {
    private static let defaults = UserDefaults.standard
    private static var ranJS = Set<ObjectIdentifier>()

    static func start() {
        if let host = LaunchArguments.string("KitePasswordPurge") {
            PasswordStore.shared.purge(host: host) { log("purged \($0) item(s) for \(host)") }
        }
        guard PasswordManager.shared.testMode else { return }
        log("test mode, store: \(PasswordStore.shared.isMemory ? "memory" : "keychain")")
        if PasswordStore.shared.isMemory, LaunchArguments.bool("KitePasswordMigrationSelfTest") {
            let from = MemoryBackend(), to = MemoryBackend()
            let origin = SiteOrigin(string: "https://example.test")!
            let old = Login(origin: origin, username: "older"), existing = Login(origin: origin, username: "existing")
            let missing = Login(origin: origin, username: "missing")
            _ = from.write(old, password: "fixture-one", context: nil)
            _ = from.write(existing, password: "fixture-old", context: nil)
            _ = to.write(existing, password: "fixture-new", context: nil)
            let first = PasswordStore.copyMissing([existing, old, missing], from: from, to: to, context: nil)
            let retry = PasswordStore.copyMissing([old, existing], from: from, to: to, context: nil)
            let ok = first == (1, 1) && retry == (0, 0) && to.read(existing, context: nil) == "fixture-new" &&
                to.read(old, context: nil) == "fixture-one" && from.read(old, context: nil) == "fixture-one"
            var access = LegacyLoginAccess()
            let fake = MemoryBackend()
            access.record(errSecInteractionNotAllowed, for: old)
            access.record(errSecAuthFailed, for: existing)
            let verify = { (login: Login) -> Bool in fake.read(login, context: nil) != nil }
            let once = access.unlock(confirm: { _ in true }, canReadSilently: verify)
            let locked = access.blocked == Set([old, existing]) && once == 0
            let trusted = access.unlock(confirm: { login in fake.addIfMissing(login, password: "fixture", context: nil) }, canReadSilently: verify)
            access.record(errSecSuccess, for: old)
            access.record(errSecSuccess, for: existing)
            let unlocked = trusted == 2 && access.blocked.isEmpty && verify(old) && verify(existing)
            log(locked && unlocked ? "legacy unlock checks passed" : "legacy unlock checks failed")
            log(ok ? "migration checks passed" : "migration checks failed")
            exit(ok && locked && unlocked ? 0 : 1)
        }
        // `-KitePasswordSeed "origin|user|password;…"` (memory store only).
        if PasswordStore.shared.isMemory, let seed = LaunchArguments.string("KitePasswordSeed") {
            let entries = seed.split(separator: ";").compactMap { entry -> (Login, String)? in
                let parts = entry.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3, let origin = SiteOrigin(string: parts[0]) else { return nil }
                return (Login(origin: origin, username: parts[1]), parts[2])
            }
            PasswordStore.shared.save(entries)
        }
        // `-KitePasswordPrivateURL " <url>"`: opens it in a private window (the leading
        // space keeps AppDelegate from also opening it as a command-line URL).
        if let text = LaunchArguments.string("KitePasswordPrivateURL"), let url = URL(string: text.trimmingCharacters(in: .whitespaces)) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    _ = (NSApp.delegate as? AppDelegate)?.openWindow(model: BrowserModel(isPrivate: true)).model.newTab(url: url)
                }
            }
        }
        let seconds = LaunchArguments.double("KitePasswordStats")
        if seconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { printStats() } }
        }
        // `-KitePasswordEvalJS <async js body> -KitePasswordEvalAfter <s>`: runs in every
        // tab's page world (e.g. kite://passwords bridge calls) and logs the result.
        if let js = LaunchArguments.string("KitePasswordEvalJS") {
            let delay = max(LaunchArguments.double("KitePasswordEvalAfter"), 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { evaluate(js) } }
        }
        // `-KitePasswordImport <csv path>` / `-KitePasswordExport <csv path>` (memory store
        // only): the manager's import/export without the file panels.
        if PasswordStore.shared.isMemory, let path = LaunchArguments.string("KitePasswordImport"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { PasswordsPage.importCSV(text) { result, error in
                log("import \(result.map { "\($0)" } ?? "nil") \(error ?? "")")
                if let out = LaunchArguments.string("KitePasswordExport") {
                    let logins = PasswordStore.shared.logins
                    PasswordStore.shared.passwords(for: logins) { secrets in
                        try? PasswordsPage.csv(logins, secrets).write(toFile: out, atomically: true, encoding: .utf8)
                        log("exported \(logins.count) to \(out)")
                    }
                }
            } } }
        }
        NotificationCenter.default.addObserver(forName: .passwordsDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                log("store: " + PasswordStore.shared.logins.map { "\($0.origin.string) user=\($0.username)" }.joined(separator: ", "))
            }
        }
    }

    static var autoSaveDelay: Double? {
        guard PasswordManager.shared.testMode else { return nil }
        let value = LaunchArguments.double("KitePasswordAutoSave")
        return value > 0 ? value : nil
    }

    static func pageReady(_ webView: WKWebView) {
        guard let js = LaunchArguments.string("KitePasswordTestJS"), !ranJS.contains(ObjectIdentifier(webView)) else { return }
        ranJS.insert(ObjectIdentifier(webView))
        webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in if case .failure(let error) = result { log("test JS failed: \(error.localizedDescription)") } }
    }

    static func log(_ text: String) {
        FileHandle.standardError.write(Data("[passwords] \(text)\n".utf8))
    }

    private static func evaluate(_ js: String) {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            for tab in controller.model.allTabs {
                guard let webView = tab.webView else { continue }
                webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
                    switch result {
                    case .success(let value): log("eval \(webView.url?.absoluteString ?? ""): \(value)")
                    case .failure(let error): log("eval \(webView.url?.absoluteString ?? "") failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private static func printStats() {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            for tab in controller.model.allTabs {
                guard let webView = tab.webView else { continue }
                webView.callAsyncJavaScript("return window.__kitePw ? JSON.stringify(window.__kitePw.stats()) : 'not injected'",
                                            arguments: [:], in: nil, in: PasswordManager.world) { result in
                    let text = (try? result.get()) as? String ?? "error"
                    log("stats \(webView.url?.absoluteString ?? "") \(text)")
                }
            }
        }
    }
}
