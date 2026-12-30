#if DEBUG
import AppKit
import LoginSyncKit
import WebKit

/// Debug-only end-to-end check of login sync with real WebKit stores, without iCloud: this Kite is
/// device A (its own LoginSync, tabs, page script, reloads), and the test makes device B (a second
/// engine on its own data store, with a hidden web view to use the site). Both sync through the
/// folder transport. The site is a loopback test server with a cookie session (HttpOnly) and a
/// localStorage token. Fake test accounts only.
///
///   Kite -KiteBackground YES -KitePasswordStore memory -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO \
///        -KiteLoginSyncFolder <dir>/cloud -KiteLoginSyncAllowLocal YES -KiteLoginSyncRejectWindow 2 -KiteLoginSyncSelfTest YES
///
/// Prints "LOGIN SYNC SELFTEST: n passed, m failed" and quits.
@MainActor
enum LoginSyncSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        PasswordSyncSelfTest.runIfRequested(app)   // -KitePasswordSyncSelfTest
        if AppDelegate.isBackground, LaunchArguments.bool("KiteLoginSyncProbe") { probe(app) }
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteLoginSyncSelfTest"), LoginSync.isTestRun else { return }
        guard PasswordStore.shared.isMemory else { print("LOGIN SYNC SELFTEST: needs -KitePasswordStore memory"); exit(2) }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 240) {
            print("  FAIL timed out")
            print("LOGIN SYNC SELFTEST: \(runner.passed) passed, \(runner.failed + 1) failed")
            fflush(stdout)
            exit(1)
        }
        Task { @MainActor in
            if LoginSync.testZone != nil { await runner.runCloud() } else { await runner.run() }
            runner.server?.stop()
            print("LOGIN SYNC SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// scripts/login-sync-test.sh: prints each tab's title when it changes ("TAB <title>"), and
    /// the sync status, so a script can follow two Kite processes.
    private static var probeTimer: Timer?
    private static func probe(_ app: AppDelegate) {
        var seen: [ObjectIdentifier: String] = [:]
        var status = ""
        probeTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
            MainActor.assumeIsolated {
                for tab in app.windows.flatMap(\.model.allTabs) {
                    let title = tab.webView?.title ?? ""
                    guard !title.isEmpty, seen[ObjectIdentifier(tab)] != title else { continue }
                    seen[ObjectIdentifier(tab)] = title
                    print("TAB \(title)")
                }
                if LoginSync.shared.statusText != status {
                    status = LoginSync.shared.statusText
                    print("STATUS \(status)")
                }
                fflush(stdout)
            }
        }
    }

    /// The test site's sessions (token → user).
    final class Sessions: @unchecked Sendable {
        private let lock = NSLock()
        private var users: [String: String] = [:]
        func add(_ user: String) -> String {
            let token = UUID().uuidString
            lock.withLock { users[token] = user }
            return token
        }
        func user(_ token: String?) -> String? { token.flatMap { t in lock.withLock { users[t] } } }
    }

    @MainActor private final class Runner: NSObject, WKNavigationDelegate {
        let app: AppDelegate
        var passed = 0, failed = 0
        var server: SelfTestHTTPServer?
        let sessions = Sessions()
        var base = ""
        init(_ app: AppDelegate) { self.app = app }

        func check(_ ok: Bool, _ name: String) {
            if ok { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

        func until(_ timeout: Double = 8, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if await condition() { return true }
                await sleep(0.1)
            }
            return await condition()
        }

        func startServer() async -> Bool {
            let sessions = self.sessions
            guard let server = try? SelfTestHTTPServer(routeWithHeaders: { path, headers in
                func cookie(_ name: String) -> String? {
                    (headers["cookie"] ?? "").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                        .first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
                }
                func page(_ title: String, _ script: String = "") -> Data {
                    Data("<!doctype html><meta charset=utf-8><title>\(title)</title><body>\(title)<script>\(script)</script>".utf8)
                }
                var response = SelfTestHTTPServer.Response()
                if path.hasPrefix("/login?u=") {
                    let user = String(path.dropFirst("/login?u=".count))
                    let token = sessions.add(user)
                    response.headers["Set-Cookie"] = "sid=\(token); Path=/; Max-Age=3600; HttpOnly; SameSite=Lax"
                    response.body = page("Signed in", "localStorage.setItem('kiteTestToken', 'tok-\(user)'); document.cookie = 'pref=dark; path=/; SameSite=None';")
                } else if path.hasPrefix("/home") {
                    if let user = sessions.user(cookie("sid")) {
                        response.body = page("Home \(user)", "document.title += localStorage.getItem('kiteTestToken') ? ' +storage' : ''")
                    } else {
                        response.body = page("Sign in")
                    }
                } else if path.hasPrefix("/refuse") {
                    // A site that ties sessions to a device: it drops a session it didn't make here.
                    response.headers["Set-Cookie"] = "sid=gone; Path=/; Max-Age=0"
                    response.body = page("Refused")
                } else if path.hasPrefix("/form") {
                    response.body = page("Form", "document.body.innerHTML = '<form action=\"/welcome\"><input name=u autocomplete=username><input type=password name=p><button>Sign in</button></form>'")
                } else if path.hasPrefix("/welcome") {
                    response.headers["Set-Cookie"] = "app=signed-in; Path=/; Max-Age=3600; HttpOnly"
                    response.body = page("Welcome")
                } else if path.hasPrefix("/logout") {
                    response.headers["Set-Cookie"] = "sid=gone; Path=/; Max-Age=0"
                    response.body = page("Signed out")
                } else {
                    response.status = "404 Not Found"
                }
                return response
            }) else { return false }
            self.server = server
            let port = await server.start()
            base = "http://127.0.0.1:\(port)"
            return port != 0
        }

        // Device B: its own store, engine and a hidden web view.
        var storeB: WKWebsiteDataStore!
        var engineB: LoginSyncEngine!
        var transportB: FolderTransport!
        var webB: WKWebView!
        var cloudB: CloudKitTransport?

        /// Login sync against CloudKit's Development environment, in a zone of its own
        /// (`-KiteLoginSyncZone LoginSyncTest-…`) that is deleted at the end whatever happens. Needs a
        /// build signed with KITE_ICLOUD=dev. Only the test site's fake cookies exist in this run's
        /// stores (all in memory). Push delivery needs two real devices (docs/login-sync.md).
        func runCloud() async {
            guard let controller = app.windows.first else { check(false, "a window"); return }
            guard CloudKitTransport.isEntitled() else { check(false, "this build is signed for iCloud (KITE_ICLOUD=dev)"); return }
            guard LoginSync.zoneName.hasPrefix("LoginSyncTest-") else { check(false, "the zone is a test zone"); return }
            guard await startServer() else { check(false, "test server starts"); return }
            let data = AppPaths.overrideFolder ?? URL(fileURLWithPath: NSTemporaryDirectory())
            await makeDeviceB(folder: nil, state: data.appendingPathComponent("deviceB.state"))
            let ready = await until(30) { if case .synced = self.engineB.status { return true }; return self.engineB.status.blocksSync }
            check(ready && !engineB.status.blocksSync, "device B reaches iCloud (\(engineB.status.text()))")
            guard let cloudB, !engineB.status.blocksSync else { _ = await cloudB?.zones(prefix: LoginSync.zoneName, delete: true); return }

            // B signs in and sends it, end-to-end encrypted.
            check(await visitB("/login?u=cloudy") == "Signed in", "device B signs in")
            check(await until(30) { self.engineB.sentCount > 0 }, "B sends the sign-in to iCloud")
            let theirs = await sid(storeB)?.value
            if let record = try? await cloudB.serverRecord(for: "127.0.0.1") {
                let plain = record.allKeys()
                let encrypted = record.encryptedValues.allKeys()
                check(Set(plain).isSubset(of: Set(encrypted)) && encrypted == ["payload"] && record.encryptedValues["payload"] is Data,
                      "the record's only field is the encrypted payload (fields \(plain), encrypted \(encrypted))")
                check(UUID(uuidString: record.recordID.recordName) != nil, "the record name doesn't reveal the site")
            } else { check(false, "the server's record can be read") }

            // Kite turns sync on: it fetches B's sign-in, and its tab opens signed in.
            SettingsStore.set(LoginSync.prefKey, true)
            guard await until(5, { LoginSync.shared.engine?.isRunning == true }), let engineA = LoginSync.shared.engine,
                  let cloudA = engineA.transport as? CloudKitTransport else { check(false, "Kite's sync starts with CloudKit"); return }
            check(await until(40) { await self.sid(Profiles.dataStore)?.value == theirs },
                  "the sign-in reaches Kite through iCloud, decrypted and applied (\(engineA.status.text()))")
            let tab = controller.model.newTab(url: URL(string: base + "/home")!)
            check(await until { self.title(tab) == "Home cloudy +storage" }, "Kite's tab opens signed in, with the site's storage (\(title(tab)))")
            if let mine = await sid(Profiles.dataStore) { check(mine.isHTTPOnly, "HttpOnly survives the trip") }

            // Live: both are running and B signs in again. (CloudKit sends no push for a change to the
            // device that made it, so Kite asks, as it does on activation and before navigations.)
            _ = await visitB("/login?u=live")
            let live = await sid(storeB)?.value
            check(await until(30) { await engineA.fetch(); return await self.sid(Profiles.dataStore)?.value == live },
                  "a running Kite gets another device's new sign-in")

            // A sign-out on B goes to iCloud as a deletion.
            await sleep(1)
            _ = await visitB("/logout")
            check(await until(30) { await self.sid(self.storeB) == nil && self.engineB.sentCount > 1 }, "B signs out and sends it")
            check(await until(20) {
                guard let record = try? await cloudB.serverRecord(for: "127.0.0.1"), let data = record.encryptedValues["payload"] as? Data,
                      let entry = SyncCodec.decode(data)?.entries.first(where: { $0.key.hasPrefix("c\u{1F}sid\u{1F}") }) else { return false }
                return entry.value.value == nil
            }, "iCloud holds the sign-out as a deletion of the session cookie")
            check(await until(30) { await engineA.fetch(); return await self.sid(Profiles.dataStore) == nil }, "B's sign-out signs the running Kite out")

            // Quiet: nothing more goes out.
            await sleep(4)
            let quiet = engineA.sentCount + engineB.sentCount
            await sleep(6)
            check(engineA.sentCount + engineB.sentCount == quiet, "no sync loop through iCloud (\(quiet) records sent)")

            // Remove synced data: the zone is deleted on the server.
            var removed: Any?
            _ = FeatureBridge.handle("loginSync.removeRemote", [:], controller: controller, webView: nil) { value, _ in removed = value }
            check(await until(30) { removed != nil } && removed as? Bool == true, "Remove synced data from iCloud succeeds (\(String(describing: removed)))")
            check(await cloudA.zones(prefix: LoginSync.zoneName).isEmpty, "the test zone is gone from iCloud")
            check(await until(20) { await self.engineB.fetch(); return self.engineB.status == .removedRemotely }, "and the other device stops")
            let left = await cloudA.zones(prefix: "LoginSyncTest-", delete: true)
            print("  info test zones cleaned up: \(left.count)")
            engineB.stop()
        }

        func makeDeviceB(folder: URL?, state: URL) async {
            storeB = WKWebsiteDataStore.nonPersistent()
            let local = WebKitLocalStore(dataStore: storeB)
            local.startObserving()
            let transport: LoginSyncTransport
            if let folder {
                transportB = FolderTransport(folder: folder, secret: LoginSync.zoneName)
                transportB.pollInterval = 0.25
                transport = transportB
            } else {
                cloudB = CloudKitTransport(zoneName: LoginSync.zoneName, stateURL: state.appendingPathExtension("cloudkit"))
                transport = cloudB!
            }
            var options = LoginSyncEngine.Options(siteOf: { SiteOrigin.registrable($0) })
            options.allowLocalHosts = true
            options.observeDelay = 0.3
            options.sendDelay = 0.4
            options.rejectionWindow = 2
            engineB = LoginSyncEngine(transport: transport, local: local, stateURL: state, options: options)
            engineB.log = { print("  log B: \($0)"); fflush(stdout) }
            cloudB?.log = engineB.log
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = storeB
            webB = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            await engineB.start()
        }

        /// B uses the site; B's page reports its localStorage like Kite's page script does.
        func visitB(_ path: String) async -> String {
            webB.load(URLRequest(url: URL(string: base + path)!))
            _ = await until(5) { !self.webB.isLoading && self.webB.url?.path == String(path.split(separator: "?")[0]) }
            await sleep(0.2)
            // What Kite tells its engine: the site is in use, and a sign-in when there was one.
            engineB.siteUsed("127.0.0.1")
            if path.hasPrefix("/login") { engineB.userSignedIn("127.0.0.1") }
            if let items = try? await webB.evaluateJavaScript("JSON.stringify(Object.fromEntries(Object.entries(localStorage)))") as? String,
               let dict = try? JSONSerialization.jsonObject(with: Data(items.utf8)) as? [String: String] {
                engineB.observeStorage(origin: base, items: dict, firstInDocument: false)
            }
            return webB.title ?? ""
        }

        func cookies(_ store: WKWebsiteDataStore) async -> [HTTPCookie] {
            await withCheckedContinuation { c in store.httpCookieStore.getAllCookies { c.resume(returning: $0) } }
        }

        func sid(_ store: WKWebsiteDataStore) async -> HTTPCookie? {
            await cookies(store).first { $0.name == "sid" && $0.domain == "127.0.0.1" }
        }

        func title(_ tab: Tab?) -> String { tab?.webView?.title ?? "" }

        func run() async {
            guard let controller = app.windows.first else { check(false, "a window"); return }
            guard await startServer() else { check(false, "test server starts"); return }
            let data = AppPaths.overrideFolder ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let folder = URL(fileURLWithPath: (LoginSync.testFolder! as NSString).expandingTildeInPath, isDirectory: true)

            // Off by default in test runs; on through the setting, like the switch in Settings.
            check(!LoginSync.shared.enabled, "test runs don't sync until asked")
            SettingsStore.set(LoginSync.prefKey, true)
            check(await until { LoginSync.shared.engine?.isRunning == true }, "turning the setting on starts sync")
            guard let engineA = LoginSync.shared.engine, let transportA = engineA.transport as? FolderTransport else { return }
            await makeDeviceB(folder: folder, state: data.appendingPathComponent("deviceB.state"))

            // 1. Kite's tab opens the site signed out; B signs in; the tab reloads once and is signed in.
            let tab = controller.model.newTab(url: URL(string: base + "/home")!)
            check(await until { self.title(tab) == "Sign in" }, "Kite's tab shows the site signed out")
            check(await visitB("/login?u=alice") == "Signed in", "device B signs in")
            check(await until(10) { self.title(tab) == "Home alice +storage" },
                  "the sign-in reaches Kite: the open tab reloads once and is signed in, with its storage (\(title(tab)))")
            if let theirs = await sid(storeB), let mine = await sid(Profiles.dataStore) {
                check(mine.value == theirs.value && mine.isHTTPOnly && mine.path == "/" && mine.sameSitePolicy == theirs.sameSitePolicy
                      && abs((mine.expiresDate ?? .distantPast).timeIntervalSince(theirs.expiresDate ?? .distantFuture)) < 2,
                      "the cookie keeps HttpOnly, path, SameSite and expiry")
            } else { check(false, "the cookie keeps HttpOnly, path, SameSite and expiry") }
            let pref = await cookies(Profiles.dataStore).first { $0.name == "pref" }
            let prefB = await cookies(storeB).first { $0.name == "pref" }
            check(pref?.isSessionOnly == true, "a session cookie stays a session cookie")
            check(pref != nil && pref?.sameSitePolicy == prefB?.sameSitePolicy, "SameSite=None stays (\(prefB?.sameSitePolicy?.rawValue ?? "nil") → \(pref?.sameSitePolicy?.rawValue ?? "nil"))")

            // 2. A new tab is signed in at once.
            let second = controller.model.newTab(url: URL(string: base + "/home")!)
            check(await until { self.title(second) == "Home alice +storage" }, "a new tab of the site opens signed in")

            // 3. No sync loop.
            await sleep(2)
            let saves = transportA.saves + transportB.saves
            await sleep(2.5)
            check(transportA.saves + transportB.saves == saves, "no sync loop: nothing is sent while nothing changes (\(saves) saves so far)")

            // 4. Signing out in Kite signs B out (a while after the sign-in was first used: right after
            // it, a removal is the site refusing the other device's sign-in).
            await sleep(max(0, LaunchArguments.double("KiteLoginSyncRejectWindow") + 0.5 - 4.5))
            tab.load(URL(string: base + "/logout")!)
            check(await until { self.title(tab) == "Signed out" }, "Kite signs out")
            check(await until(10) { await self.sid(self.storeB) == nil }, "the sign-out reaches B (its cookie is deleted)")
            check(await visitB("/home") == "Sign in", "B is signed out of the site")

            // 5. Signing in on Kite reaches B.
            tab.load(URL(string: base + "/login?u=bob")!)
            check(await until { self.title(tab) == "Signed in" }, "Kite signs in as another user")
            check(await until(10) { await self.visitB("/home").hasPrefix("Home bob") }, "Kite's sign-in reaches B")

            // 6. Conflict: the later change wins on both.
            _ = try? await tab.webView?.evaluateJavaScript("document.cookie = 'theme=first; path=/; max-age=3600'")
            _ = await until(10) { await self.cookies(self.storeB).first { $0.name == "theme" }?.value == "first" }
            await sleep(2.5)
            await withCheckedContinuation { c in
                storeB.httpCookieStore.setCookie(HTTPCookie(properties: [.name: "theme", .value: "from-b", .domain: "127.0.0.1", .path: "/",
                                                                         .expires: Date().addingTimeInterval(3600)])!) { c.resume() }
            }
            await sleep(0.3)
            _ = try? await tab.webView?.evaluateJavaScript("document.cookie = 'theme=from-kite; path=/; max-age=3600'")
            check(await until(10) {
                let a = await self.cookies(Profiles.dataStore).first { $0.name == "theme" }?.value
                let b = await self.cookies(self.storeB).first { $0.name == "theme" }?.value
                return a == "from-kite" && b == "from-kite"
            }, "conflicting changes: the later one wins on both devices")

            // A sign-in with a password in Kite: noticed, and it outranks a newer value a signed-out device gets.
            func appCookie(_ store: WKWebsiteDataStore) async -> String? { await cookies(store).first { $0.name == "app" }?.value }
            func setB(_ value: String) async {
                let cookie = HTTPCookie(properties: [.name: "app", .value: value, .domain: "127.0.0.1", .path: "/", .expires: Date().addingTimeInterval(3600)])!
                await withCheckedContinuation { c in storeB.httpCookieStore.setCookie(cookie) { c.resume() } }
            }
            await setB("visitor")
            _ = await until(10) { await appCookie(Profiles.dataStore) == "visitor" }
            let form = controller.model.newTab(url: URL(string: base + "/form")!)
            _ = await until { self.title(form) == "Form" }
            await sleep(1)
            _ = try? await form.webView?.evaluateJavaScript("document.querySelector('[name=u]').value='test'; document.querySelector('[name=p]').value='fake-password'; document.querySelector('button').click()")
            _ = await until { self.title(form) == "Welcome" }
            await setB("visitor-rotated")
            check(await until(12) {
                let a = await appCookie(Profiles.dataStore), b = await appCookie(self.storeB)
                return a == "signed-in" && b == "signed-in"
            }, "a password sign-in in Kite outranks a signed-out device's newer cookie")
            print("  info A=\(await appCookie(Profiles.dataStore) ?? "-") B=\(await appCookie(storeB) ?? "-") form tab=\(title(form))")
            controller.model.close(form)
            controller.model.select(tab)

            // 7. A private window never syncs.
            let before = await sid(storeB)?.value
            let privateController = app.openWindow(model: BrowserModel(isPrivate: true))
            let privateTab = privateController.model.newTab(url: URL(string: base + "/login?u=carol")!)
            check(await until { self.title(privateTab) == "Signed in" }, "a private window signs in")
            await sleep(2)
            check(await sid(storeB)?.value == before, "a private window's sign-in doesn't sync")
            check(await visitB("/home").hasPrefix("Home bob"), "B stays signed in as before")
            privateController.window?.close()

            // 8. An AI agent's tab never syncs.
            let agentTab = controller.model.newTab(url: nil, select: false)
            agentTab.agentClient = "Test Agent"
            agentTab.load(URL(string: base + "/login?u=dave")!)
            check(await until { self.title(agentTab) == "Signed in" }, "an agent's tab signs in (in the profile)")
            await sleep(2)
            check(await visitB("/home").hasPrefix("Home bob"), "an agent's sign-in doesn't reach B")
            controller.model.close(agentTab)
            controller.model.select(tab)

            // 9. A site that refuses another device's sign-in here: the refusal isn't sent back (B stays
            // signed in), and Settings lists the site as not synced on this Mac.
            let window = engineA.options.rejectionWindow
            engineA.options.rejectionWindow = 30
            _ = await visitB("/login?u=henry")
            let henry = await sid(storeB)?.value
            check(await until(10) { await self.sid(Profiles.dataStore)?.value == henry }, "B's new sign-in reaches Kite")
            let refuse = controller.model.newTab(url: URL(string: base + "/refuse")!)
            check(await until { self.title(refuse) == "Refused" }, "the site refuses it on Kite")
            check(await until { engineA.rejectedSites.contains("127.0.0.1") }, "Kite notes the site refused the synced sign-in")
            await sleep(2)
            check(await sid(storeB)?.value == henry, "the refusal doesn't sign the other device out")
            check((LoginSync.shared.settingsJSON()["rejected"] as? [String]) == ["127.0.0.1"], "Settings lists it")
            _ = FeatureBridge.handle("loginSync.retry", ["site": "127.0.0.1"], controller: controller, webView: nil) { _, _ in }
            check(engineA.rejectedSites.isEmpty, "Try again lets it sync again")
            engineA.options.rejectionWindow = window
            controller.model.close(refuse)

            // 10. Delete browsing data on Kite stays on Kite.
            var done = false
            _ = FeatureBridge.handle("siteData.remove", ["all": true], controller: controller, webView: nil) { _, _ in done = true }
            _ = await until { done }
            await sleep(2)
            check(await sid(storeB) != nil, "deleting this Mac's site data doesn't sign the other device out")

            // B signs in again (Kite gets it), for the last checks.
            _ = await visitB("/login?u=erin")
            check(await until(10) { await self.sid(Profiles.dataStore) != nil }, "after a local clean-up, the next sign-in still syncs")

            // 11. "Don't sync" a site.
            var reply: Any?
            _ = FeatureBridge.handle("loginSync.exclude", ["site": base], controller: controller, webView: nil) { value, _ in reply = value }
            check(await until { reply != nil } && (reply as? [String: Any])?["site"] as? String == "127.0.0.1", "a site is added to the don't-sync list")
            check(await until(10) { self.engineB.excludedSites.contains("127.0.0.1") }, "the list reaches the other device")
            let kiteSid = await sid(Profiles.dataStore)?.value
            _ = await visitB("/login?u=frank")
            await sleep(2)
            check(await sid(Profiles.dataStore)?.value == kiteSid, "an excluded site's sign-in doesn't sync")
            engineA.setExcluded("127.0.0.1", false)

            // 12. Turning sync off.
            SettingsStore.set(LoginSync.prefKey, false)
            check(engineA.isRunning == false && engineA.status == .off, "turning the setting off stops sync")
            let offSid = await sid(Profiles.dataStore)?.value
            _ = await visitB("/login?u=grace")
            await sleep(2)
            check(await sid(Profiles.dataStore)?.value == offSid, "with sync off nothing arrives")
            let json = LoginSync.shared.settingsJSON()
            check(json["status"] as? String == "Off" && json["enabled"] as? Bool == false, "Settings shows it off")

            // 13. Remove synced data: the other device stops.
            SettingsStore.set(LoginSync.prefKey, true)
            check(await until { engineA.isRunning }, "sync turns on again")
            var removed: Any?
            _ = FeatureBridge.handle("loginSync.removeRemote", [:], controller: controller, webView: nil) { value, _ in removed = value }
            check(await until { removed != nil } && removed as? Bool == true, "Remove synced data from iCloud succeeds")
            check(!LoginSync.shared.enabled && !engineA.isRunning, "and turns sync off here")
            check(await until(10) { self.engineB.status == .removedRemotely }, "the other device stops syncing")

            // Nothing secret on disk: the state files hold digests, never cookie values.
            engineA.persistNow()
            engineB.persistNow()
            var leaked = false
            let enumerator = FileManager.default.enumerator(at: data, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "state" || url.pathExtension == "rec" else { continue }
                let bytes = (try? Data(contentsOf: url)) ?? Data()
                for secret in ["tok-alice", "tok-bob", kiteSid, offSid].compactMap({ $0 }) where bytes.range(of: Data(secret.utf8)) != nil { leaked = true }
            }
            check(!leaked, "no cookie or storage value is written to disk in the clear")
            engineB.stop()
        }
    }
}
#endif
