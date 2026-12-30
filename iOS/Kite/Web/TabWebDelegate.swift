import UIKit
import WebKit

/// Navigation and UI delegate of one tab's web view.
@MainActor
final class TabWebDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    unowned let tab: Tab
    /// HTTPS-First's upgraded load in flight (the Mac's HTTPSFirst.swift, shared).
    private let httpsFirst = HTTPSFirst.Tracker()

    init(tab: Tab) { self.tab = tab }

    /// The browser that shows this tab (for prompts, new tabs, menus).
    var browser: BrowserViewController? { tab.store.flatMap { BrowserViewController.forStore($0) } }

    // MARK: Policy

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        // A page loaded hidden: it may go nowhere the user would notice; a link tap takes one over.
        if Preloader.intercepts(action, in: tab) { decisionHandler(.cancel, preferences); return }
        let url = action.request.url
        if let url, let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "file", "data", "blob", "javascript"].contains(scheme) {
            // tel:, mailto:, maps, app links: hand to iOS for a link the user tapped.
            if action.navigationType == .linkActivated || action.targetFrame?.isMainFrame == true {
                if let handler = WebHooks.shared.externalApp { handler(tab, url, action) } else { UIApplication.shared.open(url) }
            }
            decisionHandler(.cancel, preferences)
            return
        }
        if action.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        if action.targetFrame?.isMainFrame == true, let request = WebHooks.shared.rewriteMainFrameRequest?(tab, action) {
            // Link Tracking Protection: load the cleaned address instead.
            decisionHandler(.cancel, preferences)
            DispatchQueue.main.async { webView.load(request) }
            return
        }
        // Two per-navigation switches, no script or rule list: an http page tried over HTTPS first
        // (main frame), and Safari's advanced tracking protection (every frame, by the top page's site).
        httpsFirst.prepare(preferences, for: action, in: webView, isPrivate: tab.isPrivate)
        AdvancedTrackingProtection.prepare(preferences, topURL: action.targetFrame?.isMainFrame == true ? url : webView.url,
                                           isPrivate: tab.isPrivate)
        if action.targetFrame?.isMainFrame == true, let url {
            WebEngine.shared.blocker.prepareMainFrame(url: url, in: webView.configuration.userContentController)
            WebHooks.shared.pagePreferences.forEach { $0(tab, url, preferences) }
            // A file (HTML or a web archive another app handed over, a download): its scripts
            // never run. A web archive's page (shown under the address it was saved from) gets
            // no policy decision of its own: it keeps these preferences (SecurityReviewTests).
            if url.isFileURL { preferences.allowsContentJavaScript = false }
            LoginSync.beforeNavigation(to: url, in: webView, isPrivate: tab.isPrivate) { decisionHandler(.allow, preferences) }
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame { httpsFirst.responded() }
        if Preloader.interceptsDownload(response, in: tab) { decisionHandler(.cancel); return }
        if !response.canShowMIMEType { decisionHandler(.download); return }
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download); return
        }
        if response.isForMainFrame, let url = response.response.url {
            WebEngine.shared.blocker.prepareMainFrame(url: url, in: webView.configuration.userContentController)
            tab.pendingMainFrameMIMEType = response.response.mimeType   // a PDF is protected from sleeping
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        WebHooks.shared.download?(download, tab)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        WebHooks.shared.download?(download, tab)
    }

    // MARK: Progress

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        WebEngine.shared.blocker.resetCount(for: webView)
        tab.blockedCount = 0
        tab.loadStarted()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        httpsFirst.committed(webView.url)
        if Preloader.holdsBack(tab, finished: false) { return }   // runs when a tab adopts the page
        tab.didCommit()
        WebHooks.shared.didCommit.forEach { $0(tab) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if Preloader.holdsBack(tab, finished: true) { return }
        tab.didFinish()
        WebHooks.shared.didFinish.forEach { $0(tab) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        httpsFirst.ended(in: webView)
        tab.didFinish()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        httpsFirst.ended(in: webView)
        if Preloader.failed(tab, error) { return }
        if WebEngine.shared.blocker.isBlockedLoad(error) {
            // A popup whose first load the blocker stopped: close it instead of an error page.
            if webView.backForwardList.currentItem == nil, let store = tab.store, store.visibleTabs.count > 1 {
                store.close(tab)
            }
            return
        }
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled,
              !(nsError.domain == "WebKitErrorDomain" && nsError.code == 102) else { return }
        WebHooks.shared.provisionalFailure?(tab, nsError)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if Preloader.cancels(tab, .failed) { return }
        HealthMonitor.shared.recordWebContentCrash(wasVisible: tab.browser?.store.selected === tab)
        // Jetsam or a crash: reload the page if it is on screen (later if the app is in the
        // background, never in a crash loop), else on next show.
        TabLifecycle.shared.webContentProcessDidTerminate(tab)
    }

    /// WebKit SPI: a content rule list acted (blocked counter).
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func _webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                  performedAction action: NSObject, forURL url: URL) {
        WebEngine.shared.blocker.ruleListAction(webView, identifier: identifier, action: action, url: url)
    }

    /// WebKit SPI (UI delegate): a video of the page entered or left picture in picture
    /// (TabLifecycle never sleeps such a tab).
    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    func _webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange inPictureInPicture: Bool) {
        if webView === tab.webView { tab.isInPictureInPicture = inPictureInPicture }
    }

    /// WebKit SPI: rendering milestones (first visually non-empty layout).
    @objc(_webView:renderingProgressDidChange:)
    func _webView(_ webView: WKWebView, renderingProgressDidChange events: UInt) {
        if events & WebKitPrivate.firstVisuallyNonEmptyLayout != 0 {
            WebHooks.shared.firstPaint.forEach { $0(tab) }
        }
    }

    // MARK: Auth

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            HTTPSFirst.noteTLS(host: challenge.protectionSpace.host, isPrivate: tab.isPrivate)
            httpsFirst.tlsAnswered(host: challenge.protectionSpace.host)   // the server speaks TLS: no bound
        }
        if let answer = Preloader.challenge(challenge, in: tab) { return answer }
        if let handler = WebHooks.shared.authChallenge { return await handler(tab, challenge) }
        return (.performDefaultHandling, nil)
    }

    // MARK: UI

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let store = tab.store else { return nil }
        // Ad popups (the lists' $popup rules), also from links, as on the Mac. Pop-ups without
        // a user gesture are WebKit's (Block Pop-ups: javaScriptCanOpenWindowsAutomatically).
        if let url = action.request.url, !WebEngine.shared.blocker.shouldAllowPopup(url: url, opener: webView.url, isPrivate: tab.isPrivate) {
            return nil
        }
        // Its own user content controller: the blocker swaps per-navigation scripts.
        WebEngine.shared.configureFresh(configuration, isPrivate: tab.isPrivate)
        if let url = action.request.url {
            WebEngine.shared.blocker.prepareMainFrame(url: url, in: configuration.userContentController)
        }
        let webView = KiteWebView(frame: .zero, configuration: configuration)
        let newTab = store.open(nil, isPrivate: tab.isPrivate, select: true, afterCurrent: true, opener: tab)
        newTab.adopt(webView)
        return webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        tab.store?.close(tab)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        guard let block = await dialogMayShow(webView) else { return }
        if await JavaScriptDialogs.alert(message, frame: frame, in: browser, offerBlock: block) { dialogs.blocked = true }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard let block = await dialogMayShow(webView) else { return false }
        let answer = await JavaScriptDialogs.confirm(message, frame: frame, in: browser, offerBlock: block)
        if answer == nil { dialogs.blocked = true }
        return answer ?? false
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        guard let block = await dialogMayShow(webView) else { return nil }
        guard let answer = await JavaScriptDialogs.prompt(prompt, defaultText: defaultText, frame: frame, in: browser, offerBlock: block) else {
            dialogs.blocked = true
            return nil
        }
        return answer
    }

    /// The JavaScript dialogs of the page shown (counted per page, a back/forward entry).
    private var dialogs: (page: WKBackForwardListItem?, count: Int, blocked: Bool) = (nil, 0, false)

    /// As in Safari: a background tab's dialog waits until its tab is shown (nil, answered "no",
    /// if the tab closes or sleeps first); a page that blocked dialogs gets none; from the third
    /// dialog of a page on, the dialog offers to block the rest. Returns whether to offer that.
    private func dialogMayShow(_ webView: WKWebView) async -> Bool? {
        guard await JavaScriptDialogs.waitUntilShown(tab), tab.webView === webView else { return nil }
        let page = webView.backForwardList.currentItem
        if dialogs.page !== page || page == nil { dialogs = (page, 0, false) }
        guard !dialogs.blocked else { return nil }
        dialogs.count += 1
        return dialogs.count > JavaScriptDialogs.dialogsBeforeOffer
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        if let handler = WebHooks.shared.mediaPermission { return await handler(tab, origin, type) }
        return .prompt
    }

    func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo)
        async -> UIContextMenuConfiguration? {
        WebHooks.shared.contextMenu?(tab, elementInfo)
    }

    func webView(_ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo,
                 willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating) {
        guard let url = elementInfo.linkURL else { return }
        animator.addCompletion { [weak self] in self?.tab.load(url) }
    }
}

