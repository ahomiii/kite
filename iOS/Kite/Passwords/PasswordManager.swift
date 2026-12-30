import UIKit
import WebKit
import LocalAuthentication

/// A login the user may want to save, waiting for its "Save password?" banner.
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
        // Safari on iOS fills only after a tap on the AutoFill bar (and Face ID): fill on
        // page load is off by default here (the Mac app follows Chrome and has it on).
        UserDefaults.standard.register(defaults: ["passwords.offerToSave": true, "passwords.autofillOnLoad": false,
                                                  "passwords.privateAutofill": true])
        return .standard
    }()
    static func value(_ key: String) -> Bool { defaults.bool(forKey: "passwords." + key) }
    static func set(_ key: String, _ value: Bool) { defaults.set(value, forKey: "passwords." + key) }
    static var offerToSave: Bool { value("offerToSave") }
    static var autofillOnLoad: Bool { value("autofillOnLoad") }
    /// Private tabs never save; whether they may fill saved logins (Safari: yes).
    static var privateAutofill: Bool { value("privateAutofill") }
}

/// Native side of the password manager: installs the content script, receives its
/// messages, decides what may be filled where, and drives the save banner and the
/// AutoFill bar. Port of the Mac app's PasswordManager (docs/passwords.md), minus the
/// agent hooks and macOS keychain migration.
@MainActor
final class PasswordManager: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = PasswordManager()
    /// Kite's isolated world (the same name as the Mac app's): pages can't reach it.
    static let world = WKContentWorld.world(name: "Kite")

    /// Logins, addresses and cards are offered on web pages only: never in a file, whose frames
    /// report the origin a web archive was saved from (docs/ios-security.md, "Web archives").
    nonisolated static func fills(pageAt url: URL?) -> Bool { url?.isFileURL != true }
    static let handlerName = "kitePasswords"

    private var scripts: [Bool: WKUserScript] = [:]

    private struct Pending {
        let request: PasswordSaveRequest
        var observations: [NSKeyValueObservation]
    }
    private var pending: [ObjectIdentifier: Pending] = [:]
    /// Strong passwords suggested per web view, saved automatically on submit.
    private var generated: [ObjectIdentifier: (webView: WeakWebView, origin: SiteOrigin, password: String)] = [:]
    private let automaticFillRequested = NSHashTable<WKWebView>.weakObjects()
    /// A saved password is being read for a fill (one at a time).
    private var readingFill = false
    /// The origin of the document each web view shows (set at every main-frame commit).
    private let committedOrigins = NSMapTable<WKWebView, OriginBox>.weakToStrongObjects()
    private final class OriginBox { let origin: SiteOrigin?; init(_ origin: SiteOrigin?) { self.origin = origin } }
    final class WeakWebView { weak var value: WKWebView?; init(_ value: WKWebView) { self.value = value } }

    // MARK: Install

    static func install() {
        PageScripts.register { controller, isPrivate in shared.install(on: controller, isPrivate: isPrivate) }
        WebHooks.shared.didCommit.append { tab in if let webView = tab.webView { shared.webViewDidCommit(webView) } }
        PasswordUI.startObservingKeyboard()
        AppLifecycle.shared.onDidEnterBackground { PasswordAuth.lock() }
        // Settings ▸ AutoFill: the lists first (Addresses and Payment Cards join after
        // Passwords, AutofillManager), then the switches.
        SettingsRegistry.register(order: SettingsRegistry.Order.autofill) {
            SettingsRegistry.Section(title: "AutoFill", footer: nil, rows: [
                .link(title: "Passwords", symbol: "key.fill", detail: { nil }, open: { PasswordsViewController() }),
            ], keywords: ["Import Passwords", "Export Passwords"])
        }
        SettingsRegistry.register(order: SettingsRegistry.Order.autofill + 10) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .toggle(title: "Offer to Save Passwords", symbol: "key.viewfinder",
                        get: { PasswordSettings.offerToSave }, set: { PasswordSettings.set("offerToSave", $0) }),
                .toggle(title: "Fill Passwords on Page Load", symbol: "wand.and.sparkles",
                        get: { PasswordSettings.autofillOnLoad }, set: { PasswordSettings.set("autofillOnLoad", $0) }),
                .toggle(title: "Fill Passwords in Private Tabs", symbol: "hand.raised",
                        get: { PasswordSettings.privateAutofill }, set: { PasswordSettings.set("privateAutofill", $0) }),
            ])
        }
    }

    /// Called for every tab's content controller (`PageScripts`).
    func install(on controller: WKUserContentController, isPrivate: Bool) {
        let capture = !isPrivate
        if !capture && !PasswordSettings.privateAutofill { return }
        let script = scripts[capture] ?? WKUserScript(source: PasswordScript.source(capture: capture, test: false),
                                                      injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: Self.world)
        scripts[capture] = script
        controller.addUserScript(script)
        controller.addScriptMessageHandler(self, contentWorld: Self.world, name: Self.handlerName)
    }

    // MARK: Messages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        // Only our isolated world can post here, and only the frame's real origin counts.
        guard message.world == Self.world, let webView = message.webView, Self.fills(pageAt: webView.url),
              let body = message.body as? [String: Any], let type = body["t"] as? String,
              let origin = SiteOrigin(message.frameInfo.securityOrigin) else { replyHandler(nil, nil); return }
        let frame = FrameContext(webView: webView, frame: message.frameInfo, origin: origin)
        if type == "submit" || type == "done" { LoginSync.password(type, in: webView, host: origin.host) }
        if type == "init", message.frameInfo.isMainFrame, body["v"] as? Bool == true, body["login"] as? Bool == true {
            LoginSync.password("form", in: webView, host: origin.host)
        }
        PasswordStore.shared.whenLoaded { [self] in
            switch type {
            case "init": handleInit(frame, body, reply: replyHandler)
            case "focus": replyHandler(showSuggestions(frame, body), nil)
            case "key": replyHandler(nil, nil)
            case "hide":
                let reason = body["r"] as? String ?? ""
                if reason != "scroll" && reason != "resize" { PasswordUI.hideBar(for: webView, autofill: false) }
                replyHandler(nil, nil)
            case "submit": handleSubmit(frame, body); replyHandler(nil, nil)
            case "done": presentPending(for: webView); replyHandler(nil, nil)
            default: replyHandler(nil, nil)
            }
        }
    }

    @MainActor struct FrameContext {
        let webView: WKWebView
        let frame: WKFrameInfo
        let origin: SiteOrigin
        var isPrivate: Bool { !webView.configuration.websiteDataStore.isPersistent }
        /// Main frame, or a frame of the same origin as the committed main document.
        /// Cross-origin iframes are never filled.
        var isFillable: Bool { frame.isMainFrame || PasswordManager.shared.isFillable(subframe: origin, in: webView) }
        var trusted: Bool {
            guard let page = PasswordManager.shared.document(of: webView)?.origin else { return false }
            return [origin, page].allSatisfy { !CertificateExceptions.isBypassed(host: $0.host, isPrivate: isPrivate) }
        }
        var canSave: Bool { trusted && !isPrivate && PasswordSettings.offerToSave && !PasswordStore.shared.isNeverSaved(origin) }
        var canFill: Bool { trusted && isFillable && (!isPrivate || PasswordSettings.privateAutofill) }
    }

    func isFillable(subframe origin: SiteOrigin, in webView: WKWebView) -> Bool {
        committedOrigins.object(forKey: webView)?.origin == origin
    }

    /// The document on screen: its origin, and an identity that changes at every
    /// main-frame commit (a fill that waited for Face ID checks it is still the same page).
    func document(of webView: WKWebView) -> (origin: SiteOrigin?, id: AnyObject)? {
        committedOrigins.object(forKey: webView).map { ($0.origin, $0) }
    }

    private func handleInit(_ frame: FrameContext, _ body: [String: Any], reply: @escaping @MainActor (Any?, String?) -> Void) {
        // Fill on load (off by default): one exact match, a visible login form, a secure
        // origin, main or same-origin frame, and either a user gesture or the only visible
        // login form of a top-level page (docs/passwords.md).
        let exact = PasswordStore.shared.matches(for: frame.origin).exact
        let gesture = body["g"] as? Bool == true
        let onlyForm = body["one"] as? Bool == true && frame.frame.isMainFrame
        guard PasswordSettings.autofillOnLoad, frame.canFill, frame.origin.isSecure, exact.count == 1,
              body["v"] as? Bool == true, body["login"] as? Bool == true, gesture || onlyForm,
              !automaticFillRequested.contains(frame.webView), !Preloader.isHidden(frame.webView) else { reply([:], nil); return }
        automaticFillRequested.add(frame.webView)
        let login = exact[0]
        readForFill(login, frame: frame) { password in
            guard let password else { reply([:], nil); return }
            reply(["f": [login.username, password]], nil)
        }
    }

    private func showSuggestions(_ frame: FrameContext, _ body: [String: Any]) -> Bool {
        guard frame.canFill, isOnScreen(frame.webView), let kind = body["k"] as? String else { return false }
        var items: [PasswordUI.Suggestion] = []
        if kind == "new" {
            guard frame.canSave else { return false }
            items.append(.generate(PasswordStore.generatePassword()))
        } else {
            let (exact, related) = PasswordStore.shared.matches(for: frame.origin)
            items = exact.map { .login($0, related: false) } + related.map { .login($0, related: true) }
            if items.isEmpty { return false }
        }
        PasswordUI.showBar(items, for: frame.webView, site: frame.origin.display) { [weak self] choice in
            self?.choose(choice, frame)
        }
        barRequest = (WeakWebView(frame.webView), frame.frame, frame.origin, body)
        return true
    }

    /// Password sync: logins that arrive while the bar is up show in it at once.
    private var barRequest: (webView: WeakWebView, frame: WKFrameInfo, origin: SiteOrigin, body: [String: Any])?
    func refreshBar() {
        guard let request = barRequest, let webView = request.webView.value, PasswordUI.barWebView === webView else { barRequest = nil; return }
        _ = showSuggestions(FrameContext(webView: webView, frame: request.frame, origin: request.origin), request.body)
    }

    private func choose(_ choice: PasswordUI.Suggestion, _ frame: FrameContext) {
        switch choice {
        case .login(let login, _):
            readForFill(login, frame: frame) { [weak self] password in
                guard let password else { return }
                self?.fill(frame, username: login.username, password: password, mode: "click")
            }
        case .generate(let password):
            generated[ObjectIdentifier(frame.webView)] = (WeakWebView(frame.webView), frame.origin, password)
            fill(frame, username: "", password: password, mode: "gen")
        case .address, .card: break   // AutofillManager's
        }
    }

    /// The tab is the one on screen in its window, and the app is in front.
    func isOnScreen(_ webView: WKWebView) -> Bool {
        guard UIApplication.shared.applicationState == .active, let tab = (webView as? KiteWebView)?.tab,
              let store = tab.store else { return BrowserData.isUnitTestRun }
        return store.selected === tab
    }

    private func readForFill(_ login: Login, frame: FrameContext, done: @escaping @MainActor (String?) -> Void) {
        let view = frame.webView
        let document = committedOrigins.object(forKey: view)
        func stillEligible() -> Bool {
            frame.canFill && committedOrigins.object(forKey: view) === document && isOnScreen(view)
        }
        // No Face ID here (the Mac's rule since 15dd125e): filling a site the user is on, after
        // they picked the login (or with Fill on Load, a setting of their own), never asks. Face
        // ID guards what shows or moves a password: reveal, copy, export (PasswordsViewController)
        // and payment cards.
        guard stillEligible(), !readingFill else { done(nil); return }
        readingFill = true
        PasswordStore.shared.password(for: login) { password in
            self.readingFill = false
            guard let password, stillEligible() else { done(nil); return }
            PasswordStore.shared.markUsed(login)
            done(password)
        }
    }

    private func fill(_ frame: FrameContext, username: String, password: String, mode: String) {
        // The script re-checks location.origin against the origin verified here.
        frame.webView.callAsyncJavaScript("return window.__kitePw ? window.__kitePw.fill(o, u, p, m) : false",
                                          arguments: ["o": frame.origin.string, "u": username, "p": password, "m": mode],
                                          in: frame.frame, in: Self.world) { _ in }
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

        // A suggested strong password is saved right away (Safari does the same).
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
        // for a change-password form without a username field, the one whose password was
        // the "current" one (or the only one).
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
    /// script's "done") before offering to save.
    private func stash(_ request: PasswordSaveRequest, for webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        let present: (WKWebView) -> Void = { [weak self] webView in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.presentPending(for: webView) } }
        }
        let observations = [
            webView.observe(\.url, options: [.new]) { webView, _ in present(webView) },
            webView.observe(\.isLoading, options: [.new]) { webView, _ in if !webView.isLoading { present(webView) } },
        ]
        pending[key] = Pending(request: request, observations: observations)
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
        guard let tab = (webView as? KiteWebView)?.tab, let store = tab.store, store.selected === tab,
              let browser = BrowserViewController.forStore(store) else { return }
        PasswordUI.showSavePrompt(entry.request, in: browser)
    }

    /// A tab took over a page loaded hidden (Preloader): fill-on-load, held back while it was
    /// hidden, may run now.
    func webViewDidAdopt(_ webView: WKWebView) {
        automaticFillRequested.remove(webView)
        webView.callAsyncJavaScript("if (window.__kitePw && window.__kitePw.reinit) window.__kitePw.reinit()",
                                    arguments: [:], in: nil, in: Self.world) { _ in }
    }

    /// A web view committed a new page: suggested passwords for another site are
    /// dropped (they hold plaintext passwords), and fill-on-load may run again.
    func webViewDidCommit(_ webView: WKWebView) {
        automaticFillRequested.remove(webView)
        let page = SiteOrigin(url: webView.url)
        committedOrigins.setObject(OriginBox(page), forKey: webView)
        let key = ObjectIdentifier(webView)
        if let entry = generated[key], entry.webView.value !== webView || page != entry.origin { generated[key] = nil }
        PasswordUI.hideBar(for: webView)
    }

    // MARK: Banner buttons

    func accept(_ request: PasswordSaveRequest, username: String) {
        let login = Login(origin: request.origin, username: username)
        let replacing = request.mode == .update ? request.existing : nil
        PasswordStore.shared.save([(login, request.password)], replacing: replacing == login ? nil : replacing)
    }

    func neverSave(_ request: PasswordSaveRequest) {
        PasswordStore.shared.setNeverSave(request.origin.string, true)
    }

    func undoSaved(_ request: PasswordSaveRequest) {
        if request.existing == nil { PasswordStore.shared.delete(Login(origin: request.origin, username: request.username)) }
    }
}

/// Face ID / Touch ID / the passcode before a saved password is filled or shown.
/// A device without a passcode has nothing to ask for: access is allowed (as in Safari).
@MainActor
enum PasswordAuth {
    /// One successful authentication covers the next minute (several fields, a reveal
    /// then a copy), like the Mac app's grace period.
    private static var lastSuccess: Date?
    static let grace: TimeInterval = 60

    static func authenticate(_ reason: String, force: Bool = false, _ done: @escaping @MainActor (Bool) -> Void) {
        if PasswordStore.shared.isMemory && (BrowserData.isUITestRun || BrowserData.isUnitTestRun) { done(true); return }
        if !force, let lastSuccess, Date().timeIntervalSince(lastSuccess) < grace { done(true); return }
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            let ok = (error as? LAError)?.code == .passcodeNotSet
            if ok { lastSuccess = Date() }
            done(ok)
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if ok { lastSuccess = Date() }
                    done(ok)
                }
            }
        }
    }

    /// Forget the grace period (the app went to the background).
    static func lock() { lastSuccess = nil }
}
