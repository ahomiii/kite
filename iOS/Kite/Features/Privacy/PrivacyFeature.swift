import WebKit

/// Ad blocking and privacy: the page menu's ad-blocker section, Settings ▸ Ad Blocker /
/// Privacy, the privacy report's data, Link Tracking Protection and the background
/// filter-list refresh. The blocker itself is `BlockerBridge` (WebEngine starts it).
@MainActor
enum PrivacyFeature {
    static func install() {
        Preferences.shared.defaults.register(defaults: [
            LinkTrackingProtection.preferenceKey: LinkTrackingProtection.Mode.allBrowsing.rawValue,
        ])
        ShieldsMenu.register()
        NavigationProtections.install()   // HTTPS-First, advanced tracking protection
        GlobalPrivacyControl.install()
        SiteData.install()
        ShieldsSettings.register()

        // Privacy report: blocked requests of normal tabs, batched off the main thread.
        let report = PrivacyReportStore.shared
        report.load()
        WebEngine.shared.blocker.onBlockedRequest.append { webView, blockedURL, pageURL in
            guard let tab = (webView as? KiteWebView)?.tab, !tab.isPrivate, let host = blockedURL.host else { return }
            report.record(blockedHost: host, pageHost: pageURL?.host)
        }
        DataSources.privacyReport = { report.report(lifetimeTotal: WebEngine.shared.blocker.totalBlocked) }
        AppLifecycle.shared.onDidEnterBackground { report.flushNow() }

        // Link Tracking Protection on top-level navigations the user starts.
        WebHooks.shared.rewriteMainFrameRequest = { tab, action in
            LinkTrackingProtection.rewrite(action, isPrivate: tab.isPrivate)
        }
        WebHooks.shared.rewriteUserURL = { tab, url in
            LinkTrackingProtection.cleanedUserURL(url, isPrivate: tab.isPrivate)
        }

        BlockerBackgroundUpdates.register()
    }
}
