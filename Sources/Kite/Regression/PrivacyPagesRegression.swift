#if DEBUG
import AppKit
import Network
import WebKit

/// Privacy cases: what web pages, agents and other programs can reach.
extension PrivacyRegression {
    private typealias Support = PrivacySupport

    static let pageCases: [RegressionCase] = [
        RegressionCase("15a251a5 private-download-resume", "A private download could continue with the normal profile's cookies", engine: .webkit) { t in
            guard let (server, port) = await t.server({ path, headers in path == "/file" ? Support.slowFile(headers) : Support.page("<p>page</p>") }) else { return }
            let base = "http://127.0.0.1:\(port)", manager = DownloadManager.shared
            let normal = t.window(), secret = t.window(isPrivate: true)
            guard let normalTab = await t.tab(base + "/", in: normal), let privateTab = await t.tab(base + "/", in: secret),
                  let item = await Support.download(base + "/file", in: secret, t), let normalView = normalTab.webView, let privateView = privateTab.webView else { return }
            t.check(item.isPrivate, "it is a private download")
            _ = await t.until(item.chromium == nil ? 5 : 0.5) { item.completedBytes > 50_000 }
            manager.pause(item)
            guard t.check(await t.until { item.resumeData != nil }, "it is paused") else { return }
            let requests = server.hits("/file")
            manager.resume(item, using: normalView)
            await t.sleep(0.4)
            t.check(item.isPaused && !item.resuming && server.hits("/file") == requests, "a normal window can't continue it")
            manager.resume(item, using: privateView)
            t.check(await t.until { server.hits("/file") > requests && !item.isPaused }, "its own window can")
        },
        RegressionCase("15cb9a33 foreign-frame-cards", "An ad's frame with only a name and an expiry field was offered saved cards, and filled without Touch ID", engine: .webkit) { t in
            guard let (_, port) = await t.server({ path, _ in
                let style = "<style>body{margin:0}input{display:block;width:200px;height:30px;box-sizing:border-box}</style>"
                let ad = "<input name=n autocomplete=cc-name><input name=x autocomplete=cc-exp>"
                return switch path {
                case "/ad": Support.page(style + "<form>\(ad)</form>")
                case "/pay": Support.page(style + "<form><input name=c autocomplete=cc-number>\(ad)</form>")
                default: Support.page("<p>shop</p>")
                }
            }) else { return }
            var card = SavedCard()
            (card.name, card.month, card.year, card.last4, card.network) = ("Test Person", 4, 2031, "4242", "Visa")
            let store = AutofillStore.shared
            let saved = await withCheckedContinuation { done in store.save(card, number: "4242424242424242") { done.resume(returning: $0) } }
            guard t.check(saved, "a card is saved") else { return }
            t.afterwards { PasswordUI.hideDropdown(); for card in store.cards { store.deleteCard(card.id) } }
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return }
            _ = await t.js(tab, "document.body.innerHTML = ['ad', 'pay'].map((name, i) => `<iframe src='http://localhost:\(port)/${name}' style='position:absolute;left:60px;top:${90 + 150 * i}px;width:300px;height:120px;border:0'></iframe>`).join('')")
            await t.sleep(0.8)
            @MainActor func offered(y: CGFloat) async -> Bool {
                PasswordUI.hideDropdown()
                view.window?.makeFirstResponder(view)
                AgentInput.click(view, at: view.convert(NSPoint(x: 160, y: view.isFlipped ? y : view.bounds.height - y), to: nil))
                return await t.until(1.5) { PasswordUI.isDropdownShown }
            }
            t.check(await offered(y: 255), "a payment provider's card number field is offered the card")
            t.check(!(await offered(y: 105)), "a name field with no number beside it isn't")
        },
        RegressionCase("30b887dc rel-next-other-site", "A page's rel=next link to another site was loaded hidden, with that site's cookies") { t in
            guard let (server, port) = await t.server({ _, _ in Support.page("<p>page</p>") }) else { return }
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/list", in: window), let view = tab.webView,
                  await Support.usePreloader(t, window, port) else { return }
            Preloader.shared.linkCandidate(URL(string: "http://localhost:\(port)/list?page=other")!, kind: .next, in: view, of: tab)
            await t.sleep(0.5)
            t.equal(server.hits("/list?page=other"), 0, "requests to the other site")
            Preloader.shared.linkCandidate(URL(string: "http://127.0.0.1:\(port)/list?page=2")!, kind: .next, in: view, of: tab)
            t.check(await t.until { server.hits("/list?page=2") == 1 }, "the site's own next page loads")
        },
        RegressionCase("30b887dc press-other-site", "Pressing the mouse button on a link to another site loaded it before the click") { t in
            guard let (server, port) = await t.server({ _, _ in Support.page("<p>page</p>") }) else { return }
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView,
                  await Support.usePreloader(t, window, port) else { return }
            Preloader.shared.pressLink(URL(string: "http://localhost:\(port)/other")!, in: view, of: tab)
            await t.sleep(0.5)
            t.equal(server.hits("/other"), 0, "requests to the other site")
            Preloader.shared.pressLink(URL(string: "http://127.0.0.1:\(port)/same")!, in: view, of: tab)
            t.check(await t.until { server.hits("/same") == 1 }, "a link on the page's own site loads")
        },
        RegressionCase("63761a26 bridge-after-quit", "After Kite quit, the MCP bridge sent its access token to whatever program had taken the port") { t in
            guard let (server, port) = await t.server({ _, headers in
                Support.Bridge.proof(headers) ?? SelfTestHTTPServer.Response(type: "application/json", body: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
            }), let bridge = Support.Bridge(folder: t.folder(), port: port) else { t.check(false, "the bridge"); return }
            t.afterwards { bridge.stop() }
            @MainActor func tokens() -> Int { server.receivedRequests.filter { $0.contains(Support.Bridge.token) }.count }
            bridge.send("initialize", id: 1)
            guard t.check(await t.until(10) { bridge.replies == 1 }, "the bridge talks to Kite", bridge.log), t.check(tokens() == 1, "with the token") else { return }
            let pid = bridge.kite.processIdentifier
            bridge.kite.terminate()
            guard t.check(await t.until { kill(pid, 0) != 0 }, "Kite quits") else { return }
            bridge.send("ping", id: 2)
            _ = await t.until { bridge.log.contains("Kite quit") || tokens() > 1 }
            t.equal(tokens(), 1, "requests with the token after Kite quit it was only sent to Kite")
            t.check(bridge.log.contains("Kite quit"), "the bridge notices", bridge.log)
        },
        RegressionCase("b5d84686 bridge-redirect", "The MCP bridge followed redirects, away from Kite") { t in
            guard let (elsewhere, other) = await t.server({ _, _ in SelfTestHTTPServer.Response(type: "application/json", body: Data("{}".utf8)) }),
                  let (server, port) = await t.server({ _, headers in
                      Support.Bridge.proof(headers) ?? SelfTestHTTPServer.Response(status: "307 Temporary Redirect", headers: ["Location": "http://127.0.0.1:\(other)/mcp"])
                  }), let bridge = Support.Bridge(folder: t.folder(), port: port) else { t.check(false, "the bridge"); return }
            t.afterwards { bridge.stop() }
            bridge.send("initialize", id: 1)
            t.check(await t.until(10) { bridge.replies == 1 }, "the client gets an answer", bridge.log)
            t.check(server.receivedRequests.contains { $0.hasPrefix("POST") }, "the bridge asked")
            t.equal(elsewhere.receivedRequests.count, 0, "requests where the redirect points")
        },
        RegressionCase("63761a26 storage-of-another-origin", "A page loaded ahead of time could get another site's session storage when the page with the link had just moved on", engine: .webkit) { t in
            guard let (first, one) = await t.server({ path, _ in
                path.hasPrefix("/link") ? Support.page("<script>new Image().src = '/seen?' + location.pathname + encodeURIComponent(JSON.stringify(Object.entries(sessionStorage)))</script>")
                    : Support.page("<script>sessionStorage.setItem('own', '1')</script>")
            }), let (_, two) = await t.server({ _, _ in Support.page("<script>sessionStorage.setItem('foreign', 'secret')</script>") }) else { return }
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(two)/", in: window), let view = tab.webView,
                  await Support.usePreloader(t, window, one) else { return }
            // What Preloader asks the page is held back until the page has moved on.
            typealias Done = @convention(block) (AnyObject?, NSError?) -> Void
            final class Held { var isOn = false; var calls: [() -> Void] = [] }
            let held = Held(), selector = NSSelectorFromString("evaluateJavaScript:inFrame:inContentWorld:completionHandler:")
            guard Support.replace(WKWebView.self, selector, t, { original in
                let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, NSString, WKFrameInfo?, WKContentWorld, Done?) -> Void).self)
                let block: @convention(block) (AnyObject, NSString, WKFrameInfo?, WKContentWorld, Done?) -> Void = { view, script, frame, world, done in
                    let run = { call(view, selector, script, frame, world, done) }
                    if held.isOn, script.contains("sessionStorage") { held.calls.append(run) } else { run() }
                }
                return block
            }) else { return }
            @MainActor func seen(_ link: String) -> String? {
                first.receivedRequests.first { $0.hasPrefix("GET /seen") && $0.contains(link) }?.removingPercentEncoding
            }
            for (link, leaves) in [("/link-stays", false), ("/link-leaves", true)] {
                tab.load(URL(string: "http://127.0.0.1:\(one)/")!)
                guard t.check(await t.until { tab.committedURL?.port == Int(one) && !view.isLoading }, "the page with the link") else { return }
                held.isOn = leaves
                Preloader.shared.pressLink(URL(string: "http://127.0.0.1:\(one)\(link)")!, in: view, of: tab)
                if leaves {
                    guard t.check(await t.until { !held.calls.isEmpty }, "the storage is asked for") else { return }
                    tab.load(URL(string: "http://127.0.0.1:\(two)/")!)
                    guard t.check(await t.until { tab.committedURL?.port == Int(two) && !view.isLoading }, "the page moves on") else { return }
                    held.isOn = false
                    held.calls.forEach { $0() }
                    await t.sleep(0.5)
                    t.check(seen(link)?.contains("secret") != true, "the link's page doesn't see the other site's storage", seen(link) ?? "")
                } else {
                    t.check(await t.until { seen(link)?.contains("own") == true }, "a link's page gets its own site's storage", seen(link) ?? "no page")
                }
            }
        },
        RegressionCase("6d1d1d77 passkey-committed-page", "The passkey relay took the address being loaded for the page's own", engine: .webkit) { t in
            guard let (server, port) = await t.server({ _, _ in Support.page("") }) else { return }
            server.holdsTLS = true
            let tab = t.window().model.newTab(url: nil), view = tab.makeWebView()
            view.loadSimulatedRequest(URLRequest(url: URL(string: "https://shown.example/")!), responseHTML: "<p>shown</p>")
            guard t.check(await t.until { tab.committedURL?.host == "shown.example" && !view.isLoading }, "a page is on screen") else { return }
            view.load(URLRequest(url: URL(string: "https://localhost:\(port)/")!))
            guard t.check(await t.until { view.url?.host == "localhost" }, "another one is loading") else { return }
            t.check(PasskeyRelay.sameOrigin(frame: PageOrigin(scheme: "https", host: "localhost", port: Int(port)), page: view) == nil, "the site being loaded isn't the page's")
            t.equal(PasskeyRelay.sameOrigin(frame: PageOrigin(scheme: "https", host: "shown.example", port: 0), page: view), "https://shown.example", "the one on screen is")
        },
        RegressionCase("1fc2b762 dragged-internal-link", "A kite:// or file: link dragged from a page onto the tabs or the address bar opened") { t in
            let port = await t.pages("<p>page</p>")
            guard let view = await t.tab("http://127.0.0.1:\(port)/", in: t.window())?.webView else { return }
            for address in ["kite://settings", "file:///etc/hosts"] {
                t.check(URLDrop.url(from: Support.Drag(URL(string: address)!, from: view)) == nil, "\(address) from a page is refused")
            }
            t.check(URLDrop.url(from: Support.Drag(URL(string: "https://example.com/")!, from: view)) != nil, "a web link from it isn't")
            t.check(URLDrop.url(from: Support.Drag(URL(string: "file:///etc/hosts")!, from: nil)) != nil, "nor a file from the Finder")
        },
        RegressionCase("b5d84686 agent-card-numbers", "Agents saw full payment card numbers in form fields") { t in
            let tools = AgentTools(), number = "4242424242424242", client = "Regression agent"
            @MainActor func text(_ output: AgentTools.Output) -> String { output.content.compactMap { $0["text"] as? String }.joined() }
            let port = await t.pages("<label>Number <input id=c value='\(number)'></label><label>Order <input id=o value='1234567890123'></label>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            let id = tools.number(tab)
            let snapshot = text(await tools.call("snapshot", ["tab": id], client: client))
            t.check(snapshot.contains("•••• 4242") && !snapshot.contains(number), "a snapshot shows the last four digits", String(snapshot.prefix(300)))
            t.check(snapshot.contains("1234567890123"), "other numbers stay readable")
            let typed = text(await tools.call("type", ["tab": id, "selector": "#o", "text": number, "clear": true], client: client))
            t.check(!typed.contains(number), "nor does typing one echo it", String(typed.prefix(300)))
        },
        RegressionCase("b5d84686 duplicate-headers", "The agent server accepted requests with two Host, Origin or Authorization headers and took the last") { t in
            let queue = DispatchQueue(label: "kite.regression.http"), parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            guard let listener = try? NWListener(using: parameters) else { t.check(false, "a listener"); return }
            nonisolated(unsafe) var open: [HTTPConnection] = []
            listener.newConnectionHandler = { connection in
                let http = HTTPConnection(connection: connection, queue: queue, precheck: { _ in nil }, handler: { _, reply in reply(.text(200, "in")) })
                open.append(http)
                http.start()
            }
            listener.start(queue: queue)
            t.afterwards { listener.cancel(); queue.sync { open.forEach { $0.close() } } }
            guard t.check(await t.until { (listener.port?.rawValue ?? 0) != 0 }, "it listens"), let port = listener.port else { return }
            @MainActor func status(_ headers: [String]) async -> String {
                let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
                connection.start(queue: queue)
                defer { connection.cancel() }
                connection.send(content: Data(("GET /mcp HTTP/1.1\r\n" + headers.joined(separator: "\r\n") + "\r\n\r\n").utf8), completion: .contentProcessed { _ in })
                return await withCheckedContinuation { done in
                    connection.receive(minimumIncompleteLength: 12, maximumLength: 4096) { data, _, _, _ in
                        done.resume(returning: String(decoding: (data ?? Data()).prefix(12).suffix(3), as: UTF8.self))
                    }
                }
            }
            let host = "Host: 127.0.0.1", auth = "Authorization: Bearer a", origin = "Origin: http://127.0.0.1"
            t.equal(await status([host, auth, origin]), "200", "one of each")
            t.equal(await status([host, "Host: evil.example", auth]), "400", "two Host headers")
            t.equal(await status([host, auth, "authorization: Bearer b"]), "400", "two Authorization headers")
            t.equal(await status([host, auth, origin, "Origin: https://evil.example"]), "400", "two Origin headers")
        },
        RegressionCase("b5d84686 external-link-window", "A link from another app opened in the user's private window") { t in
            let port = await t.pages("<p>external</p>"), url = URL(string: "http://127.0.0.1:\(port)/external")!
            let normal = t.window(), secret = t.window(isPrivate: true)
            // Hidden test windows have no order of their own: the private one is in front.
            let order = [secret, normal].compactMap(\.window) as NSArray
            guard Support.replace(type(of: NSApp), #selector(getter: NSApplication.orderedWindows), t, { _ in
                let block: @convention(block) (AnyObject) -> NSArray = { _ in order }
                return block
            }), t.check(t.app.frontmostBrowser === secret, "the private window is in front") else { return }
            t.app.openExternal(url)
            t.check(!secret.model.allTabs.contains { $0.url == url }, "not in the private window")
            let host = t.app.windows.first { $0.model.allTabs.contains { $0.url == url } }
            t.check(host.map { !$0.model.isPrivate } == true, "in a normal one")
            for window in t.app.windows where window !== normal { for tab in window.model.allTabs where tab.url == url { window.model.close(tab) } }
        },
        RegressionCase("b5d84686 external-link-schemes", "Another app could make Kite open its own pages or data: addresses") { t in
            let window = t.window()
            @MainActor func tabs() -> [Tab] { t.app.windows.flatMap(\.model.allTabs) }
            let before = tabs().count, windows = t.app.windows.count
            let addresses = ["kite://passwords", "data:text/html,spoof", "javascript:alert(1)"]
            t.app.application(NSApp, open: addresses.compactMap(URL.init(string:)))
            for address in addresses {
                let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL), targetDescriptor: nil,
                                                   returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                event.setParam(NSAppleEventDescriptor(string: address), forKeyword: AEKeyword(keyDirectObject))
                t.app.perform(NSSelectorFromString("handleURLEvent:reply:"), with: event, with: event)
            }
            await t.sleep(0.1)
            t.check(tabs().count == before && t.app.windows.count == windows, "nothing opens", "\(tabs().compactMap(\.url))")
            for tab in tabs().dropFirst(before) { tab.owner?.close(tab) }
            _ = window
        },
        RegressionCase("b5d84686 settings-commands", "Other Kite pages, or a settings page an agent drove, could start imports and change permissions, shields, profiles or the default browser") { t in
            DefaultBrowser.testSetter = { $0(false) }
            t.afterwards { DefaultBrowser.testSetter = nil; SitePermissions.shared.clear("https://regression.example"); WebEngine.shared.blocker.setEnabled(true, for: "regression.example") }
            let window = t.window(), nobody = UUID().uuidString
            let commands = [("import.run", "{ id: 'none', bookmarks: false, history: false }"), ("permissions.clear", "{ origin: 'https://regression.example' }"),
                            ("permissions.set", "{ kind: 'camera', origin: 'https://regression.example', value: 'allow' }"),
                            ("shields.disable", "{ site: 'regression.example' }"), ("shields.enable", "{ site: 'regression.example' }"), ("siteData.remove", "{ names: [] }"),
                            ("profiles.delete", "{ id: '\(nobody)' }"), ("profiles.rename", "{ id: '\(nobody)', name: 'x' }"), ("defaultBrowser.set", "{}")]
            guard let about = await t.tab("kite://about", in: window) else { return }
            for (name, args) in commands { t.check((await Support.command(about, name, args)).hasPrefix("refused"), "kite://about: \(name) is refused") }
            guard let settings = await t.tab("kite://settings", in: window), let view = settings.webView else { return }
            t.equal(await Support.command(settings, "permissions.set", commands[2].1), "ok", "the settings page may")
            SitePermissions.shared.clear("https://regression.example")
            AgentHooks.markControlled(view)
            for (name, args) in commands { t.check((await Support.command(settings, name, args)).hasPrefix("refused"), "settings an agent drove: \(name) is refused") }
            t.check(SitePermissions.shared.decisions["https://regression.example"] == nil, "nothing changed")
        },
        RegressionCase("b5d84686 source-fetch", "Any Kite page could fetch any address with the profile's cookies") { t in
            guard let (server, port) = await t.server({ _, _ in Support.page("<p>source</p>") }) else { return }
            let base = "http://127.0.0.1:\(port)", window = t.window()
            guard let about = await t.tab("kite://about", in: window), let own = URL(string: base + "/own"), let source = DevTools.sourceURL(for: own),
                  let viewer = await t.tab(source.absoluteString, in: window) else { return }
            t.check((await Support.command(about, "source.fetch", "{ url: '\(base)/about' }")).hasPrefix("refused"), "kite://about can't")
            t.check((await Support.command(viewer, "source.fetch", "{ url: '\(base)/other' }")).hasPrefix("refused"), "a source page can't fetch another address")
            t.equal(await Support.command(viewer, "source.fetch", "{ url: '\(base)/own' }"), "ok", "its own")
            t.equal(server.hits("/about") + server.hits("/other"), 0, "requests for the others")
        },
        RegressionCase("b5d84686 private-permissions", "Private windows inherited camera, microphone and location permissions given in normal windows") { t in
            let store = SitePermissions.shared, site = "https://regression-camera.example"
            t.afterwards { store.clear(site) }
            store.set(.allow, .camera, for: site)
            t.check(store.decision(.camera, for: site) == .allow && store.decision(.camera, for: site, isPrivate: true) == nil, "an allow stays in normal windows")
            store.set(.block, .camera, for: site)
            t.check(store.decision(.camera, for: site, isPrivate: true) == .block, "a block counts everywhere")
        },
        RegressionCase("b5d84686 hidden-page-permission", "A remembered permission let a page in no window use the camera or the location", engine: .webkit) { t in
            let port = await t.pages("<p>camera</p>")
            let window = t.window()
            guard let front = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = front.webView else { return }
            final class Origin: NSObject, WKScriptMessageHandler {
                var value: WKSecurityOrigin?
                func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { value = message.frameInfo.securityOrigin }
            }
            let origin = Origin()
            view.configuration.userContentController.add(origin, name: "regressionOrigin")
            _ = await t.js(front, "webkit.messageHandlers.regressionOrigin.postMessage(1); 1")
            view.configuration.userContentController.removeScriptMessageHandler(forName: "regressionOrigin")
            guard t.check(await t.until { origin.value != nil }, "the page's origin"), let site = origin.value else { return }
            let hidden = window.model.newTab(url: URL(string: "http://127.0.0.1:\(port)/hidden"), select: false)
            hidden.loadInBackground(size: NSSize(width: 800, height: 600))
            guard t.check(await t.until { hidden.committedURL != nil }, "a page loads in the background"), let page = hidden.webView,
                  t.check(page.window == nil, "it is in no window") else { return }
            let key = SitePermissions.key(site)
            SitePermissions.shared.set(.allow, .camera, for: key)
            t.afterwards { SitePermissions.shared.clear(key) }
            var answers: [String: WKPermissionDecision] = [:]
            @MainActor func ask(_ webView: WKWebView, _ name: String) {
                SitePermissions.shared.request([.camera], origin: site, webView: webView) { answers[name] = $0 }
            }
            // A test's data stores are never kept, which is how Kite knows a private window.
            guard Support.replace(WKWebsiteDataStore.self, NSSelectorFromString("isPersistent"), t, { _ in
                let block: @convention(block) (AnyObject) -> Bool = { _ in true }
                return block
            }) else { return }
            ask(view, "on screen")
            t.check(await t.until(2) { answers["on screen"] == .grant }, "the page on screen gets what was remembered")
            ask(page, "hidden")   // asks the user, which waits until the page is shown
            await t.sleep(0.3)
            t.check(answers["hidden"] != .grant, "the page nobody sees doesn't")
        },
        RegressionCase("b5d84686 pending-internal-load", "While Kite was opening a local file or a data: page itself, a web page could use that permission for another one") { t in
            let window = t.window()
            for (allowed, others) in [("file:///tmp/kite-regression-a.html", ["file:///tmp/kite-regression-b.html"]),
                                      ("data:text/html,a", ["data:text/html,b"]),
                                      ("kite://about", ["kite://about?x=1", "kite://about/x", "kite://settings"])] {
                let tab = window.model.newTab(url: URL(string: "about:blank"))
                tab.load(URL(string: allowed)!)   // the web view's own question comes on a later turn
                for other in others { t.check(!tab.takeAllowedInternalLoad(URL(string: other)!), "\(other) isn't what Kite opened") }
                t.check(tab.takeAllowedInternalLoad(URL(string: allowed)!), "\(allowed) is")
            }
        },
        RegressionCase("b5d84686 private-certificate", "A certificate accepted in a private window stayed accepted after it closed") { t in
            let print = Data([1, 2, 3])
            t.afterwards { CertificateExceptions.reset() }
            CertificateExceptions.allow(host: "regression.example", fingerprint: print, isPrivate: true)
            CertificateExceptions.allow(host: "normal.example", fingerprint: print, isPrivate: false)
            let window = t.app.openWindow(model: BrowserModel(isPrivate: true))
            t.check(CertificateExceptions.isBypassed(host: "regression.example", isPrivate: true), "it is accepted while the window is open")
            window.window?.close()
            t.check(await t.until(2) { !CertificateExceptions.isBypassed(host: "regression.example", isPrivate: true) }, "it is forgotten with the last private window")
            t.check(CertificateExceptions.isBypassed(host: "normal.example", isPrivate: false), "a normal window's stays")
        },
        RegressionCase("b5d84686 symlinked-download", "A download was written through a dangling symlink placed in the downloads folder") { t in
            let folder = t.folder(), link = folder.appendingPathComponent("report.txt")
            try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("elsewhere.txt"))
            t.equal(DownloadManager.uniqueDestination(in: folder, for: "report.txt", avoiding: []).lastPathComponent, "report 2.txt", "the free name")
            let partial = folder.appendingPathComponent(".partial")
            try? Data("report".utf8).write(to: partial)
            let done = try? DownloadManager.finishFile(partial, to: link, replacing: nil, source: nil, isPrivate: false, avoiding: [])
            t.equal(done?.lastPathComponent, "report 2.txt", "where the file ends up")
        },
        RegressionCase("b5d84686 private-download-notice", "Finishing a private download announced its path to every app", engine: .webkit) { t in
            guard let (_, port) = await t.server({ path, _ in
                path.hasPrefix("/file") ? SelfTestHTTPServer.Response(type: "application/octet-stream", body: Data("bytes".utf8),
                                                                     headers: ["Content-Disposition": "attachment; filename=\"\(path.dropFirst(6)).bin\""]) : Support.page("<p>page</p>")
            }) else { return }
            final class Listener: NSObject {
                var paths: [String] = []
                @objc func finished(_ note: Notification) { paths.append(note.object as? String ?? "") }
            }
            let listener = Listener(), center = DistributedNotificationCenter.default()
            center.addObserver(listener, selector: #selector(Listener.finished(_:)), name: Notification.Name("com.apple.DownloadFileFinished"), object: nil, suspensionBehavior: .deliverImmediately)
            t.afterwards { center.removeObserver(listener) }
            let id = UUID().uuidString.prefix(8)
            for (window, name) in [(t.window(isPrivate: true), "secret-\(id)"), (t.window(), "public-\(id)")] {
                guard await t.tab("http://127.0.0.1:\(port)/", in: window) != nil,
                      let item = await Support.download("http://127.0.0.1:\(port)/file/\(name)", in: window, t) else { return }
                t.check(await t.until { item.finished }, "\(name) is saved", item.failureMessage ?? "")
            }
            t.check(await t.until { listener.paths.contains { $0.contains("public-\(id)") } }, "the normal one is announced")
            t.check(!listener.paths.contains { $0.contains("secret-\(id)") }, "the private one isn't")
        },
        RegressionCase("b5d84686 private-downloads-end", "Closing the last private window left its downloads running and listed") { t in
            guard let (_, port) = await t.server({ path, headers in path == "/file" ? Support.slowFile(headers) : Support.page("<p>page</p>") }) else { return }
            let base = "http://127.0.0.1:\(port)", normal = t.window(), secret = t.app.openWindow(model: BrowserModel(isPrivate: true))
            t.afterwards { if t.app.windows.contains(where: { $0 === secret }) { secret.window?.close() } }
            guard await t.tab(base + "/", in: normal) != nil, await t.tab(base + "/", in: secret) != nil,
                  let kept = await Support.download(base + "/file", in: normal, t), let item = await Support.download(base + "/file", in: secret, t) else { return }
            _ = await t.until(item.chromium == nil ? 5 : 0.5) { item.completedBytes > 50_000 }
            t.check(!item.finished && !item.failed, "the private one is running")
            secret.window?.close()
            t.check(await t.until { !DownloadManager.shared.items.contains { $0 === item } }, "it leaves the list")
            t.check(item.failed && !item.finished, "and ends")
            t.check(DownloadManager.shared.items.contains { $0 === kept } && !kept.failed, "a normal one goes on")
        },
        RegressionCase("b5d84686 command-click-schemes", "⌘-click on a crafted link opened a data:, file: or Kite page as a tab") { t in
            let links = ["data:text/html,spoof", "file:///etc/hosts", "kite://settings", "javascript:void(0)", "/web"]
            guard let window = await clickLinks(t, links, .command) else { return }
            @MainActor func opened() -> [URL] { window.model.allTabs.dropFirst().compactMap(\.committedURL) }
            t.check(await t.until { opened().contains { $0.path == "/web" } }, "the web link opens a tab")
            // (Chromium leaves an empty tab for an address it refuses.)
            t.check(opened().allSatisfy { $0.path == "/web" || $0.scheme == "about" }, "the others don't", "\(opened())")
            if window.model.selectedTab?.webView?.isChromium == false { t.equal(window.model.allTabs.count, 2, "tabs") }
        },
        RegressionCase("b5d84686 peek-schemes", "⇧-click opened a Peek for an address that isn't a web page") { t in
            guard let window = await clickLinks(t, ["data:text/html,spoof", "file:///etc/hosts", "kite://settings"], .shift) else { return }
            t.check(window.peek == nil, "no Peek opens", window.peek?.tab.url?.absoluteString ?? "")
            guard let web = await clickLinks(t, ["/web"], .shift) else { return }
            t.check(await t.until { web.peek?.tab.url?.path == "/web" }, "a web link does open one")
            web.closePeek(animated: false)
        },
    ]

    /// Clicks every link with `flags`; the window, once each click had its effect. The links are in a frame: a page's own
    /// links to such addresses are refused earlier, as loads of the tab itself.
    private static func clickLinks(_ t: RegressionTest, _ links: [String], _ flags: NSEvent.ModifierFlags) async -> BrowserWindowController? {
        let html = links.enumerated().map { "<a href=\"\($1)\" style='position:absolute;left:20px;top:\(20 + $0 * 50)px;width:240px;height:30px;display:block'>link</a>" }.joined()
        guard let (server, port) = await t.server({ path, _ in
            Support.page("<body style='margin:0'>" + (path == "/frame" ? html : "<iframe src='/frame' style='border:0;position:absolute;left:0;top:0;width:100%;height:100%'></iframe>"))
        }) else { return nil }
        let window = t.window()
        guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView,
              t.check(await t.until { server.hits("/frame") == 1 }, "the frame loads") else { return nil }
        await t.sleep(0.2)
        let width = await t.js(tab, "innerWidth") as? Double ?? 0
        for index in links.indices {
            await AgentInput.testLinkClick(view, css: CGPoint(x: 120, y: 35 + index * 50), viewportWidth: width, flags: flags)
            await t.sleep(0.25)
        }
        return window
    }
}
#endif
