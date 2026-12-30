import AppKit
import WebKit

/// Short ids for this run ("g1", "b3"): stable while Kite runs, cheap in tokens.
@MainActor
final class ShortIDs<Key: Hashable> {
    private let prefix: String
    private var byKey: [Key: Int] = [:]
    private var byNumber: [Int: Key] = [:]
    private var next = 1

    init(_ prefix: String) { self.prefix = prefix }

    func id(_ key: Key) -> String {
        if let n = byKey[key] { return prefix + String(n) }
        let n = next
        next += 1
        byKey[key] = n
        byNumber[n] = key
        return prefix + String(n)
    }

    /// "g3", "3" or 3.
    func key(_ id: String) -> Key? {
        let digits = id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
        return Int(digits).flatMap { byNumber[$0] }
    }
}

/// Browser-level tools: windows, tab management, groups, spaces, page features,
/// emulation, site data, logs, downloads, bookmarks, history, reading list,
/// settings, saved logins and import. See AgentTools.swift for the core.
extension AgentTools {
    func callBrowserTool(_ name: String, _ args: Args) async throws -> Output {
        switch name {
        case "set_window": return try setWindow(args)
        case "update_tab": return try updateTab(args)
        case "duplicate_tab": return try await duplicateTab(args)
        case "reopen_tab": return try await reopenTab(args)
        case "tab_groups": return try tabGroups(args)
        case "spaces": return try spaces(args)
        case "stop": return try stop(args)
        case "drag": return try await drag(args)
        case "get_links": return try await getLinks(args)
        case "save_pdf": return try await savePDF(args)
        case "set_cookie": return try await setCookie(args)
        case "delete_cookies": return try await deleteCookies(args)
        case "storage": return try await storage(args)
        case "clear_site_data": return try await clearSiteData(args)
        case "console_log": return try consoleLog(args)
        case "network_log": return try await networkLog(args)
        case "manage_download": return try await manageDownload(args)
        case "bookmarks_edit": return try bookmarksEdit(args)
        case "history_delete": return try await historyDelete(args)
        case "reading_list": return try readingList(args)
        case "find_in_page": return try await findInPage(args)
        case "set_zoom": return try setZoom(args)
        case "reader_mode": return try await readerMode(args)
        case "picture_in_picture": return try await pictureInPicture(args)
        case "emulate": return try await emulate(args)
        case "shields": return try shields(args)
        case "site_permissions": return try await sitePermissions(args)
        case "settings_get": return settingsGet(args)
        case "settings_set": return try settingsSet(args)
        case "fill_saved_login": return try await fillSavedLogin(args)
        case "import_browser_data": return try await importBrowserData(args)
        case "split_view": return try splitView(args)
        default: return .error("Unknown tool \(name)")
        }
    }

    // MARK: Ids

    func groupNumber(_ group: TabGroup) -> String { groupIDs.id(group.id) }
    func downloadNumber(_ item: DownloadManager.Item) -> String { downloadIDs.id(ObjectIdentifier(item)) }
    func bookmarkNumber(_ node: BookmarkStore.Node) -> String { bookmarkIDs.id(node.id) }

    func downloadInfo(_ item: DownloadManager.Item) -> [String: Any] {
        var info: [String: Any] = ["id": downloadNumber(item), "name": item.filename, "path": item.destination?.path ?? "",
         "url": item.sourceURL?.absoluteString ?? "",
         "received": item.completedBytes, "total": item.totalBytes,
         "state": item.failed ? "failed" : item.finished ? "done" : item.isPaused ? "paused" : "downloading"]
        if item.failed, let reason = item.failureMessage { info["error"] = reason }
        return info
    }

    /// The website data store a tab uses (the profile's, or the agent's private one).
    func dataStore(for tab: Tab?) -> WKWebsiteDataStore {
        if let tab, tab.isPrivate { return tab.webView?.configuration.websiteDataStore ?? WebEngine.shared.dataStore(isPrivate: true, group: tab.owner?.privateGroup ?? .agent) }
        return WebEngine.shared.dataStore(isPrivate: false)
    }

