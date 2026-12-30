import Foundation
import WebKit

/// Notices when the user signs in on this device, for `LoginSyncEngine.userSignedIn`: a submitted
/// password or an OAuth answer, then a page of the site that doesn't ask to sign in again. Never
/// sees what was typed. A sign-in it misses (a passkey, a link in an email) syncs by time.
@MainActor
public final class SignInWatcher {
    private final class Attempt {
        let site: String
        let time = Date()
        var failed = false
        init(_ site: String) { self.site = site }
    }

    public var engine: LoginSyncEngine?
    private let attempts = NSMapTable<WKWebView, Attempt>.weakToStrongObjects()

    public init() {}

    public func passwordSubmitted(in webView: WKWebView, site: String) {
        attempts.setObject(Attempt(site), forKey: webView)
        engine?.signInStarted(site)
    }

    /// A main-frame load is about to start: "Sign in with …" sends the browser back with a code.
    public func willLoad(_ url: URL, in webView: WKWebView, site: String) {
        let names = Set(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? [])
        if names.isSuperset(of: ["code", "state"]) { passwordSubmitted(in: webView, site: site) }
    }

    /// A visible sign-in form: an attempt just before failed, or the site refused another device's sign-in.
    public func formShown(in webView: WKWebView, site: String) {
        attempts.object(forKey: webView)?.failed = true
        engine?.siteAsksToSignIn(site)
    }

    /// A page of the web view committed, or its form went away (sign-ins without a page load).
    public func pageChanged(in webView: WKWebView) {
        guard let attempt = attempts.object(forKey: webView) else { return }
        attempt.failed = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak webView] in   // time for a form to show again
            MainActor.assumeIsolated {
                guard let self, let webView, self.attempts.object(forKey: webView) === attempt else { return }
                self.attempts.removeObject(forKey: webView)
                if !attempt.failed, Date().timeIntervalSince(attempt.time) < 120 { self.engine?.userSignedIn(attempt.site) }
                else { self.engine?.signInEnded(attempt.site) }
            }
        }
    }

    /// Reloads a page unless the user typed into a field, is watching/listening to media, or is in fullscreen.
    public static func reloadIfUntouched(_ webView: WKWebView, reload: @escaping @MainActor () -> Void) {
        webView.evaluateJavaScript("""
            Boolean(document.fullscreenElement ||
              [...document.querySelectorAll('video,audio')].some(m => !m.paused && !m.ended) ||
              (navigator.userActivation && navigator.userActivation.hasBeenActive &&
                [...document.querySelectorAll('input,textarea')].some(e => !['hidden', 'checkbox', 'radio', 'submit', 'button'].includes(e.type) && e.value && e.value !== e.defaultValue)))
            """, in: nil, in: .defaultClient) { result in
            if case .success(let touched) = result, touched as? Bool == true { return }
            reload()
        }
    }
}
