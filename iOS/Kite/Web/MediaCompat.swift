import UIKit
import WebKit

/// Safari's identity on iOS, so sites serve the same pages and media as to Safari. The
/// WKWebView media stack is Safari's own (FairPlay, HEVC/HDR, PiP, AirPlay, Media
/// Session); what differs in an app is identity, which this makes Safari's:
///
/// - iPhone / iPad mobile pages: WebKit's "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like
///   Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko)" + `applicationName`
///   ("Version/27.0 Mobile/15E148 Safari/604.1"), byte for byte Mobile Safari's.
/// - Desktop websites (iPad default, "Request Desktop Website"): WebKit's Mac string +
///   `desktopApplicationName` ("Version/27.0 Safari/605.1.15"), set per navigation with
///   the SPI Safari uses (`WKWebpagePreferences._applicationNameForUserAgentWithModern
///   Compatibility`). Without it WebKit appends the mobile tail to the Mac string, which
///   no Safari sends.
/// - No `window.webkit` in web pages: Kite's message handlers live in its own content
///   world (`FeatureWorld`), never the page world. iOS Safari has no `window.safari`, so
///   no shim either.
///
/// UserAgentTests and SafariIdentityUITests compare with what Safari on the same
/// simulator sends.
@MainActor
enum MediaCompat {
    /// Safari's version ("27.0", "26.0.1"): its own bundle's on a simulator (it can lag the
    /// OS there: the iOS 27.1 simulator's Safari is 27.0), else the OS's, which
    /// Safari on iOS is versioned with. Read once (a small plist, on first use).
    nonisolated static let safariVersion: String = {
        if let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"], !root.isEmpty,
           let info = NSDictionary(contentsOfFile: root + "/Applications/MobileSafari.app/Info.plist"),
           let version = info["CFBundleShortVersionString"] as? String, isVersion(version) { return version }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return os.patchVersion > 0 ? "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)" : "\(os.majorVersion).\(os.minorVersion)"
    }()

    /// "27", "27.0", "26.0.1": digits and dots only.
    nonisolated static func isVersion(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 12 && text.allSatisfy { $0.isNumber || $0 == "." } && text.first!.isNumber
    }

    /// Appended by WebKit after "(KHTML, like Gecko)": Mobile Safari's tail, byte for byte.
    nonisolated static var applicationName: String { "Version/\(safariVersion) Mobile/15E148 Safari/604.1" }

    /// Safari for iPad's tail in desktop mode (its Mac user agent).
    nonisolated static var desktopApplicationName: String { "Version/\(safariVersion) Safari/605.1.15" }

    /// WebEngine.makeConfiguration: every tab's configuration.
    static func configure(_ configuration: WKWebViewConfiguration) {
        configuration.applicationNameForUserAgent = applicationName
    }

    /// Every main-frame navigation (WebHooks.pagePreferences): the tail WebKit uses when
    /// the page loads as a desktop website. Set per navigation because WebKit takes it
    /// from the navigation's website policies, not the configuration.
    @discardableResult
    static func setDesktopApplicationName(_ name: String, on preferences: WKWebpagePreferences) -> Bool {
        let selector = NSSelectorFromString("_setApplicationNameForUserAgentWithModernCompatibility:")
        guard preferences.responds(to: selector) else { return false }
        preferences.perform(selector, with: name)
        return true
    }

    /// Nothing in the page world (see above).
    static func install(on controller: WKUserContentController) {}

    // MARK: Fullscreen video

    /// Element fullscreen (`isElementFullscreenEnabled`: video players' own fullscreen
    /// buttons, `requestFullscreen()`): the chrome hides while a page is fullscreen and
    /// comes back after, so nothing of Kite's shows over or around the video.
    static func observeFullscreen(_ tab: Tab) {
        guard let webView = tab.webView else { return }
        let state = tab.features
        guard state.observedWebView !== webView else { return }
        state.observedWebView = webView
        state.fullscreenObservation = webView.observe(\.fullscreenState, options: [.new]) { [weak tab] web, _ in
            MainActor.assumeIsolated {
                guard let tab, let browser = tab.browser else { return }
                let fullscreen = web.fullscreenState == .enteringFullscreen || web.fullscreenState == .inFullscreen
                setChromeHidden(fullscreen, in: browser)
            }
        }
    }

    static func setChromeHidden(_ hidden: Bool, in browser: BrowserViewController) {
        guard let chromeView = browser.chrome?.view else { return }
        if hidden {
            chromeView.isHidden = true
        } else if chromeView.isHidden {
            chromeView.alpha = 0
            chromeView.isHidden = false
            UIView.animate(withDuration: 0.2) { chromeView.alpha = 1 }
        }
    }

    static func install() {
        WebHooks.shared.pagePreferences.append { _, _, preferences in
            setDesktopApplicationName(desktopApplicationName, on: preferences)
        }
        WebHooks.shared.didCommit.append { tab in observeFullscreen(tab) }
    }
}