    /// `url` if given, else the tab's page (either must be http/https).
    func webURL(_ args: Args) throws -> (URL, Tab?) {
        let tab = args.int("tab") != nil || args.string("url") == nil ? try self.tab(args) : nil
        let text = args.string("url") ?? tab?.webView?.url?.absoluteString ?? tab?.url?.absoluteString ?? ""
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw Failure("Pass `url` (http/https), or use a tab that shows a web page.")
        }
        return (url, tab)
    }

    // MARK: Windows

    func setWindow(_ args: Args) throws -> Output {
        guard let controller = try window(args) ?? frontController, let window = controller.window else {
            throw Failure("No window. Call new_window first.")
        }
        use(controller.model)
        var notes: [String] = []
        if args.bool("show") == true {
            if AgentHeadless.isHidden { throw Failure("Kite runs headless: windows can only be shown once the user opens Kite.") }
            notes.append(AgentHeadless.show(controller) ? "Moved on screen." : "Already a normal window.")
        }
        let hidden = AgentHeadless.isHiddenWindow(window)
        if ["x", "y", "width", "height"].contains(where: { args.double($0) != nil }) {
            var frame = window.frame
            let top = frame.maxY
            if let w = args.double("width") { frame.size.width = CGFloat(min(max(w, 300), 8000)) }
            if let h = args.double("height") { frame.size.height = CGFloat(min(max(h, 200), 8000)) }
            frame.origin.y = top - frame.height   // resizing keeps the top-left corner
            if hidden {
                if args.double("x") != nil || args.double("y") != nil { notes.append("x/y ignored: headless windows stay off-screen.") }
            } else {
                if let x = args.double("x") { frame.origin.x = CGFloat(x) }
                if let y = args.double("y") { frame.origin.y = CGFloat(y) }
            }
            if frame.width < window.minSize.width || frame.height < window.minSize.height {
                window.minSize = NSSize(width: min(window.minSize.width, frame.width), height: min(window.minSize.height, frame.height))
            }
            window.setFrame(frame, display: true)
        }
        if let minimized = args.bool("minimized") {
            if hidden || AppDelegate.isBackground { notes.append("minimized ignored: Kite runs in the background.") }
            else if minimized { window.miniaturize(nil) } else { window.deminiaturize(nil) }
        }
        if args.bool("focus") == true, !hidden, !AppDelegate.isBackground {
            // Comes to the front of Kite's windows; Kite itself is only activated if it already is.
            if NSApp.isActive { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        }
        var text = AgentTools.jsonText(windowInfo(controller, front: frontController))
        if !notes.isEmpty { text += "\n" + notes.joined(separator: " ") }
        return .text(text)
    }

    // MARK: Tabs

    func updateTab(_ args: Args) throws -> Output {
        let tab = try self.tab(args, required: true)
        guard var controller = controller(of: tab) else { throw Failure("Tab not found.") }
        if let muted = args.bool("muted") { tab.setMuted(muted) }
        if let favorite = args.bool("favorite"), favorite != (tab.kind == .favorite) {
            controller.model.move(tab, to: favorite ? .favorites : .tabs, index: favorite ? .max : 0)
        }
        if let pinned = args.bool("pinned"), pinned != (tab.kind == .pinned) {
            controller.model.move(tab, to: pinned ? .pinned : .tabs, index: pinned ? .max : 0)
        }
        if args.int("window") != nil, let target = try window(args), target !== controller {
            let source = controller
            guard source.model.isPrivate == target.model.isPrivate, source.model.privateGroup == target.model.privateGroup else {
                throw Failure("Tabs only move between windows of the same kind (normal to normal, private to private).")
            }
            source.model.release(tab)
            tab.kind = .normal
            tab.homeURL = nil
            tab.groupID = nil
            target.model.insert(tab, select: true)
            if source.model.allTabs.isEmpty { source.close() }
            controller = target
        }
        if let index = args.int("index") {
            let model = controller.model
            let section = model.section(of: tab)
            model.move(tab, to: section, index: max(0, index))
        }
        return .json(tabInfo(tab, window: controller))
    }

    func duplicateTab(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        guard let controller = controller(of: tab) else { throw Failure("Tab not found.") }
        try checkAccess(tab)
        let copy = Tab(url: tab.url ?? tab.webView?.url, title: tab.title, isPrivate: controller.model.isPrivate)
        copy.interactionState = TabState(tab.webView?.interactionState) ?? tab.interactionState
        return try await openOwn(copy, from: controller, after: tab, args)
    }

    func reopenTab(_ args: Args) async throws -> Output {
        guard let controller = try window(args) ?? frontController else { throw Failure("No window.") }
        let model = controller.model
        guard let record = model.recentlyClosed.first else { throw Failure("No recently closed tab in window \(number(controller)).") }
        if let url = record.url, Self.isRestricted(url) { throw Failure("The last closed tab showed one of Kite's own pages; agents can't reopen it.") }
        if AgentHeadless.isAgentModel(model) {
            model.reopenClosedTab()
            guard let tab = model.selectedTab else { throw Failure("Could not reopen the tab.") }
            tab.agentClient = args.client
            AgentWorkspace.shared.setCurrent(tab, client: args.client)
            return .json(tabInfo(tab, window: controller))
        }
        // The user's window: the agent gets a tab of its own with that page, and the user can still reopen theirs.
        let tab = Tab(url: record.url, title: record.title, isPrivate: model.isPrivate)
        tab.interactionState = record.state
        return try await openOwn(tab, from: controller, after: nil, args)
    }

    /// A tab made from another one is the agent's own, by the rules of new_tab: off-screen or in its group
    /// of the user's window, never selected there, and its current tab from now on. Copies of private tabs
    /// stay in their (agent's) private window.
    private func openOwn(_ tab: Tab, from controller: BrowserWindowController, after anchor: Tab?, _ args: Args) async throws -> Output {
        tab.agentClient = args.client
        var window = controller
        let inOwnWindow = AgentHeadless.isAgentModel(controller.model)
        if !controller.model.isPrivate, !(inOwnWindow && anchor?.agentClient == args.client),
           let home = AgentWorkspace.shared.open(tab, client: args.client) {
            window = home
        } else {
            controller.model.insert(tab, after: anchor, select: inOwnWindow)
        }
        AgentWorkspace.shared.setCurrent(tab, client: args.client)
        if AgentHeadless.isAgentModel(window.model) { use(window.model) }
        if !tab.isNewTabPage {
            _ = try live(tab)
            await waitForLoad(tab, timeout: 15)
        }
        AgentHub.shared.refreshIndicator()
        return .json(tabInfo(tab, window: window))
    }

    func stop(_ args: Args) throws -> Output {
        let tab = try self.tab(args)
        tab.stop()
        return .text("Stopped loading tab \(number(tab)) at \(Self.show(tab.webView?.url ?? tab.url)).")
    }

    // MARK: Tab groups

    private func findGroup(_ id: String?) throws -> (TabGroup, BrowserWindowController) {
        guard let id, let uuid = groupIDs.key(id) else { throw Failure("Pass `group` (an id like \"g1\" from tab_groups list).") }
        for controller in controllers {
            if let group = controller.model.group(id: uuid) { return (group, controller) }
        }
        throw Failure("No tab group \(id). Call tab_groups(action: \"list\").")
    }

    private func tabsArgument(_ args: Args) throws -> [Tab] {
        let ids: [Int]
        if let raw = args.raw["tabs"] {
            guard let list = raw as? [Any] else { throw Failure("Pass an array of tab ids.") }
            ids = try list.map {
                guard let id = Args(["tab": $0]).targetID("tab") else { throw Failure("Invalid tab id. Call list_tabs.") }
                return id
            }
        } else { ids = args.targetID("tab").map { [$0] } ?? [] }
        return try ids.map { n in
            guard let uuid = tabUUIDs[n], let tab = allTabs.first(where: { $0.id == uuid }) else {
                throw Failure("No tab with id \(n). Call list_tabs.")
            }
            return tab
        }
    }

    private func groupInfo(_ group: TabGroup, _ controller: BrowserWindowController) -> [String: Any] {
        ["id": groupNumber(group), "window": number(controller), "title": group.title, "color": group.color.rawValue,
         "collapsed": group.isCollapsed, "tabs": controller.model.tabs(in: group).map { number($0) }]
    }

    func tabGroups(_ args: Args) throws -> Output {
        let action = (args.string("action") ?? "list").lowercased()
        let color = try args.string("color").map { name -> TabGroupColor in
            guard let color = TabGroupColor(rawValue: name.lowercased() == "gray" ? "grey" : name.lowercased()) else {
                throw Failure("Colors: \(TabGroupColor.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            return color
        }
        switch action {
        case "list":
            let scope = try window(args).map { [$0] } ?? controllers
            return .json(scope.flatMap { controller in controller.model.liveGroups.map { groupInfo($0, controller) } })
        case "create":
            let tabs = try tabsArgument(args)
            guard let first = tabs.first, let controller = controller(of: first) else { throw Failure("Pass `tabs` (ids from list_tabs).") }
            guard tabs.allSatisfy({ $0.owner === controller.model && controller.model.space(of: $0) === controller.model.currentSpace }) else {
                throw Failure("All tabs of a group must be in the same window (and space).")
            }
            let group = controller.model.createGroup(with: tabs, title: args.string("title") ?? "", color: color)
            if args.bool("collapsed") == true { controller.model.setCollapsed(group, true) }
            return .json(groupInfo(group, controller))
        case "update":
            let (group, controller) = try findGroup(args.string("group"))
            controller.model.updateGroup(group, title: args.string("title"), color: color)
            if let collapsed = args.bool("collapsed") { controller.model.setCollapsed(group, collapsed) }
            return .json(groupInfo(group, controller))
        case "add":
            let (group, controller) = try findGroup(args.string("group"))
            let tabs = try tabsArgument(args)
            guard !tabs.isEmpty else { throw Failure("Pass `tabs`.") }
            guard tabs.allSatisfy({ $0.owner === controller.model }) else { throw Failure("Move the tabs into window \(number(controller)) first (update_tab with window).") }
            for tab in tabs { controller.model.add(tab, to: group) }
            return .json(groupInfo(group, controller))
        case "remove":
            let tabs = try tabsArgument(args)
            guard !tabs.isEmpty else { throw Failure("Pass `tabs`.") }
            for tab in tabs { tab.owner?.removeFromGroup(tab) }
            return .text("Removed \(tabs.count) tab(s) from their group.")
        case "ungroup":
            let (group, controller) = try findGroup(args.string("group"))
            let count = controller.model.tabs(in: group).count
            controller.model.ungroup(group)
            return .text("Ungrouped \(count) tab(s).")
        case "close":
            let (group, controller) = try findGroup(args.string("group"))
            let tabs = controller.model.tabs(in: group)
            for tab in tabs { controller.model.close(tab) }
            if !Preferences.shared.interface.isSidebarStyle && controller.model.stripTabs.isEmpty { controller.close() }
            return .text("Closed the group and its \(tabs.count) tab(s).")
        default:
            throw Failure("action: list, create, update, add, remove, ungroup or close.")
        }
    }

    // MARK: Spaces

    func spaces(_ args: Args) throws -> Output {
        guard let controller = try window(args) ?? frontController else { throw Failure("No window. Call new_window first.") }
        let model = controller.model
        func index() throws -> Int {
            if let n = args.int("space"), model.spaces.indices.contains(n - 1) { return n - 1 }
            if let name = args.string("space"), let i = model.spaces.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) { return i }
            throw Failure("Pass `space`: its number (1-based) or name. Call spaces(action: \"list\").")
        }
        func list() -> Output {
            .json(["window": number(controller), "spaces": model.spaces.enumerated().map { i, space in
                ["space": i + 1, "name": space.name, "icon": space.icon, "color": space.color.rawValue, "current": i == model.currentSpaceIndex,
                 "tabs": space.tabs.count, "pinned": space.pinned.count] as [String: Any]
            }, "favorites": model.favorites.map { number($0) }] as [String: Any])
        }
        func color() throws -> SpaceColor? {
            guard let name = args.string("color") else { return nil }
            guard let color = SpaceColor(rawValue: name.lowercased()) else {
                throw Failure("color: " + SpaceColor.allCases.map(\.rawValue).joined(separator: ", ") + ".")
            }
            return color
        }
        switch (args.string("action") ?? "list").lowercased() {
        case "list": return list()
        case "create":
            model.addSpace(name: args.string("name") ?? "Space \(model.spaces.count + 1)", icon: args.string("icon") ?? "circle.fill",
                           color: try color() ?? .next(after: model.spaces))
            return list()
        case "select":
            model.selectSpace(at: try index())
            return list()
        case "rename":
            let space = model.spaces[try index()]
            if let name = args.string("name") { space.name = String(name.prefix(60)) }
            if let icon = args.string("icon") { space.icon = String(icon.prefix(40)) }
            if let color = try color() { space.color = color }
            model.updateSpace(space)
            return list()
        case "delete":
            guard model.spaces.count > 1 else { throw Failure("A window keeps at least one space.") }
            model.removeSpace(at: try index())
            return list()
        default:
            throw Failure("action: list, create, select, rename or delete.")
        }
    }

    // MARK: Page

    func drag(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query = try requireTarget(args)
        for (from, to) in [("to_ref", "toRef"), ("to_selector", "toSelector"), ("to_text", "toText")] {
            if let v = args.string(from), !v.isEmpty { query[to] = v }
        }
        if let x = args.double("to_x"), let y = args.double("to_y") { query["x"] = x; query["y"] = y }
        let state = before(tab)
        let r = try await page(tab, "drag", query)
        let how = r["html5"] as? Bool == true ? "HTML5 drag and drop" : "pointer/mouse events"
        return .text("Dragged \(r["from"] as? String ?? "element") to \(r["to"] as? String ?? "target") (\(how), script events)."
                     + (await settle(tab, state, wait: 5, window: 0.1)))
    }

    func getLinks(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query: [String: Any] = ["max": min(max(args.int("max") ?? 100, 1), 1000)]
        if let filter = args.string("filter") { query["filter"] = filter }
        let r = try await page(tab, "links", query, timeout: 15)
        let links = r["links"] as? [[String: Any]] ?? []
        let total = r["total"] as? Int ?? links.count
        var lines = links.map { "- \($0["text"] as? String ?? "") [ref=\($0["ref"] as? String ?? "")] -> \($0["href"] as? String ?? "")" }
        if total > links.count { lines.append("… \(total - links.count) more (raise max or use filter)") }
        return .text(lines.isEmpty ? "No visible links\(args.string("filter").map { " matching “\($0)”" } ?? "")." : "\(total) link(s):\n" + lines.joined(separator: "\n"))
    }

    func savePDF(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        try await refuseIfSecretShown(tab, webView, tool: "save_pdf")
        let value = try await evaluateRaw(timeout: 30) { done in
            if let chromium = webView as? ChromiumWebView {
                Task { @MainActor in
                    do { done(.success(try await chromium.pdfData())) } catch { done(.failure(error)) }   // Page.printToPDF
                }
                return
            }
            webView.createPDF(configuration: WKPDFConfiguration()) { done($0.map { $0 as Any }) }
        }
        guard let data = value as? Data else { throw Failure("Creating the PDF failed.") }
        try Self.checkSession()
        let destination: URL
        if let path = args.string("path"), !path.isEmpty {
            guard let url = Self.fileDestination(path, extensions: ["pdf"]) else {
                throw Failure("`path` must be a .pdf file in ~/Downloads or a temporary folder (/tmp, $TMPDIR).")
            }
            destination = url
        } else {
            let folder = AppPaths.downloads
            let base = String(tab.displayTitle.components(separatedBy: CharacterSet(charactersIn: "/:\\\0\n\r\t")).joined(separator: "-")
                .trimmingCharacters(in: .whitespaces).prefix(80))
            var url = folder.appendingPathComponent((base.isEmpty ? "Page" : base) + ".pdf")
            var n = 1
            while FileManager.default.fileExists(atPath: url.path) {
                n += 1
                url = folder.appendingPathComponent("\(base.isEmpty ? "Page" : base) \(n).pdf")
            }
            destination = url
        }
        do { try data.write(to: destination, options: .atomic) } catch { throw Failure("Could not write \(destination.path): \(error.localizedDescription)") }
        return .text("Saved tab \(number(tab)) as PDF: \(destination.path) (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))).")
    }

    func findInPage(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        guard let text = args.string("text"), !text.isEmpty else { throw Failure("Pass `text`.") }
        let configuration = WKFindConfiguration()
        configuration.backwards = args.bool("backwards") ?? false
        configuration.caseSensitive = args.bool("case_sensitive") ?? false
        configuration.wraps = true
        let found: Bool
        if let chromium = webView as? ChromiumWebView {
            // Chromium's find (its highlight; case-insensitive): the count below is the library's.
            found = (await ChromiumAgent.find(chromium, text, forward: !configuration.backwards) ?? 1) > 0
        } else {
            found = await withCheckedContinuation { continuation in
                webView.find(text, configuration: configuration) { continuation.resume(returning: $0.matchFound) }
            }
        }
        guard found else { return .text("“\(text)” not found on the page.") }
        let count = (try? await page(tab, "find", ["text": text, "caseSensitive": configuration.caseSensitive, "max": 1]))?["total"] as? Int
        return .text("Found “\(text)”\(count.map { " (\($0) match\($0 == 1 ? "" : "es"))" } ?? ""): selected and scrolled to the \(configuration.backwards ? "previous" : "next") match. Call again for the next one; use find for refs.")
    }

    func setZoom(_ args: Args) throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        var zoom = webView.pageZoom
        if let value = args.double("zoom") { zoom = CGFloat(value > 10 ? value / 100 : value) }   // 1.25 or 125 (%)
        switch args.string("step")?.lowercased() {
        case "in"?: zoom *= 1.1
        case "out"?: zoom /= 1.1
        case "reset"?: zoom = 1
        default: break
        }
        zoom = min(max(zoom, 0.3), 5)
        webView.pageZoom = zoom
        SiteSettings.shared.setZoom(zoom, for: webView.url?.host, isPrivate: tab.isPrivate)   // remembered per site (never persisted for private tabs)
        return .text("Zoom of tab \(number(tab)) is \(Int((zoom * 100).rounded())) % (remembered for \(webView.url?.host ?? "this page")).")
    }

    func readerMode(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        _ = try live(tab)
        let active = ReaderMode.isActive(tab)
        let want = args.bool("on") ?? !active
        if want == active { return .text("Reader mode is already \(active ? "on" : "off") for tab \(number(tab)).") }
        if want {
            guard ReaderMode.isAvailable(tab) else { throw Failure("Reader mode isn't available: the page doesn't look like an article.") }
            ReaderMode.enter(tab)
        } else {
            ReaderMode.leave(tab)
        }
        for _ in 0..<80 where ReaderMode.isActive(tab) != want { await sleep(0.1) }
        await waitForLoad(tab, timeout: 10)
        guard ReaderMode.isActive(tab) == want else { throw Failure("Reader mode didn't \(want ? "open" : "close").") }
        return .text("Reader mode \(want ? "on" : "off"): \(Self.show(tab.webView?.url)) — “\(tab.displayTitle)”. Use get_text or snapshot to read it.")
    }

    func pictureInPicture(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        let before = try await page(tab, "media")
        guard (before["videos"] as? Int ?? 0) > 0 else { throw Failure("The page has no <video> (cross-origin frames aren't searched).") }
        if let chromium = webView as? ChromiumWebView {
            let outcome = try await ChromiumAgent.togglePictureInPicture(chromium)
            if outcome == "unsupported" { throw Failure("The video doesn't allow picture in picture.") }
        } else {
            PictureInPicture.toggle(in: webView)
        }
        await sleep(0.6)
        let after = try await page(tab, "media")
        let pip = after["pip"] as? Bool == true
        return .text(pip ? "The video is now in picture in picture." : (before["pip"] as? Bool == true ? "Picture in picture closed." : "The browser did not enter picture in picture (the video may not be playing or support it)."))
    }

    // MARK: Emulation

    private static var offlineList: WKContentRuleList?
    private static let offlineViews = NSHashTable<WKWebView>.weakObjects()

    private func offlineRules() async throws -> WKContentRuleList {
        if let list = Self.offlineList { return list }
        let json = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        let list: WKContentRuleList? = await withCheckedContinuation { continuation in
            WKContentRuleListStore.default()?.compileContentRuleList(forIdentifier: "KiteAgentOffline", encodedContentRuleList: json) { list, _ in
                continuation.resume(returning: list)
            } ?? continuation.resume(returning: nil)
        }
        guard let list else { throw Failure("Could not set up offline mode.") }
        Self.offlineList = list
        return list
    }

    func emulate(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        var done: [String] = []
        let reset = args.bool("reset") == true
        if reset || args.string("user_agent") != nil {
            let agent = reset ? nil : args.string("user_agent").flatMap { $0.isEmpty ? nil : String($0.prefix(500)) }
            webView.customUserAgent = agent
            if let chromium = webView as? ChromiumWebView { try await ChromiumAgent.setUserAgent(chromium, agent) }
            done.append(agent == nil ? "default user agent" : "user agent set (reload to apply it to this page)")
        }
        if reset || args.string("color_scheme") != nil, let chromium = webView as? ChromiumWebView {
            let scheme = (reset ? "auto" : args.string("color_scheme") ?? "").lowercased()
            guard ["dark", "light", "auto", ""].contains(scheme) else { throw Failure("color_scheme: light, dark or auto.") }
            try await ChromiumAgent.setColorScheme(chromium, ["dark", "light"].contains(scheme) ? scheme : nil)
            done.append(scheme == "dark" ? "dark color scheme" : scheme == "light" ? "light color scheme" : "system color scheme")
        } else if reset || args.string("color_scheme") != nil {
            switch (reset ? "auto" : args.string("color_scheme") ?? "").lowercased() {
            case "dark": webView.appearance = NSAppearance(named: .darkAqua); done.append("dark color scheme")
            case "light": webView.appearance = NSAppearance(named: .aqua); done.append("light color scheme")
            case "auto", "": webView.appearance = nil; done.append("system color scheme")
            default: throw Failure("color_scheme: light, dark or auto.")
            }
        }
        if reset || args.bool("offline") != nil, let chromium = webView as? ChromiumWebView {
            let offline = !reset && args.bool("offline") == true
            try await ChromiumAgent.setOffline(chromium, offline)
            done.append(offline ? "offline (every network request fails; navigator.onLine is false)" : "online")
        } else if reset || args.bool("offline") != nil {
            let offline = !reset && args.bool("offline") == true
            let controller = webView.configuration.userContentController
            let list = try await offlineRules()
            try Self.checkSession()
            if offline, !Self.offlineViews.contains(webView) { controller.add(list); Self.offlineViews.add(webView) }
            if !offline, Self.offlineViews.contains(webView) { controller.remove(list); Self.offlineViews.remove(webView) }
            done.append(offline ? "offline (every network request fails; navigator.onLine stays true)" : "online")
        }
        if reset || args.double("latitude") != nil || args.double("longitude") != nil {
            if reset {
                if Self.setGeolocation(webView, nil) { done.append("real geolocation (reload to apply)") }
            } else {
                guard let lat = args.double("latitude"), let lon = args.double("longitude"), abs(lat) <= 90, abs(lon) <= 180 else {
                    throw Failure("Pass both `latitude` (−90…90) and `longitude` (−180…180).")
                }
                guard Self.setGeolocation(webView, (lat, lon, max(1, args.double("accuracy") ?? 20))) else {
                    throw Failure("Geolocation emulation isn't supported by this WebKit.")
                }
                done.append(String(format: "geolocation %.5f, %.5f (pages get it without a permission prompt)", lat, lon))
            }
        }
        if let width = args.double("width"), let height = args.double("height") {
            let size = CGSize(width: min(max(width, 200), 4000), height: min(max(height, 200), 4000))
            if let window = webView.window {
                // The page area follows the window: resize it so the web view gets `size`.
                let delta = CGSize(width: size.width - webView.bounds.width, height: size.height - webView.bounds.height)
                var frame = window.frame
                let top = frame.maxY
                frame.size.width += delta.width
                frame.size.height += delta.height
                frame.origin.y = top - frame.height
                window.minSize = NSSize(width: min(window.minSize.width, frame.width), height: min(window.minSize.height, frame.height))
                window.setFrame(frame, display: true)
                window.contentView?.layoutSubtreeIfNeeded()
            } else {
                webView.frame.size = size
            }
            done.append("viewport \(Int(webView.bounds.width))×\(Int(webView.bounds.height)) pt")
        } else if args.double("width") != nil || args.double("height") != nil {
            throw Failure("Pass both `width` and `height`.")
        }
        guard !done.isEmpty else { throw Failure("Pass width+height, user_agent, color_scheme, offline, latitude+longitude or reset.") }
        return .text("Tab \(number(tab)): " + done.joined(separator: ", ") + ".")
    }

    /// Emulated geolocation per tab (its user content controller): a page-world script
    /// at document start, in every frame, answers navigator.geolocation (and reports
    /// the permission as granted), so no prompt and no CoreLocation are involved.
    private static let geoScripts = NSMapTable<WKUserContentController, WKUserScript>.weakToStrongObjects()
    private static let removeScript = NSSelectorFromString("_removeUserScript:")

    static func setGeolocation(_ webView: WKWebView, _ position: (lat: Double, lon: Double, accuracy: Double)?) -> Bool {
        if let chromium = webView as? ChromiumWebView {
            // The same script, kept by the tab's agent session for every new document.
            let source = position.map(geolocationSource)
            Task { try? await ChromiumAgent.setScript(chromium, name: "geolocation", source: source) }
            return true
        }
        let controller = webView.configuration.userContentController
        guard controller.responds(to: removeScript) else { return false }
        if let old = geoScripts.object(forKey: controller) {
            controller.perform(removeScript, with: old)
            geoScripts.removeObject(forKey: controller)
        }
        guard let position else { return true }
        let source = geolocationSource(position)
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        controller.addUserScript(script)
        geoScripts.setObject(script, forKey: controller)
        webView.evaluateJavaScript(source, in: nil, in: .page) { _ in }   // the document on screen now
        return true
    }

    private static func geolocationSource(_ position: (lat: Double, lon: Double, accuracy: Double)) -> String {
        """
        (() => {
          const g = window.Geolocation && Geolocation.prototype; if (!g) return;
          const at = () => { const c = { latitude: \(position.lat), longitude: \(position.lon), accuracy: \(position.accuracy), altitude: null, altitudeAccuracy: null, heading: null, speed: null };
            c.toJSON = () => Object.assign({}, c); const p = { coords: c, timestamp: Date.now() }; p.toJSON = () => ({ coords: c.toJSON(), timestamp: p.timestamp }); return p; };
          let n = 0;
          const def = (k, f) => Object.defineProperty(g, k, { value: f, configurable: true, writable: true });
          def('getCurrentPosition', function (ok) { if (typeof ok === 'function') setTimeout(() => ok(at()), 0); });
          def('watchPosition', function (ok) { if (typeof ok === 'function') setTimeout(() => ok(at()), 0); return ++n; });
          def('clearWatch', function () {});
          const perms = navigator.permissions;
          if (perms && perms.query) { const q = perms.query.bind(perms);
            perms.query = d => d && d.name === 'geolocation' ? Promise.resolve({ name: 'geolocation', state: 'granted', onchange: null, addEventListener() {}, removeEventListener() {}, dispatchEvent() { return true; } }) : q(d); }
        })();
        """
    }

    // MARK: Split view

    func splitView(_ args: Args) throws -> Output {
        func list() -> [[String: Any]] {
            controllers.flatMap { controller -> [[String: Any]] in
                guard let manager = controller.splitsIfLoaded else { return [] }
                return manager.groups.map { group in
                    ["window": number(controller), "tabs": group.tabs.map { number($0) }, "visible": manager.visible === group] as [String: Any]
                }
            }
        }
        switch (args.string("action") ?? "list").lowercased() {
        case "list":
            return .json(list())
        case "open":
            let tab = try self.tab(args)
            guard let controller = controller(of: tab) else { throw Failure("Tab not found.") }
            if let urlText = args.string("url"), !urlText.isEmpty {
                let url = URLFixup.navigationURL(for: urlText)
                try checkNavigation(url)
                controller.model.select(tab)
                controller.splits.openBeside(url)
            } else {
                let other = try self.tab(args, key: "with", required: true)
                guard other !== tab, other.owner === tab.owner else { throw Failure("`with` must be another tab of the same window (update_tab can move it there).") }
                controller.splits.makeSplit(tab, other)
            }
            AgentHub.shared.refreshIndicator()
            return .json(list())
        case "close":
            let tab = try self.tab(args)
            guard let controller = controller(of: tab), let group = controller.splitsIfLoaded?.group(for: tab) else {
                throw Failure("Tab \(number(tab)) isn't in a split view.")
            }
            controller.splits.endSplit(group)
            return .json(list())
        default:
            throw Failure("action: list, open {tab?, with | url} or close {tab?}.")
        }
    }

    // MARK: Shields and permissions

    func shields(_ args: Args) throws -> Output {
        let (url, tab) = try webURL(args)
        guard let host = url.host?.lowercased() else { throw Failure("Pass `url`.") }
        let blocker = WebEngine.shared.blocker
        if let enabled = args.bool("enabled") {
            if tab?.isPrivate == true { blocker.setEnabled(enabled, for: host, persistent: false) } else { blocker.setEnabled(enabled, for: host) }
        }
        var info: [String: Any] = ["site": BlockerBridge.site(for: host), "shields": blocker.isEnabled(for: host, isPrivate: tab?.isPrivate ?? false) ? "up" : "down",
                                   "adBlocking": Preferences.shared.adBlocking]
        if let tab { info["blockedOnPage"] = tab.blockedCount }
        var text = AgentTools.jsonText(info)
        if args.bool("enabled") != nil { text += "\nReload the page to apply." }
        return .text(text)
    }

    func sitePermissions(_ args: Args) async throws -> Output {
        let store = SitePermissions.shared
        guard let kindName = args.string("kind") else { return .json(store.settingsJSON()) }
        guard let kind = SitePermissions.Kind(rawValue: kindName.lowercased()) else {
            throw Failure("kind: \(SitePermissions.Kind.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let origin: String
        if let text = args.string("origin") ?? args.string("url") {
            guard let parsed = SiteOrigin(string: text) else { throw Failure("Pass `origin` like https://example.com.") }
            origin = parsed.string
        } else {
            let (url, _) = try webURL(args)
            guard let parsed = SiteOrigin(url: url) else { throw Failure("Pass `origin`.") }
            origin = parsed.string
        }
        guard let value = args.string("value")?.lowercased() else {
            return .text("\(kind.rawValue) on \(origin): \(store.decision(kind, for: origin)?.rawValue ?? "ask")")
        }
        let decision: SitePermissions.Decision?
        switch value {
        case "allow": decision = .allow
        case "block": decision = .block
        case "ask", "reset": decision = nil
        default: throw Failure("value: allow, block or ask.")
        }
        if decision == .allow {
            // Granting camera, microphone or location to a site is the user's call.
            guard let ok = await AgentApproval.confirm(
                "Allow “\(args.client)” to let \(origin) \(kind.prompt.lowercased())?",
                detail: "The agent asks to always allow \(origin) to \(kind.prompt.lowercased()) in Kite. You can change it later in Settings › Site settings.")
            else { throw Failure("Another approval prompt is open; try again shortly.") }
            guard ok else { throw Failure("The user did not allow it.") }
        }
        try Self.checkSession()
        store.set(decision, kind, for: origin)
        return .text("\(kind.rawValue) on \(origin): \(decision?.rawValue ?? "ask").")
    }

    // MARK: Cookies, storage, site data

    func setCookie(_ args: Args) async throws -> Output {
        let (url, tab) = try webURL(args)
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw Failure("Pass `url`.") }
        guard let name = args.string("name"), !name.isEmpty else { throw Failure("Pass `name` and `value`.") }
        let rawDomain = (args.string("domain") ?? host).lowercased()
        let cleanDomain = rawDomain.hasPrefix(".") ? String(rawDomain.dropFirst()) : rawDomain
        guard !cleanDomain.isEmpty, host == cleanDomain || host.hasSuffix("." + cleanDomain) else {
            throw Failure("Cookie `domain` (\(rawDomain)) must match `url` host (\(host)).")
        }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: args.string("value") ?? "", .path: args.string("path") ?? "/",
            .domain: rawDomain,
        ]
        // Unix seconds up to the year 9999 (today's timestamps are above Args.numberLimit).
        if let expires = args.double("expires", limit: 253_402_300_799), expires >= 0 { properties[.expires] = Date(timeIntervalSince1970: expires) }
        else if let text = args.string("expires"), let date = ISO8601DateFormatter().date(from: text) { properties[.expires] = date }
        else if let given = args.raw["expires"], !(given is NSNull) {
            throw Failure("Invalid `expires`: pass Unix time in seconds (e.g. 1900000000) or an ISO 8601 date.")
        }
        if args.bool("secure") == true { properties[.secure] = "TRUE" }
        if args.bool("http_only") == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite = args.string("same_site")?.lowercased() {
            properties[.sameSitePolicy] = sameSite == "strict" ? HTTPCookieStringPolicy.sameSiteStrict : HTTPCookieStringPolicy.sameSiteLax
        }
        guard let cookie = HTTPCookie(properties: properties) else { throw Failure("Invalid cookie.") }
        LoginSync.shared.agentWillChange(host: cleanDomain)   // an agent's change never syncs
        if let engine = chromiumProfile(for: tab, url: url) {
            try await ChromiumAgent.setCookie(cookie, url: url, view: engine.view)
            return .text("Set cookie \(name) for \(cookie.domain)\(cookie.path).")
        }
        let store = dataStore(for: tab).httpCookieStore
        await withCheckedContinuation { continuation in store.setCookie(cookie) { continuation.resume() } }
        return .text("Set cookie \(name) for \(cookie.domain)\(cookie.path).")
    }

    func deleteCookies(_ args: Args) async throws -> Output {
        let (url, tab) = try webURL(args)
        guard let host = url.host?.lowercased() else { throw Failure("Pass `url`.") }
        LoginSync.shared.agentWillChange(host: host)   // an agent's change never syncs
        let chromium = chromiumProfile(for: tab, url: url)
        let store = dataStore(for: tab).httpCookieStore
        let all: [HTTPCookie]
        if let chromium { all = try await ChromiumAgent.cookies(chromium.view) }
        else { all = await withCheckedContinuation { continuation in store.getAllCookies { continuation.resume(returning: $0) } } }
        let name = args.string("name")
        let matching = all.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (host == domain || host.hasSuffix("." + domain)) && (name == nil || cookie.name == name)
        }
        for cookie in matching {
            try Self.checkSession()
            if let chromium { try await ChromiumAgent.deleteCookie(cookie, view: chromium.view); continue }
            await withCheckedContinuation { continuation in store.delete(cookie) { continuation.resume() } }
        }
        return .text("Deleted \(matching.count) cookie(s) for \(host)\(name.map { " named \($0)" } ?? "").")
    }

    func storage(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let action = (args.string("action") ?? "get").lowercased()
        guard ["get", "set", "remove", "clear"].contains(action) else { throw Failure("action: get, set, remove or clear.") }
        var query: [String: Any] = ["action": action, "type": (args.string("type") ?? "local").lowercased() == "session" ? "session" : "local"]
        if let key = args.string("key") { query["key"] = key }
        if let value = args.raw["value"] { query["value"] = value is String ? value : AgentTools.jsonText(value) }
        if ["set", "remove"].contains(action), query["key"] == nil { throw Failure("Pass `key`.") }
        let r = try await page(tab, "storage", query)
        if action == "get" {
            if query["key"] != nil { return .text(AgentTools.jsonText(r["value"] ?? NSNull())) }
            return .json(r["items"] ?? [String: Any]())
        }
        return .text("Done; \(query["type"] as? String ?? "local")Storage of \(tab.webView?.url?.host ?? "the page") has \(r["count"] as? Int ?? 0) item(s).")
    }

    func clearSiteData(_ args: Args) async throws -> Output {
        let (url, tab) = try webURL(args)
        guard let host = url.host?.lowercased() else { throw Failure("Pass `url`.") }
        let wanted = args.strings("types").map { $0.lowercased() }
        var types = Set<String>()
        if wanted.isEmpty || wanted.contains("cookies") { types.insert(WKWebsiteDataTypeCookies) }
        if wanted.isEmpty || wanted.contains("storage") {
            types.formUnion([WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases,
                             WKWebsiteDataTypeWebSQLDatabases, WKWebsiteDataTypeServiceWorkerRegistrations, WKWebsiteDataTypeFileSystem])
        }
        if wanted.isEmpty || wanted.contains("cache") {
            types.formUnion([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache])
        }
        guard !types.isEmpty else { throw Failure("types: cookies, storage, cache (default: all).") }
        if let engine = chromiumProfile(for: tab, url: url) {
            return try await clearChromiumSiteData(url: url, host: host, wanted: wanted, view: engine.view)
        }
        let store = dataStore(for: tab)
        let site = SiteOrigin.registrable(host)
        LoginSync.shared.agentWillChange(host: host)   // an agent's change never syncs
        let records: [WKWebsiteDataRecord] = await withCheckedContinuation { continuation in
            store.fetchDataRecords(ofTypes: types) { continuation.resume(returning: $0) }
        }
        let matching = records.filter { record in
            let name = record.displayName.lowercased()
            return name == site || name == host || host.hasSuffix("." + name)
        }
        try Self.checkSession()
        await withCheckedContinuation { continuation in store.removeData(ofTypes: types, for: matching) { continuation.resume() } }
        return .text("Cleared \(wanted.isEmpty ? "cookies, storage and cache" : wanted.joined(separator: ", ")) of \(site) (\(matching.count) record(s)).")
    }

    /// clear_site_data for the Chromium profile: the site's cookies (every subdomain), and storage and caches of
    /// its usual origins (http/https of the host, the site and www.).
    private func clearChromiumSiteData(url: URL, host: String, wanted: [String], view: ChromiumWebView?) async throws -> Output {
        let site = SiteOrigin.registrable(host)
        LoginSync.shared.agentWillChange(host: host)   // an agent's change never syncs
        var cleared = 0
        if wanted.isEmpty || wanted.contains("cookies") {
            for cookie in try await ChromiumAgent.cookies(view) {
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard domain == site || domain.hasSuffix("." + site) else { continue }
                try Self.checkSession()
                try await ChromiumAgent.deleteCookie(cookie, view: view)
                cleared += 1
            }
        }
        var types: [String] = []
        if wanted.isEmpty || wanted.contains("storage") {
            types += ["local_storage", "indexeddb", "websql", "service_workers", "file_systems", "shared_storage", "storage_buckets"]
        }
        if wanted.isEmpty || wanted.contains("cache") { types += ["cache_storage", "shader_cache"] }
        var origins: [String] = []
        if !types.isEmpty {
            var names: Set<String> = [host, site]
            if site.contains("."), site.rangeOfCharacter(from: .letters) != nil { names.insert("www." + site) }   // not for an IP address
            var failure: Error?
            if let own = SiteOrigin(url: url)?.string, url.port != nil {   // the page's own origin, with its port
                do { try await ChromiumAgent.clearOrigin(own, types: types, view: view); origins.append(own) } catch { failure = error }
            }
            for name in names.sorted() {
                for scheme in ["https", "http"] {
                    try Self.checkSession()
                    do {
                        try await ChromiumAgent.clearOrigin("\(scheme)://\(name)", types: types, view: view)
                        origins.append("\(scheme)://\(name)")
                    } catch { failure = error }
                }
            }
            if origins.isEmpty, let failure { throw failure }
        }
        return .text("Cleared \(wanted.isEmpty ? "cookies, storage and cache" : wanted.joined(separator: ", ")) of \(site) (\(cleared) cookie(s), \(origins.count) origin(s); Chromium).")
    }

    // MARK: Logs

    func consoleLog(_ args: Args) throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        let level = args.string("level")?.lowercased()
        var entries = AgentLogs.shared.console(webView, clear: args.bool("clear") ?? false)
        if let level { entries = entries.filter { $0.level == level || (level == "warn" && $0.level == "error") } }
        let max = min(max(args.int("max") ?? 50, 1), AgentLogs.limit)
        let shown = entries.suffix(max)
        guard !shown.isEmpty else { return .text("No console messages\(level.map { " (\($0))" } ?? "") since the agent started watching tab \(number(tab)).") }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        var lines = shown.map { "[\(formatter.string(from: $0.time)) \($0.level)] \($0.text)" }
        if entries.count > shown.count { lines.insert("… \(entries.count - shown.count) earlier", at: 0) }
        return .text(lines.joined(separator: "\n"))
    }

    func networkLog(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        let clear = args.bool("clear") ?? false
        let filter = args.string("filter")?.lowercased()
        if let id = args.string("id") {
            // Like evaluate_js: nothing of a page a saved password was filled into (a server may echo it).
            if await AgentHooks.isMarkedSameOrigin(webView, .secret) {
                throw Failure("Response bodies are off on this page: a saved password was filled into it. Submit or navigate first.")
            }
            guard let number = Int(id.drop { $0 == "n" }), let entry = AgentLogs.shared.network(webView, clear: false).first(where: { $0.id == number }) else {
                throw Failure("No request \(id). Call network_log for the ids.")
            }
            guard let body = entry.body else {
                throw Failure("No text kept for \(id) (\(entry.text)): it isn't text, was empty or too large, or its page is gone.")
            }
            let offset = min(max(args.int("offset") ?? 0, 0), body.count), size = min(max(args.int("max_chars") ?? 20_000, 100), 100_000)
            var part = String(body.dropFirst(offset).prefix(size))
            let end = offset + part.count
            if end < body.count { part += "\n… (\(end) of \(body.count) characters; continue with offset: \(end))" }
            else if entry.length > body.count { part += "\n… (only the first \(body.count) of \(entry.length) characters were kept)" }
            return .text(part)
        }
        let max = min(max(args.int("max") ?? 50, 1), 500)
        let requests = AgentLogs.shared.network(webView, clear: clear).filter { filter == nil || $0.text.lowercased().contains(filter!) }
        let r = try await page(tab, "resources", ["clear": clear], timeout: 10)
        var lines: [String] = []
        if let nav = r["nav"] as? [String: Any] {
            let status = nav["s"] as? Int ?? 0
            lines.append("Document: \(nav["t"] as? String ?? "navigate") \(status > 0 ? "\(status) " : "")\(nav["d"] as? Int ?? 0)ms \(nav["u"] as? String ?? "")")
        }
        if !requests.isEmpty {
            lines.append("fetch/XHR (\(requests.count)):")
            lines += requests.suffix(max).map { "- n\($0.id) \($0.level) \($0.text)\($0.body == nil ? "" : " [\($0.length) characters]")" }
        }
        let resources = (r["list"] as? [[String: Any]] ?? []).filter { filter == nil || ($0["u"] as? String ?? "").lowercased().contains(filter!) }
        if !resources.isEmpty {
            lines.append("Resources (\(resources.count)\(resources.count > max ? ", last \(max)" : "")):")
            lines += resources.suffix(max).map { e in
                let status = e["s"] as? Int ?? 0
                let size = e["z"] as? Int ?? 0
                return "- \(e["t"] as? String ?? "other") \(status > 0 ? "\(status) " : "")\(e["d"] as? Int ?? 0)ms\(size > 0 ? " \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))" : "") \(String((e["u"] as? String ?? "").prefix(300)))"
            }
        }
        if AgentLogs.shared.pending(webView) > 0 { lines.append("\(AgentLogs.shared.pending(webView)) fetch/XHR request(s) still running.") }
        return .text(lines.isEmpty ? "No requests recorded." : lines.joined(separator: "\n"))
    }

    // MARK: Downloads

    func manageDownload(_ args: Args) async throws -> Output {
        let items = DownloadManager.shared.agentItems
        let item: DownloadManager.Item
        if let id = args.string("id") {
            guard let key = downloadIDs.key(id), let found = items.first(where: { ObjectIdentifier($0) == key }) else {
                throw Failure("No download \(id). Call list_downloads.")
            }
            item = found
        } else {
            guard let latest = items.first else { throw Failure("No downloads.") }
            item = latest
        }
        switch (args.string("action") ?? "wait").lowercased() {
        case "wait":
            let deadline = Date().addingTimeInterval(min(max(args.double("timeout") ?? 60, 0), 3600))
            while !item.finished && !item.failed && !item.isPaused && Date() < deadline && AgentHub.current?.revoked != true { await sleep(0.2) }
        case "cancel":
            DownloadManager.shared.cancel(item)
            await sleep(0.2)
        case "pause":
            DownloadManager.shared.pause(item)
        case "resume":
            guard let webView = allTabs.compactMap(\.webView).first(where: { DownloadManager.shared.canResume(item, using: $0) }) else {
                throw Failure("Open a tab (in the same kind of window) first: resuming needs one.")
            }
            DownloadManager.shared.resume(item, using: webView)
            await sleep(0.3)
        case "remove":
            let active = !item.finished && !item.failed && !item.isPaused
            let label = downloadNumber(item)
            DownloadManager.shared.remove(item)
            return .text(active ? "Cancelled \(label) and removed it from the list."
                                : "Removed \(label) from the list (the file stays).")
        default:
            throw Failure("action: wait, cancel, pause, resume or remove.")
        }
        return .json(downloadInfo(item))
    }

    // MARK: Bookmarks, history, reading list

    func bookmarkNode(_ id: String) -> BookmarkStore.Node? {
        guard let uuid = bookmarkIDs.key(id) ?? UUID(uuidString: id) else { return nil }
        func find(_ node: BookmarkStore.Node) -> BookmarkStore.Node? {
            if node.id == uuid { return node }
            for child in node.children ?? [] { if let hit = find(child) { return hit } }
            return nil
        }
        return find(BookmarkStore.shared.bar) ?? find(BookmarkStore.shared.other)
    }

    /// nil = the bookmarks bar.
    func bookmarkFolder(_ name: String?) throws -> BookmarkStore.Node? {
        guard let name, !name.isEmpty else { return nil }
        switch name.lowercased() {
        case "bar", "bookmarks bar", "favorites": return nil
        case "other", "other bookmarks": return BookmarkStore.shared.other
        default:
            guard let node = bookmarkNode(name), node.isFolder else { throw Failure("No bookmark folder \(name): use \"bar\", \"other\" or a folder id from bookmarks_list.") }
            return node
        }
    }

    func bookmarksEdit(_ args: Args) throws -> Output {
        guard let id = args.string("id"), let node = bookmarkNode(id) else { throw Failure("Pass `id` (from bookmarks_list).") }
        guard node !== BookmarkStore.shared.bar, node !== BookmarkStore.shared.other else { throw Failure("The top-level folders can't be changed.") }
        if args.bool("remove") == true {
            BookmarkStore.shared.remove(node)
            return .text("Removed \(node.isFolder ? "folder" : "bookmark") “\(node.title)”.")
        }
        if args.string("title") != nil || args.string("url") != nil {
            var url: URL? = nil
            if let text = args.string("url") {
                guard let parsed = URL(string: text), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else { throw Failure("Bookmarks hold http/https URLs.") }
                url = parsed
            }
            BookmarkStore.shared.rename(node, title: args.string("title") ?? node.title, url: url)
        }
        if args.string("folder") != nil {
            let folder = try bookmarkFolder(args.string("folder")) ?? BookmarkStore.shared.bar
            guard folder !== node else { throw Failure("A folder can't go inside itself.") }
            BookmarkStore.shared.move(node, to: folder, index: args.int("index") ?? .max)
        }
        return .json(["id": bookmarkNumber(node), "title": node.title, "url": node.url?.absoluteString ?? NSNull()] as [String: Any])
    }

    func historyDelete(_ args: Args) async throws -> Output {
        if args.bool("all") == true {
            let ok = await withCheckedContinuation { c in HistoryStore.shared.clear { c.resume(returning: $0) } }
            guard ok else { throw Failure("Could not clear browsing history.") }
            PasskeyRelay.forgetSites()
            Predict.forget()   // what Kite learned is derived from history
            return .text("Cleared the whole browsing history.")
        }
        let urls = args.strings("urls") + (args.string("url").map { [$0] } ?? [])
        guard !urls.isEmpty else { throw Failure("Pass `url`/`urls` (exactly as history_search lists them), or all: true.") }
        let ok = await withCheckedContinuation { c in HistoryStore.shared.delete(urls: urls) { c.resume(returning: $0) } }
        guard ok else { throw Failure("Could not delete the selected visits.") }
        return .text("Deleted \(urls.count) URL(s) from history.")
    }

    func readingList(_ args: Args) throws -> Output {
        let list = ReadingList.shared
        let formatter = ISO8601DateFormatter()
        func find() throws -> ReadingList.Item {
            guard let text = args.string("url"), let item = list.items.first(where: { $0.url.absoluteString == text }) else {
                throw Failure("Pass `url` of an item in the reading list.")
            }
            return item
        }
        switch (args.string("action") ?? "list").lowercased() {
        case "list":
            return .json(list.items.map { ["url": $0.url.absoluteString, "title": $0.title, "read": $0.read, "added": formatter.string(from: $0.added)] as [String: Any] })
        case "add":
            let (url, tab) = try webURL(args)
            list.add(url: url, title: args.string("title") ?? (tab?.displayTitle ?? ""))
            return .text("Added \(url.absoluteString) to the reading list.")
        case "remove":
            let item = try find()
            list.remove(item.id)
            return .text("Removed \(item.url.absoluteString).")
        case "read", "unread":
            let item = try find()
            list.setRead(item.id, args.string("action")?.lowercased() == "read")
            return .text("Marked \(item.url.absoluteString) as \(args.string("action")!.lowercased()).")
        default:
            throw Failure("action: list, add, remove, read or unread.")
        }
    }

    // MARK: Settings

    /// Preferences agents may not change: their own access, password manager settings,
    /// developer tools, auto-updater, iCloud login sync, and what Kite shares to improve itself.
    static func agentMayChange(_ key: String) -> Bool {
        let lower = key.lowercased()
        if lower.hasPrefix("agent") || lower.hasPrefix("passwords.") || key.hasPrefix("Kite") { return false }
        let restricted: Set<String> = ["developerTools", "automaticallyUpdates", "betaUpdates", LoginSync.prefKey, PasswordSync.prefKey,
                                       ImproveKite.telemetryKey, ImproveKite.legacyUsageKey, ImproveKite.legacyModelsKey,
                                       "passkeyRelay", Shortcuts.defaultsKey]
        return !restricted.contains(key)
    }

    /// Kite's preferences: every default it registers (camelCase keys, plus `passwords.*`).
    private static var preferenceKeys: [String: Any] {
        _ = PasswordSettings.offerToSave   // registers the passwords.* defaults
        let registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        return registered.filter { key, _ in
            guard let first = key.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(first) else { return false }
            return !key.contains(".") || key.hasPrefix("passwords.")
        }
    }

    func settingsGet(_ args: Args) -> Output {
        let wanted = Set(args.strings("keys"))
        let defaults = UserDefaults.standard
        var out: [String: Any] = [:]
        for key in Self.preferenceKeys.keys.sorted() where wanted.isEmpty || wanted.contains(key) {
            if let value = defaults.object(forKey: key) { out[key] = value }
        }
        out["interface"] = Preferences.shared.interface.rawValue
        if wanted.isEmpty {
            out["_choices"] = ["interface": Interface.allCases.map(\.rawValue), "searchEngine": SearchEngine.allCases.map(\.rawValue)]
            out["_readOnly"] = Self.preferenceKeys.keys.filter { !Self.agentMayChange($0) }.sorted()
        }
        return .json(out)
    }

    func settingsSet(_ args: Args) throws -> Output {
        guard let key = args.string("key"), let raw = args.raw["value"] else { throw Failure("Pass `key` and `value` (see settings_get).") }
        guard Self.agentMayChange(key) else { throw Failure("\(key) can only be changed by the user (Settings).") }
        if let removed = Preferences.removedKeys[key] { throw Failure("\(key) is no longer supported. \(removed)") }
        let p = Preferences.shared
        switch key {
        case "interface":
            guard let value = Interface(named: args.string("value") ?? "") else {
                throw Failure("interface: \(Interface.allCases.map { "\($0.rawValue) (\($0.title))" }.joined(separator: ", ")); \(Interface.allCases.map { $0.title.lowercased() }.joined(separator: " and ")) work too.")
            }
            p.interface = value
        case "searchEngine":
            guard let value = SearchEngine(rawValue: args.string("value")?.lowercased() ?? "") else {
                throw Failure("searchEngine: \(SearchEngine.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            p.searchEngine = value
        case "sleepTabsAfterMinutes":
            guard let minutes = args.int("value") else { throw Failure("A number of minutes (0 = never).") }
            p.sleepTabsAfterMinutes = minutes
        default:
            guard let current = Self.preferenceKeys[key] else {
                throw Failure("Unknown setting \(key). settings_get lists them.")
            }
            let value: Any
            if let number = current as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                guard let bool = args.bool("value") else { throw Failure("\(key) takes true or false.") }
                value = bool
            } else if current is NSNumber {
                guard let number = args.double("value") else { throw Failure("\(key) takes a number.") }
                value = number.rounded() == number && !(current is Double && "\(current)".contains(".")) ? NSNumber(value: Int(number)) : NSNumber(value: number)
            } else if current is String {
                guard let text = raw as? String else { throw Failure("\(key) takes a string.") }
                value = String(text.prefix(1000))
            } else {
                throw Failure("\(key) can't be changed by agents.")
            }
            UserDefaults.standard.set(value, forKey: key)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
        return .text("\(key) = \(AgentTools.jsonText(key == "interface" ? p.interface.rawValue : UserDefaults.standard.object(forKey: key) ?? raw))")
    }

    // MARK: Saved logins

    func fillSavedLogin(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        guard let origin = SiteOrigin(url: webView.url) else { throw Failure("The tab doesn't show a web page.") }
        if tab.isPrivate && !PasswordSettings.privateAutofill { throw Failure("Saved logins aren't filled in private windows (Settings › Passwords & autofill).") }
        // Same rule as PasswordManager.FrameContext.canFill: never on a site the user
        // visited despite an invalid certificate (it may not be the real one).
        let untrusted = { CertificateExceptions.isBypassed(host: origin.host, isPrivate: tab.isPrivate) }
        let untrustedMessage = "Saved logins aren't filled on \(origin.display): its certificate is invalid and was accepted by the user, so it may not be the real site."
        if untrusted() { throw Failure(untrustedMessage) }
        await withCheckedContinuation { continuation in PasswordStore.shared.whenLoaded { continuation.resume() } }
        let exact = PasswordStore.shared.matches(for: origin).exact
        try Self.checkSession()
        guard !exact.isEmpty else { throw Failure("No saved login for \(origin.display).") }
        let login: Login
        if let username = args.string("username") {
            guard let match = exact.first(where: { $0.username == username }) else {
                throw Failure("No saved login for “\(username)” on \(origin.display). Saved usernames: \(exact.map(\.username).joined(separator: ", ")).")
            }
            login = match
        } else if exact.count == 1 {
            login = exact[0]
        } else {
            throw Failure("Several saved logins for \(origin.display): \(exact.map(\.username).joined(separator: ", ")). Pass `username`.")
        }
        // A script the agent ran here (or in a same-origin tab) could have left a listener on the field.
        if await AgentHooks.isMarkedSameOrigin(webView, .scripted) {
            throw Failure("fill_saved_login is off on this page: an agent script (evaluate_js) ran in it, and it could read the password. Reload the page (reload) and fill before running scripts.")
        }
        let document = webView.backForwardList.currentItem
        let chromiumDocument = (webView as? ChromiumWebView).map(ChromiumAgent.documentGeneration)
        guard let allowed = await AgentApproval.confirm(
            "Allow “\(args.client)” to sign in to \(origin.display) as “\(login.username)”?",
            detail: "Kite fills your saved password into the page. The agent never sees the password.", allowTitle: "Fill Password")
        else { throw Failure("Another approval prompt is open; try again shortly.") }
        guard allowed else { throw Failure("The user did not allow filling the saved password.") }
        try Self.checkSession()
        let authentication = await withCheckedContinuation { continuation in
            PasswordManager.shared.authenticateLogin("fill the saved login you approved") { ok, context in
                continuation.resume(returning: (ok, context))
            }
        }
        guard authentication.0 else { throw Failure("The saved login was not unlocked.") }
        try Self.checkSession()
        guard tab.webView === webView, SiteOrigin(url: webView.url) == origin, webView.backForwardList.currentItem === document,
              chromiumDocument == (webView as? ChromiumWebView).map(ChromiumAgent.documentGeneration) else {
            throw Failure("The page changed while waiting for approval; nothing was filled.")
        }
        if untrusted() { throw Failure(untrustedMessage) }   // accepted while the prompt was open
        guard await AgentHooks.mark(webView, .secret), !(await AgentHooks.isMarkedSameOrigin(webView, .scripted)) else {
            throw Failure("The page isn't responding (or a script ran in it meanwhile); nothing was filled.")
        }
        let password: String? = await withCheckedContinuation { continuation in
            PasswordStore.shared.password(for: login, context: authentication.1) { continuation.resume(returning: $0) }
        }
        guard let password else { throw Failure("Kite couldn't read the saved password.") }
        try Self.checkSession()
        // Straight into the password manager's isolated world, which re-checks the origin.
        let filled: Bool = await withCheckedContinuation { continuation in
            webView.callAsyncJavaScript("return window.__kiteAgentSecret === true && !window.__kiteAgentScripted && !!window.__kitePw && window.__kitePw.fill(o, u, p, 'click')",
                                        arguments: ["o": origin.string, "u": login.username, "p": password],
                                        in: nil, in: PasswordManager.world) { result in
                continuation.resume(returning: ((try? result.get()) as? Bool) ?? false)
            }
        }
        guard filled else { throw Failure("No visible password field to fill on the page.") }
        PasswordStore.shared.markUsed(login)
        return .text("Filled the saved login for “\(login.username)” on \(origin.display) (the password stays hidden from agents; evaluate_js is off on this page until it navigates). Submit with click or press_key Enter.")
    }

    // MARK: Import

    func importBrowserData(_ args: Args) async throws -> Output {
        guard let source = args.string("source"), !source.isEmpty else {
            // Discovery reads other browsers' folders: off the main thread.
            let data: Data = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let rows = BrowserImport.sources().map(\.json)
                    continuation.resume(returning: (try? JSONSerialization.data(withJSONObject: rows)) ?? Data("[]".utf8))
                }
            }
            return .text(String(decoding: data, as: UTF8.self))
        }
        guard source.contains("/"), source.count < 200, !source.contains("..") else {
            throw Failure("Unknown source “\(source)”. Call import_browser_data without `source` to list them (ids like \"chrome/Default\").")
        }
        let resolved: BrowserImport.Source? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: BrowserImport.sources().first { $0.id == source })
            }
        }
        guard let resolved else {
            throw Failure("Unknown source “\(source)”. Call import_browser_data without `source` to list them (ids like \"chrome/Default\").")
        }
        let label = resolved.profile.isEmpty || resolved.profile == "Default" ? resolved.browser : "\(resolved.browser) — \(resolved.profile)"
        let bookmarks = args.bool("bookmarks") ?? true, history = args.bool("history") ?? true
        guard bookmarks || history else { throw Failure("Nothing to import: set bookmarks and/or history.") }
        let what = [bookmarks ? "bookmarks" : nil, history ? "history" : nil].compactMap { $0 }.joined(separator: " and ")
        guard let allowed = await AgentApproval.confirm(
            "Allow “\(args.client)” to import \(what) from \(label)?",
            detail: "Kite reads that browser profile's \(what) and adds them to Kite.", allowTitle: "Import")
        else { throw Failure("Another approval prompt is open; try again shortly.") }
        guard allowed else { throw Failure("The user did not allow the import.") }
        try Self.checkSession()
        let outcome: BrowserImport.Outcome = await withCheckedContinuation { continuation in
            BrowserImport.run(sourceID: source, bookmarks: bookmarks, history: history) { continuation.resume(returning: $0) }
        }
        if let error = outcome.error { throw Failure(error) }
        return .text("Imported \(outcome.bookmarks) bookmark(s), \(outcome.history) history entr\(outcome.history == 1 ? "y" : "ies") and \(outcome.readingList) reading list item(s) from \(source).")
    }
}
