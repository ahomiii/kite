import AppKit
import WebKit

/// Serves `kite://<page>` from HTML files bundled in Resources/Pages and gives
/// those pages (and only those) a JSON bridge: `await kite.call(cmd, args)`.
/// Pages: newtab (fallback), bookmarks, settings, about, source, terms; history,
/// downloads and passwords only send old links on to Settings (Downloads for
/// downloads). Each is served with the interface preset's look (`data-ui`).
@MainActor
final class InternalPages: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply {
    static let shared = InternalPages()
    static let scheme = "kite"
    static let pages = ["history", "bookmarks", "downloads", "settings", "newtab", "about", "passwords", "source", "terms"]

    /// Chrome-style aliases typed into the address bar.
    static func resolve(_ text: String) -> URL? {
        let lower = text.lowercased()
        for prefix in ["kite://", "brave://", "chrome://", "about:", "arc://"] where lower.hasPrefix(prefix) {
            let page = String(lower.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if page == "blank" { return URL(string: "about:blank") }
            // Pages that moved into Settings open its tab (reused), not a page that forwards there.
            if ["history", "downloads", "passwords", "engine"].contains(page) { return Settings.url(section: page) }
            if pages.contains(page) { return URL(string: "kite://\(page)") }
            // A settings section: kite://settings#privacy, chrome://settings/searchEngines…
            if let url = URL(string: "kite://" + text.dropFirst(prefix.count)), Settings.isSettings(url) {
                return Settings.url(section: Settings.section(of: url))
            }
        }
        return nil
    }

    // Pages define their own shim (Pages/kite.js):
    //   window.kite = { call: (cmd, args) => webkit.messageHandlers.kite.postMessage({cmd, args}) }
    // so nothing is injected into ordinary web pages.

    /// Web views that loaded a kite:// page, for the live preset switch.
    private let pageViews = NSHashTable<WKWebView>.weakObjects()

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: .interfaceDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InternalPages.shared.interfaceChanged() }
        }
        EnginePage.startBroadcasting()
    }

    /// Fires `event` (detail: `json`, a JSON value Kite made) in every open kite://`host` page `include` accepts.
    func sendEvent(_ event: String, json: String, host: String, include: (WKWebView) -> Bool = { _ in true }) {
        let script = "dispatchEvent(new CustomEvent('\(event)', { detail: \(json) }))"
        for webView in pageViews.allObjects where webView.url?.scheme == Self.scheme && webView.url?.host == host && include(webView) {
            webView.evaluateJavaScript(script)
        }
    }

    /// Every open kite:// page takes the new preset's look (kite.css `data-ui`), and
    /// pages that lay out by preset (settings) get a `kite:ui` event.
    private func interfaceChanged() {
        let ui = Preferences.shared.interface.rawValue
        let script = "document.documentElement.dataset.ui = '\(ui)'; dispatchEvent(new CustomEvent('kite:ui', { detail: '\(ui)' }))"
        for webView in pageViews.allObjects where webView.url?.scheme == Self.scheme {
            webView.evaluateJavaScript(script)
        }
    }

    /// The browser window a kite:// page's command acts on: the page's own window,
    /// else (a page not on screen) the front browser window, opened if there is none.
    static func browserWindow(for webView: WKWebView? = nil, create: Bool = true) -> BrowserWindowController? {
        if let own = webView?.window?.windowController as? BrowserWindowController { return own }
        let app = NSApp.delegate as? AppDelegate
        let front = app?.windows.last { !$0.model.isPrivate } ?? app?.windows.last
        if let front {
            if !AppDelegate.isBackground && webView != nil { front.window?.makeKeyAndOrderFront(nil) }
            return front
        }
        return create ? app?.openWindow(model: BrowserModel(isPrivate: false)) : nil
    }

    func register(on configuration: WKWebViewConfiguration) {
        // Configurations WebKit copies for window.open already carry the handler.
        if configuration.urlSchemeHandler(forURLScheme: Self.scheme) == nil {
            configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        }
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "kite")
    }

    // MARK: Scheme


    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        // kite://welcome only in the welcome window (Onboarding), never in a tab.
        guard let url = task.request.url, let host = url.host, Self.pages.contains(host) || (host == "welcome" && Onboarding.hosts(webView)) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        // History and bookmarks only use icons already stored by Kite.
        // Never contact a site just because the user opened a local list.
        if url.path == "/cached-icon", ["settings", "bookmarks", "history"].contains(host),
           let page = webView.url, page.scheme == Self.scheme, page.host == host,
           let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "host" })?.value,
           let source = URL(string: "https://" + name), source.host == name,
           let icon = FaviconStore.shared.cachedIcon(for: source),
           let image = (icon.representations.first as? NSBitmapImageRep)?.cgImage
               ?? icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            sendIcon(image, url: url, to: task)
            return
        }
        // Shared assets: kite://<page>/<file> → Pages/<file>; the page itself → Pages/<page>.html.
        let file = url.path.isEmpty || url.path == "/" ? "\(host).html" : String(url.path.dropFirst())
        guard (file != "welcome.html" || host == "welcome"), var data = BundledPages.data(file) else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
        if (file as NSString).pathExtension == "html" {
            // The preset's look from the first paint: <html data-ui="…"> (kite.css).
            let attributes = " data-ui=\"\(Preferences.shared.interface.rawValue)\""
            var text = String(decoding: data, as: UTF8.self)
            if let range = text.range(of: "<html") {
                text.replaceSubrange(range, with: "<html" + attributes)
                data = Data(text.utf8)
            }
            pageViews.add(webView)
        }
        let type: String
        switch (file as NSString).pathExtension {
        case "css": type = "text/css"
        case "js": type = "text/javascript"
        case "svg": type = "image/svg+xml"
        case "png": type = "image/png"
        case "jpg": type = "image/jpeg"
        case "heic": type = "image/heic"
        default: type = "text/html"
        }
        // No network access, no form posts, and never inside web pages' frames (clickjacking);
        // bookmarks and terms may be framed only by Kite's own kite:// pages (inline in Settings).
        let embeddable = (url.path.isEmpty || url.path == "/") && (host == "bookmarks" || host == "terms")
        let frameSrc = host == "settings" ? "kite:" : "'none'"
        var headers: [String: String] = [
            "Content-Type": type + "; charset=utf-8",
            "Content-Security-Policy": "default-src kite: data: https:; script-src kite: 'unsafe-inline'; style-src kite: 'unsafe-inline'; img-src kite: data:; connect-src 'none'; frame-src \(frameSrc); frame-ancestors \(embeddable ? "kite:" : "'none'"); form-action 'none'",
        ]
        if !embeddable { headers["X-Frame-Options"] = "DENY" }
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { iconTasks.remove(ObjectIdentifier(task)) }

    /// Icon requests being encoded. A stopped one must not be answered (WebKit throws).
    private var iconTasks: Set<ObjectIdentifier> = []

    /// Answers with `image` as a PNG, encoded off the main thread: a history list asks for
    /// dozens of icons at once, the moment it appears.
    private func sendIcon(_ image: CGImage, url: URL, to task: WKURLSchemeTask) {
        iconTasks.insert(ObjectIdentifier(task))
        let box = UncheckedBox((task, image))
        DispatchQueue.global(qos: .userInitiated).async {
            let data = NSBitmapImageRep(cgImage: box.value.1).representation(using: .png, properties: [:])
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let task = box.value.0
                    guard self.iconTasks.remove(ObjectIdentifier(task)) != nil else { return }
                    guard let data else { task.didFailWithError(URLError(.cannotDecodeContentData)); return }
                    task.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data)
                    task.didFinish()
                }
            }
        }
    }

    // MARK: Bridge

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.frameInfo.securityOrigin.protocol == Self.scheme,
              let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else {
            replyHandler(nil, "forbidden"); return
        }
        let args = body["args"] as? [String: Any] ?? [:]
        // A page an AI agent has driven (AgentHooks.markControlled) never gets the
        // sensitive commands, even if it somehow shows a kite:// page.
        if let webView = message.webView, AgentHooks.isControlled(webView), Self.isSensitive(cmd, args) {
            replyHandler(nil, "This tab was controlled by an AI agent. Open this page in a new tab to do that.")
            return
        }
        let controller = message.webView?.window?.windowController as? BrowserWindowController
        handle(cmd, args, controller: controller, webView: message.webView, reply: replyHandler)
    }

    /// Commands that reveal secrets, weaken security or destroy data.
    static func isSensitive(_ cmd: String, _ args: [String: Any]) -> Bool {
        if cmd.hasPrefix("passwords.") || cmd.hasPrefix("autofill.") || cmd.hasPrefix("agent.") || cmd.hasPrefix("updater.")
            || cmd.hasPrefix("loginSync.") || cmd.hasPrefix("profiles.") || cmd.hasPrefix("import.") || cmd.hasPrefix("shortcuts.")
            || cmd.hasPrefix("engine.") {
            return true
        }
        switch cmd {
        case "browsingData.clear", "history.clear", "downloads.open", "downloads.reveal",
             "downloads.clear", "downloads.chooseFolder", "siteData.remove", "permissions.set",
             "permissions.clear", "permissions.list", "siteData.list", "shields.disable", "shields.enable", "source.fetch",
             "defaultBrowser.set", "welcome.show", "settings.reset", "settings.undoReset":
            return true
        case "settings.set":
            // Also every setting agents may not change themselves (telemetry consent, password sync…).
            if !AgentTools.agentMayChange(args["key"] as? String ?? "") { return true }
            let key = (args["key"] as? String ?? "").lowercased()
            return key.hasPrefix("agent") || key.hasPrefix("passwords.")
                || ["adblocking", "blockcookiebanners", "striptrackingparameters",
                    "blockcloakedtrackers", "globalprivacycontrol", "restoresession",
                    "developertools", "automaticallyupdates", "betaupdates",
                    LoginSync.prefKey.lowercased()].contains(key)
        default: return false
        }
    }

    /// URLs the bridge's `open` may load: web pages, Kite's own pages and about:blank.
    /// Never javascript: (it would run in this privileged origin), data: or file:.
    static func isOpenable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host != nil
        case scheme: return true
        case "about": return url.absoluteString.lowercased() == "about:blank"
        default: return false
        }
    }

    /// Settings ▸ Downloads lists the downloads of its window's kind: a private
    /// window's own, else the normal ones (never private downloads in a normal window).
    private func visibleDownloads(_ controller: BrowserWindowController?) -> [DownloadManager.Item] {
        guard let controller else { return DownloadManager.shared.items.filter { !$0.isPrivate } }
        return DownloadManager.shared.items(visibleIn: controller.model)
    }

    private func handle(_ cmd: String, _ args: [String: Any], controller: BrowserWindowController?, webView: WKWebView?,
                        reply: @escaping @MainActor (Any?, String?) -> Void) {
        if Onboarding.handle(cmd, args, webView: webView, reply: reply) { return }
        if FeatureBridge.handle(cmd, args, controller: controller, webView: webView, reply: reply) { return }
        if Shortcuts.handle(cmd, args, webView: webView, reply: reply) { return }   // Settings ▸ Keyboard shortcuts
        if EnginePage.handle(cmd, args, webView: webView, reply: reply) { return }   // Settings ▸ Browser engine
        let str = { (key: String) in args[key] as? String ?? "" }
        /// Integers from JSON (numbers may arrive as Double); nil when not finite or out of range.
        let int = { (key: String, range: ClosedRange<Int>) -> Int? in
            guard let number = args[key] as? NSNumber, number.doubleValue.isFinite,
                  number.doubleValue >= Double(range.lowerBound), number.doubleValue <= Double(range.upperBound) else { return nil }
            return number.intValue
        }
        switch cmd {
        // History
        case "history.list":
            HistoryStore.shared.list(query: str("query"), limit: int("limit", 1...10_000) ?? 100,
                                     offset: int("offset", 0...10_000_000) ?? 0) { entries in
                let rows = entries.map { ["url": $0.url.absoluteString, "title": $0.title, "visits": $0.visits,
                                          "time": $0.lastVisit.timeIntervalSince1970 * 1000] as [String: Any] }
                DispatchQueue.main.async { MainActor.assumeIsolated { reply(rows, nil) } }
            }
        case "history.delete":
            HistoryStore.shared.delete(urls: args["urls"] as? [String] ?? []) { ok in
                reply(ok, ok ? nil : "Could not delete the selected visits.")
            }
        case "history.clear":
            HistoryStore.shared.clear { ok in reply(ok, ok ? nil : "Could not clear history.") }
            Predict.forget()   // what Kite learned is derived from history
            PasskeyRelay.forgetSites()

        // Bookmarks
        case "bookmarks.tree":
            reply(Self.json(BookmarkStore.shared.bar, BookmarkStore.shared.other), nil)
        case "bookmarks.add":
            if let url = URL(string: str("url")) {
                BookmarkStore.shared.add(url: url, title: str("title"), to: folder(str("parent")))
            } else if !str("title").isEmpty {
                BookmarkStore.shared.addFolder(title: str("title"), to: folder(str("parent")))
            }
            reply(true, nil)
        case "bookmarks.remove":
            if let node = node(str("id")) { BookmarkStore.shared.remove(node) }
            reply(true, nil)
        case "bookmarks.update":
            if let node = node(str("id")) { BookmarkStore.shared.rename(node, title: str("title"), url: URL(string: str("url"))) }
            reply(true, nil)
        case "bookmarks.move":
            if let node = node(str("id")), let target = folder(str("parent")) {
                BookmarkStore.shared.move(node, to: target, index: int("index", 0...Int(Int32.max)) ?? .max)
            }
            reply(true, nil)
        case "bookmarks.import":
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.html]
            if panel.runModal() == .OK, let url = panel.url, let html = try? String(contentsOf: url, encoding: .utf8) {
                reply(BookmarkStore.shared.importHTML(html), nil)
            } else { reply(0, nil) }
        // Reading list (a section of the Bookmarks page; only Arc also has a side panel)
        case "readingList.list":
            reply(ReadingList.shared.items.sorted { ($0.read ? 1 : 0, -$0.added.timeIntervalSince1970) < ($1.read ? 1 : 0, -$1.added.timeIntervalSince1970) }.map {
                ["id": $0.id.uuidString, "url": $0.url.absoluteString, "title": $0.title, "read": $0.read,
                 "added": $0.added.timeIntervalSince1970 * 1000] as [String: Any]
            }, nil)
        case "readingList.remove":
            if let id = UUID(uuidString: str("id")) { ReadingList.shared.remove(id) }
            reply(true, nil)
        case "readingList.setRead":
            if let id = UUID(uuidString: str("id")) { ReadingList.shared.setRead(id, args["read"] as? Bool ?? true) }
            reply(true, nil)
        case "bookmarks.export":
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "bookmarks.html"
            if panel.runModal() == .OK, let url = panel.url {
                try? BookmarkStore.shared.exportHTML().write(to: url, atomically: true, encoding: .utf8)
            }
            reply(true, nil)

        // Downloads (Settings ▸ Downloads): only the settings page lists them or acts on them.
        case _ where cmd.hasPrefix("downloads.") && !Settings.isSettings(webView?.url):
            reply(nil, "forbidden")
        case "downloads.list":
            reply(visibleDownloads(controller).map { item in
                // File date (for day grouping) and whether a finished file still exists on disk.
                let attrs = item.destination.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
                let date = attrs?[.creationDate] as? Date ?? Date()
                return ["id": item.serial, "name": item.filename, "path": item.destination?.path ?? "",
                        "url": item.sourceURL?.absoluteString ?? "",
                        "received": item.completedBytes, "total": item.totalBytes,
                        "fraction": item.displayFraction ?? -1, "status": DownloadText.status(item),
                        "done": item.finished, "failed": item.failed, "error": item.failureMessage ?? "",
                        "time": date.timeIntervalSince1970 * 1000, "exists": attrs != nil] as [String: Any]
            }, nil)
        case "downloads.open", "downloads.reveal", "downloads.cancel", "downloads.remove":
            // By the item's stable id: a list index shifts when a download starts or is removed.
            guard let id = int("id", 1...Int(Int32.max)),
                  let item = visibleDownloads(controller).first(where: { $0.serial == id }) else { reply(false, nil); return }
            switch cmd {
            case "downloads.open": if let path = item.destination { NSWorkspace.shared.open(path) }
            case "downloads.reveal": DownloadManager.shared.reveal(item)
            case "downloads.cancel": DownloadManager.shared.cancel(item)
            default: DownloadManager.shared.remove(item)
            }
            reply(true, nil)
        case "downloads.clear":
            // Only what this window lists: not other private groups' or normal windows' records.
            let visible = Set(visibleDownloads(controller).map(ObjectIdentifier.init))
            DownloadManager.shared.clearFinished { visible.contains(ObjectIdentifier($0)) }
            reply(true, nil)

        // Settings (one list for every preset: SettingsStore)
        case "settings.get":
            reply(SettingsStore.snapshot(), nil)
        case "settings.set":
            reply(SettingsStore.set(str("key"), args["value"]), nil)
        case "agent.copySetupPrompt":
            // The one setup for every agent (AgentGuide); the test pasteboard in test runs.
            reply(AgentSetup.copyPrompt(), nil)
        case "agent.resetAccess":
            // New token: every client (and the stdio bridge) must reconnect and be approved again.
            if AgentServer.shared.rotateToken() { reply(true, nil) }
            else { reply(nil, "Kite couldn’t save the new token and turned agent access off. Check available disk space and try again.") }

        // Navigation
        case "open":
            guard let url = URL(string: str("url")), Self.isOpenable(url) else { reply(nil, "This kind of link can't be opened from here."); return }
            (controller ?? Self.browserWindow(for: webView))?.open(url, newTab: args["newTab"] as? Bool ?? false)
            reply(true, nil)

        case "topSites":
            HistoryStore.shared.topSites(limit: int("limit", 1...100) ?? 8) { entries in
                let rows = entries.map { ["url": $0.url.absoluteString, "title": $0.title] }
                DispatchQueue.main.async { MainActor.assumeIsolated { reply(rows, nil) } }
            }
        case _ where cmd.hasPrefix("passwords."):
            PasswordsPage.handle(cmd, args, webView: webView, reply: reply)
        case _ where cmd.hasPrefix("autofill."):
            AutofillPage.handle(cmd, args, reply: reply)
        default:
            reply(nil, "unknown command")
        }
    }

    private func node(_ id: String) -> BookmarkStore.Node? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        func find(_ node: BookmarkStore.Node) -> BookmarkStore.Node? {
            if node.id == uuid { return node }
            for child in node.children ?? [] { if let hit = find(child) { return hit } }
            return nil
        }
        return find(BookmarkStore.shared.bar) ?? find(BookmarkStore.shared.other)
    }

    private func folder(_ id: String) -> BookmarkStore.Node? {
        node(id).flatMap { $0.isFolder ? $0 : nil }
    }

    private static func json(_ nodes: BookmarkStore.Node...) -> [[String: Any]] {
        func encode(_ node: BookmarkStore.Node) -> [String: Any] {
            var out: [String: Any] = ["id": node.id.uuidString, "title": node.title,
                                      "added": node.added.timeIntervalSince1970 * 1000]
            if let url = node.url { out["url"] = url.absoluteString }
            if let children = node.children { out["children"] = children.map(encode) }
            return out
        }
        return nodes.map(encode)
    }
}

/// Files of Resources/Pages (internal pages, their CSS/JS, the reader scripts). The app
/// build stores the text files LZFSE-compressed as `<file>.lzfse` (scripts/build-app.sh:
/// 372 → 118 KB on disk; reading one costs well under a millisecond).
enum BundledPages {
    private static let folder = AppPaths.bundledResource("Pages")

    static func data(_ file: String) -> Data? {
        guard let folder, !file.contains(".."), !file.hasSuffix(".lzfse") else { return nil }
        let url = folder.appendingPathComponent(file)
        if let packed = try? Data(contentsOf: url.appendingPathExtension("lzfse")) {
            return try? (packed as NSData).decompressed(using: .lzfse) as Data
        }
        return try? Data(contentsOf: url)
    }
}
