#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of the one settings implementation in every interface preset:
/// ⌘, opens kite://settings in a reused tab in every preset (never a window), the
/// page has the preset's look and the same sections, controls and actions
/// everywhere, sections and kite://settings/<sub-page> URLs route to the open tab,
/// every control changes its setting when driven through the page, switching preset
/// restyles open pages (settings and the other kite:// pages) live, and settings
/// from a private window / with no window open land in a normal window.
/// `-KiteSettingsShots <folder>` also saves screenshots (wide, narrow) per preset.
///
/// Run invisibly (debug app bundle, own data dir):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteSettingsSelfTest YES
/// Prints "SETTINGS SELFTEST: n passed, m failed" and quits. UserDefaults is the
/// user's real domain (-KiteDataDir only moves files): every value it changes is put back.
@MainActor
enum SettingsSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteSettingsSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        runner.saveDefaults()
        let finish = { (reason: String?) in
            runner.restoreDefaults()
            if let reason { print("  FAIL \(reason)"); runner.failed += 1 }
            print("SETTINGS SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        // Whatever happens, the user's defaults are put back: watchdog and SIGTERM.
        // (Screenshots of every category in both themes take a few minutes more.)
        let limit: Double = LaunchArguments.string("KiteSettingsShots") == nil ? 420 : 1200
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { MainActor.assumeIsolated { finish("timed out") } }
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { MainActor.assumeIsolated { finish("terminated") } }
        term.resume()
        Runner.signalSource = term
        Task { @MainActor in
            await runner.run()
            finish(nil)
        }
    }

    @MainActor private final class Runner {
        static var signalSource: DispatchSourceSignal?
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        private final class Once { var done = false }

        /// Runs JS in the page; "timeout" if the page doesn't answer within 5 s.
        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            return await withCheckedContinuation { continuation in
                let once = Once()
                webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                    guard !once.done else { return }
                    once.done = true
                    switch result {
                    case .success(let value): continuation.resume(returning: "\(value)")
                    case .failure(let error): continuation.resume(returning: "error: \(error.localizedDescription)")
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    guard !once.done else { return }
                    once.done = true
                    continuation.resume(returning: "timeout")
                }
            }
        }

        /// Until the settings page has run its script and loaded its values.
        func waitReady(_ webView: WKWebView?, _ timeout: Double = 8) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let webView, !webView.isLoading,
                   await js(webView, "return String(!!window.KiteSettings && document.querySelector('#engines').options.length > 0)") == "true" {
                    return true
                }
                await sleep(0.1)
            }
            return false
        }

        func poll(_ timeout: Double = 3, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            repeat {
                if await condition() { return true }
                await sleep(0.05)
            } while Date() < end
            return false
        }

        // MARK: Defaults (the user's real domain)

        private var saved: [String: Any] = [:]
        private var savedInterface = Preferences.shared.interface
        private var savedApproval = true
        private var touched: [String] {
            SettingsStore.keys + ["arcAppearance", "interface", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "betaUpdates",
                                  WhatsNew.seenKey, "acceptedTermsVersion", "improve.installID", Onboarding.completedKey, PerformanceMode.balancedChosenKey]
                + Predict.Counter.allCases.map(\.key)
        }
        private var domain: [String: Any] { UserDefaults.standard.persistentDomain(forName: IsolatedDefaults.domainName) ?? [:] }

        func saveDefaults() {
            let current = domain
            for key in touched { if let value = current[key] { saved[key] = value } }
            savedInterface = Preferences.shared.interface
            savedApproval = AgentAccess.shared.requireApproval
        }

        func restoreDefaults() {
            Preferences.shared.interface = savedInterface
            AgentAccess.shared.requireApproval = savedApproval
            for key in touched {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            Preferences.shared.applyAppearance()
        }

        /// A key given as a launch argument (`-agentAPIEnabled NO`) always reads back
        /// that value: check what was written instead.
        func stored(_ key: String) -> String {
            let pinned = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil
            return Self.text(pinned ? domain[key] : SettingsStore.value(key))
        }

        static func text(_ value: Any?) -> String {
            switch value {
            case let bool as Bool: return bool ? "true" : "false"
            case let number as NSNumber: return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : "\(number.intValue)"
            case let string as String: return string
            case nil: return "nil"
            default: return "\(value!)"
            }
        }

        // MARK: Run

        var baselineSections: String?
        var baselineControls: String?
        var baselineActions: String?

        /// How this run launched (before the test changes anything).
        var launchInterface: Interface?
        var launchChrome = ""

        func historyRemoval() async {
            guard AppPaths.isOverridden else { return }
            let history = HistoryStore.shared
            let marker = UUID().uuidString
            let since = Date()
            history.recordVisit(url: URL(string: "https://history.invalid/" + marker)!, title: marker)
            let ok = await withCheckedContinuation { c in history.delete(since: since) { c.resume(returning: $0) } }
            let removed = ["History.sqlite", "History.sqlite-wal"].allSatisfy { name in
                let file = AppPaths.support.appendingPathComponent(name)
                return (try? Data(contentsOf: file))?.range(of: Data(marker.utf8)) == nil
            }
            check(ok && removed, "time-range removal clears the URL from history and its write-ahead log")
        }

        func profileIsolation() async {
            guard AppPaths.isOverridden else { return }
            do {
                let profile = try Profiles.create(name: "Work")
                check((try? Profiles.create(name: " work ")) == nil, "profile names cannot share a sign-in zone")
                try Profiles.rename(profile.id, to: "Business")
                check(Profiles.registry().profiles.first { $0.id == profile.id }?.syncKey == "work",
                      "rename keeps the original sign-in zone")
                func remove() async -> Profiles.DeleteError? {
                    await withCheckedContinuation { c in Profiles.delete(profile.id) { c.resume(returning: $0) } }
                }
                let folder = ProfileContext.directory(for: profile.id)
                let fd = Darwin.open(folder.appendingPathComponent(".kite-lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                let locked = flock(fd, LOCK_EX | LOCK_NB) == 0
                let result = await remove()
                Darwin.close(fd)
                check(locked && result == .running && FileManager.default.fileExists(atPath: folder.path),
                      "a launching profile cannot be deleted before its PID file appears")
                check(await remove() == nil, "an idle profile can be deleted")
            } catch { check(false, "profile isolation: \(error)") }
        }

        func run() async {
            launchInterface = Preferences.shared.interface
            launchChrome = app.frontController?.chrome.map { String(describing: type(of: $0)) } ?? "none"
            check(SettingsStore.snapshot()[EdgeFullScreen.key] as? Bool == false, "edge-to-edge full screen defaults off")
            check(EdgeFullScreen.allowsHorizontal(topInset: 0, gap: nil)
                  && EdgeFullScreen.allowsHorizontal(topInset: 32, gap: 74)
                  && !EdgeFullScreen.allowsHorizontal(topInset: 32, gap: 200)
                  && !EdgeFullScreen.allowsHorizontal(topInset: 32, gap: nil),
                  "horizontal allows unobstructed displays and compact camera islands")
            let start = Interface.allCases[0]
            Preferences.shared.interface = start
            let browser = app.frontController ?? app.openWindow(model: BrowserModel(isPrivate: false))
            await profileIsolation()
            await historyRemoval()
            // Another internal page, to see it follow the preset live.
            let history = browser.model.newTab(url: URL(string: "kite://bookmarks"))
            browser.showSelectedTab()
            _ = await poll(8) { history.webView?.isLoading == false && history.webView?.url != nil }
            check(await poll { await self.js(history.webView, "return String(!!document.querySelector('#tree .tree-item'))") == "true" }, "bookmark folders are available")
            let keyboard = await js(history.webView, """
                const tree = document.querySelector('#tree');
                const key = value => document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: value, bubbles: true }));
                tree.firstElementChild.focus();
                key('End');
                key('Enter');
                const reading = document.activeElement.dataset.folder === 'reading-list';
                key('Home');
                key('Enter');
                return String(reading && document.activeElement === tree.firstElementChild);
                """)
            check(keyboard == "true", "bookmark folder keys reach the reading list and keep focus on return")
            if shots != nil { await pageShot(browser, history.webView, "bookmarks") }
            for (index, preset) in Interface.allCases.enumerated() {
                let next = Interface.allCases[(index + 1) % Interface.allCases.count]
                await runPreset(preset, next: next, history: history, browser: browser)
            }
            await routingChecks(browser)
            await lastSessionAndAgentChecks(browser)
            await historyChecks()
            await downloadsChecks()
            await passwordChecks()
            await autofillChecks()
            await performanceModeChecks()
            await engineChecks()
            await structureChecks()
            await whatsNewChecks()
            await resetChecks()
            staticChecks()
        }

        /// Settings ▸ History: search, select all (only what the search shows, every page of
        /// it), ↑/↓ through the results, Enter opens; ⌘Y and kite://history land here.
        func historyChecks() async {
            guard let browser = app.windows.first(where: { !$0.model.isPrivate }) else { check(false, "a browser window is open"); return }
            for i in 0..<120 { HistoryStore.shared.recordVisit(url: URL(string: "https://alpha.example/\(i)")!, title: "Alpha \(i)") }
            for i in 0..<30 { HistoryStore.shared.recordVisit(url: URL(string: "https://beta.example/\(i)")!, title: "Beta \(i)") }
            await sleep(0.5)
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            browser.showHistoryPage(nil)   // ⌘Y
            guard let tab = settingsTabs(browser).first else { check(false, "⌘Y opens Settings ▸ History"); return }
            let page = tab.webView
            check(await poll(8) { await self.js(page, "return String(KiteSettings.state().category)") == "history" }, "⌘Y opens Settings ▸ History")
            func state(_ key: String) async -> String { await js(page, "return String(KiteSettings.history().\(key))") }
            check(await poll(5) { await state("rows") == "100" }, "History shows the first 100 visits (\(await state("rows")))")
            if shots != nil { await pageShot(browser, page, "history") }
            let menu = await js(page, """
                const button = document.querySelector('#hList .icon-btn');
                button.click();
                const key = value => document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:value, bubbles:true, cancelable:true}));
                key('End');
                const last = document.activeElement === document.querySelector('.menu button:last-child');
                key('ArrowDown');
                const first = document.activeElement === document.querySelector('.menu button:first-child');
                key('Escape');
                return String(first && last && document.activeElement === button && KiteSettings.history().active === -1);
                """)
            check(menu == "true", "History action menu owns arrow keys and returns focus on Escape")
            // Search, then Select all: exactly the search's results.
            _ = await js(page, "const q = document.getElementById('hq'); q.value = 'Beta'; q.dispatchEvent(new Event('input')); return 1")
            check(await poll(4) { await state("rows") == "30" }, "searching Beta shows its 30 visits (\(await state("rows")))")
            _ = await js(page, "document.getElementById('hAll').click(); return 1")
            check(await poll(3) { await state("selected") == "30" }, "Select all selects only the 30 search results (\(await state("selected")))")
            check(await js(page, "return String(!document.querySelector('#history .clear').hidden)") == "true", "history offers a clear button for an active search")
            // No search: Select all fetches every page first.
            _ = await js(page, "const q = document.getElementById('hq'); q.value = ''; q.dispatchEvent(new Event('input')); return 1")
            check(await poll(4) { let sel = await state("selected"), rows = Int(await state("rows")) ?? 0; return sel == "0" && rows >= 100 }, "a new search clears the selection")
            _ = await js(page, "document.getElementById('hAll').click(); return 1")
            check(await poll(5) { Int(await state("selected")) ?? 0 >= 150 }, "Select all without a search selects every visit, past the first page (\(await state("selected")))")
            _ = await js(page, "document.getElementById('hAll').click(); return 1")
            // ↑/↓ move through the results; Enter opens the active one.
            let key = { (k: String) in "dispatchEvent(new KeyboardEvent('keydown', { key: '\(k)', bubbles: true })); return 1" }
            _ = await js(page, "document.activeElement.blur(); " + key("ArrowDown"))
            _ = await js(page, key("ArrowDown"))
            _ = await js(page, key("ArrowDown"))
            _ = await js(page, key("ArrowUp"))
            check(await state("active") == "1", "↓↓↓↑ moves to the second result (\(await state("active")))")
            let tabs = browser.model.allTabs.count
            _ = await js(page, "dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', metaKey: true, bubbles: true })); return 1")
            check(await poll(3) { browser.model.allTabs.count == tabs + 1 }, "⌘Enter opens the active result in a new tab")
            for tab in browser.model.allTabs where tab.url?.host == "alpha.example" || tab.url?.host == "beta.example" { browser.model.close(tab) }
            // Old links: kite://history?q=… lands on Settings ▸ History with the search.
            let old = browser.model.newTab(url: URL(string: "kite://history?q=Beta"))
            browser.showSelectedTab()
            check(await poll(5) { old.webView?.url?.host == "settings" && old.webView?.url?.fragment == "history" }, "kite://history lands on Settings ▸ History")
            check(await poll(5) { await self.js(old.webView, "return String(KiteSettings.history().query)") == "Beta" }, "…keeping its search")
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            if browser.model.contains(old) { browser.model.close(old) }
        }

        /// Settings ▸ Downloads (what kite://downloads was): ⌥⌘L and kite://downloads land
        /// there, ⌘Y / ⌥⌘L / the History | Downloads switch flip the same tab between the two pages,
        /// the list acts on the item it shows, a private window lists only its own downloads (in its
        /// own settings tab), and no other kite:// page may list downloads.
        func downloadsChecks() async {
            guard let browser = app.windows.first(where: { !$0.model.isPrivate }) else { check(false, "a browser window is open"); return }
            func fake(_ name: String, isPrivate: Bool, error: String? = nil) -> DownloadManager.Item {
                let item = DownloadManager.Item(download: nil, isPrivate: isPrivate, agentVisible: false)
                item.filename = name
                item.failed = true
                item.failureMessage = error
                DownloadManager.shared.insertForTesting(item)
                return item
            }
            let kept = fake("kite-selftest-kept.zip", isPrivate: false, error: "Network error")
            let doomed = fake("kite-selftest-remove.zip", isPrivate: false)
            let secret = fake("kite-selftest-private.zip", isPrivate: true)
            defer { for item in [kept, doomed, secret] { DownloadManager.shared.remove(item) } }

            for tab in settingsTabs(browser) { browser.model.close(tab) }
            browser.showDownloadsPage(nil)   // ⌥⌘L
            guard let tab = settingsTabs(browser).first else { check(false, "⌥⌘L opens Settings ▸ Downloads"); return }
            browser.showSelectedTab()
            let page = tab.webView
            let place = "const s = KiteSettings.state(); return [s.category, s.visible.join('+')].join(' ')"
            let onDownloads = "downloads downloads", onHistory = "history history"
            check(await poll(8) { await self.js(page, place) == onDownloads },
                  "⌥⌘L opens Settings ▸ Downloads (\(await js(page, place)))")
            let names = "return [...document.querySelectorAll('#dList .drow .dname')].map(e => e.textContent).join(',')"
            check(await poll(4) { await self.js(page, names).contains("kite-selftest-kept.zip") }, "Downloads lists the window's downloads (\(await js(page, names)))")
            check(!(await js(page, names)).contains("kite-selftest-private.zip"), "…never a private window's in a normal window")
            let failed = await js(page, "const r = [...document.querySelectorAll('#dList .drow')].find(e => e.textContent.includes('kite-selftest-kept.zip')); return r ? r.querySelector('.dtag').textContent + '|' + r.querySelector('.dstatus').textContent : 'none'")
            check(failed == "Failed|Network error", "a failed download says so, and why (\(failed))")
            check(await js(page, "return document.title") == "Settings - Downloads", "the tab is titled Settings - Downloads")
            if shots != nil { await pageShot(browser, page, "downloads") }
            // ⌘Y, ⌥⌘L and the switch above the two pages flip the same tab.
            browser.showHistoryPage(nil)
            check(await poll(3) { await self.js(page, place) == onHistory } && settingsTabs(browser).count == 1, "⌘Y switches the settings tab to History")
            browser.showDownloadsPage(nil)
            check(await poll(3) { await self.js(page, place) == onDownloads } && settingsTabs(browser).count == 1, "⌥⌘L switches the same tab back to Downloads")
            _ = await js(page, "document.querySelector('#nav [data-cat=history]').click(); return 1")
            check(await poll(3) { await self.js(page, place) == onHistory }, "the History item in the navigation shows History")
            _ = await js(page, "document.querySelector('#nav [data-cat=downloads]').click(); return 1")
            check(await poll(3) { await self.js(page, place) == onDownloads }, "…and the Downloads item, under History, shows Downloads")
            let order = "return [...document.querySelectorAll('#nav [data-cat]')].map(a => a.dataset.cat).slice(-4).join(',')"
            check(await js(page, order) == "history,downloads,whatsNew,about", "Downloads sits right under History, then What’s new and About (\(await js(page, order)))")
            // Remove from list: the download that row shows.
            _ = await js(page, "[...document.querySelectorAll('#dList .drow')].find(e => e.textContent.includes('kite-selftest-remove.zip')).querySelector('[aria-label=\"Remove from list\"]').click(); return 1")
            check(await poll(3) { !DownloadManager.shared.items.contains { $0 === doomed } } && DownloadManager.shared.items.contains { $0 === kept },
                  "Remove from list removes that download")
            check(await poll(3) { !(await self.js(page, names)).contains("kite-selftest-remove.zip") }, "…and the list follows")
            // Old links and bookmarks: kite://downloads lands on Settings ▸ Downloads.
            let old = browser.model.newTab(url: URL(string: "kite://downloads"))
            browser.showSelectedTab()
            check(await poll(5) { old.webView?.url?.host == "settings" && old.webView?.url?.fragment == "downloads" }, "kite://downloads lands on Settings ▸ Downloads")
            check(await poll(5) { await self.js(old.webView, place) == onDownloads }, "…showing the downloads")
            if browser.model.contains(old) { browser.model.close(old) }
            // Only the settings page lists or acts on downloads.
            let about = browser.model.newTab(url: URL(string: "kite://about"))
            browser.showSelectedTab()
            _ = await poll(5) { about.webView?.isLoading == false && about.webView?.url?.host == "about" }
            let refused = await js(about.webView, "try { await kite.call('downloads.list'); return 'listed' } catch (e) { return 'refused' }")
            check(refused == "refused", "another kite:// page can't list downloads (\(refused))")
            browser.model.close(about)
            for tab in settingsTabs(browser) { browser.model.close(tab) }

            // A private window: its own downloads, in its own settings tab (as kite://downloads was).
            let incognito = app.openWindow(model: BrowserModel(isPrivate: true))
            incognito.openNewTabPage()
            let normalTabs = settingsTabs(browser).count
            incognito.showDownloadsPage(nil)
            incognito.showSelectedTab()
            let own = settingsTabs(incognito).first?.webView
            check(own != nil && settingsTabs(browser).count == normalTabs, "⌥⌘L in a private window opens Downloads in that window")
            check(await poll(5) { await self.js(own, names).contains("kite-selftest-private.zip") }, "…listing its own downloads (\(await js(own, names)))")
            check(!(await js(own, names)).contains("kite-selftest-kept.zip"), "…and never the normal ones")
            incognito.window?.close()
            await sleep(0.2)
        }

        /// Settings ▸ Passwords & autofill (`-KitePasswordStore memory`): the list, showing and adding a
        /// password, a shown one forgotten on leaving, and kite://passwords landing here.
        func passwordChecks() async {
            guard PasswordStore.shared.isMemory, let browser = app.windows.first(where: { !$0.model.isPrivate }) else { return }
            let seeds = [("https://accounts.google.com", "ada@example.com", "Kite-flies-9000!"), ("https://www.amazon.com", "ada@example.com", "abc123"),
                         ("https://github.com", "ada", "x"), ("https://github.com", "ada-work", "y"), ("http://old.example", "<img src=x onerror=alert(1)>", "z")]
            PasswordStore.shared.save(seeds.compactMap { seed in SiteOrigin(string: seed.0).map { (Login(origin: $0, username: seed.1), seed.2) } })
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            browser.openInternal("passwords")
            let page = settingsTabs(browser).first?.webView
            let count = "return String(document.querySelectorAll('.pw-item').length)"
            check(await poll(8) { await self.js(page, count) == "5" }, "Settings ▸ Passwords & autofill lists every account (\(await js(page, count)))")
            check(await js(page, "return String(document.querySelectorAll('#pw img[src=x]').length)") == "0", "a user name is never markup")
            _ = await js(page, "[...document.querySelectorAll('.pw-item')].find(e => e.textContent.includes('Google')).click(); document.querySelector('[aria-label=\"Show password\"]').click(); return 1")
            let secret = "return document.querySelector('.v.secret')?.textContent || ''"
            check(await poll(3) { await self.js(page, secret) == "Kite-flies-9000!" }, "Show password shows it")
            if shots != nil { await pageShot(browser, page, "passwords-shown") }
            _ = await js(page, "KiteSettings.select('about'); KiteSettings.select('passwords'); return 1")
            check(await js(page, secret).isEmpty, "leaving Passwords forgets a shown password")
            _ = await js(page, """
                document.querySelector('#pwAdd').click(); await new Promise(r => setTimeout(r, 100));
                const f = document.querySelectorAll('dialog .input'); f[0].value = 'new.example'; f[1].value = 'bob'; f[2].value = 'pw';
                document.querySelector('dialog .btn.primary').click(); return 1
                """)
            check(await poll(3) { await self.js(page, count) == "6" } && PasswordStore.shared.logins.contains { $0.username == "bob" }, "Add saves a password")
            _ = await js(page, "const q = document.querySelector('#pwq'); q.value = 'github'; q.dispatchEvent(new Event('input')); return 1")
            check(await js(page, count) == "2", "searching shows the matching accounts")
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            let old = browser.model.newTab(url: URL(string: "kite://passwords"))
            browser.showSelectedTab()
            check(await poll(5) { old.webView?.url?.host == "settings" && old.webView?.url?.fragment == "passwords" }, "kite://passwords lands on Settings ▸ Passwords & autofill")
            for tab in settingsTabs(browser) { browser.model.close(tab) }
        }

        /// Addresses and cards in Settings ▸ Passwords & autofill: adding, refusing a mistyped card number, never showing a saved one.
        func autofillChecks() async {
            guard PasswordStore.shared.isMemory, let browser = app.windows.first(where: { !$0.model.isPrivate }) else { return }
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            browser.openSettings(section: "autofill")
            let page = settingsTabs(browser).first?.webView
            check(await poll(8) { await self.js(page, "return String(KiteSettings.state().category + ' ' + location.hash)") == "passwords #autofill" }, "addresses and cards open in Settings ▸ Passwords & autofill")
            let fill = { (button: String, values: [String]) in """
                document.querySelector('dialog')?.close(); document.querySelector('\(button)').click(); await new Promise(r => setTimeout(r, 100));
                const f = document.querySelectorAll('dialog .input'); \(values.enumerated().map { "f[\($0.offset)].value = '\($0.element)';" }.joined()) return 1
                """ }
            let save = "document.querySelector('dialog .btn.primary').click(); await new Promise(r => setTimeout(r, 300)); return document.querySelector('dialog .err')?.textContent || ''"
            _ = await js(page, "await new Promise(r => setTimeout(r, 400)); return 1")
            _ = await js(page, fill("#afAddAddress", ["Ada", "Lovelace", "", "12 St James Square", "SW1Y 4JH", "London", "", "GB", "+44 20 7946 0000", "ada@example.com"]))
            if shots != nil { await pageShot(browser, page, "autofill-dialog") }
            _ = await js(page, save)
            check(await poll(3) { AutofillStore.shared.addresses.contains { $0.city == "London" && $0.country == "GB" } }, "Add address saves it")
            _ = await js(page, fill("#afAddCard", ["4242 4242 4242 4241", "Ada Lovelace", "4", "2031"]))
            let refused = await js(page, save)
            check(refused.contains("card number") && AutofillStore.shared.cards.isEmpty, "a mistyped card number is refused")
            _ = await js(page, "document.querySelector('dialog .input').value = '4242 4242 4242 4242'; return 1")
            _ = await js(page, save)
            check(await poll(3) { AutofillStore.shared.cards.first?.expiry == "04/31" }, "Add card saves it")
            let listed = await poll(3) { await self.js(page, "return document.querySelector('#afCards').textContent").contains("4242") }
            let leaked = await js(page, "return document.documentElement.outerHTML + [...document.querySelectorAll('input')].map(i => i.value)").contains("42424242")
            check(listed && !leaked, "the list shows the last four digits only")
            if shots != nil { await pageShot(browser, page, "autofill") }
            for tab in settingsTabs(browser) { browser.model.close(tab) }
        }

        // MARK: Performance mode (docs/predictive-preload.md)

        private final class Count: @unchecked Sendable { var value = 0 }

        /// Settings ▸ Performance ▸ Performance mode: the value (settings_get / settings_set), the
        /// control at the top of the section, the status line, Reset what Kite learned (asks
        /// first), and Clear Browsing Data ▸ History forgetting what was learned too.
        func performanceModeChecks() async {
            let posts = Count()
            let observer = NotificationCenter.default.addObserver(forName: .performanceModeDidChange, object: nil, queue: nil) { _ in posts.value += 1 }
            defer { NotificationCenter.default.removeObserver(observer) }
            check(SettingsStore.keys.contains(PerformanceMode.defaultsKey) && SettingsStore.snapshot()["predictStats"] is [String: Int],
                  "performanceMode is a setting, and settings.get has the preloading counts")
            for mode in PerformanceMode.allCases {
                let before = posts.value, changes = Preferences.shared.performanceMode != mode
                let ok = SettingsStore.set("performanceMode", mode.rawValue)
                check(ok && SettingsStore.value("performanceMode") as? String == mode.rawValue && Preferences.shared.performanceMode == mode
                      && UserDefaults.standard.string(forKey: PerformanceMode.defaultsKey) == mode.rawValue && posts.value == before + (changes ? 1 : 0),
                      "performanceMode \(mode.rawValue) round-trips\(changes ? " and is announced" : "")")
            }
            let before = posts.value
            check(!SettingsStore.set("performanceMode", "turbo") && !SettingsStore.set("performanceMode", 2) && !SettingsStore.set("performanceMode", nil)
                  && !SettingsStore.set("performanceMode", "aggressive")
                  && Preferences.shared.performanceMode == .performance && posts.value == before,
                  "invalid performance modes (also the retired Aggressive) are refused and change nothing")
            // Balanced, once chosen, stays Balanced.
            SettingsStore.set("performanceMode", "balanced")
            check(Preferences.shared.performanceMode == .balanced && UserDefaults.standard.bool(forKey: PerformanceMode.balancedChosenKey)
                  && UserDefaults.standard.string(forKey: PerformanceMode.defaultsKey) == "balanced",
                  "Balanced is a mode of its own, kept as \"balanced\"")
            // A mode stored by an older Kite reads as Performance and is rewritten as such: "aggressive", and "balanced" never
            // chosen in this Kite (the preloading mode retired on Dec 6).
            UserDefaults.standard.removeObject(forKey: PerformanceMode.balancedChosenKey)
            for legacy in ["balanced", "aggressive"] {
                UserDefaults.standard.set(legacy, forKey: PerformanceMode.defaultsKey)
                check(Preferences.shared.performanceMode == .performance && SettingsStore.value("performanceMode") as? String == "performance"
                      && UserDefaults.standard.string(forKey: PerformanceMode.defaultsKey) == "performance",
                      "a stored \"\(legacy)\" from an older Kite reads as Performance and is migrated")
            }

            guard let browser = app.windows.first(where: { !$0.model.isPrivate }) else { check(false, "a browser window is open"); return }
            Settings.open(section: "performance", from: browser)
            guard let tab = settingsTabs(browser).first, await waitReady(tab.webView) else { check(false, "Settings ▸ Performance opens"); return }
            let page = tab.webView
            check(await poll(3) { await self.js(page, "return String(KiteSettings.state().category)") == "performance" }, "Settings ▸ Performance is shown")
            let top = await js(page, """
                const items = [...document.querySelectorAll('#performance .group > *')];
                return [items[0].matches('.radios') && items[0].querySelectorAll('.segmented [data-key=performanceMode]').length,
                  !!document.querySelector('#tabBehavior [data-key=sleepTabsAfterMinutes]'),
                  [...items[0].querySelectorAll('.segmented label')].map(t => t.textContent).join('/')].join(',')
                """)
            check(top == "3,true,Efficiency/Balanced/Performance", "Performance mode is the first control, a 3-way segmented control; Put inactive tabs to sleep is in Tabs and spaces (\(top))")
            let privacy = await js(page, "return document.querySelector('#performance .radios .rlabel .desc').textContent")
            check(privacy.contains("before you open it") && privacy.contains("stays on this Mac") && privacy.contains("private windows"),
                  "the privacy line sits with the control")
            // The page shows a value set elsewhere, and changes it.
            SettingsStore.set("performanceMode", "efficiency")
            _ = await js(page, "await load(); return 1")
            check(await js(page, Self.readScript("performanceMode")) == "efficiency", "the page shows the current mode (Efficiency)")
            _ = await js(page, "document.querySelector('input[data-key=performanceMode][value=performance]').click(); return 1")
            check(await poll(3) { Preferences.shared.performanceMode == .performance }, "choosing Performance on the page sets it")
            _ = await js(page, "document.querySelector('input[data-key=performanceMode][value=balanced]').click(); return 1")
            check(await poll(3) { Preferences.shared.performanceMode == .balanced }, "choosing Balanced on the page sets it")
            SettingsStore.set("performanceMode", "performance")

            // The status line: hidden in Efficiency, "No preloads yet" at zero, ratios otherwise (never "of 0").
            let line = "return (r => r && r.offsetParent ? document.getElementById('predictStats').textContent : 'hidden')(document.getElementById('predictStatsRow'))"
            let counts = { (pages: Int, pagesUsed: Int, tabs: Int, tabsUsed: Int) in
                for (counter, value) in [(Predict.Counter.pagesPreloaded, pages), (.pagesUsed, pagesUsed), (.tabsPreloaded, tabs), (.tabsUsed, tabsUsed)] {
                    UserDefaults.standard.set(value, forKey: counter.key)
                }
            }
            counts(0, 0, 0, 0)
            _ = await js(page, "await load(); return 1")
            check(await js(page, line) == "No preloads yet", "status line at zero: No preloads yet (\(await js(page, line)))")
            counts(58, 41, 15, 12)
            _ = await js(page, "await load(); return 1")
            check(await js(page, line) == "53 of 73 preloads used", "status line counts pages and tabs together (\(await js(page, line)))")
            check(await js(page, "return document.getElementById('preloadShare').textContent") == "73%", "preload usage percentage")
            let summary = await js(page, """
                applyPredict({performanceMode:'performance', predictStats:{pagesPreloaded:3, pagesUsed:1, tabsPreloaded:2, tabsUsed:1,
                  navigations:4, covered:1, taken:2, ready:1, headStartMS:420, wastedMS:3000}});
                document.querySelector('#preloadDetails summary').click();
                return [...document.querySelectorAll('#preloadDetails dd')].filter(e => e.offsetParent).map(e => e.textContent).join('|')
                """)
            check(summary == "1 of 3|1 of 2|25%|50%|210 ms|3 s", "breakdown keeps each denominator (\(summary))")
            counts(0, 3, 1, 1)
            _ = await js(page, "await load(); return 1")
            check(await js(page, line) == "1 of 1 preload used", "status line: used never counts more than was loaded, per part (\(await js(page, line)))")
            SettingsStore.set("performanceMode", "efficiency")
            _ = await js(page, "await load(); return 1")
            check(await js(page, line) == "hidden", "no status line in Efficiency")
            SettingsStore.set("performanceMode", "balanced")
            _ = await js(page, "await load(); return 1")
            check(await js(page, line) == "hidden", "no status line in Balanced")

            // The settings search finds it.
            var missed: [String] = []
            for word in ["speed", "fast", "preload", "prerender", "predict", "battery", "memory", "efficiency", "balanced", "performance", "mouse"] {
                _ = await js(page, "const q = document.getElementById('q'); q.value = '\(word)'; q.dispatchEvent(new Event('input')); return 1")
                let found = await poll(2) { await self.js(page, "const r = document.querySelector('#performance .radios'); return String(!!r.offsetParent && !r.hidden)") == "true" }
                if !found { missed.append(word) }
            }
            _ = await js(page, "const q = document.getElementById('q'); q.value = ''; q.dispatchEvent(new Event('input')); return 1")
            check(missed.isEmpty, "the settings search finds Performance mode (missed \(missed))")

            // Forgetting deletes files: only ever in this run's own data folder.
            guard AppPaths.isOverridden, Predict.directory.path.hasPrefix(AppPaths.support.path) else {
                check(false, "a -KiteDataDir run (forget checks skipped: they would delete real data)"); return
            }
            let learned = Predict.directory.appendingPathComponent("selftest-weights.bin")
            let plant = {
                try? Data([1, 2, 3]).write(to: learned)
                counts(5, 4, 3, 2)
            }
            let forgotten = { !FileManager.default.fileExists(atPath: learned.path) && Predict.Counter.allCases.allSatisfy { UserDefaults.standard.object(forKey: $0.key) == nil } }
            // Reset what Kite learned: asks first; Cancel keeps everything.
            plant()
            let openDialog = "document.querySelector('[data-action=resetPredict]').click(); await new Promise(r => setTimeout(r, 100)); return String(!!document.querySelector('dialog[open]'))"
            check(await js(page, openDialog) == "true", "Reset what Kite learned asks first")
            _ = await js(page, "document.querySelector('dialog[open] button[type=button]').click(); return 1")
            check(await poll { await self.js(page, "return String(!document.querySelector('dialog[open]'))") == "true" }, "Cancel dismisses reset")
            check(FileManager.default.fileExists(atPath: learned.path) && UserDefaults.standard.integer(forKey: Predict.Counter.pagesPreloaded.key) == 5,
                  "Cancel keeps what was learned")
            _ = await js(page, openDialog)
            _ = await js(page, "document.querySelector('dialog[open] button[value=ok]').click(); return 1")
            check(await poll(3) { forgotten() }, "Reset deletes the learned files and the counts")
            // Only Kite's settings page may ask for it.
            let other = browser.model.newTab(url: URL(string: "kite://about"))
            _ = await poll(5) { other.webView?.isLoading == false && other.webView?.url?.host == "about" }
            plant()
            let refused = await js(other.webView, "try { await kite.call('predict.forget'); return 'allowed' } catch (e) { return String(e.message || e) }")
            check(refused.contains("forbidden") && !forgotten(), "another Kite page can't make it forget (\(refused))")
            browser.model.close(other)
            // Clear Browsing Data: cookies and cache alone keep it; History forgets it.
            let clear = { (args: [String: Any]) async in
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    _ = FeatureBridge.handle("browsingData.clear", args, controller: browser, webView: nil) { _, _ in done.resume() }
                }
            }
            await clear(["cache": true, "hours": 1])
            check(!forgotten() && FileManager.default.fileExists(atPath: learned.path), "clearing only the cache keeps what was learned")
            await clear(["history": true, "hours": 1])
            check(forgotten(), "Clear Browsing Data ▸ History forgets what was learned")

            // Screenshots of the section (-KiteSettingsShots), Performance with counts, plus About and its neighboring support link.
            if shots != nil {
                SettingsStore.set("performanceMode", "performance")
                counts(58, 41, 15, 12)
                let appearance = NSApp.appearance
                for look in [NSAppearance.Name.aqua, .darkAqua] {
                    NSApp.appearance = NSAppearance(named: look)
                    _ = await js(page, "await load(); document.querySelector('.toast')?.remove(); KiteSettings.select('performance'); document.querySelector('#preloadDetails').open = true; return 1")
                    await pageShot(browser, page, "performance-\(look == .aqua ? "light" : "dark")")
                    _ = await js(page, "KiteSettings.select('about'); return 1")
                    await pageShot(browser, page, "about-\(look == .aqua ? "light" : "dark")")
                    _ = await js(page, "KiteSettings.select('passwords'); return 1")
                    await sleep(0.5)
                    await pageShot(browser, page, "passwords-\(look == .aqua ? "light" : "dark")")
                    _ = await js(page, "document.querySelector('#passwordOptions').scrollIntoView(); return 1")
                    await pageShot(browser, page, "password-options-\(look == .aqua ? "light" : "dark")")
                    // Keyboard shortcuts: the list (one changed), a key that collides (Swap / Cancel), recording.
                    let theme = look == .aqua ? "light" : "dark"
                    Shortcuts.replaceAll(["duplicateTab": "⌥⇧⌘K"])
                    _ = await js(page, "KiteSettings.select('shortcuts'); await new Promise(r => setTimeout(r, 400)); return 1")
                    await pageShot(browser, page, "shortcuts-\(theme)")
                    _ = await js(page, """
                        document.querySelector('.sc-row[data-id=closeTab] .sc-keys').click();
                        await new Promise(r => setTimeout(r, 100));
                        dispatchEvent(new CustomEvent('kite:shortcutKey', { detail: { id: 'closeTab', keys: '⌘R', parts: ['⌘', 'R'] } }));
                        await new Promise(r => setTimeout(r, 300)); return 1
                        """)
                    await pageShot(browser, page, "shortcuts-conflict-\(theme)")
                    _ = await js(page, "document.querySelector('.sc-row[data-id=newTab] .sc-keys').click(); await new Promise(r => setTimeout(r, 200)); return 1")
                    await pageShot(browser, page, "shortcuts-recording-\(theme)")
                    ShortcutRecorder.stop()
                    _ = await js(page, "KiteSettings.select('about'); return 1")
                    Shortcuts.replaceAll([String: String]())
                }
                NSApp.appearance = appearance
            }
            for tab in settingsTabs(browser) { browser.model.close(tab) }
        }

        /// Several saved windows: the front one opens at once, the others right after, behind it and in the
        /// session's order, and the session is whole at every moment.
        func windowRestoreChecks(theme: SpaceTheme) async {
            func records() -> [WindowRecord] {
                (0..<4).map { index in
                    let tab = TabRecord(id: UUID(), kind: .normal, url: URL(string: "kite://about?window=\(index)"), homeURL: nil, title: "W\(index)", state: nil, lastActive: nil)
                    let space = SpaceRecord(id: UUID(), name: "Space", icon: "", theme: theme, pinned: [], tabs: [tab], selected: tab.id)
                    return WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: "{{0, 0}, {\(800 + 20 * index), 600}}")
                }
            }
            let before = app.windows.count, saved = app.sessionWindows.count   // (the test itself saves no session)
            func restoredIDs() -> [UUID?] { app.windows.dropFirst(before).map { $0.model.allTabs.first?.id } }
            func savedIDs() -> [UUID?] { app.sessionWindows.dropFirst(saved).map { $0.allTabs.first?.id } }
            func wait() async { for _ in 0..<100 where !app.unrestored.isEmpty { await sleep(0.05) } }

            var windows = records(), ids = windows.map { $0.allTabs.first?.id }
            app.restore(windows)
            check(restoredIDs() == [ids[3]], "restoring four windows opens the front one first")
            check(savedIDs() == ids, "a save (or quit) before the others are back keeps all four, in order")
            // (Which window is in front isn't checked here: off every display, the window server's stacking
            // order isn't reliable. Links opened meanwhile: launched with a link and quit at once, it was in the front window.)
            await wait()
            check(restoredIDs() == ids && savedIDs() == ids, "then the others, in the session's order")
            let restored = app.windows.dropFirst(before).map(\.window)
            check(restored.map { $0?.frame.width } == [800, 820, 840, 860], "each with its own size")
            for controller in app.windows.dropFirst(before) { controller.close() }
            await sleep(0.3)

            windows = records(); ids = windows.map { $0.allTabs.first?.id }
            app.restore(windows)
            app.windows.last?.close()
            check(restoredIDs() == Array(ids.dropLast()) && savedIDs() == Array(ids.dropLast()), "closing the front window at once leaves the other three")
            for controller in app.windows.dropFirst(before) { controller.close() }
            await sleep(0.3)
            check(app.windows.count == before && app.unrestored.isEmpty, "nothing of them is left")
        }

        /// Reopen All Windows from Last Session, the restore bar, the agent bar's
        /// Don't Show Again and See Activity, the AI agents menu, the activity list.
        func lastSessionAndAgentChecks(_ stale: BrowserWindowController) async {
            // Interface switches rebuild the window controllers: use the current one.
            guard let browser = app.windows.first(where: { !$0.model.isPrivate }) else { check(false, "a browser window is open"); return }
            // A last session with one window of two tabs that aren't open now.
            let ids = [UUID(), UUID()]
            let tabs = ids.enumerated().map { index, id in
                TabRecord(id: id, kind: .normal, url: URL(string: "kite://about?last=\(index)"), homeURL: nil, title: "Last \(index)", state: nil, lastActive: nil)
            }
            let space = SpaceRecord(id: UUID(), name: "Space", icon: "", theme: browser.model.currentSpace.theme, pinned: [], tabs: tabs, selected: ids[0])
            let record = SessionRecord(windows: [WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil)])
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try? encoder.encode(record).write(to: SessionStore.lastSessionURL, options: .atomic)
            check(app.lastSessionTabCount == 2, "the last session's tabs that aren't open are offered (\(app.lastSessionTabCount))")
            let reopenItem = NSMenuItem(title: "Reopen All Windows from Last Session", action: #selector(AppDelegate.reopenLastSession(_:)), keyEquivalent: "")
            check(app.validateMenuItem(reopenItem), "History ▸ Reopen All Windows from Last Session is enabled")
            SessionRestoreBar.show(in: browser, tabs: app.lastSessionTabCount)
            check(browser.webContainer.infobar is SessionRestoreBar, "the restore bar shows")
            let before = app.windows.count
            let restoreButton = (browser.webContainer.infobar?.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Restore" })
            restoreButton?.performClick(nil)
            let reopened = app.windows.dropFirst(before).first
            check(app.windows.count == before + 1 && Set(reopened?.model.allTabs.map(\.id) ?? []) == Set(ids),
                  "one click on Restore reopens the last session's window with its tabs")
            check(!(browser.webContainer.infobar is SessionRestoreBar), "the restore bar goes away after restoring")
            check(app.lastSessionTabCount == 0 && !app.validateMenuItem(reopenItem), "nothing more to reopen once it's open")
            reopened?.close()
            await sleep(0.3)
            check(app.lastSessionTabCount == 2, "closing that window again makes it reopenable")
            try? FileManager.default.removeItem(at: SessionStore.lastSessionURL)
            await windowRestoreChecks(theme: browser.model.currentSpace.theme)

            // The agent bar: Don't Show Again turns it off (and the menu turns it back on).
            Preferences.shared.agentNotice = true
            AgentIndicator.show(browser, clients: ["Test Agent"])
            let bar = browser.webContainer.infobar
            let buttons = bar?.subviews.compactMap { ($0 as? NSButton)?.title } ?? []
            check(buttons.contains("Don’t Show Again") && buttons.contains("See Activity") && buttons.contains("Stop"),
                  "the agent bar has Don’t Show Again, See Activity and Stop (\(buttons))")
            (bar?.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Don’t Show Again" })?.performClick(nil)
            check(!Preferences.shared.agentNotice && !(browser.webContainer.infobar is AgentInfobar),
                  "Don’t Show Again hides the bar and remembers it")
            let menu = AppMenu.build(controller: browser)
            let agents = menu.items.first { $0.title == "AI agents" }?.submenu
            let titles = agents?.items.map(\.title) ?? []
            check(titles.contains("Show agents’ tabs") && titles.contains("Agent activity") && titles.contains("Show a bar while agents work"),
                  "☰ ▸ AI agents: agents’ tabs, activity, the bar (\(titles))")
            (agents?.items.first { $0.title == "Show a bar while agents work" } as? ClosureMenuItem)?.fire()
            check(Preferences.shared.agentNotice, "the menu turns the bar back on")
            AgentIndicator.hide(browser)

            // Activity: tool and site only, never typed text.
            AgentActivity.record(client: "Test Agent", tool: "navigate", arguments: ["url": "https://example.com/x"], failed: false)
            AgentActivity.record(client: "Test Agent", tool: "type", arguments: ["text": "hunter2-secret"], failed: false)
            let json = AgentActivity.json()
            check(json.first?["tool"] as? String == "type" && json.dropFirst().first?["site"] as? String == "example.com"
                  && !"\(json)".contains("hunter2"), "agent activity keeps tool and site, never typed text")
            AgentActivity.showPage(from: browser)
            let page = settingsTabs(browser).first?.webView
            let listed = await poll(5) { await self.js(page, "return document.getElementById('agentActivity')?.textContent || ''").contains("Test Agent") }
            check(listed, "Settings ▸ AI agents lists the activity")
        }

        // MARK: Browser engine

        @MainActor final class InstallRecorder {
            var states: [EngineInstaller.State] = []
            var observer: NSObjectProtocol?
        }

        /// A fake engine zip shaped like Ardia's (`Ardia.app/Contents/Frameworks/Chromium Framework.framework/…`
        /// with many small files, plus uBlock): it downloads, passes its checksum and unpacks like the real one,
        /// then fails the signature check (it isn't Ardia's). Random bytes, so the zip is as big as its files.
        func fakeEngineZip(in folder: URL) -> URL? {
            let fm = FileManager.default
            let app = folder.appendingPathComponent("stage/Ardia.app/Contents", isDirectory: true)
            let framework = app.appendingPathComponent("Frameworks/\(EngineStore.frameworkName)", isDirectory: true)
            let payload = framework.appendingPathComponent("Versions/A/Payload", isDirectory: true)
            let ublock = app.appendingPathComponent("Resources/Extensions/ublock", isDirectory: true)
            do {
                try fm.createDirectory(at: payload, withIntermediateDirectories: true)
                try fm.createDirectory(at: framework.appendingPathComponent("Resources"), withIntermediateDirectories: true)
                try fm.createDirectory(at: ublock, withIntermediateDirectories: true)
                try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>org.kite.fake-engine</string></dict></plist>".utf8)
                    .write(to: framework.appendingPathComponent("Resources/Info.plist"))
                try Data("{\"name\": \"uBlock Origin\"}".utf8).write(to: ublock.appendingPathComponent("manifest.json"))
                var generator = SystemRandomNumberGenerator()
                for index in 0..<1500 {
                    let bytes = (0..<512).map { _ in generator.next() as UInt64 }
                    try bytes.withUnsafeBytes { Data($0) }.write(to: payload.appendingPathComponent("part-\(index).bin"))
                }
            } catch { return nil }
            let zip = folder.appendingPathComponent("Ardia.zip")
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-c", "-k", "--keepParent", folder.appendingPathComponent("stage/Ardia.app").path, zip.path]
            guard (try? ditto.run()) != nil else { return nil }
            ditto.waitUntilExit()
            return ditto.terminationStatus == 0 ? zip : nil
        }

        /// Settings ▸ Browser engine is inline (no sub-page), and an install shows the installer's real progress:
        /// a fake engine from a loopback server (never the network) through a test release feed, the download's
        /// percent and size, another tab in front, the page reopened mid-download, Cancel, then the full run
        /// (checksum, unpack with its file count, signature) ending in the signature failure shown in place with
        /// Try again.
        func engineChecks() async {
            guard let (browser, page) = await openSettingsPage("engine") else { check(false, "settings open on Browser engine"); return }
            let installer = EngineInstaller.shared
            func engine(_ key: String) async -> String { await js(page, "return String(KiteSettings.engine().\(key))") }
            /// Several of the page's engine values at once, joined with "|".
            func engines(_ keys: String) async -> String {
                await js(page, "const e = KiteSettings.engine(); return '\(keys)'.split(',').map(k => String(e[k])).join('|')")
            }
            let shape = await js(page, """
                const e = KiteSettings.engine();
                return [KiteSettings.state().category, e.modes, !!document.querySelector('[data-action=engine]'), !!document.querySelector('#engineRow').offsetParent,
                        !!document.querySelector('#engineAddSite').offsetParent, e.streaming > 0, document.getElementById('subpage').hidden].join(',')
                """)
            check(shape == "engine,3,false,true,true,true,true", "Browser engine shows its modes, install row, sites and streaming list inline, no sub-page (\(shape))")
            check(await poll(3) { await engines("title,install,bar") == "Not installed|Download|false" },
                  "no engine: Not installed, with Download (\(await engines("title,install,bar")))")
            if shots != nil { await pageShot(browser, page, "engine-idle") }
            // Only the settings page may drive the installer.
            let other = browser.model.newTab(url: URL(string: "kite://about"))
            _ = await poll(5) { other.webView?.isLoading == false && other.webView?.url?.host == "about" }
            let refused = await js(other.webView, "try { await kite.call('engine.install'); return 'allowed' } catch (e) { return String(e.message || e) }")
            check(refused.contains("forbidden") && !installer.isBusy, "another Kite page can’t start the engine install (\(refused))")
            browser.model.close(other)
            if let settings = settingsTabs(browser).first { browser.model.select(settings) }
            browser.showSelectedTab()

            let fm = FileManager.default
            let scratch = fm.temporaryDirectory.appendingPathComponent("kite-engine-progress-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: scratch) }
            guard let zip = fakeEngineZip(in: scratch), let body = try? Data(contentsOf: zip) else { check(false, "fake engine zip made"); return }
            let size = Int64(body.count)
            let version = "0.0.7", name = EngineRelease.assetName(for: version)
            // 32 KB every 15 ms: a few seconds for the download, so the page can be checked during it.
            guard let server = try? SelfTestHTTPServer(route: { path in
                path == "/" + name ? .init(type: "application/zip", body: body, chunkDelay: 0.015) : .init(status: "404 Not Found", body: Data("no".utf8))
            }) else { check(false, "loopback server for the engine download"); return }
            let port = await server.start()
            defer { server.stop() }
            let digest = (try? EngineVerifier.sha256(of: zip)) ?? ""
            let feed = scratch.appendingPathComponent("feed.json")
            let release: [String: Any] = ["tag_name": "v" + version, "prerelease": false, "draft": false, "assets": [[
                "name": name, "size": size, "digest": "sha256:" + digest, "browser_download_url": "http://127.0.0.1:\(port)/\(name)"]]]
            try? JSONSerialization.data(withJSONObject: release).write(to: feed)
            EngineRelease.testFeed = feed
            let recorder = InstallRecorder()
            recorder.observer = NotificationCenter.default.addObserver(forName: EngineInstaller.didChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { recorder.states.append(EngineInstaller.shared.state) }
            }
            defer {
                if let observer = recorder.observer { NotificationCenter.default.removeObserver(observer) }
                EngineRelease.testFeed = nil
                installer.uninstall()
            }

            // Download, from the page's own button.
            _ = await js(page, "document.getElementById('engineInstall').click(); return 1")
            let started = await poll(10) { installer.state.phase == .downloading && installer.state.bytesReceived > 0 }
            check(started && installer.state.bytesExpected == size, "Download starts the installer's download (\(installer.state.phase.rawValue), \(installer.state.bytesExpected) of \(size))")
            let pattern = #"^Downloading \d{1,3}% · [\d.,]+ of [\d.,]+ MB$"#
            let downloading = { (title: String) in title.range(of: pattern, options: .regularExpression) != nil }
            check(await poll(3) {
                      let v = await engines("title,indeterminate,cancel").components(separatedBy: "|")
                      return v.count == 3 && downloading(v[0]) && v[1] == "false" && v[2] == "true"
                  }, "the page shows the download's percent and size with a bar and Cancel (\(await engines("title,indeterminate,cancel")))")
            let first = await engine("title"), firstFill = await engine("fill")
            await sleep(0.6)
            let second = await engine("title"), secondFill = await engine("fill")
            check(downloading(second) && second != first && secondFill != firstFill && firstFill.hasPrefix("scaleX("),
                  "the progress keeps moving (\(first) → \(second), \(firstFill) → \(secondFill))")
            if shots != nil { await pageShot(browser, page, "engine-downloading") }
            // Another tab in front, then back: still following.
            let front = browser.model.newTab(url: URL(string: "about:blank"))
            browser.showSelectedTab()
            let behind = await engine("title")
            await sleep(0.6)
            let later = await engine("title")
            browser.model.close(front)
            if let settings = settingsTabs(browser).first { browser.model.select(settings) }
            browser.showSelectedTab()
            check(downloading(later) && later != behind, "progress follows while another tab is in front (\(behind) → \(later))")
            // Settings reopened mid-download: the new page picks the download up.
            _ = await js(page, "location.reload(); return 1")
            await sleep(0.2)
            let reopened = await waitReady(page)
            check(reopened && installer.state.phase == .downloading, "settings reload mid-download (\(installer.state.phase.rawValue))")
            _ = await js(page, "KiteSettings.select('engine'); return 1")
            let picked = await poll(3) { downloading(await engine("title")) }
            let pickedTitle = await engine("title")
            await sleep(0.5)
            let followed = await engine("title")
            check(picked && downloading(followed) && followed != pickedTitle, "reopened settings show the running download and follow it (\(pickedTitle) → \(followed))")
            // Cancel, from the page.
            _ = await js(page, "document.getElementById('engineCancel').click(); return 1")
            check(await poll(5) { installer.state.phase == .cancelled }, "Cancel stops the download (\(installer.state.phase.rawValue))")
            check(await poll(3) { await engines("title,install,bar,cancel") == "Not installed|Download|false|false" },
                  "after Cancel the row offers Download again (\(await engines("title,install,bar,cancel")))")

            // The whole run: lookup, download, checksum, unpack, signature (fails: not Ardia's engine).
            let from = recorder.states.count
            _ = await js(page, "document.getElementById('engineInstall').click(); return 1")
            var titles: [String] = []
            let end = Date().addingTimeInterval(60)
            while Date() < end {
                let title = await engine("title")
                if titles.last != title { titles.append(title) }
                if [.failed, .installed, .cancelled].contains(installer.state.phase) { break }
                await sleep(0.03)
            }
            let run = Array(recorder.states[from...])
            let phases = run.map(\.phase.rawValue).reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
            check(phases == ["checking", "downloading", "verifying", "extracting", "signature", "failed"], "the install runs every step in order (\(phases))")
            let received = run.filter { $0.phase == .downloading }.map(\.bytesReceived)
            check(Set(received).count >= 5 && received == received.sorted() && received.last == size
                  && run.filter { $0.phase == .downloading && $0.bytesExpected != size }.isEmpty,
                  "download progress comes from URLSession: \(Set(received).count) rising values up to the zip's size")
            let hashed = run.filter { $0.phase == .verifying }
            check(!hashed.isEmpty && hashed.allSatisfy { $0.stepTotal == size } && hashed.last?.stepDone == size, "Verifying measures the bytes hashed, to the end")
            let unpacked = run.filter { $0.phase == .extracting && $0.stepTotal > 0 }
            let files = unpacked.last?.stepTotal ?? 0
            check(files > 1500 && unpacked.last?.stepDone == files && unpacked.contains { $0.stepDone > 0 && $0.stepDone < files },
                  "Unpacking counts the files unzip writes (\(unpacked.map(\.stepDone)) of \(files))")
            check(titles.contains(where: downloading) && titles.contains { $0.range(of: #"^Unpacking \d{1,3}%$"#, options: .regularExpression) != nil },
                  "the page showed the download and the unpacking with their percent (\(titles.filter { !downloading($0) }))")
            check(installer.state.phase == .failed && installer.state.error?.isEmpty == false, "a framework that isn’t Ardia’s fails the install (\(installer.state.error ?? ""))")
            let error = await poll(3) { await engines("error,install,bar") == "true|Try again|false" }
            let shownError = await engine("status")
            check(error && shownError == installer.state.error, "the error shows in place, with Try again (\(shownError))")
            check(!fm.fileExists(atPath: EngineStore.directory(for: version).path) && !EngineStore.isInstalled, "nothing of the refused engine is installed")
            if shots != nil { await pageShot(browser, page, "engine-failed") }
            // Try again starts over.
            _ = await js(page, "document.getElementById('engineInstall').click(); return 1")
            check(await poll(5) { installer.isBusy }, "Try again starts the install again")
            installer.cancel()
            _ = await poll(5) { !installer.isBusy }
            for tab in settingsTabs(browser) { browser.model.close(tab) }
        }

        // MARK: Structure, What's new, Reset all settings

        static func jsonText(_ value: Any) -> String {
            (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        }

        /// A fresh settings tab on `section` in the first normal window.
        func openSettingsPage(_ section: String) async -> (BrowserWindowController, WKWebView)? {
            guard let browser = app.windows.first(where: { !$0.model.isPrivate }) else { return nil }
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            Settings.open(section: section, from: browser)
            guard let tab = settingsTabs(browser).first, let page = tab.webView, await waitReady(page) else { return nil }
            browser.showSelectedTab()
            return (browser, page)
        }

        func search(_ page: WKWebView, _ query: String) async {
            _ = await js(page, "const q = document.getElementById('q'); q.value = \(Self.jsonText(query)); q.dispatchEvent(new Event('input')); return 1")
        }

        /// Names settings had before the December 21 restructure: search still finds them by those.
        static let oldNames: [String: String] = [
            WebsiteDarkMode.key: "Dark mode for websites", EdgeFullScreen.key: "Edge-to-edge full screen", "interface": "Tab layout",
            "arcColorfulSidebar": "Colorful tabs and toolbar", "showBookmarksBar": "Show bookmarks bar", "arcSidebarHidden": "Hide the sidebar",
            "arcSidebarOnRight": "Sidebar on the right", "separateFavoritesPerSpace": "Separate favorites for each space",
            "selectRecentTabOnClose": "Show the last used tab after closing a tab", "restoreSession": "When Kite opens",
            "ntpShowTopSites": "Show frequently visited sites", "ntpShowClock": "Show clock", "searchSuggestions": "Show search suggestions",
            "blockCookieBanners": "Hide cookie banners", "stripTrackingParameters": "Remove tracking from links",
            "globalPrivacyControl": "Send Global Privacy Control", "advancedPrivacy": "Advanced tracking and fingerprinting protection",
            PageFullscreen.fKeyDefault: "Press F for full screen video", "passkeyRelay": "Passkeys through Google Chrome",
            LoginSync.prefKey: "Sync logins with iCloud", "agentPort": "Local port", "agentTabsVisible": "Show agents’ tabs",
            PerformanceMode.defaultsKey: "Page loading", "sleepTabsAfterMinutes": "Sleep inactive tabs", "developerTools": "Developer tools",
            "showVideoDownloadButton": "Show video download button", SplitManager.optionClickKey: "Option-click opens links in split view",
        ]

        /// Every setting in `SettingsStore` has exactly one place on the page, and the settings search
        /// finds it by its name there and by the name it had before. Then a screenshot of every category.
        func structureChecks() async {
            guard let (browser, page) = await openSettingsPage("general") else { check(false, "settings open for the structure checks"); return }
            let keys = SettingsStore.keys.filter { !["agentAllowedClients", Shortcuts.defaultsKey].contains($0) }   // (lists of their own)
            let raw = await js(page, """
                const out = {};
                for (const k of \(Self.jsonText(keys))) {
                  const rows = new Set([...document.querySelectorAll(`[data-key="${k}"]`)].map(e => e.closest('.row, .radios, .presets-row')));
                  const row = [...rows][0];
                  // Its name as shown, without a Beta badge or the layout it belongs to.
                  const t = row && row.querySelector('.t')?.cloneNode(true);
                  t?.querySelectorAll('.badge, .layout-context').forEach(e => e.remove());
                  out[k] = [rows.size, row ? (t?.textContent || row.getAttribute('aria-label') || '') : ''];
                }
                return JSON.stringify(out);
                """)
            let places = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: [Any]] ?? [:]
            let notOnce = keys.filter { (places[$0]?.first as? Int) != 1 }
            check(notOnce.isEmpty, "every setting appears on the page exactly once (not once: \(notOnce.map { "\($0)=\(places[$0]?.first ?? "none")" }))")
            func found(_ key: String, _ query: String) async -> Bool {
                await search(page, query)
                return await poll(2) {
                    await self.js(page, "const e = document.querySelector('[data-key=\"\(key)\"]'); return String(document.querySelector('#panel').classList.contains('searching') && !!e && !!e.offsetParent)") == "true"
                }
            }
            var missed: [String] = [], missedOld: [String] = []
            for key in keys {
                let label = (places[key]?.last as? String ?? "").trimmingCharacters(in: .whitespaces)
                let byName = label.isEmpty ? false : await found(key, label)
                if !byName { missed.append("\(key) “\(label)”") }
                if let old = Self.oldNames[key] {
                    let byOld = await found(key, old)
                    if !byOld { missedOld.append("\(key) “\(old)”") }
                }
            }
            check(missed.isEmpty, "the settings search finds every setting by its name (missed \(missed))")
            check(missedOld.isEmpty, "…and by the name it had before (missed \(missedOld))")
            await search(page, "")
            check(await poll(2) { await self.js(page, "return String(!document.querySelector('#panel').classList.contains('searching'))") == "true" }, "clearing the search goes back to the category")

            // The category list: every one has a title and visible content, in both layouts.
            let empty = await js(page, """
                const out = [];
                for (const c of KiteSettings.categoriesFor(KiteSettings.state().ui)) {
                  KiteSettings.select(c.id);
                  if (document.getElementById('catTitle').textContent !== c.title || !KiteSettings.state().visible.length) out.push(c.id);
                }
                return out.join(',');
                """)
            check(empty.isEmpty, "every category shows its title and content (\(empty))")
            guard shots != nil else { return }
            let appearance = NSApp.appearance, layout = Preferences.shared.interface
            let categories = await js(page, "return KiteSettings.categoriesFor(KiteSettings.state().ui).map(c => c.id).join(',')").split(separator: ",").map(String.init)
            for look in [NSAppearance.Name.aqua, .darkAqua] {
                NSApp.appearance = NSAppearance(named: look)
                let theme = look == .aqua ? "light" : "dark"
                for preset in Interface.allCases {
                    if Preferences.shared.interface != preset { Preferences.shared.interface = preset; await sleep(0.4) }
                    // Every category in the first layout; in the other, the ones whose rows depend on it.
                    for id in categories where preset == Interface.allCases[0] || ["appearance", "tabs"].contains(id) {
                        _ = await js(page, "document.querySelector('.toast')?.remove(); KiteSettings.select('\(id)'); return 1")
                        await sleep(id == "history" || id == "downloads" || id == "passwords" || id == "shortcuts" ? 0.5 : 0.15)
                        await pageShot(browser, page, "cat-\(id)-\(preset.rawValue)-\(theme)")
                    }
                }
                await search(page, "dark")
                await pageShot(browser, page, "search-dark-\(theme)")
                await search(page, "")
            }
            if Preferences.shared.interface != layout { Preferences.shared.interface = layout; await sleep(0.3) }
            NSApp.appearance = appearance
        }

        /// Settings ▸ What's new: the bundled notes (newest first, one per version, plain bullets), the
        /// mark after an update (a dot in the navigation, cleared once opened), and only the settings page clearing it.
        func whatsNewChecks() async {
            let releases = WhatsNew.releases, current = WhatsNew.currentVersion
            check(WhatsNew.fileURL != nil && !releases.isEmpty, "the release notes are bundled with the app (\(releases.count) releases)")
            let number = { (v: String) in v.split(separator: ".").map { Int($0) ?? -1 } }
            check(zip(releases, releases.dropFirst()).allSatisfy { number($1.version).lexicographicallyPrecedes(number($0.version)) },
                  "release notes are newest first, one entry per version (\(releases.map(\.version)))")
            check(releases.allSatisfy { r in r.version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
                    && !r.notes.isEmpty && (r.notes + r.highlights.flatMap { [$0["title"] ?? "", $0["text"] ?? ""] }).allSatisfy { !$0.isEmpty && !$0.contains("\u{2014}") } },
                  "every entry is X.Y.Z with plain notes (no em dashes)")
            check(releases.contains { $0.version == current }, "the running version \(current) has notes")

            let suite = "org.kite.whatsnew-selftest.\(UUID().uuidString)"
            if let scratch = UserDefaults(suiteName: suite) {
                WhatsNew.noteLaunch(scratch)
                check(scratch.string(forKey: WhatsNew.seenKey) == current && WhatsNew.unseen(scratch) == nil, "a new install starts with nothing to catch up on")
                scratch.removeObject(forKey: WhatsNew.seenKey)
                scratch.set(Onboarding.termsVersion, forKey: "acceptedTermsVersion")
                WhatsNew.noteLaunch(scratch)
                check(scratch.string(forKey: WhatsNew.seenKey) == nil && WhatsNew.unseen(scratch) == current,
                      "someone who used Kite before gets this version’s notes marked")
                scratch.set("0.0.1", forKey: WhatsNew.seenKey)
                WhatsNew.noteLaunch(scratch)
                check(WhatsNew.unseen(scratch) == current, "after an update, the new version’s notes are marked")
                WhatsNew.markSeen(scratch)
                check(WhatsNew.unseen(scratch) == nil, "…once: opened, the mark is gone")
                scratch.removePersistentDomain(forName: suite)
            }
            let bundled = WhatsNew.fileURL
            let other = FileManager.default.temporaryDirectory.appendingPathComponent("kite-whats-new-\(UUID().uuidString).json")
            try? Data(#"{"releases":[{"version":"0.0.1","date":"","notes":["x"]},{"version":"","notes":["skipped"]},{"version":"0.0.0","notes":[]}]}"#.utf8).write(to: other)
            WhatsNew.fileURL = other
            check(WhatsNew.releases.map(\.version) == ["0.0.1"] && WhatsNew.unseen() == nil, "entries without a version or notes are skipped; a version without notes marks nothing")
            WhatsNew.fileURL = bundled
            try? FileManager.default.removeItem(at: other)

            UserDefaults.standard.set("0.0.1", forKey: WhatsNew.seenKey)   // as after an update
            guard let (browser, page) = await openSettingsPage("general") else { check(false, "settings open for What’s new"); return }
            check(await poll(3) { await self.js(page, "return String(KiteSettings.whatsNew().dot)") == "true" }, "after an update, What’s new has a dot in the navigation")
            if shots != nil { await pageShot(browser, page, "whatsnew-dot") }
            _ = await js(page, "document.querySelector('#nav [data-cat=whatsNew]').click(); return 1")
            check(await poll(3) {
                await self.js(page, "const s = KiteSettings.whatsNew(); return [s.dot, s.releases].join(',')") == "false,\(releases.count)"
                    && UserDefaults.standard.string(forKey: WhatsNew.seenKey) == current
            }, "opening What’s new lists every release and clears the dot")
            let first = await js(page, "const a = document.querySelector('#wnList .wn'); return [a.classList.contains('latest'), a.querySelector('h3').textContent, a.querySelectorAll('li').length].join('|')")
            check(first == "true|Kite \(releases.first?.version ?? "")|\(releases.first?.notes.count ?? 0)", "the newest release leads (\(first))")
            let big = await js(page, "const a = document.querySelector('#wnList .wn'), b = [...a.querySelectorAll('.wn-big h4')]; return [b.length, b.every(x => x.getBoundingClientRect().bottom < a.querySelector('ul').getBoundingClientRect().top)].join()")
            check(big == "\(releases.first?.highlights.count ?? 0),true", "its biggest changes stand above the smaller ones (\(big))")
            _ = await js(page, "await load(); KiteSettings.select('about'); return 1")
            check(await js(page, "return String(KiteSettings.whatsNew().dot)") == "false", "…and the dot stays away")
            _ = await js(page, "document.querySelector('[data-action=whatsNew]').click(); return 1")
            check(await poll(2) { await self.js(page, "return KiteSettings.state().category") == "whatsNew" }, "About ▸ What’s new opens it")
            await search(page, "release notes")
            check(await poll(2) { await self.js(page, "return String(!!document.querySelector('[data-action=whatsNew]').offsetParent)") == "true" }, "the settings search finds What’s new")
            await search(page, "")
            if shots != nil {
                let appearance = NSApp.appearance
                for look in [NSAppearance.Name.aqua, .darkAqua] {
                    NSApp.appearance = NSAppearance(named: look)
                    _ = await js(page, "KiteSettings.select('whatsNew'); return 1")
                    await pageShot(browser, page, "whatsnew-\(look == .aqua ? "light" : "dark")")
                }
                NSApp.appearance = appearance
            }
            // Only Kite's settings page may mark them seen.
            UserDefaults.standard.set("0.0.1", forKey: WhatsNew.seenKey)
            let other2 = browser.model.newTab(url: URL(string: "kite://about"))
            _ = await poll(5) { other2.webView?.isLoading == false && other2.webView?.url?.host == "about" }
            let refused = await js(other2.webView, "try { await kite.call('whatsNew.seen'); return 'allowed' } catch (e) { return String(e.message || e) }")
            check(refused.contains("forbidden") && UserDefaults.standard.string(forKey: WhatsNew.seenKey) == "0.0.1", "another Kite page can’t mark What’s new seen (\(refused))")
            browser.model.close(other2)
            WhatsNew.markSeen()
            for tab in settingsTabs(browser) { browser.model.close(tab) }
        }

        /// Settings ▸ General ▸ Reset all settings: asks in place, puts every setting back to its default
        /// (each through its own setter), keeps what isn't a preference, and Undo brings everything back.
        func resetChecks() async {
            let changed: [String: Any] = [WebsiteDarkMode.key: true, "searchEngine": "duckduckgo", "sleepTabsAfterMinutes": 60, "arcSidebarWidth": 300,
                                          PerformanceMode.defaultsKey: "efficiency", "adBlocking": false, "agentRequireApproval": false,
                                          "selectRecentTabOnClose": false, "ntpShowClock": true, SplitManager.optionClickKey: false, "appearance": "dark"]
            let defaults: [String: String] = [WebsiteDarkMode.key: "false", "searchEngine": "google", "sleepTabsAfterMinutes": "180", "arcSidebarWidth": "228",
                                              PerformanceMode.defaultsKey: "performance", "adBlocking": "true", "agentRequireApproval": "true",
                                              "selectRecentTabOnClose": "true", "ntpShowClock": "false", SplitManager.optionClickKey: "true", "appearance": "system"]
            let refusedSets = changed.filter { !SettingsStore.set($0.key, $0.value) }.map(\.key)
            let shortcuts = ["duplicateTab": "⌥⇧⌘K"]
            check(refusedSets.isEmpty && Shortcuts.replaceAll(shortcuts), "settings changed for the reset check (refused \(refusedSets))")
            let values = { (keys: [String]) in keys.map { "\($0)=\(Self.text(SettingsStore.value($0)))" }.sorted() }
            let before = values(Array(changed.keys))
            // What the reset must keep: consent and the layout, and data that isn't a setting.
            let keptKeys = Array(SettingsStore.keptOnReset)
            let kept = values(keptKeys)
            let data = ["acceptedTermsVersion", "improve.installID", Onboarding.completedKey, WhatsNew.seenKey]
            for key in data where UserDefaults.standard.object(forKey: key) == nil {
                UserDefaults.standard.set(key == Onboarding.completedKey ? Onboarding.version as Any : "selftest-\(key)" as Any, forKey: key)
            }
            let stored = { data.map { "\($0)=\(Self.text(UserDefaults.standard.object(forKey: $0)))" } }
            let dataBefore = stored()
            guard let (browser, page) = await openSettingsPage("general") else { check(false, "settings open for Reset all settings"); return }
            let tabs = browser.model.allTabs.count, spaces = browser.model.spaces.count
            let height = "return String(document.getElementById('resetRow').offsetHeight)"
            let state = "return KiteSettings.reset()"
            let idleHeight = await js(page, height)
            _ = await js(page, "document.getElementById('resetStart').click(); return 1")
            let asking = await js(page, state), noDialog = await js(page, "return String(!document.querySelector('dialog[open]'))")
            check(asking == "confirm" && noDialog == "true" && values(Array(changed.keys)) == before, "Reset… asks in place (no dialog) and changes nothing yet")
            check(await js(page, "return String(document.activeElement.id)") == "resetCancel", "…with the focus on Cancel")
            if shots != nil { await pageShot(browser, page, "reset-confirm") }
            _ = await js(page, "document.getElementById('resetRow').dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })); return 1")
            check(await js(page, state) == "idle" && values(Array(changed.keys)) == before, "Escape takes the question back")
            _ = await js(page, "document.getElementById('resetStart').click(); document.getElementById('resetCancel').click(); return 1")
            check(await js(page, state) == "idle" && values(Array(changed.keys)) == before, "Cancel takes the question back, nothing changed")
            let confirmHeight: String = await { _ = await js(page, "document.getElementById('resetStart').click(); return 1"); return await js(page, height) }()
            _ = await js(page, "document.getElementById('resetConfirm').click(); return 1")
            let reset = await poll(4) { await self.js(page, state) == "done" && defaults.allSatisfy { Self.text(SettingsStore.value($0.key)) == $0.value } && Shortcuts.overrides.isEmpty }
            check(reset, "Reset settings puts every setting back to its default (\(values(Array(changed.keys))), shortcuts \(Shortcuts.overrides))")
            check(values(keptKeys) == kept, "…keeps the layout, consent and iCloud sync (\(values(keptKeys)) vs \(kept))")
            check(stored() == dataBefore && browser.model.allTabs.count == tabs && browser.model.spaces.count == spaces,
                  "…and what isn’t a preference: setup and terms, the analytics install id, tabs and spaces (\(stored()))")
            check(await poll(3) {
                      let engine = await self.js(page, Self.readScript("searchEngine")), mode = await self.js(page, Self.readScript("appearance"))
                      return engine == "google" && mode == "system"
                  },
                  "the page shows the defaults at once")
            check(await js(page, "return String(document.activeElement.id)") == "resetUndo", "Undo is offered in the same row, focused")
            let doneHeight = await js(page, height)
            check(idleHeight == confirmHeight && confirmHeight == doneHeight && idleHeight != "0", "the row keeps one height in every state (\(idleHeight), \(confirmHeight), \(doneHeight))")
            if shots != nil { await pageShot(browser, page, "reset-done") }
            _ = await js(page, "document.getElementById('resetUndo').click(); return 1")
            check(await poll(4) { await self.js(page, state) == "idle" && values(Array(changed.keys)) == before && Shortcuts.overrides == shortcuts },
                  "Undo brings every setting back (\(values(Array(changed.keys))))")
            check(!SettingsStore.undoReset(), "Undo works once")
            // Only Kite's settings page may reset.
            let other = browser.model.newTab(url: URL(string: "kite://about"))
            _ = await poll(5) { other.webView?.isLoading == false && other.webView?.url?.host == "about" }
            let refused = await js(other.webView, "try { await kite.call('settings.reset'); return 'allowed' } catch (e) { return String(e.message || e) }")
            check(refused.contains("forbidden") && values(Array(changed.keys)) == before, "another Kite page can’t reset the settings (\(refused))")
            browser.model.close(other)
            check(InternalPages.isSensitive("settings.reset", [:]) && InternalPages.isSensitive("settings.undoReset", [:]), "a page an agent drove can’t reset the settings")
            for tab in settingsTabs(browser) { browser.model.close(tab) }
        }

        func settingsTabs(_ controller: BrowserWindowController) -> [Tab] {
            controller.model.allTabs.filter { Settings.isSettings($0.url) }
        }

        /// Windows other than browser windows (the removed settings window, or any other).
        func otherWindows() -> [String] {
            NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) && !($0.windowController is BrowserWindowController) && !($0 is NSPanel) }
                .map { "\(type(of: $0)) \($0.title)" }
        }

        /// `-KiteSettingsShots <folder>`: screenshots of the settings tab (window
        /// only, `screencapture -l`, never takes focus), wide and narrow.
        let shots = LaunchArguments.string("KiteSettingsShots").map { URL(fileURLWithPath: $0, isDirectory: true) }

        func capture(_ browser: BrowserWindowController, _ name: String) async {
            guard let shots, let window = browser.window else { return }
            try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            for (label, size) in [("wide", NSSize(width: 1280, height: 820)), ("narrow", NSSize(width: 620, height: 760))] {
                window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
                await sleep(0.8)
                let arguments = ["-o", "-x", "-l", String(window.windowNumber),
                                  shots.appendingPathComponent("settings-\(name)-\(dark ? "dark" : "light")-\(label).png").path]
                for _ in 0..<3 {   // screencapture sometimes misses a window that just resized
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    task.arguments = arguments
                    task.standardError = FileHandle.nullDevice
                    try? task.run()
                    task.waitUntilExit()
                    if task.terminationStatus == 0 && FileManager.default.fileExists(atPath: arguments.last!) { break }
                    await sleep(0.5)
                }
            }
            window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 1280, height: 820)), display: true)
        }

        /// The page itself (WKWebView snapshot: works for off-screen test windows, where
        /// `screencapture -l` gets nothing), wide and narrow.
        func pageShot(_ browser: BrowserWindowController, _ webView: WKWebView?, _ name: String) async {
            guard let shots, let window = browser.window, let webView else { return }
            try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
            let wide = window.frame
            for (label, size) in [("wide", NSSize(width: 1280, height: 860)), ("narrow", NSSize(width: 620, height: 860))] {
                window.setFrame(NSRect(origin: wide.origin, size: size), display: true)
                await sleep(0.6)
                // Off-screen test windows don't always run CSS animations: show their end state.
                _ = await js(webView, "document.getAnimations().forEach(a => a.finish()); return 1")
                let image: NSImage? = await withCheckedContinuation { continuation in
                    webView.takeSnapshot(with: nil) { image, _ in continuation.resume(returning: image) }
                }
                let file = shots.appendingPathComponent("settings-\(name)-\(label).png")
                if let tiff = image?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: file)
                    print("       screenshot \(file.path)")
                } else {
                    check(false, "snapshot of \(name) \(label)")
                }
            }
            window.setFrame(wide, display: true)
        }

        /// The settings page's look in the first layout (every layout must match it).
        var firstLook = ""

        // Exercise the real child window and chrome off screen without opening a Space.
        func checkEdgeFullScreen(_ window: BrowserWindow) {
            let frame = window.frame, style = window.styleMask, behavior = window.collectionBehavior
            let moved = window.acceptsMouseMovedEvents, level = window.level
            let session = EdgeFullScreen(window)
            window.edgeFullScreen = session
            session.cover(NSRect(origin: frame.origin, size: NSSize(width: 1512, height: 982)))
            window.contentView?.layoutSubtreeIfNeeded()
            check(window.level == .normal && window.acceptsMouseMovedEvents == moved, "background edge full screen leaves level normal without monitors")
            let menu = NSMenuItem(title: "", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            check(window.inFullScreenSpace && window.styleMask == .borderless
                  && window.collectionBehavior == .fullScreenAuxiliary
                  && window.frame.width == 1512 && window.frame.height == 981
                  && window.validateMenuItem(menu) && menu.title == "Exit Full Screen", "covered window stays in its Space with 1 pt top slit and exits from View")
            let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
            let hitTop = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 600, y: 981), screenFrame: screen, topInset: 32,
                                                          dockEdge: .bottom, dockHold: 140, menuTracking: false, wasMenuLatched: false, wasDockLatched: false)
            let holdTop = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 600, y: 950), screenFrame: screen, topInset: 32,
                                                           dockEdge: .bottom, dockHold: 140, menuTracking: false, wasMenuLatched: true, wasDockLatched: false)
            let leaveTop = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 600, y: 920), screenFrame: screen, topInset: 32,
                                                            dockEdge: .bottom, dockHold: 140, menuTracking: false, wasMenuLatched: true, wasDockLatched: false)
            let tracking = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 600, y: 500), screenFrame: screen, topInset: 32,
                                                            dockEdge: .bottom, dockHold: 140, menuTracking: true, wasMenuLatched: false, wasDockLatched: false)
            let hitDock = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 700, y: 1), screenFrame: screen, topInset: 32,
                                                           dockEdge: .bottom, dockHold: 140, menuTracking: false, wasMenuLatched: false, wasDockLatched: false)
            let holdDock = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 700, y: 90), screenFrame: screen, topInset: 32,
                                                            dockEdge: .bottom, dockHold: 140, menuTracking: false, wasMenuLatched: false, wasDockLatched: true)
            let otherDisplay = EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 2000, y: 981), screenFrame: screen, topInset: 32,
                                                                dockEdge: .bottom, dockHold: 140, menuTracking: false, wasMenuLatched: false, wasDockLatched: false)
            check(hitTop.menuLatched && holdTop.menuLatched && !leaveTop.menuLatched && tracking.menuLatched
                  && hitDock.dockLatched && holdDock.dockLatched && !otherDisplay.menuLatched && !otherDisplay.dockLatched,
                  "edge reveal state machine latches top menu, main-menu tracking, and Dock with hysteresis per display")
            let offSpace = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: false, appActive: false, windowIsKey: false, windowIsMain: false,
                keyWindowAboveCover: false, otherAppOnDisplay: false, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: false
            )
            let offSpaceVideo = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: false, appActive: false, windowIsKey: false, windowIsMain: false,
                keyWindowAboveCover: false, otherAppOnDisplay: false, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: true, awaitingSpaceActivation: false
            )
            let arriving = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: true, appActive: false, windowIsKey: false, windowIsMain: false,
                keyWindowAboveCover: false, otherAppOnDisplay: true, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: true
            )
            let leavingSpace = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: true, appActive: false, windowIsKey: false, windowIsMain: false,
                keyWindowAboveCover: false, otherAppOnDisplay: false, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: false
            )
            let spotlight = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: true, appActive: false, windowIsKey: false, windowIsMain: false,
                keyWindowAboveCover: false, otherAppOnDisplay: true, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: false
            )
            let floatingPanel = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: true, appActive: true, windowIsKey: false, windowIsMain: true,
                keyWindowAboveCover: false, otherAppOnDisplay: false, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: false
            )
            let passkeyCover = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: true, appActive: true, windowIsKey: true, windowIsMain: true,
                keyWindowAboveCover: false, otherAppOnDisplay: false, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: false,
                passkeyPresenting: true, screenshotOverlay: false
            )
            let screenshotOverlay = EdgeFullScreen.shouldSuspendCover(
                onActiveSpace: true, appActive: true, windowIsKey: true, windowIsMain: true,
                keyWindowAboveCover: false, otherAppOnDisplay: false, hasSheet: false, hasModal: false,
                pageFullscreenPresenting: false, awaitingSpaceActivation: false,
                passkeyPresenting: false, screenshotOverlay: true
            )
            check(!offSpace && offSpaceVideo && !arriving && !leavingSpace && spotlight && floatingPanel && passkeyCover && screenshotOverlay,
                  "edge cover stays armed off-Space and across Space transitions, while yielding to sheets, video, Spotlight, panels, passkeys, and screenshots")
            // The thumbnail's clickable area as measured on macOS 27: a normal, a flat and a narrow picture.
            func thumbnail(_ area: NSRect) -> Bool { ScreenshotThumbnail.isThumbnail(on: screen) { area.contains($0) } }
            check([NSSize(width: 145, height: 95), NSSize(width: 145, height: 38), NSSize(width: 25, height: 95)].allSatisfy {
                      thumbnail(NSRect(origin: NSPoint(x: screen.maxX - 10 - $0.width, y: screen.minY + 76), size: $0))
                          && thumbnail(NSRect(origin: NSPoint(x: screen.minX + 10, y: screen.minY + 76), size: $0))
                  } && !thumbnail(.zero) && !thumbnail(screen),
                  "edge cover yields to a screenshot thumbnail in a bottom corner, not to the idle Screenshot window or its capture controls")
            check(EdgeFullScreen.shouldIgnoreOcclusion(covering: true, exiting: false, onActiveSpace: true, miniaturized: false, pageFullscreenPresenting: false)
                  && !EdgeFullScreen.shouldIgnoreOcclusion(covering: true, exiting: false, onActiveSpace: false, miniaturized: false, pageFullscreenPresenting: false)
                  && !EdgeFullScreen.shouldIgnoreOcclusion(covering: true, exiting: true, onActiveSpace: true, miniaturized: false, pageFullscreenPresenting: false)
                  && !EdgeFullScreen.shouldIgnoreOcclusion(covering: true, exiting: false, onActiveSpace: true, miniaturized: false, pageFullscreenPresenting: true),
                  "edge full screen suppresses WebKit occlusion detection on the active Space and restores it off-Space, on exit, and during page fullscreen")
            let probe = KiteWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
            let occlGetter = NSSelectorFromString("_windowOcclusionDetectionEnabled")
            let occlSetter = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
            if probe.responds(to: occlGetter), probe.responds(to: occlSetter) {
                probe.setValue(true, forKey: "windowOcclusionDetectionEnabled")
                window.contentView?.addSubview(probe)
                session.syncWebViewOcclusion(for: window, onActiveSpace: true, pageFullscreenPresenting: false)
                let suppressed = (probe.value(forKey: "windowOcclusionDetectionEnabled") as? Bool) == false
                session.syncWebViewOcclusion(for: window, onActiveSpace: false, pageFullscreenPresenting: false)
                let restoredOffSpace = (probe.value(forKey: "windowOcclusionDetectionEnabled") as? Bool) == true
                session.syncWebViewOcclusion(for: window, onActiveSpace: true, pageFullscreenPresenting: false)
                probe.removeFromSuperview()
                let restoredOnDetach = (probe.value(forKey: "windowOcclusionDetectionEnabled") as? Bool) == true
                check(suppressed && restoredOffSpace && restoredOnDetach,
                      "edge full screen suppresses and restores WKWebView occlusion detection across Space switches and view detach")
                session.restoreWebViewOcclusion()
            }
            let controller = window.windowController as? BrowserWindowController
            let bar: NSView? = (controller?.chrome as? BraveChrome)?.strip ?? (controller?.chrome as? ArcChrome)?.sidebar
            let lights = bar?.subviews.compactMap { $0 as? NSButton }.filter { $0.target === session } ?? []
            check(lights.count == 3 && !lights[1].isEnabled && lights[2].isEnabled, "full screen has a green exit and disables minimize")
            lights.last?.performClick(nil)
            check(window.edgeFullScreen == nil, "green button exits edge-to-edge full screen")
            if window.edgeFullScreen != nil { session.finish() }
            check(window.edgeFullScreen == nil && window.styleMask == style && window.frame == frame
                  && window.level == level && window.collectionBehavior == behavior, "leaving the holder restores the original window")
        }

        func runPreset(_ preset: Interface, next: Interface, history: Tab, browser: BrowserWindowController) async {
            let name = preset.rawValue
            if Preferences.shared.interface != preset { Preferences.shared.interface = preset; await sleep(0.3) }
            check(await js(history.webView, "return document.documentElement.dataset.ui") == name, "\(name): kite://bookmarks has the preset's look")

            // ⌘, (twice: reuses the tab), in every preset.
            let tabCount = browser.model.allTabs.count
            app.showSettings(nil)
            app.showSettings(nil)
            let tabs = settingsTabs(browser)
            check(tabs.count == 1 && browser.model.allTabs.count == tabCount + 1, "\(name): ⌘, opens one settings tab (reused) (\(tabs.count))")
            check(browser.model.selectedTab === tabs.first, "\(name): the settings tab is selected")
            check(otherWindows().isEmpty, "\(name): no settings window (\(otherWindows()))")
            browser.showSelectedTab()
            let webView = tabs.first?.webView
            guard await waitReady(webView) else { check(false, "\(name): settings page loads"); return }
            check(webView?.window === browser.window && browser.webContainer.pageView === webView, "\(name): the page shows in the browser window")
            check(await js(webView, "return document.documentElement.dataset.ui") == name, "\(name): page has the preset's look (data-ui)")
            // Navigation as a tab: Brave's left list, Arc's icon tabs across the top.
            let nav = await js(webView, "return [!!document.querySelector('#nav').offsetParent, !!document.querySelector('#tabs').offsetParent].join(',')")
            check(nav == "true,false", "\(name): the same left navigation in every layout (\(nav))")
            let categories = await js(webView, "return [...document.querySelectorAll('#nav .nav-item')].map(a => a.textContent).join('|')")
            check(categories == "General|Appearance|Tabs and spaces|Links and windows|Search|Privacy and Shields|Passwords and autofill|Profiles and sync|Performance|Browser engine|Keyboard shortcuts|AI agents|History|Downloads|What’s new|About|Support Kite",
                  "\(name): settings topics in order (\(categories))")
            let support = await js(webView, "const a = document.querySelector('#nav [data-cat=about] + a'); return [a?.href, !!document.querySelector('#about [data-action=buyMeACoffee]')].join('|')")
            check(support == "https://buymeacoffee.com/arturberkovics|false", "\(name): Support Kite links directly below About")
            // Colours follow the colour mode (which the control loop below changes): compare the shape.
            let oneLook = await js(webView, "const n = document.querySelector('#nav .nav-item'), g = document.querySelector('.group'); return [getComputedStyle(n).borderRadius, getComputedStyle(n).fontWeight, getComputedStyle(g).borderRadius, Math.round(document.querySelector('#nav').getBoundingClientRect().width)].join('/')")
            if preset == Interface.allCases[0] { firstLook = oneLook } else { check(oneLook == firstLook, "\(name): the settings page looks the same as in the other layout (\(oneLook) vs \(firstLook))") }
            check(await js(webView, "return String(document.documentElement.scrollWidth <= innerWidth + 1)") == "true", "\(name): no horizontal overflow")
            // The interface picker (Appearance): stacked layout choices, with only relevant controls underneath.
            _ = await js(webView, "document.querySelector('#nav [data-cat=appearance]').click(); return 1")
            _ = await poll(3) { await self.js(webView, "return String(!!document.querySelector('#presets').offsetParent)") == "true" }
            // Locked, the switch says why beside it (the reason names the layout); free, nothing is said.
            let edge = await js(webView, "const e = document.querySelector('[data-key=edgeFullScreen]'), why = document.querySelector('#edgeAvailability'); return [e.disabled, getComputedStyle(why).visibility === 'visible' && why.textContent.includes('Horizontal')].join(',')")
            let blocked = preset == .brave && !EdgeFullScreen.allowsHorizontal(on: .main)
            if blocked {
                check(edge == "true,true" && !SettingsStore.set(EdgeFullScreen.key, true), "horizontal disables edge mode in settings and the native bridge")
            } else {
                check(edge == "false,false", "compatible layout allows edge mode")
                checkEdgeFullScreen(browser.browserWindow)
            }
            if shots != nil {
                let appearance = NSApp.appearance
                for look in [NSAppearance.Name.aqua, .darkAqua] {
                    NSApp.appearance = NSAppearance(named: look)
                    await pageShot(browser, webView, "appearance-\(name)-\(look == .aqua ? "light" : "dark")")
                }
                NSApp.appearance = appearance
            }
            let picker = await js(webView, "return [...document.querySelectorAll('#presets .preset')].map(l => l.querySelector('input').value + ':' + l.textContent.trim()).join(',')")
            check(picker == "brave:Horizontal,arc:Vertical", "\(name): the interface picker offers Horizontal and Vertical (\(picker))")
            let row = await js(webView, """
                const [first, second] = [...document.querySelectorAll('#presets .preset')].map(e => e.getBoundingClientRect());
                return String(first.height >= 44 && second.top > first.bottom && first.left === second.left && first.width === second.width)
                """)
            check(row == "true", "\(name): stacked layout choices have separate full-width targets")
            let checked = await js(webView, "return (document.querySelector('#presets input:checked') || {}).value")
            check(checked == name, "\(name): the picker shows the current layout (\(checked))")

            let layoutControls = "return [!!document.querySelector('#sidebar').offsetParent, !!document.querySelector('[data-key=ntpShowTopSites]').offsetParent, !!document.querySelector('[data-key=showBookmarksBar]').offsetParent].join(',')"
            check(await js(webView, layoutControls) == (preset == .arc ? "true,false,false" : "false,true,true"),
                  "\(name): Appearance shows only controls for the active layout")
            _ = await js(webView, "const q = document.getElementById('q'); q.value = 'width sidebar'; q.dispatchEvent(new Event('input')); return 1")
            check(await poll(2) { await self.js(webView, "return String(document.querySelector('#panel').classList.contains('searching') && !!document.querySelector('[data-key=arcSidebarWidth]').offsetParent && !document.querySelector('[data-key=arcSidebarHidden]').offsetParent)") == "true" },
                  "\(name): search matches words in any order and hides unrelated rows")
            _ = await js(webView, "document.querySelector('#nav [data-cat=profiles]').click(); return 1")
            check(await js(webView, "return String(!document.querySelector('#q').value && !!document.querySelector('#sync').offsetParent && !document.querySelector('#sidebar').offsetParent)") == "true",
                  "\(name): switching topics clears search and shows sync")
            _ = await js(webView, "KiteSettings.select('appearance'); return 1")

            for (query, expected) in [("ads", "shields"), ("port", "agents"), ("dark mode", "appearance")] {
                _ = await js(webView, "const q = document.getElementById('q'); q.value = '\(query)'; q.dispatchEvent(new Event('input')); return 1")
                let match = await poll(2) { await self.js(webView, "return KiteSettings.state().visible.join(',')") == expected }
                check(match, "\(name): \(query) finds only \(expected)")
            }
            _ = await js(webView, "KiteSettings.select('appearance'); return 1")

            _ = await js(webView, "const q = document.getElementById('q'); q.value = 'buy coffee'; q.dispatchEvent(new Event('input')); return 1")
            check(await poll(2) { await self.js(webView, "return String(!!document.querySelector('#supportResult').offsetParent && document.querySelector('#noResults').hidden)") == "true" },
                  "\(name): search finds the support link")
            _ = await js(webView, "KiteSettings.select('appearance'); return 1")

            // Same content everywhere.
            let sections = await js(webView, "return JSON.stringify(KiteSettings.sectionIds())")
            let controls = await js(webView, "return JSON.stringify(KiteSettings.controls().map(c => c.key + ':' + c.type + (c.value ? '=' + c.value : '')).sort())")
            let actions = await js(webView, "return JSON.stringify(KiteSettings.actions().sort())")
            if baselineSections == nil { baselineSections = sections; baselineControls = controls; baselineActions = actions }
            check(sections == baselineSections, "\(name): same sections as every preset")
            check(controls == baselineControls, "\(name): same controls as every preset")
            check(actions == baselineActions, "\(name): same actions as every preset")
            let keys = Set(await js(webView, "return [...new Set(KiteSettings.controls().map(c => c.key))].join(',')").split(separator: ",").map(String.init))
            let expected = Set(SettingsStore.keys).subtracting(["agentAllowedClients", Shortcuts.defaultsKey])   // (its own list: Keyboard shortcuts)
            check(keys == expected, "\(name): every setting has a control (missing \(expected.subtracting(keys).sorted()), extra \(keys.subtracting(expected).sorted()))")
            // (History and Passwords are reached from the navigation only: no second link to them in Privacy.)
            let wanted: Set<String> = ["import", "welcome", "clear", "siteData", "downloadsFolder", "bookmarks", "terms", "whatsNew",
                                       "addProfile", "taskManager", "updateLists", "resetPermissions", "resetAgents", "resetPredict",
                                       "checkUpdates", "buyMeACoffee", "wallpaperChoose", "wallpaperReset"]
            let present = Set(await js(webView, "return KiteSettings.actions().join(',')").split(separator: ",").map(String.init))
            check(wanted.isSubset(of: present), "\(name): actions present (missing \(wanted.subtracting(present).sorted()))")
            // New tab background: the user's own picture is checked, copied and used; Use Kite's goes back.
            let picture = AppPaths.support.appendingPathComponent("selftest-wallpaper.png")
            let notPicture = AppPaths.support.appendingPathComponent("selftest-not-a-picture.png")
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 6, bitsPerSample: 8, samplesPerPixel: 4,
                                          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                try? rep.representation(using: .png, properties: [:])?.write(to: picture)
            }
            try? Data("hello".utf8).write(to: notPicture)
            let installed: String? = await withCheckedContinuation { done in Wallpaper.install(picture) { name, _ in done.resume(returning: name) } }
            check(installed == "selftest-wallpaper.png" && Wallpaper.customName == installed
                  && FileManager.default.fileExists(atPath: Wallpaper.customFile.path),
                  "\(name): a chosen picture is copied and becomes the new tab background")
            let refused: String? = await withCheckedContinuation { done in Wallpaper.install(notPicture) { _, error in done.resume(returning: error) } }
            check(refused != nil && Wallpaper.customName == installed, "\(name): a file that isn't a picture is refused, the old one kept")
            Wallpaper.reset()
            check(Wallpaper.customName == nil && !FileManager.default.fileExists(atPath: Wallpaper.customFile.path),
                  "\(name): Use Kite’s deletes the copy and goes back to the landscape")
            try? FileManager.default.removeItem(at: picture)
            try? FileManager.default.removeItem(at: notPicture)
            // AI agents: one setup prompt for every agent, copied to a private pasteboard in tests.
            let board = NSPasteboard(name: NSPasteboard.Name("org.kite.settings-selftest.\(UUID().uuidString)"))
            AgentSetup.testPasteboard = board
            let general = NSPasteboard.general.changeCount
            _ = await js(webView, "document.getElementById('copySetup').click(); return 1")
            let copied = await poll(3) { board.string(forType: .string) == AgentGuide.setupPrompt }
            check(copied && NSPasteboard.general.changeCount == general && FileManager.default.fileExists(atPath: AgentGuide.fileURL.path),
                  "\(name): Copy Setup Prompt copies the prompt and writes AGENTS.md (never the real pasteboard)")
            AgentSetup.testPasteboard = nil
            board.releaseGlobally()

            // Navigation: every section is reachable in this preset's categories, exactly once.
            let covered = await js(webView, """
                const all = KiteSettings.sectionIds(), cats = KiteSettings.categoriesFor('\(name)');
                const seen = cats.flatMap(c => c.sections);
                return String(all.every(s => seen.filter(x => x === s).length === 1) && seen.length === all.length)
                """)
            check(covered == "true", "\(name): navigation reaches every section once")
            await capture(browser, name)
            await narrowChecks(browser, webView, name)

            // Routing (menus, Shields / site info links): a section opens the category holding
            // it, in the same tab, also after switching to another tab.
            let inCategory = { (section: String) in
                "const s = KiteSettings.state(); const c = s.category && KiteSettings.categoriesFor(s.ui).find(c => c.id === s.category); return String(!!c && c.sections.includes('\(section)') && s.visible.includes('\(section)') && !s.visible.includes('\(section == "search" ? "agents" : "search")'))"
            }
            for section in ["agents", "permissions", "shields"] {
                browser.model.select(history)
                Settings.open(section: section, from: browser)
                let routed = await poll(3) { await self.js(webView, inCategory(section)) == "true" }
                check(routed && browser.model.selectedTab === tabs.first && settingsTabs(browser).count == 1,
                      "\(name): openSettings(section: \(section)) shows it in the settings tab (\(await js(webView, "return JSON.stringify(KiteSettings.state().category) + location.hash")))")
            }
            // kite://settings URLs: Chrome's sub-page form, typed (chrome://, any case), opened by the app.
            browser.model.select(history)
            browser.open(URL(string: "kite://settings/searchEngines")!)
            check(await poll(3) { await self.js(webView, inCategory("search")) == "true" } && browser.model.selectedTab === tabs.first
                  && settingsTabs(browser).count == 1 && history.url?.host == "bookmarks",
                  "\(name): kite://settings/searchEngines focuses the settings tab on Search")
            browser.navigate("chrome://settings/Passwords")
            check(await poll(3) { await self.js(webView, inCategory("passwords")) == "true" } && settingsTabs(browser).count == 1,
                  "\(name): typed chrome://settings/Passwords shows Passwords")
            // The page's own navigation (left list or tabs across the top).
            _ = await js(webView, "const el = [...document.querySelectorAll('[data-cat]')].find(e => e.offsetParent && KiteSettings.categoriesFor(KiteSettings.state().ui).find(c => c.id === e.dataset.cat).sections.includes('search')); el.click(); return 1")
            check(await poll(3) { await self.js(webView, inCategory("search")) == "true" }, "\(name): clicking the navigation shows Search")

            // Drive every control through the page and read the setting back natively.
            let list = await js(webView, "return [...new Set(KiteSettings.controls().map(c => c.key))].filter(k => k !== 'interface').join(',')")
            for key in list.split(separator: ",").map(String.init) {
                if key == EdgeFullScreen.key && blocked {
                    _ = await js(webView, Self.driveScript(key))
                    check(stored(key) == "false" && UserDefaults.standard.bool(forKey: key) == false,
                          "horizontal keeps edge-to-edge off after a click")
                    continue
                }
                // The beta channel includes anonymous telemetry: that switch is locked on there.
                if key == ImproveKite.telemetryKey, UpdaterController.shared.receivesBetaUpdates {
                    let locked = await js(webView, "return String(document.querySelector('[data-key=shareTelemetry]').disabled && document.querySelector('[data-key=shareTelemetry]').checked)")
                    check(locked == "true" && ImproveKite.shared.isEnabled, "\(name): on the beta channel, unified telemetry shows on and locked")
                    continue
                }
                let enableForTest = key == "showVideoDownloadButton" && !VideoDownloadPrefs.enabled
                if enableForTest {
                    let locked = await poll {
                        await self.js(webView, "const b = document.querySelector('#downloads [data-key=showVideoDownloadButton]'); return String(b.disabled && !b.checked)") == "true"
                    }
                    check(locked && !VideoDownloadPrefs.showButton, "\(name): the toolbar button is unavailable when video downloads are off")
                    _ = await js(webView, Self.driveScript(VideoDownloadPrefs.enabledKey))
                    check(await poll { await self.js(webView, "return String(!document.querySelector('[data-key=showVideoDownloadButton]').disabled)") == "true" },
                          "\(name): enabling video downloads unlocks the button preference")
                }
                let before = await js(webView, Self.readScript(key))
                let target = await js(webView, Self.driveScript(key))
                let changed = await poll(3) { self.stored(key) == target }
                check(changed && target != before, "\(name): \(key) \(before) → \(target) (stored \(stored(key)))")
                let shown = await js(webView, Self.readScript(key))
                let pinned = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil
                check(pinned || shown == target, "\(name): \(key) control shows the new value (\(shown))")
                if key == VideoDownloadPrefs.enabledKey {
                    let injected = webView?.configuration.userContentController.userScripts.contains { $0.source.contains("kiteVideoReady") } == true
                    check(injected == VideoDownloadPrefs.enabled, "\(name): video detection scripts follow the feature switch")
                }
                // What is a rule of the ad blocker is locked without it, says why and keeps its value.
                if key == "adBlocking", stored(key) == "false" {
                    let rows = """
                        const row = k => { const e = document.querySelector(`[data-key=${k}]`), texts = [...e.closest('.row').querySelectorAll('.either > span')];
                          return [k, e.disabled, e.checked, texts.find(t => getComputedStyle(t).visibility === 'visible')?.textContent.startsWith('Turn on') ?? false].join(' ') };
                        const section = document.querySelector('#shields'), hidden = section.hidden; section.hidden = false;
                        const out = ['blockCookieBanners', 'blockCloakedTrackers', 'stripTrackingParameters'].map(row).join(', ') + ' | ' + section.offsetHeight;
                        section.hidden = hidden; return out
                        """
                    let values = ["blockCookieBanners", "blockCloakedTrackers", "stripTrackingParameters"].map { stored($0) }
                    let off = await js(webView, rows).components(separatedBy: " | ")
                    check(off[0] == "blockCookieBanners true false true, blockCloakedTrackers true false true, stripTrackingParameters false \(values[2]) false",
                          "\(name): without the ad blocker, cookie banners and disguised trackers are locked and say why; link tracking works on (\(off[0]))")
                    if shots != nil {
                        _ = await js(webView, "document.querySelector('#nav [data-cat=privacy]').click(); document.querySelector('#shields').scrollIntoView(); return 1")
                        await pageShot(browser, webView, "shields-off-\(name)")
                    }
                    _ = await js(webView, Self.driveScript(key))
                    _ = await poll(3) { self.stored(key) == "true" }
                    var on: [String] = []
                    check(await poll(3) {
                        on = await self.js(webView, rows).components(separatedBy: " | ")
                        return on[0] == "blockCookieBanners false \(values[0]) false, blockCloakedTrackers false \(values[1]) false, stripTrackingParameters false \(values[2]) false"
                    }, "\(name): the ad blocker on again: both unlocked with their stored values")
                    check(on.last == off.last && on.last != "0", "\(name): locking them moves nothing on the page (\(on.last ?? "") \(off.last ?? ""))")
                }
                if enableForTest {
                    _ = await js(webView, Self.driveScript(VideoDownloadPrefs.enabledKey))
                    check(await poll { !VideoDownloadPrefs.enabled }, "\(name): video downloads can be turned off again")
                }
            }

            // Inline sub-pages: Manage bookmarks and Terms open inside Settings with a top-left Back button (never a new tab).
            let subTabs = browser.model.allTabs.count
            _ = await js(webView, "document.querySelector('[data-action=bookmarks]').click(); return 1")
            let bmSub = await poll(3) {
                await self.js(webView, "const s = document.getElementById('subpage'), f = document.getElementById('subpageFrame'); return String(!s.hidden && !!document.getElementById('subpageBack').offsetParent && f.getAttribute('src') === 'kite://bookmarks?embedded=1')") == "true"
            }
            check(bmSub && browser.model.allTabs.count == subTabs && browser.model.selectedTab === tabs.first,
                  "\(name): Manage bookmarks opens inline inside Settings with a Back button (no new tab)")
            let bmLoaded = await poll(4) {
                await self.js(webView, "return document.getElementById('subpage').dataset.ready || ''") == "bookmarks"
            }
            check(bmLoaded, "\(name): embedded Bookmarks sub-page loads inside Settings")
            _ = await js(webView, "document.getElementById('subpageBack').click(); return 1")
            let bmBack = await poll(2) { await self.js(webView, "return String(document.getElementById('subpage').hidden)") == "true" }
            check(bmBack, "\(name): Back button returns from Bookmarks to Settings")

            _ = await js(webView, "document.querySelector('[data-action=terms]').click(); return 1")
            let termsSub = await poll(3) {
                await self.js(webView, "const s = document.getElementById('subpage'), f = document.getElementById('subpageFrame'); return String(!s.hidden && f.getAttribute('src') === 'kite://terms?embedded=1')") == "true"
            }
            check(termsSub && browser.model.allTabs.count == subTabs && browser.model.selectedTab === tabs.first,
                  "\(name): Terms opens inline inside Settings with a Back button (no new tab)")
            _ = await js(webView, "document.getElementById('subpageBack').click(); return 1")
            _ = await poll(2) { await self.js(webView, "return String(document.getElementById('subpage').hidden)") == "true" }

            // Privacy review flow: opens Privacy Notice inline with the unified telemetry switch visible.
            _ = await js(webView, "KiteSettings.openPrivacyReview(); return 1")
            let revSub = await poll(3) {
                await self.js(webView, "return String(!document.getElementById('subpage').hidden && !document.getElementById('subpageTelemetry').hidden && document.getElementById('subpageFrame').getAttribute('src') === 'kite://terms?embedded=1#privacy')") == "true"
            }
            check(revSub, "\(name): openPrivacyReview shows Privacy Notice inline with unified telemetry toggle")
            _ = await js(webView, "document.getElementById('subpageBack').click(); return 1")
            _ = await poll(2) { await self.js(webView, "return String(document.getElementById('subpage').hidden)") == "true" }

            // Merged Sleep setting: no duplicate auto-unload control, has 1h/3h/6h/12h/1d/7d/30d/Never.
            let sleepOpts = await js(webView, "return [...document.querySelectorAll('[data-key=sleepTabsAfterMinutes] option')].map(o => o.value).join(',')")
            check(sleepOpts == "30,60,180,360,720,1440,10080,43200,0", "\(name): Sleep inactive tabs has merged choices (\(sleepOpts))")
            check(await js(webView, "return String(!document.querySelector('[data-key=arcArchiveAfterHours]'))") == "true",
                  "\(name): duplicate Auto-unload control is removed")

            // Downloads location chooser: Downloads, Desktop, Documents, Custom…, Ask every time.
            let dlOptions = await js(webView, "return [...document.querySelectorAll('[data-key=downloadLocationMode] option')].map(o => o.value).join(',')")
            check(dlOptions == "downloads,desktop,documents,custom,ask", "\(name): Save files to has all 5 download location choices (\(dlOptions))")
            _ = await js(webView, "const s = document.querySelector('[data-key=downloadLocationMode]'); s.value = 'ask'; s.dispatchEvent(new Event('change', { bubbles: true })); return 1")
            let askOn = await poll(3) { Preferences.shared.downloadLocationMode == .ask }
            check(askOn && Preferences.shared.downloadFolderDescription.hasPrefix("Ask every time") && !Preferences.shared.shouldAskDownloadLocation,
                  "\(name): Save files to → Ask every time stores mode and stays non-interactive in background tests")
            _ = await js(webView, "const s = document.querySelector('[data-key=downloadLocationMode]'); s.value = 'downloads'; s.dispatchEvent(new Event('change', { bubbles: true })); return 1")
            _ = await poll(3) { Preferences.shared.downloadLocationMode == .downloads }

            // The interface picker switches preset; the open settings tab stays and restyles live.
            _ = await js(webView, "const r = document.querySelector('input[name=interface][value=\(next.rawValue)]'); r.checked = true; r.dispatchEvent(new Event('change', { bubbles: true })); return 1")
            let switched = await poll(3) { Preferences.shared.interface == next }
            check(switched, "\(name): interface picker switches to \(next.rawValue)")
            let restyled = await poll(3) { await self.js(webView, "return document.documentElement.dataset.ui") == next.rawValue }
            if next == .brave && !EdgeFullScreen.allowsHorizontal(on: .main) {
                let disabled = await js(webView, "const e = document.querySelector('[data-key=edgeFullScreen]'); return String(e.disabled && !e.checked)")
                check(disabled == "true" && !UserDefaults.standard.bool(forKey: EdgeFullScreen.key),
                      "switching to horizontal clears the saved edge preference and disables its switch")
            }
            check(restyled, "\(name): open settings tab restyles live to \(next.rawValue)")
            let relaid = await poll(3) {
                await self.js(webView, "return [!!document.querySelector('#nav').offsetParent, !!document.querySelector('#tabs').offsetParent].join(',')") == "true,false"
            }
            check(relaid, "\(name): its navigation stays the same after switching to \(next.rawValue)")
            check(settingsTabs(browser).first?.webView === webView && browser.model.selectedTab === tabs.first && otherWindows().isEmpty,
                  "\(name): the settings tab keeps its page across the switch")
            let history2 = await poll(3) { await self.js(history.webView, "return document.documentElement.dataset.ui") == next.rawValue }
            check(history2, "\(name): kite://bookmarks restyles live to \(next.rawValue)")

            _ = await js(webView, "KiteSettings.select('appearance'); return 1")
            check(await js(webView, layoutControls) == (next == .arc ? "true,false,false" : "false,true,true"),
                  "\(name): appearance follows layout changes without a reload")
            // Close it for the next preset.
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            await sleep(0.3)
        }

        /// A narrow window: nothing overflows sideways; Brave's navigation moves into a
        /// drawer (menu button), Arc's top tabs scroll from the first one.
        func narrowChecks(_ browser: BrowserWindowController, _ webView: WKWebView?, _ name: String) async {
            guard let window = browser.window else { return }
            let wide = window.frame
            window.setFrame(NSRect(origin: wide.origin, size: NSSize(width: 560, height: wide.height)), display: true)
            _ = await poll(3) { await self.js(webView, "return String(innerWidth < 560)") == "true" }
            let fits = await poll(2) { await self.js(webView, "return String(document.documentElement.scrollWidth <= innerWidth + 1)") == "true" }
            check(fits, "\(name): narrow tab: no horizontal overflow (\(await js(webView, Self.overflowScript)))")
            do {
                // Finish the drawer's 0.2 s slide first: occluded test windows don't run CSS transitions.
                let script = "document.getAnimations().forEach(a => a.finish()); const r = document.querySelector('#nav').getBoundingClientRect(); return [getComputedStyle(document.querySelector('#menuBtn')).display, r.right <= 0].join(',')"
                _ = await poll(2) { await self.js(webView, script) == "grid,true" }
                let closed = await js(webView, script)
                check(closed == "grid,true", "\(name): narrow tab: menu button, navigation in a closed drawer (\(closed))")
                _ = await js(webView, "document.querySelector('#menuBtn').click(); return 1")
                let opened = await poll(2) { await self.js(webView, "document.getAnimations().forEach(a => a.finish()); return String(document.querySelector('#nav').getBoundingClientRect().left >= 0)") == "true" }
                check(opened, "\(name): the menu button opens the navigation drawer")
                _ = await js(webView, "document.querySelector('#nav [data-cat=privacy]').click(); return 1")
                let done = await poll(2) { await self.js(webView, "return String(!document.documentElement.classList.contains('nav-open') && KiteSettings.state().category === 'privacy')") == "true" }
                check(done, "\(name): picking a category closes the drawer and shows it")
            }
            window.setFrame(wide, display: true)
            await sleep(0.2)
        }

        /// What sticks out on the right (for the failure message).
        static let overflowScript = """
            return document.documentElement.scrollWidth + '/' + innerWidth + ' ' + [...document.querySelectorAll('body *')]
              .filter(e => e.getBoundingClientRect().right > innerWidth + 1 && e.getClientRects().length)
              .slice(0, 6).map(e => e.tagName + '.' + e.className + '#' + e.id + ':' + Math.round(e.getBoundingClientRect().right)).join(' ')
            """

        /// Where settings open from elsewhere: links in Kite's pages, a private window, no window.
        func routingChecks(_ browser: BrowserWindowController) async {
            // A Settings link in kite://about, with a settings tab open: that tab, not a second one.
            app.showSettings(nil)
            let about = browser.model.newTab(url: URL(string: "kite://about"))
            browser.showSelectedTab()
            _ = await poll(5) { about.webView?.isLoading == false && about.webView?.url?.host == "about" }
            _ = await js(about.webView, "document.querySelector('a[href=\"kite://settings\"]').click(); return 1")
            check(await poll(3) { Settings.isSettings(browser.model.selectedTab?.url) } && settingsTabs(browser).count == 1
                  && about.url?.host == "about", "a Settings link in a Kite page focuses the settings tab")
            browser.model.close(about)

            // From a private window: the normal window's settings tab.
            let normalTabs = settingsTabs(browser).count
            let incognito = app.openWindow(model: BrowserModel(isPrivate: true))
            incognito.openNewTabPage()
            incognito.openSettings(section: "privacy")
            check(settingsTabs(incognito).isEmpty && settingsTabs(browser).count == normalTabs && Settings.isSettings(browser.model.selectedTab?.url),
                  "a private window opens settings in the normal window")
            incognito.open(URL(string: "kite://settings")!)
            check(settingsTabs(incognito).isEmpty, "kite://settings in a private window goes to the normal window")
            incognito.window?.close()
            await sleep(0.2)

            // No settings tab, a plain page selected: a new tab next to it; a New Tab Page is reused.
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            browser.model.select(browser.model.stripTabs.first { $0.url?.host == "bookmarks" } ?? browser.model.stripTabs[0])
            let count = browser.model.allTabs.count
            browser.openSettings(section: "search")
            check(browser.model.allTabs.count == count + 1 && Settings.isSettings(browser.model.selectedTab?.url), "settings open in a new tab")
            for tab in settingsTabs(browser) { browser.model.close(tab) }
            browser.openNewTabPage()
            let withNTP = browser.model.allTabs.count
            browser.openSettings()
            check(browser.model.allTabs.count == withNTP && Settings.isSettings(browser.model.selectedTab?.url), "a New Tab Page becomes the settings tab")
            for tab in settingsTabs(browser) { browser.model.close(tab) }

            // No window open: ⌘, opens one with the settings tab.
            for controller in app.windows { controller.window?.close() }
            await sleep(0.3)
            check(app.windows.isEmpty, "every window closed")
            app.showSettings(nil)
            let opened = app.windows.first
            check(app.windows.count == 1 && opened?.model.isPrivate == false && opened.map { settingsTabs($0).count == 1 && $0.model.allTabs.count == 1 } == true,
                  "with no window, ⌘, opens a window with the settings tab (\(app.windows.map { "\($0.model.allTabs.map { $0.url?.absoluteString ?? "ntp" })" }))")
        }

        /// Changes one control the way a click would and returns the value it now has.
        static func driveScript(_ key: String) -> String {
            """
            const els = [...document.querySelectorAll('[data-key="\(key)"]')];
            const el = els[0];
            const fire = x => x.dispatchEvent(new Event('change', { bubbles: true }));
            if (el.type === 'radio') {
              const r = els.find(x => !x.checked); r.checked = true; fire(r); return r.value;
            }
            if (el.type === 'checkbox') { el.click(); return String(el.checked); }
            if (el.tagName === 'SELECT') {
              const o = [...el.options].find(o => o.value !== el.value); el.value = o.value; fire(el); return o.value;
            }
            if (el.type === 'range') {
              const v = Number(el.value) === 300 ? 260 : 300; el.value = String(v); fire(el); return String(v);
            }
            if (el.type === 'number') {
              const v = Number(el.value) === 9444 ? 9555 : 9444; el.value = String(v); fire(el); return String(v);
            }
            return 'unknown control';
            """
        }

        static func readScript(_ key: String) -> String {
            """
            await new Promise(r => setTimeout(r, 150));
            const els = [...document.querySelectorAll('[data-key="\(key)"]')];
            const el = els[0];
            if (el.type === 'radio') return (els.find(x => x.checked) || {}).value;
            if (el.type === 'checkbox') return String(el.checked);
            return el.value;
            """
        }

        func staticChecks() {
            check(Settings.url(section: "x'); alert(1); ('").absoluteString == "kite://settings", "section ids are sanitized")
            check(Settings.section(of: URL(string: "kite://settings/privacy")!) == "privacy"
                  && Settings.section(of: URL(string: "kite://settings/a%27b")!) == nil
                  && Settings.section(of: URL(string: "kite://settings#agents")!) == "agents", "sections from sub-page and fragment URLs")
            check(InternalPages.resolve("chrome://settings/searchEngines")?.absoluteString == "kite://settings#searchEngines"
                  && InternalPages.resolve("brave://settings")?.absoluteString == "kite://settings"
                  && InternalPages.resolve("kite://settings#shields")?.absoluteString == "kite://settings#shields"
                  && InternalPages.resolve("kite://settingsx") == nil, "typed settings URLs resolve")
            check(InternalPages.resolve("chrome://downloads")?.absoluteString == "kite://settings#downloads"
                  && InternalPages.resolve("kite://history")?.absoluteString == "kite://settings#history",
                  "typed kite://downloads and kite://history open Settings ▸ History (\(InternalPages.resolve("chrome://downloads")?.absoluteString ?? "nil"))")
            check(!SettingsStore.set("sleepTabsAfterMinutes", "lots") && !SettingsStore.set("agentPort", 80)
                  && !SettingsStore.set("interface", "netscape") && !SettingsStore.set("nope", true), "invalid values are refused")
            // The removed Safari, Chrome and Firefox presets map to Brave (old settings, links, agents).
            let before = Preferences.shared.interface
            Preferences.shared.interface = .arc
            check(SettingsStore.set("interface", "safari") && Preferences.shared.interface == .brave, "interface \"safari\" maps to Brave")
            Preferences.shared.interface = .arc
            check(SettingsStore.set("interface", "chrome") && Preferences.shared.interface == .brave, "interface \"chrome\" maps to Brave")
            Preferences.shared.interface = .arc
            check(SettingsStore.set("interface", "firefox") && Preferences.shared.interface == .brave, "interface \"firefox\" maps to Brave")
            // The names the user sees work too.
            check(SettingsStore.set("interface", "Vertical") && Preferences.shared.interface == .arc, "interface \"Vertical\" is Arc")
            check(SettingsStore.set("interface", "horizontal") && Preferences.shared.interface == .brave, "interface \"horizontal\" is Brave")
            check(Interface.allCases == [.brave, .arc], "two presets: Brave, Arc")
            check(Interface.allCases.map(\.title) == ["Horizontal", "Vertical"], "shown as Horizontal and Vertical")
            check(Interface.brave.next == .arc && Interface.arc.next == .brave, "Next Interface (⇧⌘U) toggles between them")
            Preferences.shared.interface = before
            // A stored interface = safari (from an older Kite) launches into Brave, and "brave" is stored.
            let suite = "org.kite.settings-selftest.\(UUID().uuidString)"
            if let scratch = UserDefaults(suiteName: suite) {
                scratch.set("safari", forKey: "interface")
                check(Preferences.storedInterface(scratch) == .brave && scratch.string(forKey: "interface") == "brave",
                      "stored interface \"safari\" migrates to Brave on launch")
                scratch.set("arc", forKey: "interface")
                check(Preferences.storedInterface(scratch) == .arc && scratch.string(forKey: "interface") == "arc", "stored arc stays arc")
                scratch.removePersistentDomain(forName: suite)
            }
            // This run itself, when launched with a stored interface = safari (README: settings test).
            // (The rewrite on disk is checked from outside: a -KiteDataDir suite reads its plist
            // back stale in-process.)
            if LaunchArguments.string("KiteSettingsExpectMigrated") == "safari" {
                check(launchInterface == .brave && launchChrome == "BraveChrome", "launched with stored safari: Horizontal (\(launchChrome))")
            }
        }
    }
}
#endif
