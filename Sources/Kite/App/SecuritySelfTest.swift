#if DEBUG
import AppKit
import WebKit

/// Debug-only regression checks for the security fixes: private tabs stay private
/// (⌘⇧T, data stores), the kite:// bridge refuses javascript: and agent-driven
/// tabs, web pages can't navigate to or frame kite:// pages, bookmarks reject
/// javascript:, the Public Suffix List decides "same site"; plus the agent API's rules
/// (Agent/AgentSecurityChecks.swift) and what hostile pages, frames, redirects and
/// downloads can do (Web/WebSecurityChecks.swift, with local fixture servers).
///
/// Run invisibly (debug app bundle, own profile, never writes the session file):
///   Kite -KiteBackground YES -KiteDataDir <dir> -KitePasswordStore memory -restoreSession NO -KiteSecuritySelfTest YES
/// Prints "SECURITY SELFTEST: n passed, m failed" and quits.
@MainActor
enum SecuritySelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteSecuritySelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("SECURITY SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var log: [String] = []
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func waitLoaded(_ tab: Tab, _ timeout: Double = 8) async {
            let end = Date().addingTimeInterval(timeout)
            await sleep(0.2)
            while Date() < end, tab.webView?.isLoading ?? true { await sleep(0.1) }
        }

        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            do {
                let value = try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
                return "\(value ?? "nil")"
            } catch { return "error: \(error.localizedDescription)" }
        }

        func run() async {
            await privateTabs()
            await bridge()
            await webPagesCantReachInternalPages()
            staticChecks()
            await AgentSecurityChecks.run(check)   // Agent/AgentSecurityChecks.swift
            await WebSecurityChecks.run(app, check)   // Web/WebSecurityChecks.swift
            await DownloadPrintChecks.run(app, check)   // Web/DownloadPrintChecks.swift
        }

        // ⌘⇧T in a private window, private data stores.
        func privateTabs() async {
            let controller = app.openWindow(model: BrowserModel(isPrivate: true))
            let model = controller.model
            let tab = model.newTab(url: URL(string: "about:blank#one"))
            let store1 = tab.makeWebView().configuration.websiteDataStore
            check(!store1.isPersistent, "private tab uses an ephemeral store")
            model.close(tab)
            model.reopenClosedTab()
            let reopened = model.selectedTab
            check(reopened?.isPrivate == true, "⌘⇧T in a private window reopens a private tab")
            check(reopened?.makeWebView().configuration.websiteDataStore === store1, "reopened tab shares the window's private store")
            let copy = reopened.map { model.duplicate($0); return model.selectedTab }
            check(copy??.isPrivate == true, "duplicated private tab is private")

            let agentModel = BrowserModel(isPrivate: true, privateGroup: .agent)
            let agentController = app.openWindow(model: agentModel)
            let agentTab = agentModel.newTab(url: URL(string: "about:blank#agent"))
            check(agentTab.makeWebView().configuration.websiteDataStore !== store1, "agent private window has its own store")
            agentController.close()

            controller.close()
            await sleep(0.3)
            let next = app.openWindow(model: BrowserModel(isPrivate: true))
            let fresh = next.model.newTab(url: URL(string: "about:blank#two"))
            check(fresh.makeWebView().configuration.websiteDataStore !== store1, "new private window after the last one closed gets a fresh store")
            next.close()
            await sleep(0.2)
        }

        // The kite:// bridge.
        func bridge() async {
            let controller = app.openWindow(model: BrowserModel(isPrivate: false))
            let tab = controller.model.newTab(url: URL(string: "kite://settings"))
            controller.showSelectedTab()
            await waitLoaded(tab)
            check(tab.webView?.url?.scheme == "kite", "kite://settings opened by the app loads (\(tab.webView?.url?.absoluteString ?? "nil"))")
            let open = await js(tab.webView, "try { await kite.call('open', {url: 'javascript:document.title=\"pwned\"'}); return 'accepted' } catch (e) { return 'rejected' }")
            await sleep(0.3)
            check(open == "rejected" && tab.webView?.title != "pwned", "bridge open refuses javascript: (\(open))")
            let data = await js(tab.webView, "try { await kite.call('open', {url: 'data:text/html,hi'}); return 'accepted' } catch (e) { return 'rejected' }")
            check(data == "rejected", "bridge open refuses data:")
            tab.load(URL(string: "javascript:document.title='pwned2'")!)
            await sleep(0.3)
            check(tab.webView?.title != "pwned2", "Tab.load ignores javascript:")
            let fallback = await js(tab.webView, "openUrl('javascript:document.title=\"pwned3\"'); await new Promise(r => setTimeout(r, 300)); return document.title")
            check(fallback != "pwned3", "kite.js openUrl fallback never follows javascript:")
            let dialog = await js(tab.webView, "const p = showDialog({title: 't', body: 'b'}); document.querySelector('dialog .btn.primary').click(); return String(await p)")
            check(dialog == "true", "dialogs (form method=dialog) still work under form-action 'none' (\(dialog))")
            let get = await js(tab.webView, "const s = await kite.call('settings.get'); return String(!!s.agentSetupCommand && s.agentRequireApproval === true)")
            check(get == "true", "settings.get has the agent section data (\(get))")

            let pw = controller.model.newTab(url: Settings.url(section: "passwords"))
            controller.showSelectedTab()
            await waitLoaded(pw)
            let listed = await js(pw.webView, "try { await webkit.messageHandlers.kite.postMessage({cmd: 'passwords.list', args: {}}); return 'ok' } catch (e) { return 'refused: ' + e.message }")
            check(listed == "ok", "passwords.list works for a normal tab (\(listed), \(pw.webView?.url?.absoluteString ?? "nil"))")
            if let webView = pw.webView { AgentHooks.markControlled(webView) }
            let refused = await js(pw.webView, "try { await webkit.messageHandlers.kite.postMessage({cmd: 'passwords.list', args: {}}); return 'ok' } catch (e) { return 'refused' }")
            check(refused == "refused", "passwords.* refused in an agent-driven tab")
            let setting = await js(pw.webView, "try { await webkit.messageHandlers.kite.postMessage({cmd: 'settings.set', args: {key: 'agentRequireApproval', value: false}}); return 'ok' } catch (e) { return 'refused' }")
            check(setting == "refused" && Preferences.shared.agentRequireApproval, "agent settings refused in an agent-driven tab")
            let harmless = await js(pw.webView, "try { await webkit.messageHandlers.kite.postMessage({cmd: 'bookmarks.tree', args: {}}); return 'ok' } catch (e) { return 'refused' }")
            check(harmless == "ok", "harmless commands still work in an agent-driven tab")
            controller.close()
            await sleep(0.2)
        }

        // Navigation and framing from web content.
        func webPagesCantReachInternalPages() async {
            let controller = app.openWindow(model: BrowserModel(isPrivate: false))
            let tab = controller.model.newTab(url: URL(string: "about:blank"))
            controller.showSelectedTab()
            let webView = tab.makeWebView()
            await waitLoaded(tab)
            webView.loadHTMLString("<iframe id=f src='kite://settings'></iframe><p>web page</p>", baseURL: URL(string: "https://example.com/"))
            await waitLoaded(tab)
            await sleep(0.5)
            let frame = await js(webView, "try { return document.getElementById('f').contentWindow.location.href } catch (e) { return 'kite page loaded in frame' }")
            check(frame != "kite page loaded in frame", "a web page can't frame kite://settings (\(frame))")
            _ = await js(webView, "location.href = 'kite://passwords'; return 1")
            await sleep(0.8)
            check(webView.url?.scheme == "https", "a web page can't navigate to kite://passwords (\(webView.url?.absoluteString ?? "nil"))")
            _ = await js(webView, "window.open('kite://settings'); return 1")
            await sleep(0.5)
            check(!controller.model.allTabs.contains { $0.url?.scheme == "kite" }, "a web page can't window.open kite://settings")
            _ = await js(webView, "location.href = 'file:///etc/hosts'; return 1")
            await sleep(0.5)
            check(webView.url?.scheme == "https", "a web page can't navigate to file://")
            controller.open(URL(string: "kite://bookmarks")!)
            await waitLoaded(tab)
            check(webView.url?.absoluteString == "kite://bookmarks", "the app can still open kite://bookmarks in the same tab")
            controller.close()
            await sleep(0.2)
        }

        func staticChecks() {
            check(SiteOrigin.registrable("alice.github.io") == "alice.github.io", "PSL: alice.github.io is its own site")
            check(SiteOrigin(string: "https://alice.github.io")?.isRelated(to: SiteOrigin(string: "https://evil.github.io")!) == false,
                  "alice.github.io logins are not offered on evil.github.io")
            check(SiteOrigin.registrable("login.example.co.uk") == "example.co.uk", "PSL: login.example.co.uk → example.co.uk")
            check(SiteOrigin(string: "https://a.example.com")?.isRelated(to: SiteOrigin(string: "https://b.example.com")!) == true,
                  "subdomains of one site are still related")
            let before = BookmarkStore.shared.all().count
            _ = BookmarkStore.shared.importHTML("<DL><DT><A HREF=\"javascript:alert(1)\">x</A><DT><A HREF=\"https://ok.example/\">ok</A></DL>")
            check(BookmarkStore.shared.all().count == before + 1 && !BookmarkStore.shared.all().contains { $0.url?.scheme == "javascript" },
                  "bookmark import drops javascript: URLs")
            BookmarkStore.shared.add(url: URL(string: "javascript:alert(2)")!, title: "js")
            check(!BookmarkStore.shared.all().contains { $0.url?.scheme == "javascript" }, "bookmarks.add drops javascript: URLs")
            check(PasswordsPage.neutralized("=HYPERLINK(1)") == "'=HYPERLINK(1)" && PasswordsPage.neutralized("bob") == "bob",
                  "CSV export neutralizes formulas")
            // UserDefaults is the user's real domain (KiteDataDir only moves files): put the value back.
            let key = "sleepTabsAfterMinutes"
            let saved = UserDefaults.standard.persistentDomain(forName: IsolatedDefaults.domainName)?[key]
            Preferences.shared.sleepTabsAfterMinutes = Int.max
            check(Preferences.shared.sleepTabsAfterMinutes == Preferences.sleepTabsRange.upperBound, "sleepTabsAfterMinutes is clamped")
            TabLifecycle.shared.sweep(olderThan: nil)   // would overflow before
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            check(AgentTools.screenshotDestination("~/.zshrc") == nil && AgentTools.screenshotDestination("/tmp/kite-shot.png") != nil,
                  "screenshot paths limited to temp/Downloads images")
            check(AgentTools.uploadableFile("/etc/hosts") == nil && AgentTools.uploadableFile("~/Library/Preferences/x.plist") == nil,
                  "uploads limited to user files")
        }
    }
}
#endif
