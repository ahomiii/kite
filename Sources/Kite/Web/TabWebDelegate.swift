import AppKit
import WebKit

/// Navigation and UI delegate of one tab.
@MainActor
final class TabWebDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private unowned let tab: Tab

    init(tab: Tab) { self.tab = tab }

    private var model: BrowserModel? { tab.owner }
    /// When the main frame's current navigation started (SlotAllocator: measured load times).
    private var provisionalStart: Date?
    private var restoringHistory = false
    /// HTTPS-First: this tab's upgraded http load in flight.
    private let httpsFirst = HTTPSFirst.Tracker()

    // MARK: Policy

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        Bench.mark("firstPolicy")
        let url = action.request.url
        if action.targetFrame?.isMainFrame == true { BenchResearch.event("policyAction", webView, url?.absoluteString ?? "") }
        // "Visit this website anyway" on a certificate error page.
        if url?.scheme?.lowercased() == ErrorPage.proceedScheme {
            decisionHandler(.cancel, preferences)
            if action.targetFrame?.isMainFrame == true, action.navigationType == .linkActivated {
                proceedPastCertificateError(token: url?.absoluteString.dropFirst(ErrorPage.proceedScheme.count + 1), in: webView)
            }
            return
        }
        // "Visit anyway" on the blocked-page screen.
        if url?.scheme?.lowercased() == ErrorPage.unblockScheme {
            decisionHandler(.cancel, preferences)
            if action.targetFrame?.isMainFrame == true, action.navigationType == .linkActivated {
                visitBlockedPage(token: url?.absoluteString.dropFirst(ErrorPage.unblockScheme.count + 1), in: webView)
            }
            return
        }
        // A page loading ahead of time (Predict/Preloader) only goes where rule 4 lets a hidden
        // load start: a redirect or a script taking it to a URL that changes something, to plain
        // http on a host never visited, or back in the list it carries drops it.
        if action.targetFrame?.isMainFrame == true, Preloader.isHidden(tab),
           action.navigationType == .backForward || Preloader.sendsSomething(action)
            || !(url.map { Preloader.isSafeNavigation($0, ofHidden: tab) } ?? false),
           Preloader.cancels(tab, .unsafe) {
            decisionHandler(.cancel, preferences)
            return
        }
        // Engine modes: a page the other engine shows (a link from a kite:// page to a website in Chromium
        // mode; in Automatic, a streaming site and back) moves the tab to that engine (Tab.switchEngine).
        if action.targetFrame?.isMainFrame == true, let url, webView === tab.webView, !Preloader.isHidden(tab),
           tab.needsEngineSwitch(for: url) {
            decisionHandler(.cancel, preferences)
            tab.switchEngine(to: url)
            return
        }
        // Kite's pages (and local files) only load when the app asks for them (address
        // bar, menus, bookmarks, restore), from another such page, or by going back
        // and forward in the tab: never because a web page navigated or framed them.
        if let url, let scheme = url.scheme?.lowercased(), scheme == InternalPages.scheme || scheme == "file" {
            let source = Self.sourceFrame(of: action)?.securityOrigin.protocol.lowercased() ?? ""
            let mainFrame = action.targetFrame?.isMainFrame == true
            let appInitiated = mainFrame && tab.takeAllowedInternalLoad(url)   // always consumed
            let fromHistory = mainFrame && Self.isHistoryLoad(action, of: url, in: webView)
            if !(appInitiated || fromHistory || source == scheme) { decisionHandler(.cancel, preferences); return }
            // A Settings link in one of Kite's pages: the window's settings tab, reused (and a
            // sub-page link, kite://settings/privacy, as the section it names).
            if mainFrame, action.navigationType == .linkActivated, Settings.isSettings(url), let model,
               tab.isPrivate || (Settings.tab(in: model).map { $0 !== tab } ?? false) || url.path.count > 1 {
                decisionHandler(.cancel, preferences)
                let controller = (NSApp.delegate as? AppDelegate)?.windows.first { $0.model === model }
                if Settings.isSettings(webView.url) && !tab.isPrivate { tab.load(Settings.url(section: Settings.section(of: url))) }
                else { Settings.open(url, newTab: false, from: controller) }
                return
            }
        } else if let url, url.scheme?.lowercased() == "data", action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload {
            // A data: URL as the whole page only when the user asked for it (typed, a
            // bookmark, restore, back/forward) or from another data: page; never because
            // a web page navigated there (Chrome and Firefox block that too: a data: page
            // can imitate any site under an address that starts with unreadable noise).
            // Frames and downloads (<a download href="data:…">) are unaffected.
            let source = Self.sourceFrame(of: action)?.securityOrigin.protocol.lowercased() ?? ""
            let appInitiated = tab.takeAllowedInternalLoad(url)   // always consumed
            if !(appInitiated || source == "data" || Self.isHistoryLoad(action, of: url, in: webView)) {
                decisionHandler(.cancel, preferences); return
            }
        } else if action.targetFrame?.isMainFrame == true {
            tab.clearAllowedInternalLoad()   // the app's kite:// load was superseded
        }
        // javascript: as a main-frame load of a tab showing one of Kite's pages (a link in
        // the page, a URL dropped on it) would run in that privileged origin.
        if url.map({ !Tab.isLoadable($0) }) ?? false, action.targetFrame?.isMainFrame == true,
           Self.sourceFrame(of: action)?.securityOrigin.protocol.lowercased() == InternalPages.scheme
            || tab.committedURL?.scheme?.lowercased() == InternalPages.scheme {
            decisionHandler(.cancel, preferences); return
        }
        if action.shouldPerformDownload { decisionHandler(.download, preferences); return }
        // ⌥-click on a link opens it in split view beside this page (Zen; the new pane takes over a
        // page the Preloader loaded for the hovered link), or else downloads it (Safari, Chrome).
        if action.navigationType == .linkActivated, action.modifierFlags.intersection([.option, .command, .control]) == .option,
           let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            if Self.isUserInitiated(action), model?.openLinkInSplit?(tab, url) == true {
                decisionHandler(.cancel, preferences); return
            }
            decisionHandler(.download, preferences); return
        }

        // ⌘⌥-click: a little window (Zen's); ⇧-click: a Peek (Zen's Glance). Both take over the page
        // the press loaded ahead of time. Web links the user clicked, never for an agent; ⇧⌘ stays a tab.
        if action.navigationType == .linkActivated, let url, let model, !Self.isMiddleClick(action), Self.isUserInitiated(action),
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           tab.agentClient == nil, !model.isAgentTab(tab), !AgentHeadless.isAgentModel(model) {
            let flags = action.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == [.command, .option] {
                decisionHandler(.cancel, preferences)
                LittleWindowController.open(url, from: tab, in: model)
                return
            }
            if flags == .shift, model.allTabs.contains(tab), let show = model.showPeek {
                decisionHandler(.cancel, preferences)
                let peek = Tab(url: url, isPrivate: tab.isPrivate)
                peek.owner = model
                show(peek, tab)
                return
            }
        }

        // ⌘-click / middle-click: open in a new tab (background unless ⇧).
        // Guard against web iframes opening top-level data:/file:/kite:/javascript: tabs.
        if action.navigationType == .linkActivated, let url,
           action.modifierFlags.contains(.command) || Self.isMiddleClick(action) {
            let scheme = url.scheme?.lowercased() ?? ""
            let source = Self.sourceFrame(of: action)?.securityOrigin.protocol.lowercased() ?? ""
            let allowed = scheme == "http" || scheme == "https"
                || (scheme == InternalPages.scheme && source == InternalPages.scheme)
                || (scheme == "file" && source == "file")
                || (scheme == "data" && source == "data")
            guard allowed else { decisionHandler(.cancel, preferences); return }
            let foreground = action.modifierFlags.contains(.shift)
            let opened = model?.newTab(url: url, select: foreground, after: tab)
            decisionHandler(.cancel, preferences)
            // Like Safari and Chrome, a background tab loads at once, at this page's size,
            // so it is ready when the user switches to it (else it started only then).
            if !foreground, !Bench.off("BackgroundLoad") { opened?.loadInBackground(size: webView.bounds.size) }
            return
        }

        // Arc's Peek: the chrome may show this link in a floating card instead (web links only).
        if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame == true, let url,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let model, let show = model.showPeek, model.peekPolicy?(tab, url) == true {
            let peek = Tab(url: url, isPrivate: tab.isPrivate)
            peek.owner = model
            show(peek, tab)
            decisionHandler(.cancel, preferences)
            return
        }

        // Hand non-web schemes (mailto:, facetime:, app links) to macOS, but only for
        // a link the user clicked, and after asking (Safari's "Open in …?").
        if let url, let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "file", "data", "blob", "javascript", InternalPages.scheme].contains(scheme) {
            if action.targetFrame?.isMainFrame ?? true, Preloader.cancels(tab, .externalApp) { decisionHandler(.cancel, preferences); return }
            // A click the user really made: a script's `link.click()` is a link
            // activation too, and must neither raise the prompt nor reuse an "Allow".
            if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame ?? true, Self.isUserInitiated(action) {
                let site = Self.sourceFrame(of: action)?.securityOrigin.host ?? webView.url?.host ?? ""
                ExternalAppPrompt.open(url, site: site, in: webView.window, isPrivate: tab.isPrivate)
            }
            decisionHandler(.cancel, preferences)
            return
        }

        // A link whose page loaded ahead of time (Predict/Preloader: hovered or pressed): the tab
        // takes that page over instead of loading it again.
        if action.targetFrame?.isMainFrame == true, let url, Preloader.instance != nil,
           action.navigationType == .linkActivated || (action.navigationType == .other && Preloader.wasJustPressed(url, in: tab)),
           (action.request.httpMethod ?? "GET").uppercased() == "GET", action.request.httpBody == nil,
           Self.sourceFrame(of: action)?.isMainFrame ?? true, Self.isUserInitiated(action), !Self.isRedirect(action),
           !tab.isOpenedByPage, tab.adoptPreloadedLink(url) {
            decisionHandler(.cancel, preferences)
            return
        }

        // A link through a known tracking redirector goes straight to its destination (Brave's debouncing).
        if let destination = WebEngine.shared.blocker.debouncedURL(for: action) {
            decisionHandler(.cancel, preferences)
            webView.load(URLRequest(url: destination))
            return
        }
        if action.targetFrame?.isMainFrame == true, let url {
            Preloader.instance?.tabNavigates(tab, to: url)   // its links' hidden pages are of no use any more
            if let model, NavJournal.mayRecord(tab: tab, in: model) { NavJournal.shared.noteNavigationAction(action.navigationType, tabID: tab.id) }
            restoringHistory = action.navigationType == .backForward
            tab.pendingLoadIsPOST = action.request.httpMethod?.uppercased() == "POST"
            WebEngine.shared.blocker.prepareMainFrame(url: url, in: webView.configuration.userContentController)
            MediaCompat.prepareMainFrame(url: url, in: webView.configuration.userContentController)
        }
        NavigationPrivacy.prepare(preferences)   // Global Privacy Control
        httpsFirst.prepare(preferences, for: action, in: webView, isPrivate: tab.isPrivate)
        NavigationPrivacy.prepareAdvanced(preferences, topURL: action.targetFrame?.isMainFrame == true ? url : webView.url, isPrivate: tab.isPrivate)
        WebEngine.shared.blocker.prepare(preferences, for: action, in: webView)
        if action.targetFrame?.isMainFrame == true, let url {
            // Another device's sign-in for this site arriving right now lands before the page loads.
            LoginSync.shared.beforeNavigation(to: url, in: webView) { decisionHandler(.allow, preferences) }
        } else {
            decisionHandler(.allow, preferences)
        }
    }

    /// WKNavigationAction.buttonNumber is a button mask on macOS (1 left, 2 right,
    /// 4 middle), not NSEvent's button number.
    static func isMiddleClick(_ action: WKNavigationAction) -> Bool { action.buttonNumber == 4 }

    /// Back/forward to, or a reload of, a kite://, file:// or data: page this tab really
    /// has in its history. The navigation type alone isn't enough: a web page that is
    /// reloaded, or reached with Back, can answer with a redirect, which keeps the type.
    /// So the step must not be a redirect (`_isRedirect`, WebKit SPI, when available)
    /// and the very page (fragment aside) must be in the tab's back/forward list.
    static func isHistoryLoad(_ action: WKNavigationAction, of url: URL, in webView: WKWebView) -> Bool {
        if action.responds(to: NSSelectorFromString("_isRedirect")), action.value(forKey: "_isRedirect") as? Bool == true { return false }
        func same(_ other: URL?) -> Bool {
            guard let other else { return false }
            return other.scheme?.lowercased() == url.scheme?.lowercased() && other.host?.lowercased() == url.host?.lowercased()
                && other.path == url.path && other.query == url.query
        }
        let list = webView.backForwardList
        switch action.navigationType {
        case .reload: return same(list.currentItem?.url)
        case .backForward: return same(list.currentItem?.url) || list.backList.contains { same($0.url) } || list.forwardList.contains { same($0.url) }
        default: return false
        }
    }

    /// A server or script redirect (`-[WKNavigationAction _isRedirect]`, WebKit SPI, when available).
    static func isRedirect(_ action: WKNavigationAction) -> Bool {
        guard action.responds(to: NSSelectorFromString("_isRedirect")) else { return false }
        return action.value(forKey: "_isRedirect") as? Bool ?? false
    }

    /// Whether a user gesture started the navigation (`-[WKNavigationAction _isUserInitiated]`,
    /// WebKit SPI); true when WebKit no longer says.
    static func isUserInitiated(_ action: WKNavigationAction) -> Bool {
        guard action.responds(to: NSSelectorFromString("_isUserInitiated")) else { return true }
        return (action.value(forKey: "_isUserInitiated") as? Bool) ?? true
    }

    /// `sourceFrame` is declared non-optional but is nil for some app-initiated
    /// loads; read it without trusting the annotation.
    static func sourceFrame(of action: WKNavigationAction) -> WKFrameInfo? {
        action.value(forKey: "sourceFrame") as? WKFrameInfo
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame { httpsFirst.responded() }
        if !response.canShowMIMEType {
            decisionHandler(.download); return
        }
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download); return
        }
        // A hidden preloaded page that got an HTTP error (4xx/5xx, e.g. 404/429/500 on SPAs
        // or rate-limited routes): drop it immediately so clicking the link loads normally
        // instead of adopting a broken site error page.
        if response.isForMainFrame, Preloader.isHidden(tab),
           let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            HealthMonitor.shared.recordPreloaderDrop(reason: "http_error", statusCode: http.statusCode)
            _ = Preloader.cancels(tab, .failed)
            decisionHandler(.cancel)
            return
        }
        if response.isForMainFrame { tab.pendingMainFrameMIMEType = response.response.mimeType }   // a PDF (TabLifecycle)
        if response.isForMainFrame, let url = response.response.url {
            BenchResearch.event("policyResponse", webView, url.absoluteString)
            // Final URL after redirects, before the document exists.
            WebEngine.shared.blocker.prepareMainFrame(url: url, in: webView.configuration.userContentController)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        trackDownload(download, in: webView)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        trackDownload(download, in: webView)
    }

    // Private WKNavigationDelegate callback: "Download Linked File" (or Image, Video…) in the page's
    // context menu. Without it nobody tells WebKit where the file goes, and it drops the download.
    @objc(_webView:contextMenuDidCreateDownload:)
    func _webView(_ webView: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
        trackDownload(download, in: webView)
    }

    /// An agent's tab, or a tab of the user's an agent works with right now.
    private var isAgentsDoing: Bool { model?.isAgentTab(tab) == true || AgentHooks.isCallRunning(on: tab) }

    /// Downloads of the user's private windows are hidden from agents.
    private func trackDownload(_ download: WKDownload, in webView: WKWebView) {
        // A hidden page, or a tab woken ahead of time (Predict/Preloader): nobody asked for this file.
        if Preloader.cancels(tab, .download) || Preloader.cancelsWoken(tab) { download.cancel(nil); return }
        DownloadManager.shared.track(download, isPrivate: tab.isPrivate,
                                     agentVisible: !tab.isPrivate || (model.map(AgentTools.isAccessible) ?? false),
                                     webView: webView, asksForSignIn: !isAgentsDoing)
        // A blank target=_blank / window.open tab whose first navigation became a download
        // (e.g. Google Drive): close the empty tab once WebKit finishes handing off the download,
        // like Chrome and Safari do.
        if tab.committedURL == nil, webView.backForwardList.currentItem == nil,
           tab.kind == .normal, let model, model.allTabs.count > 1,
           !model.isAgentTab(tab), !AgentHooks.isControlled(webView) {
            let closingTab = tab
            DispatchQueue.main.async { [weak model] in
                guard let model, model.contains(closingTab),
                      closingTab.committedURL == nil,
                      closingTab.webView?.backForwardList.currentItem == nil,
                      model.allTabs.count > 1 else { return }
                UndoCenter.shared.withoutRecording { model.close(closingTab) }
            }
        }
    }

    // MARK: Progress

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        WebEngine.shared.blocker.resetCount(for: webView)
        BenchResearch.event("provisional", webView)
        provisionalStart = Date()
        tab.didStartMainFrameNavigation(navigation)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Bench.mark("firstCommit")
        (webView as? KiteWebView)?.clearInitialSessionScript()
        BenchResearch.event("commit", webView)
        WebsiteDarkMode.updateAppearance(webView, url: webView.url)
        WebsiteDarkMode.committed(webView)
        if !tab.isPrivate { EngineLoginMigration.shared.visited(webView.url, in: webView.isChromium ? .chromium : .webkit) }
        if restoringHistory { WebsiteDarkMode.refresh(webView) }
        restoringHistory = false
        scriptPrint?.pageChanged()
        tab.didCommit()
        httpsFirst.committed(webView.url)
        PageFullscreen.shared.pageDidCommit(webView)
        Features.didCommit(webView, tab: tab, navigation: navigation)
        PasswordManager.shared.webViewDidCommit(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Bench.mark("firstFinish")
        BenchScenario.navigationEnded(webView, error: nil)
        BenchResearch.navigationEnded(webView, error: nil)
        BenchResearch.dumpScripts(webView)
        tab.didEndMainFrameLoad()
        if let start = provisionalStart, let url = webView.url, !tab.isPrivate, tab.agentClient == nil, NavJournal.enabled {
            SlotAllocator.shared.noteLoadTime(url: url, seconds: Date().timeIntervalSince(start))
        }
        provisionalStart = nil
        guard let url = webView.url, !Preloader.isHidden(tab) else { return }   // a hidden page's visit counts at adoption
        // A tab woken ahead of time: its visit counts when the user selects it (Preloader).
        if !tab.isPrivate, !Preloader.isWoken(tab) { HistoryStore.shared.recordVisit(url: url, title: webView.title ?? "") }
        // Private tabs only use icons already cached: no fetch, nothing written.
        if tab.favicon == nil {
            if tab.isPrivate { tab.favicon = FaviconStore.shared.cachedIcon(for: url) }
            else { FaviconStore.shared.load(for: tab, webView: webView) }
        }
        Features.didFinish(webView, tab: tab)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        BenchScenario.navigationEnded(webView, error: error)
        BenchResearch.navigationEnded(webView, error: error)
        tab.didEndMainFrameLoad()
        Features.didFail(webView, tab: tab, navigation: navigation)
        httpsFirst.ended(in: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        (webView as? KiteWebView)?.clearInitialSessionScript()
        BenchScenario.navigationEnded(webView, error: error)
        BenchResearch.navigationEnded(webView, error: error)
        Features.didFail(webView, tab: tab, navigation: navigation)
        tab.didFailProvisionalNavigation(navigation)
        httpsFirst.ended(in: webView)
        // The load became a download (or a policy stopped it) and the page on screen stays:
        // if that is one of Kite's pages, it gets its bridge back. The navigation policy took
        // it off for the web page this load was going to show (MediaCompat.prepareMainFrame),
        // and without it the page's every command fails until it is reloaded.
        if (error as NSError).domain == "WebKitErrorDomain", (error as NSError).code == 102, let committed = tab.committedURL {
            MediaCompat.prepareMainFrame(url: committed, in: webView.configuration.userContentController)
        }
        // The blocker stopped the page itself. A script's popup closes without a word; anything
        // else (a link the user clicked, in this tab or a new one, a typed address, a page sending
        // the tab there) says so, with Go Back and "Visit anyway", instead of a tab that does
        // nothing or vanishes.
        if WebEngine.shared.blocker.isBlockedLoad(error) {
            if Preloader.cancels(tab, .failed) { return }
            let isNewTab = webView.backForwardList.currentItem == nil
            if isNewTab, tab.openedByScript, tab.owner?.allTabs.count ?? 0 > 1 {
                UndoCenter.shared.withoutRecording { tab.owner?.close(tab) }   // not the user's action
                return
            }
            guard let blocked = ((error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? tab.url,
                  blocked.scheme == "http" || blocked.scheme == "https" else { return }
            let token = UUID().uuidString
            blockedPage = (token, blocked)
            ErrorPage.showBlocked(url: blocked, in: webView, token: token)
            return
        }
        let error = error as NSError
        guard error.code != NSURLErrorCancelled,
              !(error.domain == "WebKitErrorDomain" && error.code == 102) else { return }  // frame load interrupted
        if Preloader.cancels(tab, .failed) { return }   // a hidden page: the tab loads it itself, error page and all
        let failing = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? tab.url
        certificateError = nil
        // A certificate error the user may click through: never in a tab an agent drives.
        if CertificateExceptions.isCertificateError(error), let failing, let host = failing.host,
           let print = CertificateExceptions.leafFingerprint(of: error), !AgentHooks.isControlled(webView) {
            let token = UUID().uuidString
            certificateError = (token, failing, host, print)
            ErrorPage.show(error, url: failing, in: webView, proceedToken: token)
            return
        }
        ErrorPage.show(error, url: failing, in: webView)
    }

    /// The blocked-page screen on show: its one-time "Visit anyway" token and the page.
    private var blockedPage: (token: String, url: URL)?

    /// "Visit anyway" on the blocked-page screen: blocking goes off for that site until Kite
    /// quits, and the page loads.
    private func visitBlockedPage(token: Substring?, in webView: WKWebView) {
        guard let pending = blockedPage, let token, pending.token == token,
              webView.url?.host?.lowercased() == pending.url.host?.lowercased(),
              !AgentHooks.isControlled(webView), let host = pending.url.host else { return }
        blockedPage = nil
        WebEngine.shared.blocker.allowUntilQuit(host, isPrivate: tab.isPrivate)
        tab.load(pending.url)
    }

    /// The certificate error page on screen: its one-time link token, the page and
    /// the certificate the server showed.
    private var certificateError: (token: String, url: URL, host: String, fingerprint: Data)?

    /// The user clicked "Visit this website anyway": warn, then allow exactly that
    /// certificate for that host until Kite quits, and load the page.
    private func proceedPastCertificateError(token: Substring?, in webView: WKWebView) {
        guard let pending = certificateError, let token, pending.token == token,
              webView.url?.host?.lowercased() == pending.host.lowercased(),
              !AgentHooks.isControlled(webView), let window = webView.window else { return }
        ErrorPage.confirmProceed(host: pending.host, in: window) { [weak self, weak webView] visit in
            guard visit, let self, let webView, self.certificateError?.token == pending.token else { return }
            self.certificateError = nil
            CertificateExceptions.allow(host: pending.host, fingerprint: pending.fingerprint, isPrivate: self.tab.isPrivate)
            webView.load(URLRequest(url: pending.url))
        }
    }

    /// Recent automatic reloads after a web content crash (back-off).
    private var crashReloads: [Date] = []

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let wasVisible = tab.owner?.selectedTab === tab || tab.keepAlive
        if !Preloader.isHidden(tab) { HealthMonitor.shared.recordWebContentCrash(wasVisible: wasVisible) }
        PageFullscreen.shared.documentEnded(webView)
        scriptPrint?.pageChanged()
        AgentHooks.contentProcessEnded?(tab)   // agent calls waiting on this page fail fast
        // A crashed or jetsammed tab reloads when the user looks at it, at most twice a
        // minute: a page that keeps crashing gets a "page crashed" page with Reload
        // instead of a crash-reload loop.
        // On screen = selected, or shown beside it (Arc split pane, `keepAlive`).
        guard wasVisible else { tab.discard(); return }
        let now = Date()
        crashReloads = crashReloads.filter { now.timeIntervalSince($0) < 60 }
        if crashReloads.count < 2 {
            crashReloads.append(now)
            webView.reload()
        } else {
            ErrorPage.showCrashed(url: webView.url ?? tab.url, in: webView)
        }
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust {
            HTTPSFirst.noteTLS(host: challenge.protectionSpace.host, isPrivate: tab.isPrivate)
            httpsFirst.tlsAnswered(host: challenge.protectionSpace.host)
        }
        // A certificate the system rejects, but the user chose to visit this site anyway.
        if method == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust {
            // Only hosts the user allowed get this far (no trust evaluation on the main thread otherwise).
            if CertificateExceptions.isBypassed(host: challenge.protectionSpace.host, isPrivate: tab.isPrivate),
               CertificateExceptions.accepts(trust, host: challenge.protectionSpace.host, isPrivate: tab.isPrivate) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }
        let space = challenge.protectionSpace, store = webView.configuration.websiteDataStore
        let remember = { (credential: URLCredential?) in   // for this site's downloads
            if let credential { SessionCredentials.remember(credential, for: space, in: store) }
        }
        if Preloader.cancels(tab, .signIn) { completionHandler(.cancelAuthenticationChallenge, nil); return }   // never a prompt for a hidden page
        // The page on screen, and a load the user started (its server may be the one asking).
        let pageHosts = [tab.committedURL?.host, tab.userNavigationPending ? tab.url?.host : nil].compactMap { $0 }
        if method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
           AgentHooks.runAuth(challenge, tab: tab, webView: webView, pageHosts: pageHosts, completion: { remember($0); completionHandler($0 == nil ? .cancelAuthenticationChallenge : .useCredential, $0) }) {
            return   // an agent's own tab, or its call asked for this: it (or the user) answers
        }
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
              let window = webView.window else {
            completionHandler(.performDefaultHandling, nil); return
        }
        Dialogs.credentials(for: challenge.protectionSpace, pageHosts: pageHosts, in: window) { credential in
            remember(credential)
            completionHandler(credential == nil ? .cancelAuthenticationChallenge : .useCredential, credential)
        }
    }

    // MARK: UI

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let model else { return nil }
        // Web pages can't open Kite's own pages or local files in a new window.
        if let scheme = action.request.url?.scheme?.lowercased(), scheme == InternalPages.scheme || scheme == "file",
           Self.sourceFrame(of: action)?.securityOrigin.protocol.lowercased() != scheme {
            return nil
        }
        // Nor a data: page as a whole tab (see the navigation policy).
        if action.request.url?.scheme?.lowercased() == "data",
           Self.sourceFrame(of: action)?.securityOrigin.protocol.lowercased() != "data" {
            return nil
        }
        // A link to another app (mailto:, zoommtg:…) with target=_blank, or a click's
        // window.open of one: asked about here, as for a link that stays in the page, and
        // no tab (it would stay behind blank). WebKit only gets here for a user gesture
        // (javaScriptCanOpenWindowsAutomatically is off).
        if let url = action.request.url, let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "file", "data", "blob", "javascript", InternalPages.scheme].contains(scheme) {
            if !Preloader.cancels(tab, .externalApp), Self.isUserInitiated(action) {
                let site = Self.sourceFrame(of: action)?.securityOrigin.host ?? webView.url?.host ?? ""
                ExternalAppPrompt.open(url, site: site, in: webView.window, isPrivate: tab.isPrivate)
            }
            return nil
        }
        // ClamBlock popup rules ($popup): drop ad popups before a tab appears.
        if let url = action.request.url, url.scheme == "http" || url.scheme == "https",
           !WebEngine.shared.blocker.shouldAllowPopup(url: url, opener: webView.url, isPrivate: tab.isPrivate) {
            return nil
        }
        // A pressed link whose page loaded ahead of time and that opens without a handle on this
        // page (target=_blank, no rel=opener): Kite opens the tab itself, and it takes that page over.
        let background = (action.modifierFlags.contains(.command) || Self.isMiddleClick(action)) && !action.modifierFlags.contains(.shift)
        if action.navigationType == .linkActivated, let url = action.request.url, Preloader.instance != nil,
           action.responds(to: NSSelectorFromString("_hasOpener")), action.value(forKey: "_hasOpener") as? Bool == false,
           Preloader.opensOwnTab(for: url, in: model),
           !(action.modifierFlags.isEmpty && model.showPeek != nil && model.peekPolicy?(tab, url) == true) {
            let opened = model.newTab(url: url, select: !background, after: tab)
            if background { opened.loadInBackground(size: webView.bounds.size) }
            return nil
        }
        // The popup must get its own user content controller: the blocker swaps
        // per-navigation scripts on it.
        WebEngine.shared.configureFresh(configuration, isPrivate: tab.isPrivate)
        let child = Tab(openerConfiguration: configuration, isPrivate: tab.isPrivate)
        // A link (target=_blank), or a menu's "Open Link in New Window/Tab" (the user's, with no
        // handle back to this page): not a script's popup.
        let hasOpener = action.responds(to: NSSelectorFromString("_hasOpener")) ? (action.value(forKey: "_hasOpener") as? Bool ?? true) : true
        child.openedByScript = !(action.navigationType == .linkActivated || (Self.isUserInitiated(action) && !hasOpener))
        // ⌘-click and middle-click open in the background (`background`, above), ⇧ brings the tab forward.
        if action.navigationType == .linkActivated, action.modifierFlags.isEmpty, let url = action.request.url,
           let show = model.showPeek, model.peekPolicy?(tab, url) == true {
            child.owner = model     // Arc's Peek (target=_blank link)
            show(child, tab)
        } else {
            model.insert(child, after: tab, select: !background)
        }
        // A background tab lays its page out at the size it will be shown at.
        let childView = child.makeWebView(size: background ? webView.bounds.size : nil)
        // A page an AI agent drives opened this one and keeps a script handle on it
        // (window.open's result): it counts as agent-driven too (no silent autofill).
        if AgentHooks.isControlled(webView) { AgentHooks.markControlled(childView) }
        AgentHooks.propagateScripted(from: webView, to: childView)
        if let url = action.request.url, url.scheme == "http" || url.scheme == "https" {
            WebEngine.shared.blocker.prepareMainFrame(url: url, in: configuration.userContentController)
        }
        return childView
    }

    func webViewDidClose(_ webView: WKWebView) {
        // window.close(): the page's doing, not an action for the user's ⌘Z.
        if LittleWindowController.close(tab) { return }
        UndoCenter.shared.withoutRecording { model?.close(tab) }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        if AgentHooks.runDialog(.alert, message: message, host: frame.securityOrigin.host, tab: tab, webView: webView,
                                completion: { _, _ in completionHandler() }) { return }
        let closed = AgentHooks.usersDialogOpened(in: tab)
        Dialogs.alert(message, host: frame.securityOrigin.host, for: webView) { closed(); completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        if AgentHooks.runDialog(.confirm, message: message, host: frame.securityOrigin.host, tab: tab, webView: webView,
                                completion: { ok, _ in completionHandler(ok) }) { return }
        let closed = AgentHooks.usersDialogOpened(in: tab)
        Dialogs.confirm(message, host: frame.securityOrigin.host, for: webView) { closed(); completionHandler($0) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        if AgentHooks.runDialog(.prompt, message: prompt, defaultText: defaultText, host: frame.securityOrigin.host, tab: tab,
                                webView: webView, completion: { _, text in completionHandler(text) }) { return }
        let closed = AgentHooks.usersDialogOpened(in: tab)
        Dialogs.prompt(prompt, defaultText: defaultText, host: frame.securityOrigin.host, for: webView) { closed(); completionHandler($0) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        if let urls = AgentHooks.takeUpload(for: tab) { completionHandler(urls); return }   // agent upload_file
        if AgentHooks.fileChooserOffscreen(tab, webView: webView) { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard let window = webView.window else { completionHandler(nil); return }
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    // Private WKUIDelegate callback: window.print(), from any frame. The page's script waits until
    // the completion handler is called.
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func _webView(_ webView: WKWebView, printFrame frame: AnyObject, pdfFirstPageSize size: CGSize,
                  completionHandler: @escaping @MainActor () -> Void) {
        if Preloader.cancels(tab, .print) || Preloader.cancelsWoken(tab) { completionHandler(); return }   // nobody opened it yet
        let print = scriptPrint ?? ScriptPrint()
        scriptPrint = print
        let mayShow = !isAgentsDoing && !(model.map(AgentHeadless.isAgentModel) ?? true)
        print.requested(frame, of: webView, mayShow: mayShow, reply: completionHandler)
    }

    /// Made by the page's first window.print().
    private var scriptPrint: ScriptPrint?

    /// The tab's web view came into a window (KiteWebView): a print it asked for before can show.
    func didEnterWindow() { scriptPrint?.showSoon() }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        // Remembered per-site decisions and Brave's prompt (Features/SitePermissions).
        SitePermissions.shared.request(SitePermissions.kinds(for: type), origin: origin, webView: webView, decide: decisionHandler)
    }

    // Private WKUIDelegate callback: the link under the mouse, for the status bubble.
    @objc(_webView:mouseDidMoveOverElement:withFlags:userInfo:)
    func _webView(_ webView: WKWebView, mouseDidMoveOverElement hitTestResult: AnyObject?,
                  withFlags flags: NSEvent.ModifierFlags, userInfo: AnyObject?) {
        let link = hitTestResult?.value(forKey: "absoluteLinkURL") as? URL
        tab.hoveredLink = link
        // A link whose page may load as the button goes down on it: in the main frame, not a download.
        var preloadable = link
        if link != nil, let result = hitTestResult {
            if result.responds(to: NSSelectorFromString("linkSuggestedFilename")),
               let name = result.value(forKey: "linkSuggestedFilename") as? String, !name.isEmpty { preloadable = nil }
            if result.responds(to: NSSelectorFromString("frameInfo")),
               let frame = result.value(forKey: "frameInfo") as? WKFrameInfo, !frame.isMainFrame { preloadable = nil }
        }
        tab.preloadableLink = preloadable
        Preconnect.hover(link, preloads: preloadable != nil, in: webView, of: tab)
    }

    // Private WKUIDelegate callback: a video of the page entered or left picture in picture
    // (TabLifecycle never sleeps such a tab).
    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    func _webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange inPictureInPicture: Bool) {
        if webView === tab.webView { tab.isInPictureInPicture = inPictureInPicture }
    }

    // Private WKNavigationDelegate callback: rendering milestones (Bench.renderingEvents).
    @objc(_webView:renderingProgressDidChange:)
    func _webView(_ webView: WKWebView, renderingProgressDidChange events: UInt) {
        if webView === tab.webView { tab.didReachRenderingProgress(events) }
        Bench.renderingProgress(webView, events)
        if BenchResearch.enabled {
            for (bit, name) in [(0, "firstLayout"), (1, "firstVisualLayout"), (6, "firstPaint"), (8, "firstMeaningfulPaint")]
            where events & (1 << UInt(bit)) != 0 { BenchResearch.event(name, webView) }
        }
    }

    // Private WKNavigationDelegate callback: a content rule list acted on a request.
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func _webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                  performedAction action: NSObject, forURL url: URL) {
        WebEngine.shared.blocker.ruleListAction(webView, identifier: identifier, action: action, url: url)
        BenchResearch.ruleListAction(webView, identifier: identifier, action: action, url: url)
    }
}