/// Extension points features fill in at launch (downloads, permissions, context menus,
/// error pages, history…), so they don't edit the delegate.
@MainActor
final class WebHooks {
    static let shared = WebHooks()
    var didCommit: [(Tab) -> Void] = []
    var didFinish: [(Tab) -> Void] = []
    var firstPaint: [(Tab) -> Void] = []
    var download: ((WKDownload, Tab) -> Void)?
    var provisionalFailure: ((Tab, NSError) -> Void)?
    var authChallenge: ((Tab, URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?))?
    var mediaPermission: ((Tab, WKSecurityOrigin, WKMediaCaptureType) async -> WKPermissionDecision)?
    var contextMenu: ((Tab, WKContextMenuElementInfo) -> UIContextMenuConfiguration?)?
    /// A main-frame navigation to load as another request instead (nil: go ahead), e.g.
    /// Link Tracking Protection's cleaned address.
    var rewriteMainFrameRequest: ((Tab, WKNavigationAction) -> URLRequest?)?
    /// A URL the app is about to load in a tab (typed, pasted, opened from another app or a
    /// bookmark: `Tab.load`), rewritten (nil: as is).
    var rewriteUserURL: ((Tab, URL) -> URL?)?
    /// A link to another app (tel:, mailto:, itms-apps:…) the user tapped or the page
    /// navigated to (default: open it).
    var externalApp: ((Tab, URL, WKNavigationAction) -> Void)?
    /// Adjusts a main-frame load's page preferences (desktop / mobile website, user agent).
    var pagePreferences: [(Tab, URL, WKWebpagePreferences) -> Void] = []
}

