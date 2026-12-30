#if DEBUG
import AppKit
import BlockerKit
import WebKit

/// Debug-only checks for the memory and CPU work: the ad blocker's memory-mapped
/// tables (generic hiding index, popup rules) work in the app, the generic hiding
/// script's frugal modes (tiny frames, fruitless class churn) still hide what they
/// must, Kite's scripts share one isolated world, heavy background tabs sleep
/// sooner, back/forward caches (with their suspended web content processes)
/// are freed when no longer useful, hidden tabs give memory back without
/// reloading, a tab's idle time starts when it leaves the screen, and closed tabs
/// and windows leave no web view or process behind.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteMemorySelfTest YES
/// Prints "MEMORY SELFTEST: n passed, m failed" and quits.
@MainActor
enum MemorySelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteMemorySelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 280) {
            MainActor.assumeIsolated {
                print("  FAIL timed out")
                print("MEMORY SELFTEST: timed out")
                fflush(stdout)
                exit(1)
            }
        }
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print("MEMORY SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            let value = try? await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
            return value.map { "\($0)" } ?? "nil"
        }

        func load(_ tab: Tab, _ url: String, _ html: String) async {
            tab.webView?.loadSimulatedRequest(URLRequest(url: URL(string: url)!), responseHTML: html)
            for _ in 0..<80 {
                await sleep(0.1)
                if tab.webView?.isLoading == false, tab.webView?.url?.absoluteString == url { break }
            }
            await sleep(0.3)
        }

        func run() async {
            // The blocker's lists ship in Kite.app (a debug binary outside it uses the source tree's,
            // AppPaths.bundledResource); without them it starts with no rules and every check below fails.
            let lists = AppPaths.bundledResource("Blocker")
            check(lists.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
                  "the ad blocker's bundled lists are found", lists?.path ?? "nil")
            // Start-up work over: native lists, engines, generic index and popup tables (a first
            // launch with a fresh data dir builds them all).
            await ContentBlocker.shared.whenSettled()
            blockerTables()
            sharedWorld()
            guard let controller = app.windows.first else { check(false, "a window"); return }
            // `-KiteMemoryOnly efficiency,backforward`: only these parts (a busy Mac doesn't finish them all in time).
            let only = LaunchArguments.string("KiteMemoryOnly").map { Set($0.split(separator: ",").map(String.init)) }
            // First compaction: the checks after the generic hiding's churn wait on a hidden page's 1 s timers.
            func wants(_ part: String) -> Bool { only?.contains(part) ?? true }
            if wants("resume") { await compactedTabsComeBackOnScreen() }
            if wants("playing") { await userSleepsPlayingTab() }
            if wants("generic") { await genericHiding(controller.model) }
            if wants("heavy") { await heavyTabs(controller.model) }
            if wants("idle") { await idleStartsWhenHidden() }
            if wants("release") { await hiddenTabsGiveMemoryBack() }
            if wants("efficiency") { await efficiencyOnly() }
            if wants("compaction") { await tier1CompactionAndPrewarm() }
            if wants("critical") { await criticalPressureOneAtATime() }
            if wants("protections") { await protectionsKeepTabs() }
            if wants("visits") { await visitsCount() }
            if wants("discard") { await discardKeepsScrollAndForm() }
            if wants("backforward") { await backForwardCache(controller.model) }
            if wants("picture") { await newTabPicture(controller) }
            if wants("closed") { await closedTabsFreed() }
        }

        /// The new tab page's picture counts as Kite's memory only while a new tab page is on screen.
        func newTabPicture(_ controller: BrowserWindowController) async {
            guard let content = controller.window?.contentView else { check(false, "a window for the new tab page"); return }
            let others = Wallpaper.shownForTesting   // the window's own page, if it shows one
            for _ in 0..<others { Wallpaper.pageLeft() }
            defer { for _ in 0..<others { Wallpaper.pageAppeared() } }
            let page = BraveNewTabPage(controller: controller)
            page.frame = content.bounds
            func shows() async -> Bool {
                for _ in 0..<60 {
                    if let contents = Wallpaper.picture?.contents, page.pictureForTesting === contents { return true }
                    await sleep(0.05)
                }
                return false
            }
            content.addSubview(page)
            check(await shows() && Wallpaper.stateForTesting == .nonVolatile, "the new tab page shows its picture from one surface", "\(String(describing: Wallpaper.stateForTesting))")
            let surface = Wallpaper.picture?.surface
            page.removeFromSuperview()
            await sleep(0.1)
            check(Wallpaper.stateForTesting == .volatile, "…which macOS may take back once no new tab page is on screen", "\(String(describing: Wallpaper.stateForTesting))")
            content.addSubview(page)
            check(Wallpaper.stateForTesting == .nonVolatile && Wallpaper.picture?.surface === surface && page.pictureForTesting === surface,
                  "…shown again: the same picture at once")
            page.removeFromSuperview()
            await sleep(0.1)
            Wallpaper.emptyForTesting()
            content.addSubview(page)
            check(await shows() && Wallpaper.picture?.surface !== surface, "…and decoded again if macOS took it")
            page.removeFromSuperview()
            await sleep(0.1)
        }

        /// A hidden tab gives memory back (memory pressure; Efficiency or `-KiteHiddenRelease YES`:
        /// after a minute) without losing its page: same process, same document state, nothing
        /// reloads; once per hiding; never the tab on screen.
        func hiddenTabsGiveMemoryBack() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            check(TabLifecycle.hiddenReleaseAfterIdle == (Preferences.shared.performanceMode == .efficiency || LaunchArguments.bool("KiteHiddenRelease")), "hidden tabs keep everything until memory pressure in Performance mode (switching back stays as fast), and give memory back after a minute in Efficiency")
            let hidden = model.newTab(url: nil, select: true)
            _ = hidden.makeWebView()
            await load(hidden, "https://hidden.kite-selftest.example/", "<p>hidden</p><script>window.state = 42; let junk = []; for (let r = 0; r < 20; r++) junk = Array.from({length: 200000}, (_, i) => ({ i, r })); junk = null</script>")
            let front = model.newTab(url: URL(string: "kite://about"), select: true)
            await sleep(1)
            let pid = hidden.webView.flatMap(TaskManager.webProcessID)
            let before = pid.flatMap { TaskManager.usage(of: $0)?.footprint } ?? 0
            var commits = 0
            let token = model.observe { event in if case .tab(let tab, .loading) = event, tab === hidden, hidden.isLoading { commits += 1 } }
            TabLifecycle.shared.releaseHiddenTabMemory()
            check(!hidden.memoryReleased, "a tab hidden for less than \(Int(TabLifecycle.hiddenReleaseSeconds)) s keeps everything")
            hidden.lastActive = Date().addingTimeInterval(-(TabLifecycle.hiddenReleaseSeconds + 5))
            front.lastActive = Date().addingTimeInterval(-3600)
            TabLifecycle.shared.releaseHiddenTabMemory()
            check(hidden.memoryReleased && !front.memoryReleased, "a tab hidden for a minute gives memory back, the tab on screen never")
            await sleep(3)
            let after = pid.flatMap { TaskManager.usage(of: $0)?.footprint } ?? 0
            check(after > 0 && after < before, "…its web content process got smaller", "\(before >> 20) → \(after >> 20) MB")
            check(hidden.webView.flatMap(TaskManager.webProcessID) == pid && hidden.isLive, "…in the same process, still loaded")
            model.select(hidden)
            await sleep(0.5)
            check(await js(hidden.webView, "return window.state") == "42", "…with its page state intact (no reload)")
            check(commits == 0, "…and nothing reloaded")
            check(!hidden.memoryReleased, "shown again, it may give memory back after its next hiding")
            model.select(front)
            await sleep(0.3)
            TabLifecycle.shared.handleMemoryPressure(critical: false)
            check(hidden.memoryReleased && hidden.isLive, "under memory pressure a just-hidden tab gives memory back at once (and stays loaded)")
            model.removeObserver(token)
            controller.window?.close()
            await sleep(0.3)
        }

        /// Every mode: a slept tab's process exits, also on a busy Mac (`WebKitPrivate.closePage`).
        func sleptProcessExits(in model: BrowserModel, mode: PerformanceMode) async {
            let shown = model.selectedTab
            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            await load(tab, "https://sleeps-\(mode.rawValue).kite-selftest.example/", "<p>sleeps</p>")
            if let shown { model.select(shown) }
            let pid = tab.webView.flatMap(TaskManager.webProcessID)
            tab.discard()
            for _ in 0..<150 { if let pid, kill(pid, 0) == 0 { await sleep(0.1) } else { break } }
            check(pid.map { kill($0, 0) != 0 } ?? false, "\(mode.title): a slept tab's web content process exits")
            model.close(tab)
        }

        /// What only Efficiency mode does: the one-minute timer after a tab left the screen, the earlier default sleep,
        /// the shorter back/forward cache, and processes that exit although the Mac is busy.
        func efficiencyOnly() async {
            let key = PerformanceMode.defaultsKey, sleepKey = "sleepTabsAfterMinutes"
            let defaults = UserDefaults.standard
            let mode = defaults.object(forKey: key)
            let chosen = defaults.persistentDomain(forName: IsolatedDefaults.domainName)?[sleepKey]
            defer {
                if let mode { defaults.set(mode, forKey: key) } else { defaults.removeObject(forKey: key) }
                if let chosen { defaults.set(chosen, forKey: sleepKey) } else { defaults.removeObject(forKey: sleepKey) }
            }
            if TabLifecycle.shared.hiddenTimerIsWaiting { TabLifecycle.shared.fireHiddenTimerForTesting() }
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            await load(tab, "https://leaves.kite-selftest.example/", "<p>leaves</p>")
            for other in [PerformanceMode.performance, .balanced] {
                Preferences.shared.performanceMode = other
                defaults.removeObject(forKey: sleepKey)
                check(Preferences.shared.sleepTabsAfterMinutes == Preferences.defaultSleepMinutes && TabLifecycle.backForwardCacheBackgroundSeconds == 120,
                      "\(other.title): tabs sleep after 3 hours, back/forward caches go after 2 minutes")
                TabLifecycle.shared.tabLeftScreen()
                check(!TabLifecycle.shared.hiddenTimerIsWaiting, "\(other.title): no timer when a tab leaves the screen")
                await sleptProcessExits(in: model, mode: other)
            }
            Preferences.shared.performanceMode = .efficiency
            check(Preferences.shared.sleepTabsAfterMinutes == Preferences.efficiencySleepMinutes, "Efficiency: tabs sleep after an hour when the user picked no time")
            Preferences.shared.sleepTabsAfterMinutes = Preferences.defaultSleepMinutes
            check(Preferences.shared.sleepTabsAfterMinutes == Preferences.defaultSleepMinutes, "Efficiency: a time the user picked wins, also 3 hours")
            Preferences.shared.sleepTabsAfterMinutes = 0
            check(Preferences.shared.sleepTabsAfterMinutes == 0, "Efficiency: …and Never")
            let front = model.newTab(url: URL(string: "kite://about"), select: true)
            await sleep(0.5)
            check(TabLifecycle.shared.hiddenTimerIsWaiting, "Efficiency: a tab leaving the screen starts the one-minute timer")
            TabLifecycle.shared.fireHiddenTimerForTesting()
            check(!tab.memoryReleased && TabLifecycle.shared.hiddenTimerIsWaiting, "Efficiency: a tab hidden for less keeps everything, and the timer waits on for it")
            tab.lastActive = Date().addingTimeInterval(-(TabLifecycle.hiddenReleaseSeconds + 1))
            TabLifecycle.shared.fireHiddenTimerForTesting()
            check(tab.memoryReleased && tab.backForwardCacheCleared && !TabLifecycle.shared.hiddenTimerIsWaiting,
                  "Efficiency: after a minute its memory and back/forward cache go, and no timer is left")
            let pid = tab.webView.flatMap(TaskManager.webProcessID)
            tab.discard()
            for _ in 0..<150 { if let pid, kill(pid, 0) == 0 { await sleep(0.1) } else { break } }
            check(pid.map { kill($0, 0) != 0 } ?? false, "Efficiency: a slept tab's web content process exits")
            model.close(front)
            controller.window?.close()
            await sleep(0.3)
        }

        /// A tab's idle time (tab sleep) starts when it leaves the screen, not when it
        /// was selected: a tab read for hours then left (another tab, another space)
        /// is not slept at the next sweep.
        func idleStartsWhenHidden() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let minutes = Preferences.shared.sleepTabsAfterMinutes
            Preferences.shared.sleepTabsAfterMinutes = 30
            let read = model.newTab(url: URL(string: "kite://about"), select: true)
            await sleep(0.5)
            read.lastActive = Date().addingTimeInterval(-4 * 3600)   // selected 4 h ago, read since
            let other = model.newTab(url: URL(string: "kite://about"), select: true)
            await sleep(0.3)
            TabLifecycle.shared.sweep(olderThan: nil)
            check(read.isLive, "a tab used for hours stays loaded right after switching to another tab")
            model.select(read)
            await sleep(0.3)
            read.lastActive = Date().addingTimeInterval(-4 * 3600)
            model.addSpace(name: "Other", icon: "")
            _ = model.newTab(url: URL(string: "kite://about"), select: true)
            await sleep(0.3)
            TabLifecycle.shared.sweep(olderThan: nil)
            check(read.isLive && other.isLive, "…and right after switching to another space")
            Preferences.shared.sleepTabsAfterMinutes = minutes
            controller.window?.close()
            await sleep(0.3)
        }

        /// Closed tabs, layout switches and closed windows leave nothing behind: every
        /// web view is deallocated and its web content process exits.
        func closedTabsFreed() async {
            WebEngine.shared.dropSpareWebView()
            final class Weak { weak var view: WKWebView?; init(_ v: WKWebView?) { view = v } }
            var refs: [Weak] = []
            var pids: [pid_t] = []
            let alive = { (pid: pid_t) in kill(pid, 0) == 0 }
            let initial = Preferences.shared.interface
            for round in 0..<3 {
                let model = BrowserModel(isPrivate: false)
                let controller = app.openWindow(model: model)
                var tabs: [Tab] = []
                for i in 0..<6 {
                    let tab = model.newTab(url: nil, select: true)
                    _ = tab.makeWebView()
                    await load(tab, "https://leak\(round)-\(i).kite-selftest.example/",
                               "<p>page \(i)</p><script>window.big = Array.from({length: 50000}, (_, i) => ({ i }))</script>")
                    tabs.append(tab)
                }
                for preset in Interface.allCases + [initial] { Preferences.shared.interface = preset; await sleep(0.15) }
                for tab in tabs {
                    refs.append(Weak(tab.webView))
                    if let pid = tab.webView.flatMap(TaskManager.webProcessID) { pids.append(pid) }
                }
                // Half closed one by one, the rest with their window.
                for tab in tabs.prefix(3) { model.close(tab) }
                controller.window?.close()
                await sleep(0.5)
            }
            let closed = Date()
            for _ in 0..<60 where refs.contains(where: { $0.view != nil }) || pids.contains(where: alive) { await sleep(0.1) }
            let leaked = refs.filter { $0.view != nil }.count
            let late = pids.filter(alive).count
            // WebKit keeps some processes without a page for 20–60 s (docs/performance.md, "WebKit facts"),
            // longer on a busy Mac. Left behind is what never exits.
            while pids.contains(where: alive), Date().timeIntervalSince(closed) < 120 { await sleep(0.5) }
            print(String(format: "  info %d of %d processes still running after the first wait, %d after %.1f s",
                         late, pids.count, pids.filter(alive).count, Date().timeIntervalSince(closed)))
            check(refs.count == 18 && leaked == 0, "closed tabs and windows free their web views (after layout switches)",
                  "\(leaked) of \(refs.count) still alive")
            check(pids.count == 18 && !pids.contains(where: alive), "…and their web content processes exit",
                  "\(pids.filter(alive).count) of \(pids.count) still running")
        }

        /// The blocker's big tables are files mapped into memory, and they answer.
        func blockerTables() {
            let mapped = BlockerBridge.directory.appendingPathComponent("BlockerKit/Mapped")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: mapped.path)) ?? []
            check(names.contains { $0.hasSuffix("-g2.bin") } && names.contains { $0.hasSuffix("-g2.exceptions.bin") },
                  "generic hiding index written as mapped tables", "\(names)")
            check(names.contains { $0.hasSuffix("-p1.bin") }, "popup rules written as a mapped table", "\(names)")
            let opener = URL(string: "https://news.kite-selftest.example/")
            check(!ContentBlocker.shared.shouldAllowPopup(url: URL(string: "https://greekexternal.com/landing")!, opener: opener),
                  "an ad popup (`||greekexternal.com^$popup`) is denied from the mapped table")
            check(ContentBlocker.shared.shouldAllowPopup(url: URL(string: "https://www.wikipedia.org/")!, opener: opener),
                  "an ordinary popup is allowed")
            let selectors = ContentBlocker.shared.debugGenericSelectors(url: URL(string: "https://news.kite-selftest.example/")!,
                                                                        tokens: [".ad-slot-wrapper", "#bcmsCookieInfoTextWrapper", ".no-such-token-kite"]) ?? []
            check(selectors.contains { $0.contains(".ad-slot-wrapper") } && selectors.contains("#bcmsCookieInfoTextWrapper") && selectors.count < 200,
                  "generic index lookups (class, id) from the mapped table", "\(selectors.count) selectors")
            let footprint = TaskManager.usage(of: getpid())?.footprint ?? 0
            print("  info UI process footprint with the blocker ready: \(footprint >> 20) MB")
        }

        func sharedWorld() {
            check(PasswordManager.world == FeatureWorld.world && PageFullscreen.world == FeatureWorld.world,
                  "passwords, page fullscreen and features share one isolated world")
        }

        /// The generic hiding script in its frugal modes still hides what it must.
        func genericHiding(_ model: BrowserModel) async {
            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            let page = """
            <!doctype html><html><body>
            <div id="content">content</div>
            <div id="churn"></div>
            <iframe id="tiny" width="1" height="1" srcdoc="<div class='ad-slot-wrapper' id='ad'>ad</div>"></iframe>
            <iframe id="big" width="300" height="120" srcdoc="<div class='ad-slot-wrapper' id='ad'>ad</div>"></iframe>
            <script>
            const churn = document.getElementById('churn');
            for (let i = 0; i < 50; i++) { const d = document.createElement('div'); d.className = 'cell'; churn.appendChild(d); }
            </script>
            </body></html>
            """
            await load(tab, "https://generic.kite-selftest.example/page", page)
            await sleep(0.5)
            let frameDisplay = { (id: String) async -> String in
                await self.js(tab.webView, "const f = document.getElementById('\(id)'); const e = f.contentDocument.getElementById('ad'); return e ? getComputedStyle(e).display : 'missing'")
            }
            let big = await frameDisplay("big")
            check(big == "none", "generic hiding applies in a visible subframe", big)
            _ = await js(tab.webView, "const f = document.getElementById('tiny'); f.width = 300; f.height = 120; return 1")
            await sleep(1)
            let tiny = await frameDisplay("tiny")
            check(tiny == "none", "a 1×1 frame starts generic hiding once it is resized to something visible", tiny)
            // 3,000 fruitless class changes after load: attribute watching stops, insertions are still seen.
            _ = await js(tab.webView, """
            const cells = document.querySelectorAll('#churn .cell');
            for (let round = 0; round < 60; round++) {
              for (const c of cells) c.classList.toggle('on');
              await new Promise(r => setTimeout(r, 0));
            }
            const ad = document.createElement('div'); ad.className = 'ad-slot-wrapper'; ad.id = 'late'; ad.textContent = 'late ad';
            document.body.appendChild(ad);
            return 1
            """)
            // The tab is in the background (`hidden`): WebKit aligns its timers to 1 s, so the script's
            // batched question can leave at the next second (measured: hidden after 1.05 s). Up to 3 s.
            var late = ""
            for _ in 0..<30 {
                await sleep(0.1)
                late = await js(tab.webView, "return getComputedStyle(document.getElementById('late')).display")
                if late == "none" { break }
            }
            let content = await js(tab.webView, "return getComputedStyle(document.getElementById('content')).display")
            check(late == "none" && content != "none", "after heavy class churn, an ad inserted later is still hidden",
                  "late=\(late) content=\(content)")
            model.close(tab)
        }

        /// Background tabs sleep only after the user's setting, however much memory
        /// they use (no early sleep for heavy tabs, no cap on live tabs).
        func heavyTabs(_ model: BrowserModel) async {
            let heavy = model.newTab(url: URL(string: "kite://about"), select: true)
            let light = model.newTab(url: URL(string: "kite://about"), select: true)
            let front = model.newTab(url: URL(string: "kite://about"), select: true)
            let minutes = Preferences.shared.sleepTabsAfterMinutes
            Preferences.shared.sleepTabsAfterMinutes = 30
            let idle = Date().addingTimeInterval(-TimeInterval(10 * 60))
            heavy.lastActive = idle
            light.lastActive = idle
            let heavyView = heavy.webView, lightView = light.webView
            TabLifecycle.shared.footprintOverrideForTesting = { webView in
                webView === heavyView ? 400 << 20 : webView === lightView ? 60 << 20 : nil
            }
            TabLifecycle.shared.sweep(olderThan: nil)
            check(heavy.isLive, "a heavy background tab (400 MB) unused for 10 min stays loaded (setting: 30 min)")
            check(light.isLive, "a light background tab waits for the user's setting (30 min)")
            TabLifecycle.shared.handleMemoryPressure(critical: false)
            check(heavy.isLive && light.isLive, "a memory pressure warning sleeps no tab")
            heavy.lastActive = Date().addingTimeInterval(-31 * 60)
            TabLifecycle.shared.sweep(olderThan: nil)
            check(!heavy.isLive && light.isLive, "after the setting (30 min) a tab sleeps")
            check(Preferences.shared.registeredSleepDefault == 180, "default: tabs sleep after 3 hours")
            check(front.isLive, "the selected tab never sleeps")
            Preferences.shared.sleepTabsAfterMinutes = 0
            light.lastActive = Date().addingTimeInterval(-3600)
            TabLifecycle.shared.sweep(olderThan: nil)
            check(light.isLive, "\"never sleep tabs\" also keeps heavy tabs")
            TabLifecycle.shared.footprintOverrideForTesting = nil
            Preferences.shared.sleepTabsAfterMinutes = minutes
            for _ in 0..<50 where TabLifecycle.footprint(of: front.webView!) == nil { await sleep(0.1) }
            check(TabLifecycle.footprint(of: front.webView!).map { $0 > 1 << 20 } ?? false,
                  "a tab's web content footprint is readable", "\(String(describing: TabLifecycle.footprint(of: front.webView!)))")
            for tab in [heavy, light, front] { model.close(tab) }
        }

        /// A tab that went to another site keeps the old site's process (suspended, for
        /// Back) until the back/forward cache is trimmed; Back still works afterwards.
        func backForwardCache(_ model: BrowserModel) async {
            WebEngine.shared.dropSpareWebView()
            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            await load(tab, "https://first.kite-selftest.example/", "<p id=p>first</p><script>window.big = Array.from({length: 100000}, (_, i) => ({ i }))</script>")
            await sleep(0.5)
            let first = tab.webView.flatMap(TaskManager.webProcessID)
            await load(tab, "https://second.kite-selftest.test/", "<p id=p>second</p>")
            await sleep(1.5)
            let second = tab.webView.flatMap(TaskManager.webProcessID)
            let alive = { (pid: pid_t?) in pid.map { kill($0, 0) == 0 } ?? false }
            check(first != nil && second != nil && first != second && alive(first),
                  "a cross-site navigation keeps the previous site's process (suspended, for Back)",
                  "first \(String(describing: first)) second \(String(describing: second)) alive \(alive(first))")
            tab.lastCommit = Date().addingTimeInterval(-(TabLifecycle.backForwardCacheSeconds + 10))
            tab.setLoadStartedForTesting(secondsAgo: 0)
            tab.setLoadingForTesting(true)
            TabLifecycle.shared.trimBackForwardCaches()
            check(!tab.backForwardCacheCleared, "…but not while a navigation is under way (it may be Back to one of those pages)")
            tab.setLoadingForTesting(false)
            TabLifecycle.shared.trimBackForwardCaches()
            check(tab.backForwardCacheCleared, "the tab on screen drops its back/forward cache \(Int(TabLifecycle.backForwardCacheSeconds)) s after its last navigation")
            for _ in 0..<150 where alive(first) { await sleep(0.1) }   // a busy Mac gives a hidden process little time to exit
            check(!alive(first), "…and the previous site's suspended process exits",
                  "first \(String(describing: first)), now shown by \(String(describing: tab.webView.flatMap(TaskManager.webProcessID)))")
            tab.goBack()
            for _ in 0..<50 { await sleep(0.1); if tab.webView?.isLoading == false, tab.webView?.url?.host == "first.kite-selftest.example" { break } }
            check(tab.webView?.url?.host == "first.kite-selftest.example", "Back still works (the page reloads)", tab.webView?.url?.absoluteString ?? "nil")
            // A background tab: after two minutes hidden. (A tab still loading is left alone by design: wait for Back to finish.)
            // (The address doesn't exist; its failure can take longer than that.)
            for _ in 0..<100 where tab.isLoading { await sleep(0.1) }
            if tab.isLoading { tab.webView?.stopLoading(); tab.setLoadingForTesting(false) }
            let other = model.newTab(url: URL(string: "kite://about"), select: true)
            tab.lastActive = Date().addingTimeInterval(-(TabLifecycle.backForwardCacheBackgroundSeconds + 10))
            tab.backForwardCacheCleared = false
            other.backForwardCacheCleared = false
            TabLifecycle.shared.trimBackForwardCaches()
            check(tab.backForwardCacheCleared, "a background tab drops its back/forward cache after \(Int(TabLifecycle.backForwardCacheBackgroundSeconds)) s",
                  "loading \(tab.isLoading), live \(tab.isLive), idle \(Int(tab.idleSeconds)) s")
            check(!other.backForwardCacheCleared, "the tab on screen keeps its back/forward cache after a recent navigation")
            model.close(other)
            model.close(tab)
        }

        func waitLoaded(_ tab: Tab, _ timeout: Double = 8) async {
            let end = Date().addingTimeInterval(timeout)
            await sleep(0.2)
            while Date() < end, tab.webView?.isLoading ?? true { await sleep(0.05) }
        }

        /// A live background tab showing kite://about, then `select`ed away from.
        func openAbout(_ model: BrowserModel, _ controller: BrowserWindowController) async -> Tab {
            let tab = model.newTab(url: URL(string: "kite://about"), select: true)
            controller.showSelectedTab()
            await waitLoaded(tab)
            return tab
        }

        func minutesAgo(_ minutes: Double) -> Date { Date().addingTimeInterval(-minutes * 60) }

        /// The user's own Sleep Tab (both layouts), and closing a pinned tab in Vertical (it unloads), work on
        /// a tab playing sound too: the automatic sleep never touches such a tab, the user's command does.
        func userSleepsPlayingTab() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let playing = await openAbout(model, controller)
            _ = await openAbout(model, controller)
            playing.isAudible = true   // what WebKit reports for a page playing sound
            model.unload(playing)
            check(!playing.isLive && !playing.isAudible, "Sleep Tab sleeps a tab playing sound", "live \(playing.isLive)")
            let interface = Preferences.shared.interface
            Preferences.shared.interface = .arc
            let pinned = await openAbout(model, controller)
            model.move(pinned, to: .pinned, index: 0)
            _ = await openAbout(model, controller)
            pinned.isAudible = true
            model.close(pinned)
            check(model.contains(pinned) && !pinned.isLive, "Vertical: closing a pinned tab playing sound unloads it", "live \(pinned.isLive)")
            Preferences.shared.interface = interface
            controller.window?.close()
            await sleep(0.2)
        }

        /// Critical memory pressure sleeps one tab at a time, least recently used first, and goes on
        /// while (and only while) pressure stays critical; recently left, picture-in-picture and
        /// typed-into tabs go last or never; at most half the background tabs per episode, the
        /// heavier first among tabs left in the same minute.
        func criticalPressureOneAtATime() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let minutes = Preferences.shared.sleepTabsAfterMinutes
            Preferences.shared.sleepTabsAfterMinutes = 180
            let oldest = await openAbout(model, controller), older = await openAbout(model, controller)
            let recent = await openAbout(model, controller), justLeft = await openAbout(model, controller)
            let edited = await openAbout(model, controller), pip = await openAbout(model, controller)
            let front = await openAbout(model, controller)
            oldest.lastActive = minutesAgo(90); older.lastActive = minutesAgo(60); recent.lastActive = minutesAgo(20)
            justLeft.lastActive = minutesAgo(2)
            edited.lastActive = minutesAgo(120); edited.hadUserEdits = true
            pip.lastActive = minutesAgo(150); pip.isInPictureInPicture = true
            front.lastActive = minutesAgo(300)
            let live = { (tabs: [Tab]) in tabs.map { $0.isLive ? "1" : "0" }.joined() }
            let all = [oldest, older, recent, justLeft, edited, pip, front]
            TabLifecycle.pressureLevelOverride = TabLifecycle.criticalLevel
            TabLifecycle.shared.handleMemoryPressure(critical: true)
            check(!oldest.isLive && older.isLive && recent.isLive && edited.isLive && pip.isLive && front.isLive,
                  "critical pressure sleeps one tab, the least recently used (not all at once)", live(all))
            check(TabLifecycle.shared.criticalReliefActive, "…and keeps checking while pressure stays critical")
            TabLifecycle.shared.criticalReliefTick()
            check(!older.isLive && recent.isLive && edited.isLive, "…one more per tick (\(Int(TabLifecycle.criticalStepSeconds)) s), next least recently used", live(all))
            TabLifecycle.pressureLevelOverride = 2
            TabLifecycle.shared.criticalReliefTick()
            check(recent.isLive && !TabLifecycle.shared.criticalReliefActive, "…and stops once pressure is no longer critical", live(all))
            TabLifecycle.pressureLevelOverride = TabLifecycle.criticalLevel
            TabLifecycle.shared.handleMemoryPressure(critical: true)
            check(!recent.isLive && edited.isLive, "a new episode: unprotected tabs first", live(all))
            if TabLifecycle.shared.criticalEpisodeCap >= 2 {
                TabLifecycle.shared.criticalReliefTick()
                check(!edited.isLive, "…a tab typed into only after them (soft protections yield to critical pressure)", live(all))
            }
            TabLifecycle.shared.criticalReliefTick()
            check(justLeft.isLive && pip.isLive && front.isLive && !TabLifecycle.shared.criticalReliefActive,
                  "never a tab left minutes ago, one in picture in picture or the selected one; nothing left, the episode ends", live(all))
            controller.window?.close()
            await sleep(0.3)

            // The cap, and the footprint among tabs left in the same minute.
            let model2 = BrowserModel(isPrivate: false)
            let controller2 = app.openWindow(model: model2)
            let light = await openAbout(model2, controller2), heavy = await openAbout(model2, controller2)
            _ = await openAbout(model2, controller2)
            light.lastActive = minutesAgo(45); heavy.lastActive = minutesAgo(45)
            let lightView = light.webView, heavyView = heavy.webView
            TabLifecycle.shared.footprintOverrideForTesting = { $0 === heavyView ? 900 << 20 : $0 === lightView ? 80 << 20 : nil }
            TabLifecycle.shared.handleMemoryPressure(critical: true)
            check(!heavy.isLive && light.isLive, "among tabs left in the same minute the heavier sleeps first", live([light, heavy]))
            TabLifecycle.shared.criticalReliefTick()
            check(light.isLive || TabLifecycle.shared.criticalEpisodeCap > 1, "at most half of the background tabs per episode",
                  "cap \(TabLifecycle.shared.criticalEpisodeCap)")
            TabLifecycle.shared.footprintOverrideForTesting = nil
            TabLifecycle.pressureLevelOverride = nil
            TabLifecycle.shared.criticalReliefTick()
            check(!TabLifecycle.shared.criticalReliefActive, "the episode timer is gone afterwards")
            Preferences.shared.sleepTabsAfterMinutes = minutes
            controller2.window?.close()
            await sleep(0.3)
        }

        /// The proactive sleep (and Vertical's auto-unload, same rules) skips tabs a reload would hurt.
        func protectionsKeepTabs() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let minutes = Preferences.shared.sleepTabsAfterMinutes
            Preferences.shared.sleepTabsAfterMinutes = 30
            var tabs: [String: Tab] = [:]
            for name in ["plain", "edited", "pdf", "heardNow", "heardBefore", "loading", "loadingForever", "pip", "pinned", "frequent"] {
                tabs[name] = await openAbout(model, controller)
            }
            _ = await openAbout(model, controller)
            let t = { (name: String) in tabs[name]! }
            t("edited").hadUserEdits = true
            t("pdf").setShowsPDFForTesting(true)
            t("heardNow").setAudibleEndedForTesting(secondsAgo: 10)
            t("heardBefore").setAudibleEndedForTesting(secondsAgo: TabLifecycle.audioGraceSeconds + 60)
            t("loading").setLoadingForTesting(true); t("loading").setLoadStartedForTesting(secondsAgo: 10)
            t("loadingForever").setLoadingForTesting(true)
            t("loadingForever").setLoadStartedForTesting(secondsAgo: TabLifecycle.loadingGraceSeconds + 60)
            t("pip").isInPictureInPicture = true
            t("pinned").kind = .pinned
            t("frequent").setVisitsForTesting(25)
            let flag = TabLifecycle.keepsFrequentTabs
            TabLifecycle.keepsFrequentTabs = true
            check(TabLifecycle.shared.protection(of: t("pinned")) == .soft && TabLifecycle.shared.protection(of: t("frequent")) == .soft,
                  "-KiteKeepFrequentTabs: pinned tabs and tabs visited often are protected from the proactive sleep")
            TabLifecycle.keepsFrequentTabs = false
            check(TabLifecycle.shared.protection(of: t("pinned")) == .none && TabLifecycle.shared.protection(of: t("frequent")) == .none,
                  "…off by default (more memory kept loaded)")
            check(TabLifecycle.shared.protection(of: t("pip")) == .hard && TabLifecycle.shared.protection(of: t("edited")) == .soft,
                  "picture in picture is a hard protection, typed text a soft one")
            for tab in tabs.values { tab.lastActive = minutesAgo(60) }
            TabLifecycle.shared.sweep(olderThan: nil)
            let state = tabs.keys.sorted().map { "\($0)=\(t($0).isLive ? "live" : "slept")" }.joined(separator: " ")
            check(!t("plain").isLive, "an unprotected tab sleeps after the setting", state)
            check(t("edited").isLive, "a tab the user typed into stays loaded", state)
            check(t("pdf").isLive, "a PDF stays loaded (its position)", state)
            check(t("heardNow").isLive && !t("heardBefore").isLive, "a tab heard in the last minute stays, one heard earlier sleeps", state)
            check(t("loading").isLive && !t("loadingForever").isLive, "a loading page stays, one 'loading' for minutes sleeps", state)
            check(t("pip").isLive, "a tab in picture in picture stays", state)
            check(!t("pinned").isLive && !t("frequent").isLive, "pinned and often visited tabs sleep as before (flag off)", state)
            TabLifecycle.keepsFrequentTabs = flag
            t("loading").setLoadingForTesting(false); t("loadingForever").setLoadingForTesting(false)
            Preferences.shared.sleepTabsAfterMinutes = minutes
            controller.window?.close()
            await sleep(0.3)
        }

        /// A stay of 3 s or more on a tab is a visit; flicking through is not.
        func visitsCount() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let a = await openAbout(model, controller)
            let b = await openAbout(model, controller)
            let before = a.visits
            model.select(a); controller.showSelectedTab()
            await sleep(3.2)
            model.select(b); controller.showSelectedTab()
            check(abs(a.visits - before - 1) < 0.01, "a stay of 3 s or more on a tab counts as a visit", "\(a.visits)")
            model.select(a); controller.showSelectedTab()
            await sleep(0.3)
            model.select(b); controller.showSelectedTab()
            check(abs(a.visits - before - 1) < 0.01, "…flicking through it does not", "\(a.visits)")
            check(a.record.visits.map { abs($0 - a.visits) < 0.01 } ?? false, "…and the session keeps it")
            controller.window?.close()
            await sleep(0.3)
        }

        /// F10: a slept tab comes back at its scroll position with the text typed into its form
        /// (WebKit saves both into the session state when the page is hidden). Typing is seen by
        /// Kite's own script and protects the tab until the next navigation.
        func discardKeepsScrollAndForm() async {
            guard let server = try? SelfTestHTTPServer(route: { _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("""
                <!doctype html><meta name=viewport content="width=device-width">
                <form><input id=field name=field></form>
                <div style="height:6000px;background:linear-gradient(#fff,#888)">long</div>
                """.utf8)
                return response
            }) else { check(false, "self-test HTTP server"); return }
            let port = await server.start()
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let minutes = Preferences.shared.sleepTabsAfterMinutes
            Preferences.shared.sleepTabsAfterMinutes = 30
            let tab = model.newTab(url: URL(string: "http://127.0.0.1:\(port)/long"), select: true)
            controller.showSelectedTab()
            await waitLoaded(tab)
            await sleep(0.3)
            check(!tab.hadUserEdits, "a page nobody typed into is not protected")
            let typed = await js(tab.webView, "const i = document.getElementById('field'); i.focus(); document.execCommand('insertText', false, 'hello kite'); return i.value")
            for _ in 0..<20 where !tab.hadUserEdits { await sleep(0.1) }
            check(tab.hadUserEdits, "typing into a field protects the tab (Kite's script, trusted input only)", typed)
            _ = await js(tab.webView, "window.scrollTo(0, 1500); return scrollY")
            await sleep(1)
            let other = await openAbout(model, controller)
            await sleep(1)
            tab.lastActive = minutesAgo(4 * 60)
            TabLifecycle.shared.sweep(olderThan: nil)
            check(tab.isLive, "a tab typed into does not sleep on the clock")
            tab.discard()
            check(!tab.isLive && tab.interactionState != nil, "slept (critical pressure), its session state kept")
            model.select(tab); controller.showSelectedTab()
            await waitLoaded(tab)
            var scroll = "", value = ""
            for _ in 0..<50 {
                scroll = await js(tab.webView, "return Math.round(scrollY)")
                value = await js(tab.webView, "return document.getElementById('field')?.value ?? ''")
                if scroll == "1500", value == "hello kite" { break }
                await sleep(0.1)
            }
            check(scroll == "1500", "a slept tab comes back at its scroll position", scroll)
            check(value == "hello kite", "…with the text typed into its form", value)
            check(tab.hadUserEdits, "…and stays protected (the text it brought back is still unsaved)")
            _ = await js(tab.webView, "history.pushState({}, '', '/long?sent=1'); return 1")
            for _ in 0..<20 where tab.hadUserEdits { await sleep(0.1) }
            check(!tab.hadUserEdits, "a same-document navigation (a single-page app moved on) lifts the protection")
            tab.load(URL(string: "http://127.0.0.1:\(port)/other")!)
            await waitLoaded(tab)
            _ = await js(tab.webView, "const i = document.getElementById('field'); i.focus(); document.execCommand('insertText', false, 'x'); return 1")
            for _ in 0..<20 where !tab.hadUserEdits { await sleep(0.1) }
            tab.load(URL(string: "http://127.0.0.1:\(port)/third")!)
            await waitLoaded(tab)
            check(!tab.hadUserEdits, "…and so does a new page")
            model.close(other)
            Preferences.shared.sleepTabsAfterMinutes = minutes
            controller.window?.close()
            server.stop()
            await sleep(0.3)
        }

        /// Tier 1 compaction: a background tab idle 20+ minutes compacts in place without
        /// reloading or losing page state, and pre-warms immediately on hover/pointer approach.
        func tier1CompactionAndPrewarm() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let bg = model.newTab(url: nil, select: true)
            _ = bg.makeWebView()
            await load(bg, "https://compact.kite-selftest.example/", "<p>compact</p><script>window.keepMe = 777; let big = Array.from({length: 150000}, (_, i) => ({ i })); big = null;</script>")
            let front = model.newTab(url: URL(string: "kite://about"), select: true)
            await sleep(0.5)
            // Under 20 minutes: never compacted.
            bg.lastActive = Date().addingTimeInterval(-10 * 60)
            TabLifecycle.shared.compactIdleTabs()
            check(!bg.isCompacted, "Tier 1: a background tab idle 10 min stays uncompacted")
            // Past 20 minutes: compacted in place (stays live, front tab never compacted).
            bg.lastActive = Date().addingTimeInterval(-(TabLifecycle.compactIdleSeconds + 60))
            front.lastActive = Date().addingTimeInterval(-3600)
            TabLifecycle.shared.compactIdleTabs()
            await sleep(0.3)
            check(bg.isCompacted && bg.isLive && !front.isCompacted,
                  "Tier 1: a background tab idle 20+ min compacts in place (front tab untouched)")
            // Hovering / moving mouse toward it resumes immediately before click.
            PointerPredictor.tabHoverChanged(from: nil, to: bg)
            check(!bg.isCompacted, "Tier 1: hovering/approaching a compacted tab pre-warms it immediately")
            model.select(bg)
            controller.showSelectedTab()
            let state = await js(bg.webView, "return window.keepMe")
            check(state == "777", "Tier 1: page state is 100% intact after compaction + pre-warm (\(state))")
            controller.window?.close()
            await sleep(0.2)
        }

        /// Whether the page draws frames (a compacted web content process stays suspended: no frame
        /// comes until it is resumed).
        func drawsFrames(_ tab: Tab) async -> Bool {
            await js(tab.webView, "return await Promise.race([new Promise(r => requestAnimationFrame(() => r('frame'))), new Promise(r => setTimeout(() => r('none'), 1500))])") == "frame"
        }

        /// A compacted tab that comes on screen some other way than being selected (the second pane of
        /// a split view), or whose web content process another tab shares (a page and its popup), draws
        /// again: compaction left the whole process suspended.
        func compactedTabsComeBackOnScreen() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let front = model.newTab(url: nil, select: true)
            _ = front.makeWebView()
            await load(front, "https://front.kite-selftest.example/", "<p>front</p>")
            let partner = model.newTab(url: nil, select: false)
            _ = partner.makeWebView()
            await load(partner, "https://partner.kite-selftest.example/", "<p>partner</p>")
            controller.showSelectedTab()
            partner.lastActive = Date().addingTimeInterval(-(TabLifecycle.compactIdleSeconds + 60))
            TabLifecycle.shared.compactIdleTabs()
            await sleep(0.3)
            check(partner.isCompacted, "Tier 1 (split): the background tab compacts first")
            controller.splits.makeSplit(front, partner, focus: front)
            controller.showSelectedTab()
            await sleep(0.3)
            check(!partner.isCompacted && partner.webView?.window != nil, "Tier 1 (split): a compacted tab shown as a split pane is resumed",
                  "compacted \(partner.isCompacted), in window \(partner.webView?.window != nil)")
            check(await drawsFrames(partner), "Tier 1 (split): …and its page draws frames")
            if let group = controller.splits.groups.first { controller.splits.endSplit(group) }

            // A page and its popup (window.open: one web content process).
            let opener = model.newTab(url: nil, select: true)
            _ = opener.makeWebView()
            await load(opener, "https://opener.kite-selftest.example/", "<p>opener</p>")
            controller.showSelectedTab()
            let before = model.allTabs.count
            _ = try? await opener.webView?.evaluateJavaScript("window.open('about:blank', '_blank', 'popup'); 1")
            for _ in 0..<30 where model.allTabs.count == before { await sleep(0.1) }
            guard let popup = model.allTabs.first(where: { $0.isOpenedByPage }), let openerView = opener.webView, let popupView = popup.webView,
                  let pid = TaskManager.webProcessID(openerView), TaskManager.webProcessID(popupView) == pid else {
                check(false, "Tier 1 (shared process): a popup shares its opener's web content process")
                controller.window?.close()
                await sleep(0.2)
                return
            }
            model.select(front)
            controller.showSelectedTab()
            await sleep(0.3)
            opener.lastActive = Date().addingTimeInterval(-(TabLifecycle.compactIdleSeconds + 60))
            popup.lastActive = Date().addingTimeInterval(-5 * 60)
            TabLifecycle.shared.compactIdleTabs()
            await sleep(0.3)
            check(opener.isCompacted, "Tier 1 (shared process): the opener idle 20+ min compacts")
            model.select(popup)
            controller.showSelectedTab()
            await sleep(0.3)
            check(await drawsFrames(popup), "Tier 1 (shared process): its popup, selected, draws frames (the shared process was resumed)")
            controller.window?.close()
            await sleep(0.2)
        }
    }
}

#endif
