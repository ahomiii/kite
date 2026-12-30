import UIKit
import WebKit
import Network
import CryptoKit
import Security

/// What an error page on screen is about (TabFeatures.errorPage).
struct ErrorPageState {
    let url: URL
    let kind: ErrorPages.Kind
    /// One-time token the page's buttons carry (checked by the handler).
    let token: String
    /// Certificate errors: the certificate the server showed (SHA-256), host.
    var fingerprint: Data?
}

/// Native, Kite-styled error pages (offline, server not found, timeout, certificate…),
/// shown in the failing tab at the failing URL (`loadSimulatedRequest`: the address bar
/// keeps the address; Reload retries). The buttons talk to Kite through a message
/// handler in Kite's isolated world, injected only into error pages; a web page can't
/// reach it. Offline pages reload by themselves when the connection is back (Safari).
@MainActor
enum ErrorPages {
    enum Kind: Equatable {
        case offline, serverNotFound, cannotConnect, timedOut, certificate, secureConnection, tooManyRedirects, generic
    }

    static func install() {
        WebHooks.shared.provisionalFailure = { tab, error in show(error, in: tab) }
        WebHooks.shared.authChallenge = { tab, challenge in await handleChallenge(challenge, tab: tab) }
        WebHooks.shared.externalApp = { tab, url, action in ExternalApps.open(url, from: tab, action: action) }
        WebHooks.shared.didCommit.append { tab in
            // A real page replaced the error page.
            if let state = tab.features.errorPage, tab.webView?.url != state.url { tab.features.errorPage = nil }
        }
        WebHooks.shared.didFinish.append { tab in
            if tab.features.errorPage != nil, let webView = tab.webView,
               webView.url == tab.features.errorPage?.url { wireButtons(in: webView) }
        }
    }

