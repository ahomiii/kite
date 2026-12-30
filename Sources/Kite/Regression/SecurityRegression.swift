#if DEBUG
import AppKit
import WebKit

/// Regression tests: hostile pages and files, address spoofing, downloads' safety (see Regression.swift).
@MainActor
enum SecurityRegression {
    static let group = RegressionGroup(name: "security", cases: [
        // MARK: Agents and saved passwords
        RegressionCase("c2446b9a revealed-password-snapshot", "After Show password, an agent's snapshot contained the saved password", timeout: 30) { t in
            guard let page = await agentPage(t, "<title>Sign in</title><label>Code <input id=f type=password value=\(secret)></label>") else { return }
            let hidden = await page.call("snapshot")
            t.check(!hidden.isError && !text(hidden).contains(secret), "hidden: the snapshot has no password", String(text(hidden).prefix(300)))
            _ = await t.js(page.tab, "document.getElementById('f').type = 'text'; 1")
            let shown = await page.call("snapshot")
            t.check(!shown.isError && text(shown).contains("Code") && !text(shown).contains(secret),
                    "after the page's Show password: still no password", String(text(shown).prefix(300)))
        },
        RegressionCase("c2446b9a revealed-password-picture", "An agent could take a screenshot or PDF of a filled saved password in clear text", timeout: 25) { t in
            guard let page = await agentPage(t, "<title>Sign in</title><input id=f type=password value=\(secret)>"), let view = page.tab.webView else { return }
            let folder = t.folder()
            let pdf = folder.appendingPathComponent("page.pdf").path
            _ = await page.call("snapshot")   // the agent has looked at the sign-in page
            AgentHooks.markSecret(view)   // what filling a saved login does
            _ = await t.js(page.tab, "document.getElementById('f').type = 'text'; 1")
            let picture = await page.call("screenshot"), document = await page.call("save_pdf", ["path": pdf])
            t.check(picture.isError && text(picture).contains("clear text"), "screenshot refused while the password shows", String(text(picture).prefix(200)))
            t.check(document.isError && !FileManager.default.fileExists(atPath: pdf), "save_pdf refused while the password shows", String(text(document).prefix(200)))
            _ = await t.js(page.tab, "document.getElementById('f').type = 'password'; 1")
            let again = await page.call("screenshot")
            t.check(!again.isError, "screenshot works once it is hidden again", String(text(again).prefix(200)))
        },
        RegressionCase("ec948e5c own-page-console", "What one of Kite's own pages printed while the tab left it could reach an agent", engine: .webkit) { t in
            guard let page = await agentPage(t, "<title>w</title><p>web</p>"),
                  let (_, port) = await t.server({ _, _ in
                      SelfTestHTTPServer.Response(body: Data("<title>next</title><script>console.log('from-the-web')</script>".utf8), delay: 0.5)
                  }) else { return }
            _ = await page.call("console_log")   // the agent watches this tab
            page.tab.load(URL(string: "kite://about")!)
            guard t.check(await t.until { page.tab.committedURL?.scheme == "kite" && page.tab.webView?.isLoading == false }, "kite://about opens") else { return }
            _ = await t.js(page.tab, "setInterval(() => console.log('from-kites-page'), 20); addEventListener('pagehide', () => console.log('from-kites-page')); 1")
            page.tab.load(URL(string: "http://127.0.0.1:\(port)/next")!)
            guard t.check(await t.until { page.tab.committedURL?.path == "/next" && page.tab.webView?.isLoading == false }, "the web page opens") else { return }
            await t.sleep(0.2)
            let log = text(await page.call("console_log"))
            t.check(log.contains("from-the-web"), "the web page's own line is there", String(log.prefix(200)))
            t.check(!log.contains("from-kites-page"), "no line of Kite's page", String(log.prefix(200)))
        },

        // MARK: Video downloads
        RegressionCase("c2446b9a video-headers-origin", "Video downloads sent a site's captured sign-in headers to other servers, also after redirects") { t in
            let ok: @Sendable (String, [String: String]) -> SelfTestHTTPServer.Response = { _, _ in .init(type: "video/mp4", body: Data("segment".utf8)) }
            guard let (other, otherPort) = await t.server(ok),
                  let (own, ownPort) = await t.server({ path, headers in
                      path == "/moved" ? .init(status: "302 Found", headers: ["Location": "http://127.0.0.1:\(otherPort)/landed"]) : ok(path, headers)
                  }) else { return }
            let page = URL(string: "http://127.0.0.1:\(ownPort)/watch")!
            let http = VideoNativeHTTP(context: VideoNativeContext(pageURL: page, userAgent: "Kite", extraHeaders: ["X-Player-Token": "tok-1"], capturedFrom: page))
            t.afterwards { http.invalidate() }
            for address in ["http://127.0.0.1:\(ownPort)/segment", "http://127.0.0.1:\(otherPort)/segment", "http://127.0.0.1:\(ownPort)/moved"] {
                _ = try? await http.fetchData(url: URL(string: address)!)
            }
            func tokens(_ server: SelfTestHTTPServer, _ path: String) -> [Bool] {
                server.receivedRequests.filter { $0.hasPrefix("GET \(path) ") }.map { $0.lowercased().contains("x-player-token: tok-1") }
            }
            t.equal(tokens(own, "/segment"), [true], "the site itself gets its header")
            t.equal(tokens(other, "/segment"), [false], "a segment on another server doesn't")
            t.equal(tokens(other, "/landed"), [false], "nor one a redirect leads to")
        },
        RegressionCase("c2446b9a video-samesite-cookies", "Video downloads sent SameSite=Lax and Strict cookies to other sites") { t in
            guard let (server, port) = await t.server({ _, _ in .init(type: "video/mp4", body: Data("segment".utf8)) }) else { return }
            func cookie(_ name: String, _ domain: String, _ policy: String?) -> HTTPCookie? {
                var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: "/"]
                if let policy { properties[.sameSitePolicy] = policy }
                return HTTPCookie(properties: properties)
            }
            let cookies = ["localhost", "127.0.0.1"].flatMap { domain in
                [cookie("lax", domain, "lax"), cookie("strict", domain, "strict"), cookie("open", domain, nil)].compactMap { $0 }
            }
            t.equal(cookies.count, 6, "cookies made")
            let http = VideoNativeHTTP(context: VideoNativeContext(pageURL: URL(string: "http://127.0.0.1:\(port)/watch")!, userAgent: "Kite", cookies: cookies))
            t.afterwards { http.invalidate() }
            _ = try? await http.fetchData(url: URL(string: "http://localhost:\(port)/cross")!)
            _ = try? await http.fetchData(url: URL(string: "http://127.0.0.1:\(port)/same")!)
            t.equal(cookieNames(server, "/cross"), ["open"], "another site gets only the cookie without SameSite")
            t.equal(cookieNames(server, "/same"), ["lax", "open", "strict"], "the page's own site gets all")
        },

        // MARK: What is cleared, stored and sent
        RegressionCase("c2446b9a clear-downloads-range", "Clear browsing data dropped the whole download list whatever the time range") { t in
            let old = DownloadManager.Item(download: nil, isPrivate: false, agentVisible: false)
            let new = DownloadManager.Item(download: nil, isPrivate: false, agentVisible: false)
            (old.finished, new.finished) = (true, true)
            guard setStart(of: old, Date(timeIntervalSinceNow: -2 * 3600)) else { t.check(false, "the start time can be set"); return }
            DownloadManager.shared.insertForTesting(old)
            DownloadManager.shared.insertForTesting(new)
            t.afterwards { DownloadManager.shared.remove(old); DownloadManager.shared.remove(new) }
            await clearBrowsingData(["hours": 1, "downloads": true])
            t.check(!DownloadManager.shared.items.contains { $0 === new }, "the download of the last hour is cleared")
            t.check(DownloadManager.shared.items.contains { $0 === old }, "the one of two hours ago stays")
            await clearBrowsingData(["hours": 0, "downloads": true])
            t.check(!DownloadManager.shared.items.contains { $0 === old }, "all time clears it too")
        },
        RegressionCase("e9393900 clear-history-leftovers", "Cleared history was still in the write-ahead log, and visited sites' icons stayed on disk") { t in
            let host = "cleared-\(UUID().uuidString.lowercased()).invalid"
            t.check(FaviconStore.storeImported(icon, host: host) && FaviconStore.hasStoredIcon(host: host), "an icon is stored")
            HistoryStore.shared.recordVisit(url: URL(string: "https://\(host)/page")!, title: "visit")
            HistoryStore.shared.flushSync()
            func onDisk() -> Bool {
                ["History.sqlite", "History.sqlite-wal"].contains { name in
                    (try? Data(contentsOf: AppPaths.support.appendingPathComponent(name)))?.range(of: Data(host.utf8)) != nil
                }
            }
            t.check(onDisk(), "the visit is on disk")
            await clearBrowsingData(["hours": 0, "history": true])
            t.check(!onDisk(), "the address is gone from the database and its log")
            t.check(await t.until(3) { !FaviconStore.hasStoredIcon(host: host) }, "the site's icon is gone")
        },
        RegressionCase("c2446b9a sharing-off-stops-upload", "Sharing turned off during an upload didn't stop the rest of it") { t in
            // The upload address and session are made at the first use: an address that doesn't exist, answered by UploadCatcher.
            guard UploadCatcher.install(), t.check(ImproveKite.endpoint?.host == UploadCatcher.host, "uploads stay in this process") else {
                t.check(false, "uploads can be caught"); return
            }
            let sharing = ImproveKite.shared
            // Two model files (a header is all the uploader reads).
            var file = Data()
            for value in [TinyNet.magic, TinyNet.formatVersion, 1, 2, 4, 1] as [UInt32] { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
            file.append(Data(count: 12))   // samples (UInt64), extras (UInt32)
            let names = ["0-regression-a", "0-regression-b"]
            for name in names {
                let url = Predict.directory.appendingPathComponent(name + ".net")
                try? file.write(to: url)
                t.afterwards { try? FileManager.default.removeItem(at: url) }
            }
            for key in ["improve.sentModels", "improve.sentModelTimes", "improve.installID", ImproveKite.legacyUsageKey, ImproveKite.legacyModelsKey] {
                t.setDefault(key, nil)
            }
            t.setDefault("improve.lastUsageReport", Date().timeIntervalSince1970)   // only the models are due
            t.setDefault(ImproveKite.telemetryKey, true)
            func hits(_ name: String) -> Int { UploadCatcher.paths.filter { $0 == "/v1/models/" + name }.count }

            sharing.tick()
            guard t.check(await t.until { hits(names[0]) == 1 }, "the upload starts") else { return }
            sharing.telemetryChoice = false   // while the first request is still answered
            await t.sleep(1)
            t.equal(hits(names[1]), 0, "nothing more is sent after sharing went off")
            sharing.telemetryChoice = true
            sharing.tick()
            t.check(await t.until { hits(names[1]) == 1 }, "turned on again: the other file goes")
            await t.sleep(0.6)   // its answer
            sharing.telemetryChoice = false
        },

        // MARK: Test runs and switches
        RegressionCase("c2446b9a test-run-store", "A test run naming a profile opened that real profile's cookies", engine: .webkit, timeout: 40) { t in
            if let named = LaunchArguments.string("KiteProfile").flatMap(UUID.init(uuidString:)) {   // the run below
                let store = Profiles.dataStore
                t.check(ProfileContext.id == named && !store.isPersistent, "a test run's store is in memory, not the profile's")
                return
            }
            // The store is chosen once per process: a second Kite, with a profile that doesn't exist.
            let data = t.folder(), process = Process(), output = Pipe()
            process.executableURL = Bundle.main.executableURL
            process.arguments = ["-KiteBackground", "YES", "-KiteDataDir", data.path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                                 "-KitePasswordStore", "memory", "-KiteMuteAll", "YES", "-KiteProfile", UUID().uuidString,
                                 "-KiteRegressionSelfTest", "security", "-KiteRegressionCase", "test-run-store"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard t.check((try? process.run()) != nil, "the second Kite starts") else { return }
            t.afterwards { if process.isRunning { process.terminate() } }
            t.check(await t.until(30) { !process.isRunning }, "the second Kite ends")
            guard !process.isRunning else { return }
            let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            t.check(process.terminationStatus == 0 && log.contains("1 passed, 0 failed"), "a run naming a profile",
                    log.split(separator: "\n").filter { $0.contains("FAIL") || $0.contains("SELFTEST") }.joined(separator: " / "))
        },
        RegressionCase("e9393900 stored-switches", "Test switches that skip approval could be turned on through stored preferences") { t in
            t.setDefault("KiteRegressionStored", "YES")
            t.setDefault("KitePasswordSyncNeedsTouchID", "YES")
            t.check(UserDefaults.standard.bool(forKey: "KiteRegressionStored"), "the value is stored")
            t.check(!LaunchArguments.bool("KiteRegressionStored") && LaunchArguments.string("KitePasswordSyncNeedsTouchID") == nil, "a stored switch is ignored")
            t.check(LaunchArguments.bool("KiteBackground"), "one passed at launch counts")
        },

        // MARK: Hostile pages, hosts and rules
        RegressionCase("bc8e8bc9 preload-cross-site-redirect", "A page loaded ahead for a hovered link followed its redirect to another site", engine: .webkit) { t in
            let ports = Ports()
            guard let (server, port) = await t.server({ path, _ in
                switch path {
                case "/go": return .init(status: "302 Found", headers: ["Location": "http://localhost:\(ports.value)/landed"])
                case "/go-own": return .init(status: "302 Found", headers: ["Location": "/landed-own"])
                default: return .init(body: Data("<title>p</title><a href='/go'>a</a> <a href='/go-own'>b</a>".utf8))
                }
            }) else { return }
            ports.value = port
            let mode = Preferences.shared.performanceMode
            Preferences.shared.performanceMode = .performance
            t.afterwards { Preloader.shared.dropAll(); Preferences.shared.performanceMode = mode }
            guard t.check(Predict.allowed, "preloading is allowed (not in Low Power Mode or hot)") else { return }
            let window = t.window()
            // Only http hosts in history are loaded ahead; the preloader looks a host up when its address is typed.
            window.model.newTab(url: nil)
            for (count, host) in ["127.0.0.1", "localhost"].enumerated() {
                HistoryStore.shared.recordVisit(url: URL(string: "http://\(host):\(port)/")!, title: "visited")
                Preloader.shared.preloadPages([URL(string: "http://\(host):\(port)/typed")!], in: window.model, loadFirst: true, isSearch: false)
                guard t.check(await t.until { server.hits("/typed") == count + 1 }, "\(host) is known") else { return }
                Preloader.shared.dropAll()
            }
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return }
            t.afterwards { Preconnect.hover(nil, in: view, of: tab) }
            @MainActor func hover(_ path: String) {
                let link = URL(string: "http://127.0.0.1:\(port)\(path)")!
                tab.hoveredLink = link
                tab.preloadableLink = link
                Preconnect.hover(link, in: view, of: tab)
            }
            hover("/go-own")
            t.check(await t.until { server.hits("/landed-own") == 1 }, "a redirect within the site is followed ahead of the click", "\(Predict.stats)")
            hover("/go")
            t.check(await t.until { server.hits("/go") == 1 }, "the link is loaded ahead")
            await t.sleep(0.5)
            t.equal(server.hits("/landed"), 0, "requests to the other site")
        },
        RegressionCase("c2446b9a damaged-filter-rules", "Damaged filter rules crashed the filter converter") { t in
            let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/kite-filter-tool")
            for damaged in ["[##.ad", "[$##.ad", "]$[##.ad", "[$path=/x##.ad", "example.com#%#//scriptlet(", "example.com#%#//scriptlet"] {
                let rules = Data("example.com##.good-one\n\(damaged)\nexample.com#%#//scriptlet('log', 'good-two')".utf8)
                let options = Data("{\"bytes\": \(rules.count), \"advanced\": true, \"genericCosmetics\": false, \"maxRules\": null}\n".utf8)
                let converted = run(tool, ["convert"], options + rules), exported = run(tool, ["export-advanced"], rules)
                t.check(converted.status == 0 && converted.output.contains("good-one") && converted.output.contains("good-two"),
                        "convert survives \(damaged)", "exit \(converted.status)")
                t.check(exported.status == 0 && exported.output.contains("good-two"), "export survives \(damaged)", "exit \(exported.status)")
            }
        },
        RegressionCase("e9393900 own-pages-offline", "Kite's own pages could connect and submit forms anywhere") { t in
            guard let (server, port) = await t.server({ _, _ in .init(body: Data("<title>out</title>".utf8)) }) else { return }
            let window = t.window()
            guard let tab = await t.tab("kite://about", in: window) else { return }
            // https: what the page's other sources allow. The plain server counts the attempt.
            _ = await t.js(tab, """
                fetch('https://127.0.0.1:\(port)/fetched', { mode: 'no-cors' }).catch(() => {});
                try { navigator.sendBeacon('https://127.0.0.1:\(port)/beacon', 'x') } catch (e) {}
                1
                """)
            await t.sleep(0.5)
            t.equal(server.tlsAttempts, 0, "connections a script of the page made")
            _ = await t.js(tab, """
                const f = document.createElement('form'); f.method = 'post'; f.action = 'http://127.0.0.1:\(port)/posted';
                document.body.append(f); f.submit(); 1
                """)
            await t.sleep(0.5)
            t.equal(server.receivedRequests.count, 0, "requests a form of the page made")
            t.equal(tab.committedURL?.scheme, "kite", "the page stays")
        },
        RegressionCase("f1d9493e fullscreen-hint-site", "The full screen hint did not name the site that took the screen", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><title>f</title><div id=box>box</div>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return }
            t.afterwards { PageFullscreen.shared.exit(in: window.window!) }
            guard t.check(await t.until { window.webContainer.pageView === view && !window.webContainer.isCovered && view.window === window.window }, "the page is on screen") else { return }
            await t.sleep(0.3)
            _ = await t.js(tab, "document.getElementById('box').requestFullscreen(); 1")
            @MainActor func labels(_ view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.filter { !($0 is WKWebView) }.flatMap(labels) }
            var shown: [String] = []
            let entered = await t.until {
                guard let full = view.window as? FullscreenWindow, let content = full.contentView else { return false }
                shown = labels(content)
                return !shown.isEmpty
            }
            t.check(entered && shown.contains { $0.contains("127.0.0.1") && $0.contains("full screen") }, "the hint names the site", "\(shown)")
        },

        // MARK: Private windows
        RegressionCase("e9393900 private-favicon", "Private tabs fetched and stored favicons on disk") { t in
            guard let (server, port) = await t.server({ path, _ in
                path == "/i.png" ? .init(type: "image/png", body: icon) : .init(body: Data("<title>i</title><link rel=icon href='/i.png'><p>i</p>".utf8))
            }) else { return }
            FaviconStore.shared.clear()
            t.afterwards { FaviconStore.shared.clear() }
            guard t.check(await t.until { !FaviconStore.hasStoredIcon(host: "127.0.0.1") }, "no icon stored before") else { return }
            await t.sleep(0.1)
            guard await t.tab("http://127.0.0.1:\(port)/", in: t.window(isPrivate: true)) != nil else { return }
            await t.sleep(0.8)
            t.check(!FaviconStore.hasStoredIcon(host: "127.0.0.1"), "a private tab stores no icon")
            if EngineMode.running == .webkit { t.equal(server.hits("/i.png"), 0, "icon requests of a private tab") }
            guard await t.tab("http://127.0.0.1:\(port)/", in: t.window()) != nil else { return }
            t.check(await t.until { FaviconStore.hasStoredIcon(host: "127.0.0.1") }, "an ordinary tab's icon is stored")
        },
        RegressionCase("f5e3fc4c private-source-cookies", "View Source and Save as HTML in a private tab used the normal windows' cookies", engine: .webkit) { t in
            guard let (server, port) = await t.server({ _, _ in .init(body: Data("<title>s</title><p>s</p>".utf8)) }) else { return }
            let address = "http://127.0.0.1:\(port)"
            guard let normal = await t.tab(address + "/n", in: t.window()) else { return }
            _ = await t.js(normal, "document.cookie = 'normal=1; path=/; max-age=600'; 1")
            let window = t.window(isPrivate: true)
            guard let tab = await t.tab(address + "/page", in: window), let view = tab.webView else { return }
            _ = await t.js(tab, "document.cookie = 'mine=1; path=/; max-age=600'; 1")
            await t.sleep(0.2)
            let file = t.folder().appendingPathComponent("page.html")
            let before = server.hits("/page")
            let saved = await withCheckedContinuation { done in SavePage.write(view, as: .html, to: file) { done.resume(returning: $0) } }
            t.check(saved && server.hits("/page") == before + 1, "Save as HTML fetches the page")
            t.equal(cookieNames(server, "/page"), ["mine"], "Save as HTML: cookies sent")
            window.model.newTab(url: URL(string: "kite://source?url=" + (address + "/source").addingPercentEncoding(withAllowedCharacters: .alphanumerics)!))
            guard t.check(await t.until { server.hits("/source") > 0 }, "View Source fetches the page") else { return }
            t.equal(cookieNames(server, "/source"), ["mine"], "View Source: cookies sent")
        },
        RegressionCase("f5e3fc4c private-permission", "A private page's camera or location request was answered as a normal window's") { t in
            let site = "https://private-permission.example"
            SitePermissions.shared.set(.allow, .camera, for: site)
            t.afterwards { SitePermissions.shared.clear(site) }
            // A page no window's tab list knows yet (a popup), once per kind of store.
            for (store, expected) in [(WKWebsiteDataStore.nonPersistent(), WKPermissionDecision.deny), (WKWebsiteDataStore.default(), .grant)] {
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = store
                let catcher = OriginCatcher()
                configuration.userContentController.add(catcher, name: "origin")
                let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: configuration)
                let host = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)   // never shown
                host.isReleasedWhenClosed = false
                host.contentView = view
                view.loadHTMLString("<script>webkit.messageHandlers.origin.postMessage(1)</script>", baseURL: URL(string: site + "/"))
                guard t.check(await t.until { catcher.origin != nil }, "the page loads"), let origin = catcher.origin else { return }
                var decision: WKPermissionDecision?
                SitePermissions.shared.request([.camera], origin: origin, webView: view) { decision = $0 }
                let answered = await t.until(2) { decision != nil }
                t.check(answered && decision == expected, store.isPersistent ? "a normal page gets the saved Allow" : "a private page doesn't get a normal window's Allow",
                        "\(decision?.rawValue ?? -1)")
                host.close()
            }
            t.equal(SitePermissions.shared.decision(.camera, for: site), .allow, "the normal windows' choice is unchanged")
        },
        // Last: without the fix it takes the process down.
        RegressionCase("c2446b9a punycode-overflow", "A crafted international domain name crashed Kite") { t in
            for host in ["xn--" + String(repeating: "9", count: 59) + ".com", "xn--99999999999", "xn--a-" + String(repeating: "z9", count: 25) + ".org"] {
                t.equal(URLDisplay.displayHost(host), host, "shown as it is")
            }
            t.equal(URLDisplay.displayHost("xn--bcher-kva.de"), "b\u{fc}cher.de", "an ordinary name is still decoded")
        },
    ])

    // MARK: Helpers

    private static let secret = "hunter2-regression"

    private final class Ports: @unchecked Sendable { var value: UInt16 = 0 }   // set before the first request

    private final class OriginCatcher: NSObject, WKScriptMessageHandler {
        var origin: WKSecurityOrigin?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { origin = message.frameInfo.securityOrigin }
    }

    /// A tab an agent opened, and calls of that agent in it.
    @MainActor private struct AgentPage {
        let tools: AgentTools, id: Int, tab: Tab
        func call(_ name: String, _ args: [String: Any] = [:]) async -> AgentTools.Output {
            await tools.call(name, args.merging(["tab": id]) { $1 }, client: "Security regression")
        }
    }

    private static func agentPage(_ t: RegressionTest, _ html: String) async -> AgentPage? {
        let port = await t.pages("<!doctype html>" + html)
        let tools = AgentTools()
        let opened = await tools.call("new_tab", ["url": "http://127.0.0.1:\(port)/"], client: "Security regression")
        guard let id = (try? JSONSerialization.jsonObject(with: Data(text(opened).utf8)) as? [String: Any])?["id"] as? Int,
              let tab = try? tools.tab(Args(["tab": id])) else {
            t.check(false, "an agent's tab opens", String(text(opened).prefix(200))); return nil
        }
        let page = AgentPage(tools: tools, id: id, tab: tab)
        t.afterwards { tab.owner?.close(tab) }
        let loaded = await t.until { tab.committedURL?.port == Int(port) && tab.webView?.isLoading == false }
        return t.check(loaded, "the agent's page loads") ? page : nil
    }

    private static func text(_ output: AgentTools.Output) -> String { output.content.compactMap { $0["text"] as? String }.joined() }

    /// Names of the cookies the last request for `path` carried.
    private static func cookieNames(_ server: SelfTestHTTPServer, _ path: String) -> [String] {
        guard let request = server.receivedRequests.last(where: { $0.hasPrefix("GET \(path) ") }) else { return ["no request"] }
        let line = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cookie:") } ?? ""
        return line.dropFirst(7).split(separator: ";").map { $0.split(separator: "=")[0].trimmingCharacters(in: .whitespaces) }.sorted()
    }

    /// Makes a download look older (`started` is a constant of the class).
    private static func setStart(of item: DownloadManager.Item, _ date: Date) -> Bool {
        guard let field = class_getInstanceVariable(DownloadManager.Item.self, "started") else { return false }
        Unmanaged.passUnretained(item).toOpaque().advanced(by: ivar_getOffset(field)).assumingMemoryBound(to: Date.self).pointee = date
        return item.started == date
    }

    /// Settings ▸ Clear browsing data.
    private static func clearBrowsingData(_ args: [String: Any]) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = FeatureBridge.handle("browsingData.clear", args, controller: nil, webView: nil) { _, _ in done.resume() }
        }
    }

    private static func run(_ tool: URL, _ arguments: [String], _ input: Data) -> (status: Int32, output: String) {
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    /// Answers ImproveKite's uploads inside this process, each after half a second.
    private final class UploadCatcher: URLProtocol, @unchecked Sendable {
        static let host = "uploads.invalid"
        private static let lock = NSLock()
        nonisolated(unsafe) private static var seen: [String] = []
        static var paths: [String] { lock.withLock { seen } }

        /// ImproveKite reads its address from Info.plist, and makes its session from `.ephemeral`, once: both answer
        /// for this case from here on (sessions made later see the catcher too, which takes only its own host).
        @MainActor static func install() -> Bool {
            typealias Info = @convention(c) (AnyObject, Selector, NSString) -> AnyObject?
            typealias Make = @convention(c) (AnyObject, Selector) -> URLSessionConfiguration
            let infoName = #selector(Bundle.object(forInfoDictionaryKey:)), makeName = NSSelectorFromString("ephemeralSessionConfiguration")
            guard let info = class_getInstanceMethod(Bundle.self, infoName),
                  let make = class_getClassMethod(URLSessionConfiguration.self, makeName) else { return false }
            let oldInfo = unsafeBitCast(method_getImplementation(info), to: Info.self)
            let oldMake = unsafeBitCast(method_getImplementation(make), to: Make.self)
            let newInfo: @convention(block) (AnyObject, NSString) -> AnyObject? = { bundle, key in
                key == "KiteImproveURL" ? "https://\(host)" as NSString : oldInfo(bundle, infoName, key)
            }
            let newMake: @convention(block) (AnyObject) -> URLSessionConfiguration = { type in
                let configuration = oldMake(type, makeName)
                configuration.protocolClasses = [UploadCatcher.self] + (configuration.protocolClasses ?? [])
                return configuration
            }
            method_setImplementation(info, imp_implementationWithBlock(newInfo))
            method_setImplementation(make, imp_implementationWithBlock(newMake))
            return URLSessionConfiguration.ephemeral.protocolClasses?.first == UploadCatcher.self
        }

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url else { return }
            Self.lock.withLock { Self.seen.append(url.path) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [self] in
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("{}".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        override func stopLoading() {}
    }

    /// A red 16×16 PNG.
    nonisolated private static let icon: Data = {
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) } ?? Data()
    }()
}
#endif
