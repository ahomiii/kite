#if DEBUG
import AppKit
import WebKit

/// Debug-only checks for Chromium tabs (docs/chromium-engine.md). Needs the engine installed in the run's data
/// folder (`<dir>/Support/Engine`) and pages from a loopback server:
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KitePasswordStore memory
///        -KiteMuteAll YES -KiteEngineMode chromium -KiteChromiumSelfTest http://127.0.0.1:<port>/
///
/// The server serves `a.html` and `b.html` (any content with a <title>). Prints
/// "CHROMIUM SELFTEST: n passed, m failed" and quits.
@MainActor
enum ChromiumSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, let base = LaunchArguments.string("KiteChromiumSelfTest"), let url = URL(string: base) else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app, base: url)
            await runner.run()
            print("CHROMIUM SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// Answers the test page's messages (a page-world handler, as Kite's features register theirs).
    private final class Echo: NSObject, WKScriptMessageHandler, PageMessageReceiver {
        var received: [Any] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { received.append(message.body) }
        func receive(_ message: PageMessage) async throws -> Any? {
            received.append(message.body)
            return nil
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        let base: URL
        var passed = 0, failed = 0
        init(_ app: AppDelegate, base: URL) { self.app = app; self.base = base }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.05) }
            return condition()
        }

        func run() async {
            check(EngineMode.running == .chromium, "the run is on Chromium", "running: \(EngineMode.running)")
            check(ChromiumRuntime.shared.isStarted, "the engine started")
            guard ChromiumRuntime.shared.isStarted, let window = app.windows.first else {
                check(false, "a window", "none"); return
            }
            if LaunchArguments.bool("KiteChromiumProbeTabs") {
                let rt = ChromiumRuntime.shared
                let profile = rt.defaultProfile
                print("  note profile \(String(describing: profile)) bridge \(String(describing: ChromiumBridge.shared.extensionId))")
                for (name, win) in [("tabs", rt.tabsWindow(isPrivate: false)), ("hidden", rt.hiddenWindow), ("fresh", rt.makeEngineWindow())] {
                    for url in ["about:blank", base.appendingPathComponent("a.html").absoluteString] {
                        let tab = profile.flatMap { win?.openTab?(url, profile: $0, foreground: false) ?? nil }
                        let fg = profile.flatMap { win?.openTab?(url, profile: $0, foreground: true) ?? nil }
                        print("  note \(name) window \(win != nil) \(url): bg \(tab != nil) fg \(fg != nil)")
                    }
                }
                fflush(stdout)
            }
            ChromiumScripts.extraScriptsForTesting = [
                WKUserScript(source: "window.webkit.messageHandlers.kiteTest.postMessage({ hello: location.pathname });",
                             injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page),
            ]
            ChromiumBridge.shared.refresh()
            let a = base.appendingPathComponent("a.html"), b = base.appendingPathComponent("b.html")
            let tab = window.model.newTab(url: a, select: true)
            _ = await until(5) { tab.webView != nil }
            guard let view = tab.webView as? ChromiumWebView else {
                check(false, "the tab is a Chromium tab", String(describing: tab.webView.map { type(of: $0) })); return
            }
            check(true, "the tab is a Chromium tab")
            let echo = Echo()
            view.configuration.userContentController.add(echo, contentWorld: .page, name: "kiteTest")
            let loaded = await until(15) { !view.isLoading && view.url == a }
            check(loaded, "the page loads", "url \(view.url?.absoluteString ?? "nil") loading \(view.isLoading)")
            _ = await until(5) { !view.title.orEmpty.isEmpty }
            check(view.title?.isEmpty == false, "the title comes through", view.title ?? "nil")
            check(tab.url == a, "the tab follows the page's address", tab.url?.absoluteString ?? "nil")
            _ = await until(3) { tab.title == view.title }
            check(tab.title == view.title, "the tab's title follows", tab.title)
            // The engine hides the view of a tab it opened in the background; a shown tab's view must not stay hidden.
            _ = await until(3) { view.window != nil }
            let pageView = view.subviews.first { !$0.isHidden && $0.frame.size == view.bounds.size }
            check(view.window != nil && pageView != nil, "the selected tab's page view is in the window and not hidden",
                  view.subviews.map { "\(type(of: $0)) hidden \($0.isHidden) \($0.frame)" }.joined(separator: "; "))

            let sum = try? await view.callAsyncJavaScript("return a + b", arguments: ["a": 2, "b": 3], in: nil, contentWorld: .page)
            check((sum as? NSNumber)?.intValue == 5, "page-world calls return values", String(describing: sum))
            let path = try? await view.callAsyncJavaScript("return location.pathname", arguments: [:], in: nil, contentWorld: .defaultClient)
            check(path as? String == "/a.html", "isolated-world calls return values", String(describing: path))
            let evaluated = try? await view.evaluateJavaScript("document.title")
            check(evaluated as? String == view.title, "evaluateJavaScript", String(describing: evaluated))

            // A new document gets the rebuilt page script: its message reaches the handler.
            view.reload()
            let messaged = await until(10) { !echo.received.isEmpty }
            check(messaged, "page-world messages reach Kite's handlers", "\(echo.received)")

            _ = view.load(URLRequest(url: b))
            _ = await until(15) { !view.isLoading && view.url == b }
            check(view.url == b, "navigates to a second page", view.url?.absoluteString ?? "nil")
            _ = await until(3) { view.canGoBack }
            check(view.canGoBack, "can go back")
            let state = view.interactionState as? Data
            let decoded = state.flatMap(ChromiumTabState.decode)
            check(decoded?.entries.count == 2 && decoded?.current == 1, "session state keeps the history", String(describing: decoded))
            _ = view.goBack()
            _ = await until(10) { view.url == a && !view.isLoading }
            check(view.url == a, "goes back", view.url?.absoluteString ?? "nil")
            check(view.canGoForward, "can go forward")

            let picture = await withCheckedContinuation { continuation in
                view.takeSnapshot(with: nil) { image, _ in continuation.resume(returning: image) }
            }
            check((picture?.size.width ?? 0) > 0, "snapshot", String(describing: picture?.size))

            // A restored tab: history comes back through the engine's restore format.
            if let decoded {
                let restored = Tab(url: b, title: "", isPrivate: false)
                restored.interactionState = TabState(ChromiumTabState.encode(entries: decoded.entries.enumerated().map {
                    (URL(string: $0.element.u)!, $0.element.t, $0.offset == decoded.current)
                })!)
                window.model.insert(restored, select: false)
                restored.makeWebView(size: NSSize(width: 800, height: 600))
                let restoredView = restored.webView as? ChromiumWebView
                _ = await until(15) { restoredView?.url == b && restoredView?.isLoading == false }
                check(restoredView?.url == b, "a restored tab opens its current page", restoredView?.url?.absoluteString ?? "nil")
                check(restoredView?.canGoBack == true, "a restored tab can go back")
                window.model.select(restored)
                _ = await until(3) { restoredView?.window != nil }
                let restoredPage = restoredView.flatMap { rv in rv.subviews.first { !$0.isHidden && $0.frame.size == rv.bounds.size } }
                check(restoredPage != nil, "a restored tab's page view shows once it is selected",
                      restoredView.map { $0.subviews.map { "\(type(of: $0)) hidden \($0.isHidden)" }.joined(separator: "; ") } ?? "nil")
            }

            await engineSwitching(window)
            await privateTabs()
            ChromiumScripts.extraScriptsForTesting = []
        }

        /// Private windows' tabs live in the off-the-record profile: what they store stays there.
        func privateTabs() async {
            let page = base.appendingPathComponent("a.html")
            let configuration = WebEngine.shared.makeChromiumConfiguration(isPrivate: true, group: .user)
            guard let privateView = ChromiumWebView.make(configuration: configuration, isPrivate: true) else {
                check(false, "private: a private Chromium tab"); return
            }
            defer { privateView.closePage() }
            check(true, "private: a private Chromium tab")
            check(ArdiaCore.cast(privateView.chromiumProfileObject, to: ACProfile.self)?.offTheRecord == true, "private: off the record")
            _ = privateView.load(URLRequest(url: page))
            _ = await until(15) { !privateView.isLoading && privateView.url == page }
            _ = try? await privateView.evaluateJavaScript("document.cookie = 'kitePrivate=1; path=/'")
            let normalConfiguration = WebEngine.shared.makeChromiumConfiguration(isPrivate: false, group: .user)
            guard let normal = ChromiumWebView.make(configuration: normalConfiguration, isPrivate: false) else { return }
            defer { normal.closePage() }
            _ = normal.load(URLRequest(url: page))
            _ = await until(15) { !normal.isLoading && normal.url == page }
            let seenPrivately = try? await privateView.evaluateJavaScript("document.cookie")
            let seenNormally = try? await normal.evaluateJavaScript("document.cookie")
            check((seenPrivately as? String)?.contains("kitePrivate=1") == true, "private: its cookie is set", String(describing: seenPrivately))
            check((seenNormally as? String)?.contains("kitePrivate") == false, "private: normal tabs don't see it", String(describing: seenNormally))
        }

        /// A site rule sends a site to WebKit: the tab moves there when it navigates to it, and back to
        /// Chromium for the next site; a WebKit page's link to a Chromium site moves it too.
        func engineSwitching(_ window: BrowserWindowController) async {
            guard let port = base.port else { return }
            let saved = EngineMode.siteRules
            EngineMode.siteRules = ["localhost": .webkit]
            defer { EngineMode.siteRules = saved }
            let chromiumPage = base.appendingPathComponent("a.html")
            let webkitPage = URL(string: "http://localhost:\(port)/b.html")!
            let tab = window.model.newTab(url: chromiumPage, select: true)
            _ = await until(15) { tab.webView?.isLoading == false && tab.webView?.url == chromiumPage }
            check(tab.webView is ChromiumWebView, "switching: starts on Chromium")
            tab.load(webkitPage)
            _ = await until(15) { !(tab.webView is ChromiumWebView) && tab.webView?.url == webkitPage && tab.webView?.isLoading == false }
            check(tab.webView != nil && !(tab.webView is ChromiumWebView), "switching: a WebKit site moves the tab to WebKit",
                  String(describing: tab.webView.map { type(of: $0) }))
            check(tab.webView?.url == webkitPage, "switching: WebKit shows the page", tab.webView?.url?.absoluteString ?? "nil")
            check(tab.webView?.superview != nil, "switching: the window shows the new page")
            // A link on the WebKit page to a Chromium site.
            _ = try? await tab.webView?.evaluateJavaScript("location.href = \(ChromiumScripts.json(chromiumPage.absoluteString))")
            _ = await until(15) { tab.webView is ChromiumWebView && tab.webView?.url == chromiumPage && tab.webView?.isLoading == false }
            check(tab.webView is ChromiumWebView, "switching: a page's link back to a Chromium site moves it back")
            check(tab.url == chromiumPage, "switching: the tab's address follows", tab.url?.absoluteString ?? "nil")
            // A Chromium page navigating itself to a WebKit site.
            _ = try? await tab.webView?.evaluateJavaScript("location.href = \(ChromiumScripts.json(webkitPage.absoluteString))")
            _ = await until(15) { !(tab.webView is ChromiumWebView) && tab.webView?.url == webkitPage }
            check(!(tab.webView is ChromiumWebView) && tab.webView?.url == webkitPage, "switching: a Chromium page's own navigation moves it",
                  tab.webView?.url?.absoluteString ?? "nil")
        }
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}
#endif