    static func kind(of error: NSError) -> Kind {
        if CertificateExceptions.isCertificateError(error) { return .certificate }
        guard error.domain == NSURLErrorDomain else { return .generic }
        switch error.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive: return .offline
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return .serverNotFound
        case NSURLErrorCannotConnectToHost: return .cannotConnect
        case NSURLErrorTimedOut: return .timedOut
        case NSURLErrorSecureConnectionFailed, NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
            return .secureConnection
        case NSURLErrorHTTPTooManyRedirects, NSURLErrorRedirectToNonExistentLocation: return .tooManyRedirects
        default: return .generic
        }
    }

    struct Text {
        var title: String
        var message: String
        var symbol: String
    }

    static func text(for kind: Kind, host: String, error: NSError) -> Text {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        switch kind {
        case .offline:
            let message = error.code == NSURLErrorDataNotAllowed
                ? "Cellular data is turned off for Kite. Turn it on in Settings, or connect to Wi‑Fi."
                : "Your \(device) isn’t connected to the internet. Kite will load the page when you’re back online."
            return Text(title: "You’re Offline", message: message, symbol: "wifi.slash")
        case .serverNotFound:
            return Text(title: "Server Not Found", message: "Kite can’t find the server “\(host)”. Check the address for typos.", symbol: "questionmark.circle")
        case .cannotConnect:
            return Text(title: "Can’t Connect", message: "“\(host)” isn’t answering. The server may be down or busy.", symbol: "bolt.horizontal.circle")
        case .timedOut:
            return Text(title: "The Page Took Too Long", message: "“\(host)” didn’t respond in time. Try again in a moment.", symbol: "clock.badge.exclamationmark")
        case .certificate:
            return Text(title: "This Connection Is Not Private",
                        message: "“\(host)” may be impersonating the website to steal your personal or financial information. Go back to the previous page.",
                        symbol: "exclamationmark.shield")
        case .secureConnection:
            return Text(title: "Can’t Connect Securely", message: "Kite can’t establish a secure connection to “\(host)”.", symbol: "lock.slash")
        case .tooManyRedirects:
            return Text(title: "Too Many Redirects", message: "“\(host)” keeps redirecting to itself. Clearing the site’s cookies may help.", symbol: "arrow.triangle.2.circlepath")
        case .generic:
            return Text(title: "Can’t Open the Page", message: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    // MARK: Showing

    /// `testFingerprint`: UI tests show a certificate page without a real server.
    static func show(_ error: NSError, in tab: Tab, testFingerprint: Data? = nil) {
        guard let webView = tab.webView else { return }
        guard let url = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
                ?? (error.userInfo["NSErrorFailingURLStringKey"] as? String).flatMap(URL.init(string:)) ?? tab.url else { return }
        let kind = kind(of: error)
        tab.features.lastErrorForTesting = error
        var state = ErrorPageState(url: url, kind: kind, token: UUID().uuidString)
        if kind == .certificate {
            state.fingerprint = CertificateExceptions.leafFingerprint(of: error) ?? testFingerprint
        }
        tab.features.errorPage = state
        let host = url.host ?? url.absoluteString
        let html = page(text(for: kind, host: host, error: error), kind: kind, host: host, url: url,
                        canGoBack: webView.canGoBack, canProceed: state.fingerprint != nil, token: state.token)
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        if kind == .offline { Reachability.shared.reloadWhenOnline(tab) }
    }

    static func page(_ text: Text, kind: Kind, host: String, url: URL, canGoBack: Bool, canProceed: Bool, token: String) -> String {
        let warning = kind == .certificate
        var buttons: String
        if warning {
            buttons = """
            <button class="primary" data-action="back">\(canGoBack ? "Go Back" : "Close Page")</button>
            """
            if canProceed {
                buttons += """
                <button class="link" data-action="details" aria-expanded="false">Show Details</button>
                <div class="details" hidden>
                  <p>The certificate “\(htmlEscape(host))” presented isn’t valid: it may be expired, self-signed or issued for another website. Someone on your network could read or change what you send.</p>
                  <p>If you understand the risks, you can visit this website anyway. Don’t enter passwords or payment details.</p>
                  <button class="link danger" data-action="proceed">Visit This Website</button>
                </div>
                """
            }
        } else {
            buttons = "<button class=\"primary\" data-action=\"reload\">Try Again</button>"
        }
        return """
        <!doctype html><html data-kite-error="\(token)"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark"><title>\(htmlEscape(text.title))</title>
        <style>\(css)</style></head>
        <body class="\(warning ? "warning" : "")"><main>
        <div class="tile" aria-hidden="true">\(markSVG)<span class="badge">\(warning ? "!" : "")</span></div>
        <h1>\(htmlEscape(text.title))</h1>
        <p class="message">\(htmlEscape(text.message))</p>
        <p class="address" x-apple-data-detectors="false">\(htmlEscape(url.absoluteString))</p>
        <div class="actions">\(buttons)</div>
        </main></body></html>
        """
    }

    /// The Kite mark (docs/logo/kite-mark.svg), drawn in the page's text color.
    private static let markSVG = """
    <svg viewBox="136.5 165.8 771 771" width="44" height="44"><defs><mask id="s" maskUnits="userSpaceOnUse" x="136.5" y="165.8" width="771" height="771"><path fill="#fff" d="M136.5 165.8h771v771h-771Z"/><g stroke="#000" stroke-width="20"><path d="M475.1 189.8L598.9 686.6"/><path d="M314.4 429.8L729.6 326.2"/></g></mask></defs><path class="m" mask="url(#s)" d="M475.1 189.8L729.6 326.2L615.9 754.5L314.4 429.8Z"/><path class="m" d="M601.6 725.1C601 727.8 599.3 736.2 598.1 741.4C596.8 746.7 595.6 751.8 594.3 756.7C593 761.5 591.7 766.3 590.4 770.8C589.1 775.3 587.7 779.6 586.4 783.8C585.1 787.9 583.8 791.9 582.5 795.7C581.2 799.5 579.9 803.1 578.7 806.6C577.4 810.1 576.1 813.4 574.9 816.6C573.7 819.9 572.7 823 571.5 826C570.3 828.9 569 831.8 567.6 834.5C566.2 837.2 564.7 839.8 563.1 842.3C561.5 844.8 559.8 847.2 558 849.5C556.1 851.8 554.2 854 552 856.1C549.9 858.2 547.6 860.3 545.2 862.2C542.7 864.2 540.1 866.1 537.3 867.9C534.4 869.7 531.4 871.4 528.2 873.1C525 874.7 521.6 876.3 517.9 877.8C514.2 879.3 510.4 880.7 506.2 882C502.1 883.3 497.8 884.5 493.2 885.6C488.7 886.7 483.9 887.7 478.8 888.6C473.7 889.6 468.5 890.4 462.9 891.1C457.4 891.8 451.6 892.5 445.6 893C439.5 893.5 433.3 893.9 426.7 894.2C420.2 894.6 413.4 894.8 406.3 894.9C399.3 895 388 895 384.4 895C378.3 894.8 373.2 899.6 373 905.6C372.8 911.7 377.6 916.8 383.6 917C387.4 917.2 398.9 917.8 406.2 918C413.4 918.2 420.4 918.4 427.3 918.4C434.1 918.4 440.6 918.3 447 918.2C453.4 918 459.5 917.7 465.5 917.3C471.4 916.9 477.2 916.4 482.8 915.7C488.3 915.1 493.7 914.3 498.9 913.4C504.1 912.6 509.1 911.6 514 910.4C518.9 909.3 523.5 908 528.1 906.6C532.6 905.2 537 903.6 541.2 901.9C545.4 900.2 549.5 898.4 553.4 896.3C557.4 894.3 561.1 892.1 564.7 889.8C568.4 887.4 571.8 884.9 575.1 882.2C578.4 879.5 581.6 876.7 584.6 873.7C587.5 870.7 590.3 867.5 593 864.2C595.6 860.9 598.1 857.4 600.5 853.8C602.8 850.2 605 846.4 606.9 842.5C608.9 838.7 610.9 834.7 612.4 830.5C614 826.3 615.2 822 616.2 817.5C617.3 813.1 618.1 808.5 618.7 803.8C619.3 799.1 619.7 794.3 619.9 789.4C620.1 784.5 620.1 779.5 620 774.4C619.9 769.3 619.6 764.1 619.2 758.8C618.8 753.5 618.3 748.1 617.7 742.6C617.1 737 615.9 728.4 615.6 725.6Z"/></svg>
    """

    private static let css = """
    :root { --bg:#fafafb; --fg:#1c1c1d; --fg2:#6b6b70; --accent:#434fcf; --on-accent:#fff; --tile1:#fff; --tile2:#e8ecf4; --stroke:rgba(0,0,0,.06); --warn:#c2410c; }
    @media (prefers-color-scheme: dark) { :root { --bg:#15161c; --fg:#e6e6ea; --fg2:#a0a0a8; --accent:#7c82ff; --on-accent:#fff; --tile1:#30333f; --tile2:#15161c; --stroke:rgba(255,255,255,.08); --warn:#fb923c; } }
    html { background: var(--bg); color: var(--fg); -webkit-text-size-adjust: 100%; }
    body { margin: 0; font: -apple-system-body; font-family: -apple-system, system-ui, sans-serif; min-height: 100vh; display: flex; align-items: center; justify-content: center; }
    main { max-width: 440px; padding: 40px max(28px, env(safe-area-inset-right)) 56px max(28px, env(safe-area-inset-left)); text-align: center; }
    .tile { position: relative; width: 84px; height: 84px; margin: 0 auto 22px; border-radius: 22px; display: grid; place-items: center;
      background: linear-gradient(180deg, var(--tile1), var(--tile2)); box-shadow: inset 0 0 0 1px var(--stroke), 0 8px 24px rgba(0,0,0,.08); }
    .tile .m { fill: var(--fg); opacity: .85; }
    .badge:empty { display: none; }
    .badge { position: absolute; right: -6px; bottom: -6px; width: 28px; height: 28px; border-radius: 50%; background: var(--warn); color: #fff;
      font: 800 17px/28px ui-rounded, -apple-system, system-ui; box-shadow: 0 0 0 3px var(--bg); }
    h1 { font: 700 1.55em/1.2 ui-rounded, -apple-system, system-ui; margin: 0 0 12px; letter-spacing: -.01em; }
    .message { color: var(--fg2); line-height: 1.45; margin: 0 0 10px; }
    .address { color: var(--fg2); opacity: .75; font-size: .82em; word-break: break-all; margin: 0 0 28px; }
    .actions { display: flex; flex-direction: column; align-items: center; gap: 12px; }
    button { font: 600 1em/1 -apple-system, system-ui; border: 0; cursor: pointer; -webkit-tap-highlight-color: transparent; }
    .primary { background: var(--accent); color: var(--on-accent); border-radius: 999px; padding: 14px 34px; min-width: 200px; }
    .primary:active { opacity: .8; }
    .link { background: none; color: var(--accent); padding: 8px; }
    .danger { color: var(--warn); }
    .warning h1 { color: var(--warn); }
    .details { text-align: left; font-size: .92em; color: var(--fg2); border-top: 1px solid var(--stroke); padding-top: 8px; }
    .details[hidden] { display: none; }
    .details .link { display: block; margin: 4px auto 0; }
    """

    // MARK: Buttons

    private static let handler = ErrorPageHandler()

    /// Wires the error page's buttons (Kite's world; the page itself has no script).
    static func wireButtons(in webView: WKWebView) {
        FeatureWorld.addHandler(handler, name: "kiteErrorPage", to: webView)
        FeatureWorld.run("""
        (function(){
          var root = document.documentElement; var token = root.dataset.kiteError;
          if (!token || window.__kiteErrorWired) return; window.__kiteErrorWired = 1;
          document.addEventListener('click', function (e) {
            var b = e.target.closest('button[data-action]'); if (!b) return;
            if (b.dataset.action === 'details') {
              var d = document.querySelector('.details'); d.hidden = !d.hidden;
              b.setAttribute('aria-expanded', String(!d.hidden)); b.textContent = d.hidden ? 'Show Details' : 'Hide Details'; return;
            }
            webkit.messageHandlers.kiteErrorPage.postMessage({ action: b.dataset.action, token: token });
          });
        })()
        """, in: webView)
    }

    fileprivate static func handle(_ action: String, token: String, webView: WKWebView?, isMainFrame: Bool) {
        guard isMainFrame, let webView, let tab = webView.kiteTab, let state = tab.features.errorPage,
              state.token == token, webView.url == state.url else { return }
        switch action {
        case "reload":
            tab.features.errorPage = nil
            webView.load(URLRequest(url: state.url))
        case "back":
            tab.features.errorPage = nil
            if webView.canGoBack { webView.goBack() } else { tab.store?.close(tab) }
        case "proceed":
            guard state.kind == .certificate, let fingerprint = state.fingerprint, let host = state.url.host,
                  let browser = tab.browser else { return }
            confirmProceed(host: host, in: browser) { visit in
                guard visit, tab.features.errorPage?.token == token else { return }
                tab.features.errorPage = nil
                CertificateExceptions.allow(host: host, fingerprint: fingerprint, isPrivate: tab.isPrivate)
                webView.load(URLRequest(url: state.url))
            }
        default: break
        }
    }

    /// The last warning before visiting a site with an invalid certificate ("Go Back"
    /// is the default).
    static func confirmProceed(host: String, in browser: BrowserViewController, completion: @escaping @MainActor (Bool) -> Void) {
        let alert = UIAlertController(title: "Visit “\(host)” Anyway?",
                                      message: "Its certificate isn’t valid, so Kite can’t confirm this is the real \(host). Someone could read or change what you send. Kite allows this certificate until you quit.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Visit Website", style: .destructive) { _ in completion(true) })
        let back = UIAlertAction(title: "Go Back", style: .cancel) { _ in completion(false) }
        alert.addAction(back)
        alert.preferredAction = back
        browser.presentOnTop(alert)
    }

    // MARK: Authentication

    static func handleChallenge(_ challenge: URLAuthenticationChallenge, tab: Tab) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            // A certificate the system rejects, but the user chose to visit this site anyway.
            if let trust = space.serverTrust, CertificateExceptions.isBypassed(host: space.host, isPrivate: tab.isPrivate),
               CertificateExceptions.accepts(trust, host: space.host, isPrivate: tab.isPrivate) {
                return (.useCredential, URLCredential(trust: trust))
            }
            return (.performDefaultHandling, nil)
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM:
            guard let browser = tab.browser else { return (.cancelAuthenticationChallenge, nil) }
            guard let (user, password) = await askCredentials(space, failures: challenge.previousFailureCount,
                                                             proposed: challenge.proposedCredential, in: browser) else {
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(user: user, password: password, persistence: tab.isPrivate ? .none : .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }

    /// Safari's "Log In" alert: the site (and its realm), user name, password.
    static func askCredentials(_ space: URLProtectionSpace, failures: Int, proposed: URLCredential?,
                               in browser: BrowserViewController) async -> (String, String)? {
        await withCheckedContinuation { continuation in
            let secure = space.receivesCredentialSecurely
            var message = "“\(space.host)” requires a user name and password."
            if let realm = space.realm, !realm.isEmpty { message += "\n\(realm)" }
            if !secure { message += "\nYour password will be sent unencrypted." }
            if failures > 0 { message = "The user name or password was incorrect.\n" + message }
            let alert = UIAlertController(title: "Log In", message: message, preferredStyle: .alert)
            alert.addTextField { field in
                field.placeholder = "User Name"
                field.textContentType = .username
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
                field.text = proposed?.user
                field.accessibilityIdentifier = "auth.user"
            }
            alert.addTextField { field in
                field.placeholder = "Password"
                field.textContentType = .password
                field.isSecureTextEntry = true
                field.accessibilityIdentifier = "auth.password"
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in continuation.resume(returning: nil) })
            let login = UIAlertAction(title: "Log In", style: .default) { [weak alert] _ in
                continuation.resume(returning: (alert?.textFields?[0].text ?? "", alert?.textFields?[1].text ?? ""))
            }
            alert.addAction(login)
            alert.preferredAction = login
            browser.presentOnTop(alert)
        }
    }
}

private final class ErrorPageHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String,
              let token = body["token"] as? String else { return }
        let webView = message.webView, isMainFrame = message.frameInfo.isMainFrame
        MainActor.assumeIsolated { ErrorPages.handle(action, token: token, webView: webView, isMainFrame: isMainFrame) }
    }
}

