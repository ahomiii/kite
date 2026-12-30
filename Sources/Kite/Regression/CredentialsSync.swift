#if DEBUG
import AppKit
import LoginSyncKit
import WebKit

/// Regression tests: sign-in and password sync in the app (the engine alone: Tests/LoginSyncSmoke).
@MainActor
enum CredentialsSync {
    /// Calls `body` right after each `loadHTMLString` of the program: the view, this load and the one before it.
    static func onLoad(_ t: RegressionTest, _ body: @escaping @MainActor (WKWebView, WKNavigation?, WKNavigation?) -> Void) {
        typealias Load = @convention(c) (AnyObject, Selector, NSString, NSURL?) -> Unmanaged<WKNavigation>?
        let selector = #selector(WKWebView.loadHTMLString(_:baseURL:))
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Load.self)
        var before: [ObjectIdentifier: WKNavigation] = [:]
        let block: @convention(block) (WKWebView, NSString, NSURL?) -> WKNavigation? = { view, html, base in
            let navigation = original(view, selector, html, base)?.takeUnretainedValue()
            let previous = before.updateValue(navigation ?? WKNavigation(), forKey: ObjectIdentifier(view))
            DispatchQueue.main.async { MainActor.assumeIsolated { body(view, navigation, previous) } }
            return navigation
        }
        t.replace(WKWebView.self, selector, with: block)
    }

    static let cases: [RegressionCase] = [
        RegressionCase("63761a26 storage-read-after-a-timeout", "Login sync read one site's storage as another's after a load timed out") { t in
            let store = WKWebsiteDataStore.nonPersistent(), local = WebKitLocalStore(dataStore: store)
            let a = await local.writeStorage(origin: "https://one.example", set: ["one": "1"], remove: [])
            let b = await local.writeStorage(origin: "https://two.example", set: ["two": "2"], remove: [])
            t.check(a && b, "two sites have storage")
            // The answer of the load before (it had timed out) arrives while the next site loads.
            onLoad(t) { view, _, previous in
                guard view.configuration.websiteDataStore === store, let previous else { return }
                view.navigationDelegate?.webView?(view, didFinish: previous)
            }
            let one = await local.readStorage(origin: "https://one.example")
            t.equal(one, ["one": "1"], "the first site reads its own")
            let two = await local.readStorage(origin: "https://two.example")
            t.equal(two, ["two": "2"], "the second site reads its own")
            let wrote = await local.writeStorage(origin: "https://one.example", set: ["more": "3"], remove: [])
            let after = await local.readStorage(origin: "https://two.example")
            t.check(wrote && after == ["two": "2"], "a write stays with its site", "\(after ?? [:])")
        },
        RegressionCase("b5d84686 overlapping-storage-reads", "Two storage reads at once could mix two sites' data") { t in
            let local = WebKitLocalStore(dataStore: .nonPersistent())
            let sites = (0..<3).map { "https://site\($0).example" }
            for site in sites { _ = await local.writeStorage(origin: site, set: ["site": site], remove: []) }
            var wrong: [String] = []
            await withTaskGroup(of: (String, [String: String]?).self) { group in
                for index in 0..<12 {
                    let site = sites[index % 3]
                    group.addTask { @MainActor in
                        // Each reader comes back at once: it asks again just as the next one's turn begins.
                        var items: [String: String]?
                        for _ in 0..<3 {
                            items = await local.readStorage(origin: site)
                            if items != ["site": site] { break }
                        }
                        return (site, items)
                    }
                }
                for await (site, items) in group where items != ["site": site] { wrong.append("\(site): \(items.map { "\($0)" } ?? "nothing")") }
            }
            t.check(wrong.isEmpty, "every read gets its own site's items", wrong.joined(separator: ", "))
        },
        RegressionCase("b5d84686 storage-names-and-ports", "Storage of sites on an explicit default port, or with an item named __proto__, didn't sync") { t in
            for (scheme, port, origin) in [("https", 443, "https://a.example"), ("http", 80, "http://a.example"), ("https", 0, "https://a.example"), ("https", 8443, "https://a.example:8443")] {
                let report = PageStorageReport(isMainFrame: true, scheme: scheme, host: "a.example", port: port, body: ["items": ["k": "v"]])
                t.equal(report?.origin, origin, "\(scheme) port \(port)")
            }
            final class Receiver: NSObject, WKScriptMessageHandler {
                var report: PageStorageReport?
                func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { report = PageStorageReport(message) }
            }
            let receiver = Receiver(), configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.add(receiver, contentWorld: .defaultClient, name: "storage")
            configuration.userContentController.addUserScript(WKUserScript(source: PageStorageReport.source(handlerName: "storage"), injectionTime: .atDocumentEnd,
                                                                           forMainFrameOnly: true, in: .defaultClient))
            let port = await t.pages("<script>localStorage.setItem('__proto__', 'proto'); localStorage.setItem('plain', 'p')</script>")
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
            view.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
            _ = await t.until { view.url != nil && !view.isLoading }
            _ = try? await view.evaluateJavaScript("dispatchEvent(new Event('pagehide')); 1")
            _ = await t.until(3) { receiver.report != nil }
            t.equal(receiver.report?.items, ["__proto__": "proto", "plain": "p"], "a page's items")
            let local = WebKitLocalStore(dataStore: configuration.websiteDataStore)
            let read = await local.readStorage(origin: "http://127.0.0.1:\(port)")
            t.equal(read, ["__proto__": "proto", "plain": "p"], "and read by sync")
        },
        RegressionCase("15dd125e media-is-not-interrupted", "A sign-in arriving from another device reloaded a tab in the middle of a video") { t in
            // Two seconds of silence.
            func le(_ n: UInt32, _ size: Int) -> [UInt8] { (0..<size).map { UInt8(n >> (8 * UInt32($0)) & 255) } }
            let samples: UInt32 = 16_000
            let head = Array("RIFF".utf8) + le(36 + samples, 4) + Array("WAVEfmt ".utf8) + le(16, 4) + le(1, 2) + le(1, 2) + le(8000, 4) + le(8000, 4) + le(1, 2) + le(8, 2)
            let wav = Data(head + Array("data".utf8) + le(samples, 4) + [UInt8](repeating: 128, count: Int(samples)))
            guard let port = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                if path == "/a.wav" { response.type = "audio/wav"; response.body = wav }
                else { response.body = Data("<!doctype html><video id=v muted loop playsinline src=/a.wav></video>".utf8) }
                return response
            })?.1, let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()), let view = tab.webView else { return }
            let played = await t.run(tab, "try { await v.play(); return String(!v.paused) } catch (e) { return e.name }")
            guard t.check(played == "true", "the video plays", played) else { return }
            var reloads = 0
            SignInWatcher.reloadIfUntouched(view) { reloads += 1 }
            await t.sleep(0.6)
            t.equal(reloads, 0, "a playing page is left alone")
            _ = await t.run(tab, "v.pause(); return 1")
            SignInWatcher.reloadIfUntouched(view) { reloads += 1 }
            t.check(await t.until(3) { reloads == 1 }, "a page nobody uses reloads")
        },
        RegressionCase("b5d84686 private-clean-up", "Deleting a site's cookies in a private window counted as a clean-up of the normal windows, so the next sign-out there didn't sync") { t in
            let port = await t.pages("<title>site</title>")
            let engine = LoginSyncEngine(transport: FolderTransport(folder: t.folder(), secret: "fixture"), local: WebKitLocalStore(dataStore: .nonPersistent()),
                                         stateURL: nil, options: .init(siteOf: { $0 }))
            t.setStored(LoginSync.shared, "engine", engine as LoginSyncEngine?)
            func clearing() -> [String] { (StoredProperty.pointer(engine, "clearing", as: [String: Date].self)?.pointee.keys).map(Array.init) ?? ["?"] }
            func button(_ view: NSView, _ title: String) -> NSView? {
                if view is HoverRow, view.accessibilityLabel() == title { return view }
                return view.subviews.lazy.compactMap { button($0, title) }.first
            }
            for isPrivate in [true, false] {
                let window = t.window(isPrivate: isPrivate)
                guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let anchor = window.window?.contentView else { return }
                let panel = SiteInfoPanel.shared
                panel.show(for: tab, controller: window, anchor: anchor)
                panel.build(.cookies)
                let row = NSApp.windows.lazy.compactMap { $0.contentView.flatMap { button($0, "Delete cookies and site data") } }.first
                t.check(row?.accessibilityPerformPress() == true, "the site's cookies are deleted in the \(isPrivate ? "private" : "normal") window")
                t.equal(clearing(), isPrivate ? [] : ["127.0.0.1"], "clean-ups of the normal windows' sites")
                await t.sleep(0.2)
                panel.show(for: tab, controller: window, anchor: anchor)   // open: closes it
            }
        },
        RegressionCase("bad7c79a quit-sends-passwords", "Passwords changed just before quitting weren't sent to the other devices") { t in
            guard let sync = StoredProperty.pointer(PasswordSync.shared, "engine", as: PasswordSyncEngine?.self) else { t.check(false, "password sync's engine"); return }
            let transport = FolderTransport(folder: t.folder(), secret: "fixture")
            var options = PasswordSyncEngine.Options()
            options.sendDelay = 60   // nothing goes out by itself during the case
            let engine = PasswordSyncEngine(transport: transport, local: MacPasswordSyncStore(), stateURL: nil, saltStore: MemorySaltStore(), options: options)
            sync.pointee = engine
            t.afterwards { engine.stop(); sync.pointee = nil }
            await engine.start()
            guard t.check(await t.until(3) { engine.isRunning }, "password sync runs"), let origin = SiteOrigin(string: "https://quit.example") else { return }
            engine.localSaved([(MacPasswordSyncStore.saved(Login(origin: origin, username: "ada")), "fixture-1")])
            t.check(engine.hasChangesToSend, "a changed password waits")
            let before = transport.saves
            var answers = 0
            let reply: @convention(block) (NSApplication, Bool) -> Void = { _, ok in if ok { answers += 1 } }
            t.replace(type(of: NSApp), #selector(NSApplication.reply(toApplicationShouldTerminate:)), with: reply)
            t.setStored(t.app, "isTerminating", false)
            let answer = t.app.applicationShouldTerminate(NSApp)
            t.check(answer == .terminateLater, "quitting waits for it", "\(answer.rawValue)")
            t.check(await t.until(4) { answers == 1 }, "then goes on")
            t.check(transport.saves > before && !engine.hasChangesToSend, "the password is sent")
        },
    ]
}
#endif