/// alert / confirm / prompt as Safari shows them (an alert naming the site). With `offerBlock`
/// each also has "Don’t Allow More Dialogs" (a page looping `alert()` cannot lock the app).
@MainActor
enum JavaScriptDialogs {
    /// Dialogs a page shows before the next one offers to block the rest.
    static let dialogsBeforeOffer = 2
    static let blockTitle = "Don’t Allow More Dialogs"

    private static func title(_ frame: WKFrameInfo) -> String {
        let host = frame.securityOrigin.host
        return host.isEmpty ? "This page says" : "\(host) says"
    }

    /// True once `tab` is the selected tab of its window; false if it closes or loses its web
    /// view first. Waits on the store's events (no timer).
    static func waitUntilShown(_ tab: Tab) async -> Bool {
        guard let store = tab.store, tab.webView != nil else { return false }
        if store.selected === tab { return true }
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            var token: UUID?
            var finished = false
            token = store.observe { event in
                guard !finished else { return }
                var closed = tab.webView == nil || tab.store !== store
                if case .removed(let removed, _) = event, removed === tab { closed = true }
                if case .reset = event { closed = true }
                guard closed || store.selected === tab else { return }
                finished = true
                if let token { DispatchQueue.main.async { store.removeObserver(token) } }
                done.resume(returning: !closed)
            }
        }
    }

    /// True when the user chose to block further dialogs.
    static func alert(_ message: String, frame: WKFrameInfo, in browser: BrowserViewController?, offerBlock: Bool = false) async -> Bool {
        guard let browser else { return false }
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let alert = UIAlertController(title: title(frame), message: message, preferredStyle: .alert)
            if offerBlock { alert.addAction(UIAlertAction(title: blockTitle, style: .default) { _ in done.resume(returning: true) }) }
            alert.addAction(UIAlertAction(title: "Close", style: .default) { _ in done.resume(returning: false) })
            browser.presentOnTop(alert)
        }
    }

    /// The answer, nil when the user chose to block further dialogs.
    static func confirm(_ message: String, frame: WKFrameInfo, in browser: BrowserViewController?, offerBlock: Bool = false) async -> Bool? {
        guard let browser else { return false }
        return await withCheckedContinuation { done in
            let alert = UIAlertController(title: title(frame), message: message, preferredStyle: .alert)
            if offerBlock { alert.addAction(UIAlertAction(title: blockTitle, style: .default) { _ in done.resume(returning: nil) }) }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done.resume(returning: false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in done.resume(returning: true) })
            browser.presentOnTop(alert)
        }
    }

    /// The answer (nil: cancelled), `.none` when the user chose to block further dialogs.
    static func prompt(_ prompt: String, defaultText: String?, frame: WKFrameInfo, in browser: BrowserViewController?,
                       offerBlock: Bool = false) async -> String?? {
        guard let browser else { return .some(nil) }
        return await withCheckedContinuation { (done: CheckedContinuation<String??, Never>) in
            let alert = UIAlertController(title: title(frame), message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            if offerBlock { alert.addAction(UIAlertAction(title: blockTitle, style: .default) { _ in done.resume(returning: .none) }) }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done.resume(returning: .some(nil)) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in
                done.resume(returning: .some(alert?.textFields?.first?.text ?? ""))
            })
            browser.presentOnTop(alert)
        }
    }
}