// MARK: - Back online

/// Watches the network only while an offline error page is on screen, and reloads those
/// pages when the connection is back.
@MainActor
final class Reachability {
    static let shared = Reachability()
    private var monitor: NWPathMonitor?
    private let waiting = NSHashTable<Tab>.weakObjects()
    /// The network was seen down since watching started (only a change to "up" reloads:
    /// a path that already looks up, e.g. a captive network, must not reload in a loop).
    private var sawOffline = false

    func reloadWhenOnline(_ tab: Tab) {
        waiting.add(tab)
        guard monitor == nil else { return }
        sawOffline = false
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let reachability = Reachability.shared
                    if !up { reachability.sawOffline = true } else if reachability.sawOffline { reachability.online() }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "kite.reachability", qos: .utility))
        self.monitor = monitor
    }

    private func online() {
        for tab in waiting.allObjects {
            guard let state = tab.features.errorPage, state.kind == .offline, let webView = tab.webView,
                  webView.url == state.url else { continue }
            tab.features.errorPage = nil
            webView.load(URLRequest(url: state.url))
        }
        waiting.removeAllObjects()
        monitor?.cancel()
        monitor = nil
    }
}

// MARK: - Certificate exceptions

/// "Visit This Website" for a site whose certificate isn't valid: the user allows one
/// host with the exact certificate it showed (its SHA-256) until Kite quits; nothing is
/// saved. Private tabs keep their own list (forgotten when private browsing ends).
@MainActor
enum CertificateExceptions {
    private static var allowed: [String: Set<Data>] = [:]

