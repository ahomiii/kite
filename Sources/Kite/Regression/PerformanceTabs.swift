#if DEBUG
import AppKit
import WebKit

// Tab sleep, web content processes, what a tab costs while it is open.
extension PerformanceRegression {
    static let tabs: [RegressionCase] = [
        RegressionCase("0e4ca2de closed-page-exits", "Closed and slept tabs kept their memory for minutes on a busy Mac", engine: .webkit) { t in
            let port = await t.pages("<title>sleeps</title>sleeps"), window = t.window()
            // A hidden page's process that gets no CPU, here none at all: told to close now, it would never read it.
            for attempt in 1...3 {
                guard let tab = await t.tab("http://127.0.0.1:\(port)/\(attempt)", in: window), let view = tab.webView,
                      let pid = TaskManager.webProcessID(view) else { t.check(false, "a page with a process"); return }
                window.model.newTab(url: nil)
                await t.sleep(0.1)
                kill(pid, SIGSTOP)
                let start = PerfClock.now()
                tab.discard()
                await t.sleep(0.3)
                let early = WebKitPrivate.isClosed(view), waited = PerfClock.now() - start
                kill(pid, SIGCONT)
                if waited > 0.8 { continue }   // this Mac was too busy: Kite closes it anyway after a second
                t.check(!early, "a page is closed once its process has answered, not before")
                t.check(await t.until(4) { WebKitPrivate.isClosed(view) }, "it runs again: closed")
                t.check(await t.until(8) { kill(pid, 0) != 0 }, "and its process exits")
                return
            }
            t.check(false, "the main thread was held up three times")
        },

        RegressionCase("bc8e8bc9 sleep-is-not-idle", "Tabs were unloaded right after the Mac woke from sleep") { t in
            t.setDefault("sleepTabsAfterMinutes", 30)
            let window = t.window(), tab = window.model.newTab(url: URL(string: "kite://about"))
            t.check(await t.until(5) { tab.isLive && !tab.isLoading }, "a page")
            window.model.newTab(url: nil)
            await t.sleep(0.2)
            // Left five hours ago, of which the Mac slept all but a minute.
            tab.lastActive = Date().addingTimeInterval(-5 * 3600)
            t.store(Tab.awakeNow() - 60, in: tab, "lastActiveAwake")
            TabLifecycle.shared.sweep(olderThan: nil)
            t.check(tab.isLive, "a night with the lid closed puts no tab to sleep", "idle \(Int(tab.idleSeconds)) s")
            tab.lastActive = Date().addingTimeInterval(-5 * 3600)
            TabLifecycle.shared.sweep(olderThan: nil)
            t.check(!tab.isLive, "five hours awake do")
        },

        RegressionCase("e9393900 agents-tab-stays", "A tab an agent was working in was put to sleep") { t in
            t.setDefault("sleepTabsAfterMinutes", 30)
            let window = t.window(), tab = window.model.newTab(url: URL(string: "kite://about"))
            t.check(await t.until(5) { tab.isLive && !tab.isLoading }, "a page")
            window.model.newTab(url: nil)
            await t.sleep(0.2)
            let call = AgentHooks.Call("click", client: "regression", target: tab)
            AgentHooks.callStarted(call)
            tab.lastActive = Date().addingTimeInterval(-5 * 3600)
            TabLifecycle.shared.sweep(olderThan: nil)
            t.check(tab.isLive, "a tab an agent's call runs in stays loaded")
            AgentHooks.callEnded(call, on: tab)
            AgentHooks.forgetUse()
            tab.keepAlive = true
            TabLifecycle.shared.sweep(olderThan: nil)
            t.check(tab.isLive, "so does a pane of a split view")
            tab.keepAlive = false
            TabLifecycle.shared.sweep(olderThan: nil)
            t.check(!tab.isLive, "unused, it sleeps")
        },

        RegressionCase("c1dda1a5 unchanged-state-reused", "Saving the session stalled the main thread with many open tabs", engine: .webkit) { t in
            let port = await t.pages("<title>state</title><a href='#x'>x</a>"), window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            await t.sleep(0.3)
            _ = tab.record
            let reads = PerfCount()
            t.replace(WKWebView.self, "interactionState") { old in
                let block: @convention(block) (AnyObject) -> AnyObject? = { view in
                    reads.add()
                    typealias Getter = @convention(c) (AnyObject, Selector) -> AnyObject?
                    return unsafeBitCast(old, to: Getter.self)(view, NSSelectorFromString("interactionState"))
                }
                return block
            }
            for _ in 0..<5 { _ = tab.record }
            t.equal(reads.value, 0, "five saves of an unchanged tab archive its page's state no more")
            _ = tab.recordSnapshot(refreshAll: true)
            t.equal(reads.value, 1, "at quit it is read")
        },

        RegressionCase("6a528679 clear-tabs-cap", "Clear Tabs could keep an unlimited list of closed tabs in memory") { t in
            let model = t.window().model
            let tabs = (0..<40).map { model.newTab(url: URL(string: "http://127.0.0.1:1/\($0)"), select: false) }
            model.clearTodayTabs()
            let kept = model.recentlyClosed
            t.equal(kept.count, 25, "as many closed tabs are remembered as when closing one by one")
            t.check(kept.first?.id == tabs.last?.id, "the last ones")
        },

        RegressionCase("1bb536c5 system-fonts", "Every new tab stalled the main thread for 25 to 35 ms while WebKit listed the user's fonts", engine: .webkit) { t in
            for isPrivate in [false, true] {
                let value = WebEngine.shared.makeConfiguration(isPrivate: isPrivate).preferences.value(forKey: "shouldAllowUserInstalledFonts") as? Bool
                t.check(value == false, "pages get the system's fonts only (private \(isPrivate))", "\(String(describing: value))")
            }
        },

        RegressionCase("1d5c7e57 new-page-full-rate", "Pages opened at 60 fps on a 120 Hz screen", engine: .webkit, timeout: 30) { t in
            AdaptiveFrameRate.forceHighRefreshForTesting = true
            t.afterwards { AdaptiveFrameRate.forceHighRefreshForTesting = false }
            let port = await t.pages("<title>rate</title>rate"), controller = t.window()
            guard let window = controller.window, let tab = await t.tab("http://127.0.0.1:\(port)/a", in: controller) else { return }
            for attempt in 1...4 {
                AdaptiveFrameRate.noteInput(in: window)
                t.check(WebFeatureFlags.rendersNear60(tab.webView) == false, "input: the display's rate")
                let start = PerfClock.now()
                tab.load(URL(string: "http://127.0.0.1:\(port)/b\(attempt)")!)
                _ = await t.until(5) { tab.committedURL?.path == "/b\(attempt)" && tab.webView?.isLoading == false }
                let page = WebFeatureFlags.rendersNear60(tab.webView)
                let opened = controller.model.newTab(url: URL(string: "http://127.0.0.1:\(port)/c\(attempt)")!)
                _ = await t.until(2) { opened.webView?.window != nil }
                let new = WebFeatureFlags.rendersNear60(opened.webView)
                if PerfClock.now() - start > AdaptiveFrameRate.calmSeconds - 0.2 {
                    controller.model.select(tab)
                    await t.sleep(AdaptiveFrameRate.calmSeconds + 0.3)
                    continue   // too slow: the calm after the input was over
                }
                t.check(page == false, "the page the click opened renders at it too")
                t.check(new == false, "so does one in a new tab")
                return
            }
            t.check(false, "pages took over a second to open, four times")
        },

        RegressionCase("ace653f6 preload-sweep", "A page loaded ahead of time had Kite wake twice a second to look at it", engine: .webkit) { t in
            t.setDefault(PerformanceMode.defaultsKey, PerformanceMode.performance.rawValue)
            Predict.start()
            let port = await t.pages("<title>links</title><a href='/next'>next</a>"), window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return }
            guard t.check(Predict.allowed, "loading ahead is on (no Low Power Mode, not too hot)") else { return }
            t.afterwards { Preloader.shared.dropAll() }
            t.store(Set(["127.0.0.1"]), in: Preloader.shared, "visitedHTTPHosts")   // http is loaded ahead only for sites visited
            _ = Preloader.shared.hoverLink(URL(string: "http://127.0.0.1:\(port)/next")!, in: view, of: tab)
            guard t.check(await t.until(3) { !Preloader.shared.pages.isEmpty }, "hovering a link loads its page", "\(PreloadMetrics.counts)") else { return }
            let timer = t.stored(Preloader.shared, "sweepTimer") as? Timer
            t.check((timer?.timeInterval ?? 0) >= 5, "the look at it comes every 5 s at most", "\(String(describing: timer?.timeInterval))")
            // What the timer was for: leaving the page is noticed by itself.
            window.model.newTab(url: nil)
            t.check(await t.until(1) { Preloader.shared.pages.isEmpty && timer?.isValid == false }, "another tab selected: the page goes at once, and the timer")
        },
    ]
}
#endif
