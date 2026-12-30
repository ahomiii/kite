#if DEBUG
import AppKit
import WebKit

/// Debug-only: how long a page opened by a link in a new tab (target=_blank, a link with a handle back, window.open)
/// stays under the blank cover. The pages paint at once and keep loading for 8 s (a slow picture), as real ones do.
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KiteNewTabLinkSelfTest YES
/// On Chromium: scripts/chromium-test.sh -KiteNewTabLinkSelfTest YES
/// `-KiteNewTabLinkMode efficiency|balanced|performance`: only that mode. `-KiteNewTabLinkCross webkit|chromium` (on Chromium):
/// the links page opens in that engine and the links to the other site in the other one.
@MainActor
enum NewTabLinkSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteNewTabLinkSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Predict.ignoresNetwork = true
        Task { await run(app) }
    }

    private static let rows = ["blank", "opener", "script", "late", "crossblank", "crossopener", "crossscript", "popup", "plain"]

    private nonisolated static func route(_ path: String, port: String) -> SelfTestHTTPServer.Response {
        var response = SelfTestHTTPServer.Response()
        if path.hasPrefix("/slow") { response.type = "image/png"; response.delay = 8; return response }
        if path.hasPrefix("/links") {
            let cross = "http://localhost:\(port)"
            let style = "style='position:absolute;left:20px;width:240px;height:30px;display:block;top:"
            let links = [
                "<a target=_blank href='/page?blank' \(style)20px'>blank</a>",
                "<a target=_blank rel=opener href='/page?opener' \(style)70px'>opener</a>",
                "<a href='#' onclick=\"window.open('/page?script'); return false\" \(style)120px'>script</a>",
                "<a href='#' onclick=\"const w = window.open('about:blank'); setTimeout(() => w.location = '/page?late', 300); return false\" \(style)170px'>late</a>",
                "<a target=_blank href='\(cross)/page?crossblank' \(style)220px'>x blank</a>",
                "<a target=_blank rel=opener href='\(cross)/page?crossopener' \(style)270px'>x opener</a>",
                "<a href='#' onclick=\"window.open('\(cross)/page?crossscript'); return false\" \(style)320px'>x script</a>",
                "<a href='#' onclick=\"window.open('/page?popup', 'p', 'width=400,height=300'); return false\" \(style)370px'>popup</a>",
                "<a href='/page?plain' \(style)420px'>plain</a>",
            ]
            response.body = Data("<!doctype html><title>links</title><body style='margin:0;height:2000px'>\(links.joined())".utf8)
        } else {
            response.body = Data("<!doctype html><title>page</title><body style='background:#369'><h1>Page</h1><p>Text at once.</p><img src='/slow?\(path.count)' width=10 height=10>".utf8)
            response.delay = 0.1
        }
        return response
    }

    private static func run(_ app: AppDelegate) async {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ name: String, _ detail: String = "") {
            if ok { passed += 1; print("  ok   \(name) \(detail)") } else { failed += 1; print("  FAIL \(name) \(detail)") }
            fflush(stdout)
        }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.01) }
            return condition()
        }
        func finish() -> Never {
            print("NEW TAB LINK SELFTEST: \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
        guard let server = try? SelfTestHTTPServer(routeWithHeaders: { path, headers in
            route(path, port: headers["host"]?.split(separator: ":").last.map(String.init) ?? "")
        }) else { check(false, "server"); finish() }
        let port = await server.start()
        let links = URL(string: "http://127.0.0.1:\(port)/links")!
        guard let controller = app.windows.first else { check(false, "window"); finish() }
        let model = controller.model
        let cross = LaunchArguments.string("KiteNewTabLinkCross").flatMap(EngineMode.Engine.init(rawValue:))
        if let cross { EngineMode.siteRules = ["127.0.0.1": cross, "localhost": cross == .webkit ? .chromium : .webkit] }
        // A fresh Chromium profile holds its first page while the ad blocker starts: not what is measured here.
        if EngineMode.running != .webkit {
            let warm = model.newTab(url: URL(string: "http://\(cross == .webkit ? "localhost" : "127.0.0.1"):\(port)/links?warm")!)
            _ = await until(15) { warm.committedURL?.query == "warm" && warm.webView?.isLoading == false }
            model.close(warm)
            await sleep(4)   // the engines' first sign-in sync
        }
        for mode in LaunchArguments.string("KiteNewTabLinkMode").flatMap(PerformanceMode.init(rawValue:)).map({ [$0] }) ?? [.efficiency, .performance] {
            Preferences.shared.performanceMode = mode
            let tab = model.newTab(url: links)
            _ = await until(15) { tab.webView?.url == links && tab.webView?.isLoading == false }
            await sleep(0.5)
            for (index, row) in rows.enumerated() {
                guard let view = tab.webView else { check(false, "\(row): links page"); continue }
                model.select(tab)
                await sleep(0.3)
                let width = (try? await view.evaluateJavaScript("innerWidth")) as? Double ?? 0
                let start = Date()
                func ms(_ date: Date?) -> String { date.map { "\(Int($0.timeIntervalSince(start) * 1000))" } ?? "never" }
                await AgentInput.testLinkClick(view, css: CGPoint(x: 120, y: 35 + index * 50), viewportWidth: width, flags: [])
                var selected: Date?, committed: Date?, shown: Date?
                _ = await until(5) {
                    let now = Date()
                    guard let front = model.selectedTab, row == "plain" || front !== tab else { return false }
                    if selected == nil { selected = now }
                    if let cross, row.hasPrefix("cross"), front.webView?.isChromium != (cross == .webkit) { return false }
                    if front.webView?.url?.query == row, front.committedURL?.query == row {
                        if committed == nil { committed = now }
                        if !controller.webContainer.isCovered, controller.webContainer.pageView === front.webView { shown = now }
                    }
                    return shown != nil
                }
                let front = model.selectedTab
                let engine = front?.webView?.isChromium == true ? "Chromium" : "WebKit"
                let visible = (try? await front?.webView?.evaluateJavaScript("document.visibilityState")) as? String ?? "?"
                if let cross, row.hasPrefix("cross") {
                    check((front?.webView?.isChromium == true) == (cross == .webkit), "\(row): opened in the other engine")
                }
                let quick = shown.flatMap { s in committed.map { s.timeIntervalSince($0) < 1 && s.timeIntervalSince(start) < 2 } } ?? false
                check(quick && visible == "visible", "\(engine), \(mode), \(row): on screen soon after it arrives",
                      "(tab \(ms(selected)), page \(ms(committed)), shown \(ms(shown)) ms, \(visible))")
                if let front, front !== tab { model.close(front) }
            }
            model.close(tab)
        }
        finish()
    }
}
#endif