    private static func key(_ host: String, isPrivate: Bool) -> String {
        (isPrivate ? "p|" : "n|") + host.lowercased()
    }

    /// The server's leaf certificate of a failed TLS load (WebKit puts the trust or the
    /// chain into the error).
    static func leafFingerprint(of error: NSError) -> Data? {
        if let value = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
           CFGetTypeID(value as CFTypeRef) == SecTrustGetTypeID() {
            return leafFingerprint(value as! SecTrust)
        }
        if let chain = error.userInfo["NSErrorPeerCertificateChainKey"] as? [Any], let first = chain.first,
           CFGetTypeID(first as CFTypeRef) == SecCertificateGetTypeID() {
            return fingerprint(first as! SecCertificate)
        }
        return nil
    }

    static func leafFingerprint(_ trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        return fingerprint(leaf)
    }

    static func fingerprint(_ certificate: SecCertificate) -> Data {
        Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }

    static func allow(host: String, fingerprint: Data, isPrivate: Bool) {
        allowed[key(host, isPrivate: isPrivate), default: []].insert(fingerprint)
    }

    static func isBypassed(host: String?, isPrivate: Bool) -> Bool {
        guard let host else { return false }
        return allowed[key(host, isPrivate: isPrivate)]?.isEmpty == false
    }

    /// A server trust the system rejects is accepted only when the user allowed exactly
    /// this certificate for this host.
    static func accepts(_ trust: SecTrust, host: String, isPrivate: Bool) -> Bool {
        guard let set = allowed[key(host, isPrivate: isPrivate)], !set.isEmpty,
              let print = leafFingerprint(trust) else { return false }
        return set.contains(print)
    }

    /// Certificate errors the user may click through (not TLS protocol failures).
    static func isCertificateError(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid: return true
        case NSURLErrorSecureConnectionFailed: return leafFingerprint(of: error) != nil
        default: return false
        }
    }

    static func forgetPrivate() { allowed = allowed.filter { !$0.key.hasPrefix("p|") } }
    static func reset() { allowed = [:] }
}

// MARK: - Other apps

/// Links to other apps: Safari asks "Open in “App Store”?" before leaving; phone, FaceTime
/// and Messages links get the system's own confirmation, mail opens directly. An allowed
/// site + scheme pair isn't asked again until Kite quits.
@MainActor
enum ExternalApps {
    private static var allowed: Set<String> = []
    private static var showing = false
    /// Tests: called instead of asking / opening.
    static var testHook: ((URL, String?) -> Void)?

    /// Schemes iOS confirms itself (or that need no confirmation).
    static let direct: Set<String> = ["tel", "telprompt", "facetime", "facetime-audio", "sms", "mailto"]

    /// The app a scheme opens, for the prompt (nil: "another app").
    static func appName(for scheme: String) -> String? {
        switch scheme.lowercased() {
        case "itms-apps", "itms-appss", "apps", "macappstore": "App Store"
        case "maps", "comgooglemaps": scheme == "maps" ? "Maps" : "Google Maps"
        case "music", "itms", "itmss", "audio-player-event": "Music"
        case "itms-books", "ibooks", "itms-bookss": "Books"
        case "podcast", "podcasts", "pcast", "itpc": "Podcasts"
        case "shortcuts": "Shortcuts"
        case "x-apple-reminderkit": "Reminders"
        case "calshow", "webcal": "Calendar"
        case "facetime", "facetime-audio": "FaceTime"
        case "whatsapp": "WhatsApp"
        case "tg": "Telegram"
        case "spotify": "Spotify"
        case "zoomus", "zoommtg": "Zoom"
        case "msteams": "Microsoft Teams"
        case "slack": "Slack"
        default: nil
        }
    }

    static func open(_ url: URL, from tab: Tab, action: WKNavigationAction) {
        guard let scheme = url.scheme?.lowercased() else { return }
        let site = SiteKey.host(tab.url) ?? tab.url?.host
        if let testHook { testHook(url, site); return }
        if direct.contains(scheme) { launch(url, from: tab); return }
        let key = (site ?? "") + "|" + scheme
        if allowed.contains(key) { launch(url, from: tab); return }
        // A page can't open another app on its own while hidden, or pile up prompts.
        guard let browser = tab.browser, browser.store.selected === tab, !showing else { return }
        let title = appName(for: scheme).map { "Open in “\($0)”?" } ?? "Open in Another App?"
        let message = site.map { "“\($0)” wants to open another app." } ?? "This page wants to open another app."
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in showing = false })
        let openAction = UIAlertAction(title: "Open", style: .default) { _ in
            showing = false
            allowed.insert(key)
            launch(url, from: tab)
        }
        alert.addAction(openAction)
        alert.preferredAction = openAction
        showing = true
        browser.presentOnTop(alert)
    }

    private static func launch(_ url: URL, from tab: Tab) {
        UIApplication.shared.open(url) { [weak tab] success in
            MainActor.assumeIsolated {
                guard !success, let browser = tab?.browser else { return }
                let alert = UIAlertController(title: "Can’t Open This Link",
                                              message: "No app on this device can open “\(url.scheme ?? ""):” links.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                browser.presentOnTop(alert)
            }
        }
    }
}
