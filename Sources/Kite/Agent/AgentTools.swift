import AppKit
import WebKit

/// The MCP tools: tabs, navigation, perception, input and browser data.
@MainActor
final class AgentTools {
    struct Failure: Error { let message: String; init(_ message: String) { self.message = message } }

    /// Recheck after suspending, before any subsequent side effect.
    static func checkSession() throws {
        if AgentHub.current?.revoked == true { throw Failure(AgentHub.stoppedMessage) }
    }

    struct Output {
        var content: [[String: Any]]
        var isError = false
        /// The result as data, for a script (AgentScript); nil: the text is all there is.
        var value: Any?
        static func text(_ text: String) -> Output { Output(content: [["type": "text", "text": text]]) }
        static func error(_ text: String) -> Output { Output(content: [["type": "text", "text": text]], isError: true) }
        static func json(_ value: Any) -> Output {
            var output = Output.text(AgentTools.jsonText(value))
            output.value = value
            return output
        }
        var json: [String: Any] { ["content": content, "isError": isError] }
    }

    // MARK: Registry (short, stable ids for this run)

    var tabNumbers: [UUID: Int] = [:]
    var tabUUIDs: [Int: UUID] = [:]
    var windowNumbers: [(model: WeakBox<BrowserModel>, number: Int)] = []
    var nextTab = 1, nextWindow = 1
    /// Next ref number per document (tab, or tab + frame): refs are never reused.
    var refBase: [String: Int] = [:]
    /// Tabs whose web content process ended (crash, jetsam, or a stuck page Kite restarted).
    var crashed: [UUID: Date] = [:]
    /// Tabs whose page timed out: probed before the next call, so a page stuck in a
    /// script loop fails fast instead of making every call wait for its timeout.
    var stuck: Set<UUID> = []
    /// Private windows opened by agents (the only private windows agents can see).
    static var agentModels: [WeakBox<BrowserModel>] = []
    /// Background web views kept running for agents; restored when sessions end.
    var awake: [WeakBox<WKWebView>] = []
    var waiters: [Int: (tab: ObjectIdentifier, fail: (String) -> Void)] = [:]
    var nextWaiter = 0
    /// Short ids for tab groups ("g1"), bookmarks ("b1") and downloads ("d1").
    let groupIDs = ShortIDs<UUID>("g"), bookmarkIDs = ShortIDs<UUID>("b"), downloadIDs = ShortIDs<ObjectIdentifier>("d")

    init() {
        AgentHooks.dialogOpened = { [weak self] tab in self?.failWaiters(for: tab) }
        AgentHooks.contentProcessEnded = { [weak self] tab in
            self?.crashed[tab.id] = Date()
            self?.failWaiters(for: tab, reason: "The page crashed (its web content process ended). Kite reloads it when it is the visible tab; take a new snapshot (old refs are gone).")
        }
    }

    static func isAccessible(_ model: BrowserModel) -> Bool {
        !model.isPrivate || agentModels.contains { $0.value === model }
    }

    var app: AppDelegate? { NSApp.delegate as? AppDelegate }

    var controllers: [BrowserWindowController] {
        (app?.windows ?? []).filter { Self.isAccessible($0.model) }
    }

    /// The window the agent used last: tools without `tab`/`window` act there, so the
    /// user switching windows (or a headless Kite being opened) doesn't redirect them.
    var lastUsed: WeakBox<BrowserModel>?

    func use(_ model: BrowserModel?) { if let model { lastUsed = WeakBox(model) } }

    var frontController: BrowserWindowController? {
        if let model = lastUsed?.value, let controller = controllers.first(where: { $0.model === model }) { return controller }
        if let front = app?.frontController, Self.isAccessible(front.model) { return front }
        return controllers.last
    }

    func number(_ tab: Tab) -> Int {
        if let n = tabNumbers[tab.id] { return n }
        let n = nextTab
        nextTab += 1
        tabNumbers[tab.id] = n
        tabUUIDs[n] = tab.id
        return n
    }

    func number(_ controller: BrowserWindowController) -> Int {
        // Weak entries, pruned as windows go: a new window whose model reuses a freed
        // model's address must not inherit its id.
        windowNumbers.removeAll { $0.model.value == nil }
        if let entry = windowNumbers.first(where: { $0.model.value === controller.model }) { return entry.number }
        let n = nextWindow
        nextWindow += 1
        windowNumbers.append((WeakBox(controller.model), n))
        return n
    }

    func windowNumber(of model: BrowserModel) -> Int? {
        windowNumbers.first { $0.model.value === model }?.number
    }

    func controller(of tab: Tab) -> BrowserWindowController? {
        controllers.first { $0.model === tab.owner }
    }

    var allTabs: [Tab] { controllers.flatMap(\.model.allTabs) }

    func tab(_ args: Args, key: String = "tab", required: Bool = false) throws -> Tab {
        if let n = args.int(key) {
            guard let uuid = tabUUIDs[n], let tab = allTabs.first(where: { $0.id == uuid }) else {
                throw Failure("No tab with id \(n). Call list_tabs for current ids.")
            }
            use(tab.owner)
            AgentWorkspace.shared.setCurrent(tab, client: args.client)
            return tab
        }
        if required { throw Failure("Pass `\(key)` (an id from list_tabs).") }
        guard let tab = defaultTab(args) else {
            throw Failure("No open tab. Call new_tab or navigate first.")
        }
        return tab
    }

    /// The tab tools act on without `tab`: the agent's current tab (the one it opened or
    /// used last), else the active tab of the window it used last (at first the front window).
    func defaultTab(_ args: Args) -> Tab? {
        if let tab = AgentWorkspace.shared.currentTab(for: args.client), let owner = tab.owner,
           Self.isAccessible(owner), controllers.contains(where: { $0.model === owner }) { return tab }
        guard let tab = frontController?.model.selectedTab else { return nil }
        // Never another agent's tab (headless Kite shares its windows between agents, as before).
        if !AgentHeadless.isHidden, let other = tab.agentClient, other != args.client { return nil }
        return tab
    }

    func window(_ args: Args) throws -> BrowserWindowController? {
        guard let n = args.int("window") else { return nil }
        guard let controller = controllers.first(where: { windowNumber(of: $0.model) == n }) else {
            throw Failure("No window with id \(n). Call list_windows.")
        }
        use(controller.model)
        return controller
    }

    // MARK: Off-limits pages

    /// Kite's own pages (kite://passwords, kite://settings…), local files and
    /// about: pages other than about:blank: agents can't open them, act on them or
    /// run scripts in them.
    static func isRestricted(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case InternalPages.scheme, "file", "javascript": return true
        case "about": return url.absoluteString.lowercased() != "about:blank"
        default: return false
        }
    }

    /// Where `navigate`, `new_tab` and `new_window` may go.
    static func mayNavigate(to url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https", "data": return true
        case "about": return url.absoluteString.lowercased() == "about:blank"
        default: return false
        }
    }

    func checkNavigation(_ url: URL) throws {
        guard Self.mayNavigate(to: url) else {
            throw Failure("Agents can only open web pages (http/https). \(Self.show(url)) is off-limits: Kite's own pages, local files and other schemes can only be opened by the user.")
        }
    }

    func checkAccess(_ tab: Tab) throws {
        if Self.isRestricted(tab.url) || Self.isRestricted(tab.webView?.url) {
            throw Failure("Tab \(number(tab)) shows \(Self.show(tab.webView?.url ?? tab.url)), one of Kite's own pages or a local file. Agents can't read or control those; navigate the tab to a web page first.")
        }
    }

    /// The tab's web view, created if the tab is asleep, sized like its window's
    /// page area and kept running even when it isn't the visible tab.
    func live(_ tab: Tab) throws -> WKWebView {
        try Self.checkSession()
        if tab.isNewTabPage {
            throw Failure("Tab \(number(tab)) shows the New Tab page and has no web content yet. Use navigate first.")
        }
        try checkAccess(tab)
        let webView = tab.makeWebView()
        if !AgentHooks.isControlled(webView) {   // new to agents, or the user's again since the last call
            AgentHooks.markControlled(webView)
            AgentLogs.install(on: webView)   // console + fetch/XHR log from now on
        }
        AgentHooks.noteUse(webView)
        AgentHooks.work(in: tab)
        if AgentWorkspace.isAgentOwned(tab) { tab.lastActive = Date() }   // its sleep clock (TabLifecycle)
        tab.resumeIfCompacted(prewarmed: false)
        // The agent's off-screen page slept (TabLifecycle): its window shows the new web view.
        if webView.window == nil, let controller = controller(of: tab), controller.model.selectedTab === tab,
           AgentHeadless.isHiddenWindow(controller.window) { controller.showSelectedTab() }
        AgentHeadless.prepare(webView)
        if webView.frame.width < 50 || webView.frame.height < 50 {
            let size = controller(of: tab)?.webContainer.bounds.size ?? .zero
            webView.frame = CGRect(origin: .zero, size: size.width > 50 ? size : CGSize(width: 1280, height: 800))
        }
        if webView.window == nil, webView.configuration.preferences.hiddenPagePolicy != .none {
            webView.configuration.preferences.hiddenPagePolicy = .none
            awake.append(WeakBox(webView))
        }
        return webView
    }

    func sessionsEnded() {
        restPages()
        ChromiumAgent.detachUserTabs()
        AgentHooks.autoAnswer = nil
        AgentHooks.autoText = nil
    }

    /// Agents went quiet: background tabs they kept running are suspended again like any
    /// hidden tab, their off-screen pages stop rendering (AgentHeadless.rest). The next
    /// call on a page wakes it (webView(for:)).
    func restPages() {
        for box in awake { box.value?.configuration.preferences.hiddenPagePolicy = .suspend }
        awake.removeAll()
        AgentHooks.forgetUse()
        AgentHeadless.rest()
    }

    /// The same for the pages no agent used lately, while agents are at work on others.
    func restUnusedPages() {
        let running = Set(allTabs.filter(AgentHooks.isInUse).compactMap { $0.webView.map(ObjectIdentifier.init) })
        func unused(_ webView: WKWebView) -> Bool { !running.contains(ObjectIdentifier(webView)) && !AgentHooks.usedLately(webView) }
        awake.removeAll { box in
            guard let webView = box.value else { return true }
            guard unused(webView) else { return false }
            webView.configuration.preferences.hiddenPagePolicy = .suspend
            return true
        }
        AgentHeadless.rest(where: unused)
    }

    // MARK: Calling into the page

    func failWaiters(for tab: Tab, reason: String = "dialog") {
        let key = ObjectIdentifier(tab)
        for (id, waiter) in waiters where waiter.tab == key {
            waiters[id] = nil
            waiter.fail(reason)
        }
    }

    final class Once<T> {
        var done = false
        let continuation: CheckedContinuation<T, Error>
        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
        func finish(_ result: Result<T, Error>) {
            guard !done else { return }
            done = true
            continuation.resume(with: result)
        }
    }

    /// Runs a WebKit evaluation, failing fast on timeout or when a JS dialog
    /// blocks the page.
    func evaluate(_ tab: Tab, timeout: Double,
                          _ start: @escaping (WKWebView, @escaping (Result<Any?, Error>) -> Void) -> Void) async throws -> Any? {
        let webView = try live(tab)
        if let blocked = dialogBlocked(tab) { throw Failure(blocked) }
        if stuck.contains(tab.id) {
            if await responds(webView) { stuck.remove(tab.id) } else { throw Failure(Self.stuckMessage) }
        }
        try Self.checkSession()
        let waiterID = nextWaiter
        nextWaiter += 1
        defer { waiters[waiterID] = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once<Any?>(continuation)
            waiters[waiterID] = (ObjectIdentifier(tab), { [weak self] reason in
                let message = reason != "dialog" ? reason : self?.dialogBlocked(tab) ?? "A dialog opened."
                once.finish(.failure(Failure(message)))
            })
            start(webView) { result in once.finish(result.mapError(Self.jsError)) }
            if timeout > 6 {
                // A page whose main thread is blocked can't answer a trivial script either:
                // after 5 s, check, and report a stuck page then instead of at the timeout.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak webView] in
                    guard !once.done, let self, let webView else { return }
                    Task { @MainActor in
                        if !once.done, !(await self.responds(webView)), !once.done, self.dialogBlocked(tab) == nil {
                            self.stuck.insert(tab.id)
                            once.finish(.failure(Failure(Self.stuckMessage)))
                        }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard !once.done else { return }
                self?.stuck.insert(tab.id)
                once.finish(.failure(Failure("Timed out after \(Int(timeout)) s waiting for the page to respond. "
                                             + "It may be busy (retry, or pass a longer `timeout`) or stuck in a script; reload or navigate restarts a stuck page.")))
            }
        }
    }

    static let stuckMessage = "The page isn't responding (a script is stuck in a loop, or the page is overloaded). reload or navigate restarts it (old refs are lost); close_tab closes it."

    /// Answers a trivial script within 1.5 s (dialogs aside).
    func responds(_ webView: WKWebView) async -> Bool {
        let result: Bool = await withCheckedContinuation { continuation in
            let once = OnceBool(continuation)
            if let chromium = webView as? ChromiumWebView {
                Task { @MainActor in
                    _ = try? await ChromiumAgent.evaluate(chromium, "1", frame: nil, pageWorld: false, awaitPromise: false)
                    once.finish(true)
                }
            } else {
                webView.evaluateJavaScript("1", in: nil, in: .defaultClient) { _ in once.finish(true) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { once.finish(false) }
        }
        return result
    }

    final class OnceBool {
        var done = false
        let continuation: CheckedContinuation<Bool, Never>
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func finish(_ value: Bool) { guard !done else { return }; done = true; continuation.resume(returning: value) }
    }

    /// Before navigating a tab: a page stuck in a script can't navigate (or reload), so
    /// its web process is restarted first (Kite reloads or discards the tab). True if it was.
    @discardableResult
    func restartIfStuck(_ tab: Tab) async throws -> Bool {
        guard let webView = tab.webView, dialogBlocked(tab) == nil else { return false }
        guard stuck.contains(tab.id) || !Self.isResponsive(webView) else { return false }
        let responsive = await responds(webView)
        try Self.checkSession()
        if responsive { stuck.remove(tab.id); return false }
        if let chromium = webView as? ChromiumWebView {
            // Stop the script that keeps the page busy and load the page again (ChromiumAgent).
            _ = await ChromiumAgent.restartStuckPage(chromium)
            try Self.checkSession()
            stuck.remove(tab.id)
            crashed[tab.id] = nil
            return true
        }
        // WebKit's own restart (SPI); if the stuck process lingers, end it directly
        // (it is this tab's WebContent process, run as the user).
        let pid = (webView.responds(to: NSSelectorFromString("_webProcessIdentifier")) ? webView.value(forKey: "_webProcessIdentifier") as? Int32 : nil) ?? 0
        let killer = NSSelectorFromString("_killWebContentProcessAndResetState")
        if webView.responds(to: killer) { webView.perform(killer) }
        for _ in 0..<10 where pid > 0 && Darwin.kill(pid, 0) == 0 { await sleep(0.05) }
        if pid > 0, Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) }
        for _ in 0..<20 where tab.webView === webView && !webView.isLoading { await sleep(0.05) }
        stuck.remove(tab.id)
        crashed[tab.id] = nil
        return true
    }

    /// WebKit's own responsiveness check of the page's web process (SPI; true if unknown).
    static func isResponsive(_ webView: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_webProcessIsResponsive")
        guard webView.responds(to: selector) else { return true }
        return webView.value(forKey: "_webProcessIsResponsive") as? Bool ?? true
    }

    /// What a call on `tab` says while a dialog pauses its page (nil: none is open).
    func dialogBlocked(_ tab: Tab) -> String? {
        if let dialog = AgentHooks.dialog(for: tab), AgentHooks.mayAnswer(tab, cause: dialog.cause, client: AgentHooks.call?.client ?? "") {
            return "\(dialog.summary) is open and pauses the page. Answer it with handle_dialog"
                + (dialog.cause == nil ? "." : " (the user sees it too, and whoever answers first wins; `auto` doesn't answer dialogs in the user's tabs).")
        }
        guard AgentHooks.dialog(for: tab) != nil || AgentHooks.showsUsersDialog(tab) else { return nil }
        return "A dialog of the user's is open in tab \(number(tab)) and pauses the page. Only the user can answer it; try again when they have."
    }

    private func mayAnswer(_ dialog: AgentDialog, _ args: Args) -> Bool {
        AgentHooks.mayAnswer(dialog.tab, cause: dialog.cause, client: args.client)
    }

    static let unsupportedResult = "The script's result can't be returned (DOM nodes, functions…). Return JSON-serializable data."

    static func jsError(_ error: Error) -> Error {
        if error is Failure { return error }
        let ns = error as NSError
        if let message = ns.userInfo["WKJavaScriptExceptionMessage"] as? String {
            return Failure(message.replacingOccurrences(of: "Error: ", with: ""))
        }
        if ns.domain == WKError.errorDomain, ns.code == WKError.javaScriptResultTypeIsUnsupported.rawValue {
            return Failure(unsupportedResult)
        }
        return Failure(ns.localizedDescription)
    }

    /// Ops that look an element up by selector or text: when the main document has
    /// no match, they are tried in the page's cross-origin frames.
    static let lookupOps: Set<String> = ["resolve", "focusForTyping", "info", "selectOption", "focus", "jsHover", "jsClick",
                                         "scroll", "drag", "setFiles", "html", "snapshot", "text"]

    /// Calls an op of the in-page library (isolated world): in the main document, in
    /// `frame`, or in the cross-origin frame a ref like "f2e5" belongs to. A selector or
    /// text that matches nothing in the main document is looked up in cross-origin
    /// frames. Results from a frame carry it as `_frame` (see `mainPoint`).
    @discardableResult
    func page(_ tab: Tab, _ op: String, _ args: [String: Any] = [:], timeout: Double = 10,
              frame: AgentFrames.Frame? = nil) async throws -> [String: Any] {
        var target = frame
        if target == nil, let ref = args["ref"] as? String, let id = AgentFrames.split(ref).frame {
            target = try await frameNamed(id, tab)
        }
        do {
            return try await pageIn(tab, op, args, timeout: timeout, frame: target)
        } catch let failure as Failure where target == nil && args["ref"] == nil && Self.lookupOps.contains(op)
                    && (failure.message.hasPrefix("No element matches") || failure.message.hasPrefix("No visible element contains")) {
            guard let webView = tab.webView else { throw failure }
            if op == "jsClick" && args["selector"] == nil && args["text"] == nil { throw failure }
            for sub in await AgentFrames.agentSubframes(webView) where sub.separate {
                if let result = try? await pageIn(tab, op, args, timeout: min(timeout, 3), frame: sub) { return result }
            }
            throw failure
        }
    }

    private func pageIn(_ tab: Tab, _ op: String, _ args: [String: Any], timeout: Double,
                        frame: AgentFrames.Frame?) async throws -> [String: Any] {
        var arguments = args
        let key = tab.id.uuidString + (frame.map { "|" + $0.id } ?? "")
        arguments["base"] = refBase[key] ?? 1
        if let frame { arguments["prefix"] = frame.id }
        let value = try await evaluate(tab, timeout: timeout) { webView, done in
            if let chromium = webView as? ChromiumWebView {
                Task { @MainActor in
                    do { done(.success(try await ChromiumAgent.call(chromium, AgentPageScript.call, arguments: ["op": op, "a": arguments],
                                                                    frame: frame?.chromium))) }
                    catch { done(.failure(error)) }
                }
                return
            }
            webView.callAsyncJavaScript(AgentPageScript.call, arguments: ["op": op, "a": arguments], in: frame?.info,
                                        in: AgentPageScript.world) { done($0.map { $0 }) }
        }
        let wrapper = value as? [String: Any] ?? [:]
        if let next = wrapper["n"] as? Int { refBase[key] = next }
        var result = wrapper["r"] as? [String: Any] ?? [:]
        if let frame { result["_frame"] = frame }
        return result
    }

    func frameNamed(_ id: String, _ tab: Tab) async throws -> AgentFrames.Frame {
        guard let webView = tab.webView, let frame = await AgentFrames.frame(id, in: webView) else {
            throw Failure("Frame \(id) is gone (it navigated or was removed). Take a new snapshot for fresh refs.")
        }
        return frame
    }

    /// A point the library reported (CSS px in its document's viewport) in main-viewport
    /// CSS px, with the main viewport's width and whether the point is on screen. An
    /// element in a cross-origin frame that is scrolled out of view is brought in first.
    func mainPoint(_ tab: Tab, _ r: [String: Any]) async throws -> (point: CGPoint, vw: Double, inView: Bool) {
        let p = CGPoint(x: r["x"] as? Double ?? 0, y: r["y"] as? Double ?? 0)
        guard let frame = r["_frame"] as? AgentFrames.Frame, let webView = tab.webView else {
            return (p, r["vw"] as? Double ?? 0, r["inView"] as? Bool == true)
        }
        for attempt in 0..<2 {
            guard let converted = await AgentFrames.toMain(p, from: frame, in: webView) else {
                throw Failure("Could not locate frame \(frame.id) on the page; take a new snapshot.")
            }
            let main = try await page(tab, "ping")
            let vw = main["vw"] as? Double ?? 0, vh = main["vh"] as? Double ?? 0
            let inView = converted.x >= 0 && converted.y >= 0 && converted.x <= vw && converted.y <= vh
            if inView || attempt == 1 { return (converted, vw, inView && r["inView"] as? Bool == true) }
            try await page(tab, "scrollBy", ["x": converted.x < 0 || converted.x > vw ? converted.x - vw / 2 : 0,
                                             "y": converted.y - vh / 2])
        }
        return (p, 0, false)
    }

    /// The page's title as the agent should see it (Tab.title keeps the last non-empty one).
    func title(_ tab: Tab) -> String {
        guard let webView = tab.webView, webView.url != nil else { return tab.displayTitle }
        if let title = webView.title, !title.isEmpty { return title }
        if webView.isLoading { return tab.displayTitle }   // a duplicate or restored tab keeps its title meanwhile
        return webView.url?.host ?? tab.displayTitle
    }

    func targetArgs(_ args: Args) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in ["ref", "selector", "text"] { if let v = args.string(key), !v.isEmpty { out[key] = v } }
        return out
    }

    func requireTarget(_ args: Args) throws -> [String: Any] {
        let target = targetArgs(args)
        guard !target.isEmpty else { throw Failure("Pass `ref` (from snapshot), `selector` (CSS) or `text`.") }
        return target
    }

    // MARK: Waiting and change reports

    struct Before {
        let url: URL?
        let tabs: Set<UUID>
        let downloads: Int
        let dialog: Bool
    }

    func before(_ tab: Tab) -> Before {
        Before(url: tab.webView?.url ?? tab.url, tabs: Set(allTabs.map(\.id)), downloads: DownloadManager.shared.agentItems.count,
               dialog: dialogBlocked(tab) != nil)
    }

    /// Runs an action whose script call a JavaScript dialog may cut short: a dialog
    /// that the action itself opened (alert in a click handler) means it worked.
    func acting(_ tab: Tab, _ state: Before, done: String, _ body: () async throws -> String) async throws -> String {
        do { return try await body() } catch let failure as Failure where !state.dialog && dialogBlocked(tab) != nil {
            _ = failure
            return done
        }
    }

    func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(min(max(seconds, 0), 3600) * 1_000_000_000)) }

    /// Waits until the tab stops loading (or a dialog opens). True when loaded.
    @discardableResult
    func waitForLoad(_ tab: Tab, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        await sleep(0.05)
        while Date() < deadline && AgentHub.current?.revoked != true {
            // A dialog or a sign-in stops the load until it is answered: report it now.
            if dialogBlocked(tab) != nil || AgentHooks.prompts.contains(where: { $0.tab === tab && $0.kind == .auth }) { return false }
            guard let webView = tab.webView else { return true }
            if !webView.isLoading { return true }
            await sleep(0.1)
        }
        return false
    }

    /// After an action: notices navigation, new tabs, downloads and dialogs.
    /// `window`: how long to watch for a navigation to start.
    func settle(_ tab: Tab, _ before: Before, wait: Double, window: Double = 0.3) async -> String {
        let start = Date()
        var changed = false
        let window = wait > 0 ? window : 0.02   // timeout 0: don't watch for navigation
        while Date().timeIntervalSince(start) < window {
            await sleep(0.05)
            if dialogBlocked(tab) != nil { break }
            let webView = tab.webView
            if webView?.isLoading == true || webView?.url != before.url || Set(allTabs.map(\.id)) != before.tabs
                || DownloadManager.shared.agentItems.count != before.downloads { changed = true; break }
        }
        // A link that turned into a download leaves the page where it was: nothing to wait for.
        let onlyDownload = DownloadManager.shared.agentItems.count != before.downloads && tab.webView?.url == before.url
        if changed, wait > 0, !onlyDownload { await waitForLoad(tab, timeout: wait) }
        var notes: [String] = []
        for opened in allTabs where !before.tabs.contains(opened.id) {
            if wait > 0 { await waitForLoad(opened, timeout: min(wait, 10)) }
            let active = opened.owner?.selectedTab === opened ? " (now the active tab)" : ""
            notes.append("Opened new tab \(number(opened))\(active): \(Self.show(opened.webView?.url ?? opened.url)) “\(title(opened))”")
        }
        if let url = tab.webView?.url, url != before.url {
            let loading = tab.webView?.isLoading == true ? " (still loading; use wait_for_load)" : ""
            notes.append("Page navigated to \(Self.show(url)) — “\(title(tab))”\(loading)")
        }
        if DownloadManager.shared.agentItems.count > before.downloads, let item = DownloadManager.shared.agentItems.first {
            notes.append("Download started: \(item.filename.isEmpty ? (item.sourceURL?.absoluteString ?? "") : item.filename) (see list_downloads)")
        }
        if let blocked = dialogBlocked(tab) { notes.append(blocked) }
        for prompt in AgentHooks.prompts where prompt.tab === tab { notes.append(prompt.note) }
        notes += AgentHooks.takeNotes(for: tab)
        if let when = crashed.removeValue(forKey: tab.id), Date().timeIntervalSince(when) < 120 {
            notes.append("The page crashed during the action and was reloaded; take a new snapshot.")
        }
        return notes.isEmpty ? "" : "\n" + notes.joined(separator: "\n")
    }

    // MARK: Dispatch

    func call(_ name: String, _ raw: [String: Any], client: String = "AI agent") async -> Output {
        // Nothing an agent does lands on the user's undo stack (Model/BrowserUndo.swift).
        guard AgentHub.current?.revoked != true else { return .error(AgentHub.stoppedMessage) }
        // A script is about no tab itself: each of its steps names its own.
        let tab = name == "run_script" ? nil : target(of: raw, client: client)
        let running = tab.map { AgentHooks.Call(name, client: client, target: $0) }
        if let running { AgentHooks.callStarted(running) }
        defer { if let running, let tab { AgentHooks.callEnded(running, on: tab) } }
        await AgentHeadless.wake(tab?.webView)   // it rested while no agent used it
        return await AgentContext.$isActive.withValue(true) {
            await AgentHooks.$call.withValue(running) {
                if let tab, !tab.isLive, AgentWorkspace.isAgentOwned(tab), Self.needsPage.contains(name), (try? live(tab)) != nil {
                    await waitForLoad(tab, timeout: 15)   // it slept: the page first, then the call
                }
                return await perform(name, raw, client: client)
            }
        }
    }

    /// Tools that read or drive the page as it is (the others load one or don't need it).
    private static let needsPage: Set<String> = [
        "snapshot", "screenshot", "get_text", "get_html", "get_links", "find", "find_in_page", "click", "type", "press_key",
        "scroll", "hover", "drag", "select_option", "fill_form", "fill_saved_login", "upload_file", "evaluate_js", "wait_for", "storage",
        "save_pdf", "reader_mode", "back", "forward",
    ]

    /// The tab a call is about, without side effects: the one it names, its window's, or the agent's current one.
    private func target(of raw: [String: Any], client: String) -> Tab? {
        let args = Args(raw, client: client)
        if let n = args.int("tab") { return tabUUIDs[n].flatMap { id in allTabs.first { $0.id == id } } }
        if let n = args.int("window") { return controllers.first { windowNumber(of: $0.model) == n }?.model.selectedTab }
        return defaultTab(args)
    }

    private func perform(_ name: String, _ raw: [String: Any], client: String) async -> Output {
        let args = Args(raw, client: client)
        do {
            try Self.checkSession()
            // An invalid explicit target must never fall back to the current tab/window.
            for key in ["tab", "window"] where raw[key] != nil && args.targetID(key) == nil {
                throw Failure("Invalid \(key) id. Use an id from list_\(key)s.")
            }
            switch name {
            case "list_tabs": return listTabs()
            case "new_tab": return try await newTab(args)
            case "close_tab": return try closeTab(args)
            case "switch_tab": return try switchTab(args)
            case "list_windows": return listWindows()
            case "new_window": return try await newWindow(args)
            case "close_window": return try closeWindow(args)
            case "navigate": return try await navigate(args)
            case "back", "forward", "reload": return try await history(name, args)
            case "wait_for_load": return try await waitForLoadTool(args)
            case "wait_for": return try await waitFor(args)
            case "snapshot": return try await snapshot(args)
            case "screenshot": return try await screenshot(args)
            case "get_text": return try await getText(args)
            case "get_html": return try await getHTML(args)
            case "find": return try await find(args)
            case "click": return try await click(args)
            case "type": return try await type(args)
            case "press_key": return try await pressKey(args)
            case "scroll": return try await scroll(args)
            case "hover": return try await hover(args)
            case "select_option": return try await selectOption(args)
            case "fill_form": return try await fillForm(args)
            case "upload_file": return try await uploadFile(args)
            case "evaluate_js": return try await evaluateJS(args)
            case "run_script":
                guard let code = args.string("code") ?? args.string("script"), !code.isEmpty else { throw Failure("Pass `code`.") }
                let timeout = min(max(args.double("timeout") ?? AgentScript.defaultTimeout, 1), AgentScript.maxTimeout)
                return await AgentScript.run(code, timeout: timeout, client: client, tools: self)
            case "ask_user": return try await askUser(args)
            case "handle_dialog": return try await handleDialog(args)
            case "download": return try await download(args)
            case "list_downloads": return listDownloads()
            case "history_search": return await historySearch(args)
            case "bookmarks_list": return bookmarksList(args)
            case "bookmarks_add": return try bookmarksAdd(args)
            case "get_cookies": return try await cookies(args)
            default: return try await callBrowserTool(name, args)   // AgentBrowserTools.swift
            }
        } catch let failure as Failure {
            return .error(failure.message)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    // MARK: Tabs and windows

    /// URLs as shown to agents (data: URLs can be huge).
    static func show(_ url: URL?) -> String {
        guard let text = url?.absoluteString else { return "" }
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }

    func tabInfo(_ tab: Tab, window: BrowserWindowController) -> [String: Any] {
        var info: [String: Any] = [
            "id": number(tab), "window": number(window), "title": title(tab),
            "url": tab.isNewTabPage ? "(new tab page)" : Self.show(tab.url),
            "active": window.model.selectedTab === tab, "loading": tab.isLoading,
        ]
        if tab.kind != .normal { info["kind"] = tab.kind.rawValue }
        if !tab.isLive && !tab.isNewTabPage { info["sleeping"] = true }
        if tab.isAudible { info["audible"] = true }
        if tab.isMuted { info["muted"] = true }
        if let group = window.model.group(for: tab) { info["group"] = groupNumber(group) }
        if window.model.spaces.count > 1, let space = window.model.space(of: tab),
           let index = window.model.spaces.firstIndex(where: { $0 === space }) { info["space"] = index + 1 }
        if window.model.isPrivate { info["private"] = true }
        if let client = tab.agentClient { info["agent"] = client }
        if AgentHeadless.isHiddenWindow(window.window) { info["hidden"] = true }
        if let id = tab.folderID, let folder = window.model.space(of: tab)?.folders.first(where: { $0.id == id }) { info["folder"] = folder.name }
        if !AgentHeadless.isHiddenWindow(window.window), window.model.selectedTab === tab,
           AgentWorkspace.shared.userController === window { info["user_front"] = true }
        if let dialog = AgentHooks.dialog(for: tab) { info["dialog"] = dialog.summary }
        else if let prompt = AgentHooks.prompts.first(where: { $0.tab === tab }) { info["dialog"] = prompt.summary }
        return info
    }

    func listTabs() -> Output {
        let front = frontController
        var rows: [[String: Any]] = []
        for controller in controllers {
            for tab in controller.model.allTabs {
                var info = tabInfo(tab, window: controller)
                if controller === front && controller.model.selectedTab === tab { info["current"] = true }
                rows.append(info)
            }
        }
        return .json(rows)
    }

    func newTab(_ args: Args) async throws -> Output {
        let url = args.string("url").flatMap { $0.isEmpty ? nil : URLFixup.navigationURL(for: $0) }
        if let url { try checkNavigation(url) }
        if args.bool("for_user") == true { return try await openForUser(url, args) }
        let explicit = try window(args)
        // The agent's own tab: off-screen, or in its group / folder of the user's window.
        if explicit == nil, let (tab, controller) = AgentWorkspace.shared.newTab(client: args.client, url: url) {
            if AgentHeadless.isAgentModel(controller.model) { use(controller.model) }
            if url != nil {
                _ = try live(tab)
                if args.bool("wait") ?? true { await waitForLoad(tab, timeout: args.double("timeout") ?? 15) }
            }
            AgentHub.shared.refreshIndicator()
            return .json(tabInfo(tab, window: controller))
        }
        guard let controller = explicit ?? frontController else {
            // Headless and no window yet: the first tab opens one. The answer is the tab, as always.
            var output = try await newWindow(args)
            if let tab = (output.value as? [String: Any])?["tab"] { output = .json(tab) }
            return output
        }
        let background = args.bool("background") ?? false
        use(controller.model)
        let tab = Tab(url: url, isPrivate: controller.model.isPrivate)
        if AgentHeadless.isAgentModel(controller.model) || controller.model.isPrivate { tab.agentClient = args.client }
        controller.model.insert(tab, select: !background)
        AgentWorkspace.shared.setCurrent(tab, client: args.client)
        if url != nil {
            _ = try live(tab)
            if args.bool("wait") ?? true { await waitForLoad(tab, timeout: args.double("timeout") ?? 15) }
        }
        return .json(tabInfo(tab, window: controller))
    }

    /// `new_tab(for_user: true)`: the user asked to see a page. It opens as a normal tab
    /// of theirs, selected in their front window (a headless Kite becomes the normal app
    /// first). The window comes forward without taking the keyboard from the app in use.
    func openForUser(_ url: URL?, _ args: Args) async throws -> Output {
        guard let app else { throw Failure("App not ready.") }
        if AgentHeadless.isHidden { AgentHeadless.userOpened(app) }
        let workspace = AgentWorkspace.shared
        let controller: BrowserWindowController
        if let front = workspace.userController {
            controller = front
        } else {
            controller = app.openWindow(model: BrowserModel(isPrivate: false))
        }
        let tab = controller.model.newTab(url: url, select: true)
        controller.showSelectedTab()
        if !AppDelegate.isBackground, let window = controller.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            if NSApp.isActive { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
        }
        AgentHub.shared.refreshIndicator()
        if url != nil, args.bool("wait") ?? true { _ = try? live(tab); await waitForLoad(tab, timeout: args.double("timeout") ?? 15) }
        var info = tabInfo(tab, window: controller)
        info["note"] = "Opened for the user as one of their tabs. Pass `tab` to act on it; your own tabs stay where they were."
        return .json(info)
    }

    func closeTab(_ args: Args) throws -> Output {
        let tab = try self.tab(args, key: args.int("tab") != nil ? "tab" : "id", required: true)
        guard let controller = controller(of: tab) else { throw Failure("Tab not found.") }
        let id = number(tab)
        controller.model.close(tab)
        if !Preferences.shared.interface.isSidebarStyle && controller.model.stripTabs.isEmpty { controller.close() }
        return .text("Closed tab \(id).")
    }

    func switchTab(_ args: Args) throws -> Output {
        let tab = try self.tab(args, key: args.int("tab") != nil ? "tab" : "id", required: true)
        guard let controller = controller(of: tab) else { throw Failure("Tab not found.") }
        if AgentWorkspace.shared.isShownToUser(tab) {
            // The agent's tab in the user's window: the agent's current tab now, but the
            // user's selection (and window) stay as they are.
            var info = tabInfo(tab, window: controller)
            info["note"] = "Your current tab now. It stays in its group in the user's window and is not brought to the front."
            return .json(info)
        }
        controller.model.select(tab)
        if !AppDelegate.isBackground && !AgentHeadless.isHiddenWindow(controller.window) {
            if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) } else { controller.window?.orderFront(nil) }
        }
        return .json(tabInfo(tab, window: controller))
    }

    func windowInfo(_ controller: BrowserWindowController, front: BrowserWindowController?) -> [String: Any] {
        var info: [String: Any] = ["id": number(controller), "private": controller.model.isPrivate,
                                   "tabs": controller.model.allTabs.count, "front": controller === front]
        if let tab = controller.model.selectedTab { info["activeTab"] = number(tab); info["title"] = tab.displayTitle }
        if let window = controller.window {
            let f = window.frame
            info["frame"] = [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)]
            if AgentHeadless.isHiddenWindow(window) { info["offscreen"] = true }
            if window.isMiniaturized { info["minimized"] = true }
            if window.isKeyWindow { info["focused"] = true }
        }
        if controller.model.spaces.count > 1 { info["spaces"] = controller.model.spaces.count }
        return info
    }

    func listWindows() -> Output {
        let front = frontController
        return .json(["mode": AgentHeadless.mode, "interface": Preferences.shared.interface.rawValue,
                      "windows": controllers.map { windowInfo($0, front: front) }] as [String: Any])
    }

    func newWindow(_ args: Args) async throws -> Output {
        guard let app else { throw Failure("App not ready.") }
        let isPrivate = args.bool("private") ?? false
        let url = args.string("url").flatMap { $0.isEmpty ? nil : URLFixup.navigationURL(for: $0) }
        if let url { try checkNavigation(url) }
        // Agents' private windows share a data store of their own, never the user's.
        let model = BrowserModel(isPrivate: isPrivate, privateGroup: isPrivate ? .agent : .user)
        if isPrivate { Self.agentModels.removeAll { $0.value == nil }; Self.agentModels.append(WeakBox(model)) }
        // Off-screen like the agent's other tabs (set_window(show: true) brings it on screen).
        let controller = app.openWindow(model: model, hidden: true)
        use(model)
        if let window = controller.window, args.int("width") != nil || args.int("height") != nil {
            var frame = window.frame
            frame.size = NSSize(width: CGFloat(min(max(args.int("width") ?? Int(frame.width), 500), 8000)),
                                height: CGFloat(min(max(args.int("height") ?? Int(frame.height), 360), 8000)))
            window.setFrame(frame, display: false)
        }
        let tab = Tab(url: url, isPrivate: isPrivate)
        tab.agentClient = args.client
        model.insert(tab, select: true)
        AgentWorkspace.shared.setCurrent(tab, client: args.client)
        if url != nil { _ = try? live(tab) }
        AgentHub.shared.refreshIndicator()
        if url != nil, args.bool("wait") ?? true { await waitForLoad(tab, timeout: args.double("timeout") ?? 15) }
        return .json(["window": number(controller), "private": isPrivate, "tab": tabInfo(tab, window: controller)])
    }

    func closeWindow(_ args: Args) throws -> Output {
        guard let controller = try window(args) else { throw Failure("Pass `window` (an id from list_windows).") }
        let id = number(controller)
        controller.close()
        return .text("Closed window \(id).")
    }

    // MARK: Navigation

    func navigate(_ args: Args) async throws -> Output {
        guard let input = args.string("url") ?? args.string("url_or_query"), !input.isEmpty else {
            throw Failure("Pass `url` (a URL or search terms).")
        }
        let url = URLFixup.navigationURL(for: input)
        try checkNavigation(url)
        let fallback = args.int("tab") == nil ? defaultTab(args) : nil
        if args.int("tab") == nil && (fallback == nil || (!AgentHeadless.isHidden && !AgentWorkspace.isAgentOwned(fallback!))) {
            // Nothing open yet (e.g. a fresh headless Kite), or only the user's tabs
            // (never navigated without their id): open a tab of the agent's own.
            var newArgs = args.raw
            newArgs["url"] = url.absoluteString
            // Keep the caller: the tab is this client's own (its window or group, and its current tab).
            return try await newTab(Args(newArgs, client: args.client))
        }
        let tab = try self.tab(args)
        if !tab.isNewTabPage { try checkAccess(tab) }
        let wasNewTabPage = tab.isNewTabPage
        try await restartIfStuck(tab)
        try Self.checkSession()
        tab.load(url)
        if wasNewTabPage, let controller = controller(of: tab), controller.model.selectedTab === tab { controller.showSelectedTab() }
        _ = try live(tab)
        var loaded = true
        if args.bool("wait") ?? true { loaded = await waitForLoad(tab, timeout: args.double("timeout") ?? 20) }
        var text = "Tab \(number(tab)): \(Self.show(tab.webView?.url ?? url)) — “\(title(tab))”"
        if let blocked = dialogBlocked(tab) { text += "\n" + blocked }
        else if let prompt = AgentHooks.prompts.first(where: { $0.tab === tab }) { text += "\n" + prompt.note }
        else if !loaded { text += "\nStill loading after \(Int(args.double("timeout") ?? 20)) s; call wait_for_load, or snapshot to see what is there." }
        text += AgentHooks.takeNotes(for: tab).map { "\n" + $0 }.joined()
        return .text(text)
    }

    func history(_ action: String, _ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        if action != "reload", try await restartIfStuck(tab) { _ = try live(tab) }
        let webView = try live(tab)
        let state = before(tab)
        switch action {
        case "back":
            guard webView.canGoBack else { throw Failure("Tab \(number(tab)) has no earlier page in its history.") }
            if let item = webView.backForwardList.backItem, Self.isRestricted(item.url) { throw Failure("The previous page is off-limits to agents.") }
            if let chromium = webView as? ChromiumWebView, Self.isRestricted(ChromiumAgent.historyNeighbour(chromium, offset: -1)) {
                throw Failure("The previous page is off-limits to agents.")
            }
            webView.goBack()
        case "forward":
            guard webView.canGoForward else { throw Failure("Tab \(number(tab)) has no later page in its history.") }
            if let item = webView.backForwardList.forwardItem, Self.isRestricted(item.url) { throw Failure("The next page is off-limits to agents.") }
            if let chromium = webView as? ChromiumWebView, Self.isRestricted(ChromiumAgent.historyNeighbour(chromium, offset: 1)) {
                throw Failure("The next page is off-limits to agents.")
            }
            webView.goForward()
        default:
            if try await restartIfStuck(tab) {
                // Kite reloads the visible tab after the restart, or discards a background one…
                if tab.webView == nil { _ = try live(tab) }   // …which loads again here
            } else if args.bool("bypass_cache") == true { webView.reloadFromOrigin() } else { webView.reload() }
        }
        let notes = await settle(tab, state, wait: args.double("timeout") ?? 15)
        if action == "reload" { await waitForLoad(tab, timeout: args.double("timeout") ?? 15) }
        return .text("\(action.capitalized): tab \(number(tab)) is at \(Self.show(tab.webView?.url ?? tab.url)) — “\(title(tab))”" + notes)
    }

    func waitForLoadTool(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        _ = try live(tab)
        let timeout = args.double("timeout") ?? 15
        let start = Date()
        var loaded = await waitForLoad(tab, timeout: timeout)
        var text = loaded ? "Loaded" : "Still loading after timeout"
        if loaded, (args.string("until") ?? "load").lowercased().contains("idle") {
            // No new resource for `idle_ms` (default 500) after the load.
            // …and no fetch/XHR still running (AgentLogs counts them).
            repeat {
                let left = max(0.5, timeout - Date().timeIntervalSince(start))
                let idle = try await page(tab, "networkIdle", ["idle": args.int("idle_ms") ?? 500, "timeout": left * 1000], timeout: left + 3)
                loaded = idle["ok"] as? Bool == true
                if loaded, let webView = tab.webView, AgentLogs.shared.pending(webView) > 0 {
                    loaded = false
                    await sleep(0.1)
                } else { break }
            } while Date().timeIntervalSince(start) < timeout
            text = loaded ? "Network idle" : "Loaded, but the network did not go idle before the timeout"
        }
        text += ": \(Self.show(tab.webView?.url)) — “\(title(tab))”"
        if let blocked = dialogBlocked(tab) { text += "\n" + blocked }
        return .text(text)
    }

    func waitFor(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let timeout = args.double("timeout") ?? 10
        if let pattern = args.string("url"), !pattern.isEmpty {
            // URL contains `pattern`, or matches it as /regex/.
            let deadline = Date().addingTimeInterval(timeout)
            let regex = pattern.count > 2 && pattern.hasPrefix("/") && pattern.hasSuffix("/")
                ? try? NSRegularExpression(pattern: String(pattern.dropFirst().dropLast())) : nil
            func matches() -> Bool {
                let url = tab.webView?.url?.absoluteString ?? tab.url?.absoluteString ?? ""
                if let regex { return regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil }
                return url.contains(pattern)
            }
            while !matches() {
                try Self.checkSession()
                guard Date() < deadline else { throw Failure("Timed out after \(timeout) s: the URL is still \(Self.show(tab.webView?.url ?? tab.url)).") }
                if let blocked = dialogBlocked(tab) { throw Failure(blocked) }
                await sleep(0.1)
            }
            if args.string("selector") == nil && args.string("text") == nil {
                return .text("URL is \(Self.show(tab.webView?.url ?? tab.url))")
            }
        }
        guard args.string("selector") != nil || args.string("text") != nil else { throw Failure("Pass `selector`, `text` or `url`.") }
        let state = args.string("state") ?? "visible"
        var query: [String: Any] = ["timeout": timeout * 1000, "state": state]
        if let s = args.string("selector") { query["selector"] = s }
        if let t = args.string("text") { query["text"] = t }
        var frames: [AgentFrames.Frame] = []
        if let webView = try? live(tab) { frames = await AgentFrames.agentSubframes(webView).filter(\.separate) }
        var result: [String: Any] = ["ok": false]
        if frames.isEmpty {
            result = try await page(tab, "waitFor", query, timeout: timeout + 3)
        } else {
            // Cross-origin frames too: the main page polls for up to 0.4 s, then each frame is checked once.
            let deadline = Date().addingTimeInterval(timeout)
            let positive = state == "visible" || state == "attached"
            var once = query
            once["once"] = true
            repeat {
                var main = query
                main["timeout"] = min(400, max(1, deadline.timeIntervalSinceNow * 1000))
                let inMain = try await page(tab, "waitFor", main, timeout: 5)
                if positive {
                    if inMain["ok"] as? Bool == true { result = inMain; break }
                    var hit: [String: Any]?
                    for frame in frames {
                        if let r = try? await page(tab, "waitFor", once, timeout: 3, frame: frame), r["ok"] as? Bool == true { hit = r; break }
                    }
                    if let hit { result = hit; break }
                } else if inMain["ok"] as? Bool == true {
                    var goneEverywhere = true
                    for frame in frames {
                        if let r = try? await page(tab, "waitFor", once, timeout: 3, frame: frame), r["ok"] as? Bool != true { goneEverywhere = false; break }
                    }
                    if goneEverywhere { result = ["ok": true]; break }
                }
            } while Date() < deadline && AgentHub.current?.revoked != true
        }
        guard result["ok"] as? Bool == true else {
            throw Failure("Timed out after \(timeout) s: \(args.string("selector") ?? args.string("text") ?? "") did not become \(args.string("state") ?? "visible").")
        }
        if let ref = result["ref"] as? String { return .text("Found \(result["desc"] as? String ?? "element") [ref=\(ref)]") }
        return .text("Condition met.")
    }

    // MARK: Perception

    func snapshot(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query = targetArgs(args)
        query["interactive"] = args.bool("interactive_only") ?? false
        query["viewport"] = args.bool("viewport_only") ?? false
        query["offset"] = args.int("offset") ?? 0
        query["max"] = args.int("max_chars") ?? 20000
        var frame: AgentFrames.Frame?
        if let id = args.string("frame"), !id.isEmpty { frame = try await frameNamed(id, tab) }
        let result = try await page(tab, "snapshot", query, timeout: 20, frame: frame)
        var body = result["text"] as? String ?? ""
        if let marks = result["xframes"] as? [[String: Any]], !marks.isEmpty {
            body = await spliceFrames(tab, body, from: result["from"] as? Int ?? 0, marks: marks, parent: result["_frame"] as? AgentFrames.Frame,
                                      interactive: query["interactive"] as? Bool ?? false,
                                      budget: max(2000, (args.int("max_chars") ?? 20000) / 2), depth: 0)
        }
        var header = "Tab \(number(tab)) · \(result["title"] as? String ?? "")\nURL: \(Self.show(URL(string: result["url"] as? String ?? "")))\n"
        if let y = result["scrollY"] as? Int, let h = result["scrollHeight"] as? Int, let vh = result["viewportHeight"] as? Int, h > vh {
            header += "Scroll: \(y) of \(h - vh) px (viewport \(vh) px tall)\n"
        }
        if let modals = result["modals"] as? Int, modals > 0 { header += "Note: \(modals) modal dialog(s) open on the page.\n" }
        if let frame { header += "Frame: \(frame.id) \(Self.show(URL(string: frame.url)))\n" }
        var text = header + "\n" + body
        let total = result["total"] as? Int ?? 0
        if let next = result["next"] as? Int {
            text += "\n\n[Showing lines \(result["from"] as? Int ?? 0)–\(next) of \(total). Continue with snapshot(offset: \(next)\(frame.map { ", frame: \"\($0.id)\"" } ?? "")), or narrow with interactive_only / viewport_only / ref.]"
        } else if total == 0 {
            text += "(page has no visible content)"
        }
        return .text(text)
    }

    /// Fills the outline's cross-origin iframes in from the frames themselves (their own
    /// KiteAgent world). Each marker carries the iframe's content-box origin; the frame
    /// whose viewport WebKit maps to the same main-viewport point is the one.
    func spliceFrames(_ tab: Tab, _ text: String, from: Int, marks: [[String: Any]], parent: AgentFrames.Frame?,
                      interactive: Bool, budget: Int, depth: Int) async -> String {
        guard let webView = tab.webView, AgentFrames.available(in: webView), depth < 3 else { return text }
        let frames = await AgentFrames.agentSubframes(webView)
        guard !frames.isEmpty else { return text }
        var origins: [(frame: AgentFrames.Frame, origin: CGPoint)] = []
        for frame in frames {
            if let origin = await AgentFrames.toMain(.zero, from: frame, in: webView) { origins.append((frame, origin)) }
        }
        let offset = parent.flatMap { p in origins.first { $0.frame.id == p.id }?.origin } ?? .zero
        func sameURL(_ a: String, _ b: String) -> Bool {
            a.split(separator: "#").first == b.split(separator: "#").first && !a.isEmpty
        }
        var lines = text.components(separatedBy: "\n")
        var used = Set<String>()
        var remaining = budget
        for mark in marks.sorted(by: { ($0["line"] as? Int ?? 0) > ($1["line"] as? Int ?? 0) }) {   // bottom-up: indices stay valid
            let index = (mark["line"] as? Int ?? 0) - from
            guard lines.indices.contains(index) else { continue }
            let x = (mark["x"] as? Double ?? 0) + offset.x, y = (mark["y"] as? Double ?? 0) + offset.y
            let src = mark["src"] as? String ?? ""
            let near = origins.filter { !used.contains($0.frame.id) && abs($0.origin.x - x) < 3 && abs($0.origin.y - y) < 3 }
            guard let frame = (near.first { sameURL($0.frame.url, src) } ?? near.first
                               ?? origins.first { !used.contains($0.frame.id) && sameURL($0.frame.url, src) })?.frame else { continue }
            used.insert(frame.id)
            lines[index] = lines[index].replacingOccurrences(of: #" \[cross-origin [^\]]*\]"#, with: " [frame \(frame.id)]", options: .regularExpression)
            guard remaining > 300, let r = try? await page(tab, "snapshot", ["interactive": interactive, "noText": interactive, "max": remaining],
                                                            timeout: 5, frame: frame) else { continue }
            var child = r["text"] as? String ?? ""
            if let inner = r["xframes"] as? [[String: Any]], !inner.isEmpty {
                child = await spliceFrames(tab, child, from: 0, marks: inner, parent: frame, interactive: interactive,
                                           budget: remaining / 2, depth: depth + 1)
            }
            guard !child.isEmpty else { continue }
            let pad = String(repeating: "  ", count: (mark["depth"] as? Int ?? 0) + 1)
            var childLines = child.components(separatedBy: "\n").map { pad + $0 }
            if let next = r["next"] as? Int {
                childLines.append(pad + "- text: … the frame continues: snapshot(frame: \"\(frame.id)\", offset: \(next))")
            }
            remaining -= child.count
            if !lines[index].hasSuffix(":") { lines[index] += ":" }
            lines.insert(contentsOf: childLines, at: index + 1)
        }
        return lines.joined(separator: "\n")
    }

    func getText(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query: [String: Any] = ["offset": args.int("offset") ?? 0, "max": args.int("max_chars") ?? 20000,
                                    "links": args.bool("links") ?? false, "all": args.bool("whole_page") ?? false]
        if let s = args.string("selector") { query["selector"] = s }
        let result = try await page(tab, "text", query, timeout: 20)
        var text = "# \(result["title"] as? String ?? "")\nURL: \(Self.show(URL(string: result["url"] as? String ?? "")))\n\n" + (result["text"] as? String ?? "")
        if let next = result["next"] as? Int {
            text += "\n\n[Text continues: \(result["total"] as? Int ?? 0) characters in all. Call get_text(offset: \(next)).]"
        }
        return .text(text)
    }

    func getHTML(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query: [String: Any] = ["offset": args.int("offset") ?? 0, "max": args.int("max_chars") ?? 40000, "raw": args.bool("raw") ?? false]
        if let s = args.string("selector") { query["selector"] = s }
        if let r = args.string("ref") { query["ref"] = r }
        let result = try await page(tab, "html", query, timeout: 20)
        var text = result["html"] as? String ?? ""
        if let next = result["next"] as? Int { text += "\n\n[HTML continues: \(result["total"] as? Int ?? 0) characters. Call get_html(offset: \(next)).]" }
        return .text(text)
    }

    func find(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        guard let needle = args.string("text"), !needle.isEmpty else { throw Failure("Pass `text`.") }
        let query: [String: Any] = ["text": needle, "caseSensitive": args.bool("case_sensitive") ?? false, "max": args.int("max_results") ?? 25]
        let result = try await page(tab, "find", query)
        var hits = result["hits"] as? [[String: Any]] ?? []
        var total = result["total"] as? Int ?? 0
        if let webView = tab.webView {
            for frame in await AgentFrames.agentSubframes(webView) where frame.separate {   // cross-origin frames too
                guard let r = try? await page(tab, "find", query, timeout: 3, frame: frame) else { continue }
                total += r["total"] as? Int ?? 0
                hits += (r["hits"] as? [[String: Any]] ?? []).prefix(max(0, (args.int("max_results") ?? 25) - hits.count))
            }
        }
        guard total > 0 else { return .text("“\(needle)” not found in the visible page text.") }
        var lines = ["\(total) match\(total == 1 ? "" : "es") for “\(needle)”:"]
        for hit in hits {
            lines.append("- \(hit["desc"] as? String ?? "") [ref=\(hit["ref"] as? String ?? "")]: \(hit["context"] as? String ?? "")")
        }
        if total > hits.count { lines.append("… \(total - hits.count) more") }
        return .text(lines.joined(separator: "\n"))
    }

    // MARK: Screenshot

    /// A saved password was filled into this document (AgentHooks.DocumentMark.secret) and a
    /// reveal control now shows it in clear text: a picture of the page (screenshot,
    /// save_pdf) would hand it to the agent. Snapshots mask such fields themselves.
    func refuseIfSecretShown(_ tab: Tab, _ webView: WKWebView, tool: String) async throws {
        guard await AgentHooks.isMarked(webView, .secret) else { return }
        var shown = (try? await page(tab, "secretShown"))?["shown"] as? Bool ?? true   // no answer: the safe side
        if !shown {
            for frame in await AgentFrames.agentSubframes(webView)
            where (try? await page(tab, "secretShown", timeout: 3, frame: frame))?["shown"] as? Bool == true { shown = true; break }
        }
        if shown {
            throw Failure("\(tool) is off right now: a saved password is shown in clear text on this page. Hide it, submit or navigate first.")
        }
    }

    func screenshot(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        try await refuseIfSecretShown(tab, webView, tool: "screenshot")
        let fullPage = args.bool("full_page") ?? false
        let maxSize = CGFloat(min(max(args.int("max_size") ?? 1568, 200), 4096))
        let viewport = try await page(tab, "ping")
        let viewportWidth = viewport["vw"] as? Double ?? Double(webView.bounds.width)
        let cssScale = viewportWidth > 0 ? webView.bounds.width / viewportWidth : 1   // view pt per CSS px

        var rect: CGRect? = nil    // view coordinates
        if let target = Optional(targetArgs(args)), !target.isEmpty {
            var query = target
            query["scroll"] = true
            let p = try await page(tab, "resolve", query)
            let at = try await mainPoint(tab, p)
            try Self.checkSession()
            let w = (p["w"] as? Double ?? 0) * cssScale, h = (p["h"] as? Double ?? 0) * cssScale
            let x = at.point.x * cssScale - w / 2, y = at.point.y * cssScale - h / 2
            rect = CGRect(x: x, y: y, width: w, height: h).intersection(webView.bounds)
            guard let r = rect, !r.isNull, r.width >= 1, r.height >= 1 else { throw Failure("The element isn't visible in the viewport.") }
        }

        let image: CGImage
        var cropNote = ""
        var method = "snapshot"
        if let chromium = webView as? ChromiumWebView {
            let shot = try await chromiumScreenshot(chromium, viewport: viewport, rect: rect, cssScale: cssScale, fullPage: fullPage)
            image = shot.image
            cropNote = shot.note
            method = fullPage ? "full page" : "DevTools"
        } else if !fullPage, webView.window != nil {
            image = try await takeSnapshot(webView, rect: rect)
        } else {
            method = fullPage ? "full page" : "offscreen"
            var area = rect ?? webView.bounds
            if fullPage {
                // A very long page would shrink to an unreadable strip: capture its top
                // (2.5 × the width), and say so.
                let height = Double(viewport["sh"] as? Int ?? 0) * cssScale
                let limit = Double(webView.bounds.width) * 2.5
                if height > limit {
                    area = CGRect(x: 0, y: 0, width: webView.bounds.width, height: limit)
                    cropNote = " Captured the top \(Int(limit / cssScale)) of \(Int(height / cssScale)) CSS px (a longer page would be unreadable at this size); scroll and take more screenshots, or use get_text."
                } else { area = .null }
            }
            image = try await renderPDF(webView, rect: area.isNull ? nil : area, maxSize: maxSize)
        }
        let format = (args.string("format") ?? "png").lowercased() == "jpeg" ? "jpeg" : "png"
        let quality = args.double("quality") ?? 0.8
        // Scaling and compressing take up to hundreds of milliseconds: not on the main thread.
        let encoded = await Task.detached(priority: .userInitiated) { () -> (image: CGImage, data: Data, base64: String)? in
            let scaled = Self.fit(image, maxSize: maxSize)
            return Self.encode(scaled, format: format, quality: quality).map { (scaled, $0, $0.base64EncodedString()) }
        }.value
        try Self.checkSession()
        guard let (scaled, data, base64) = encoded else { throw Failure("Could not encode the image.") }
        var text = "Screenshot of tab \(number(tab)) (\(method)): \(scaled.width)×\(scaled.height) px.\(cropNote)"
        if !fullPage && rect == nil {
            let cssPerPixel = Double(webView.bounds.width) / cssScale / Double(scaled.width)
            text += String(format: " 1 image px = %.3f CSS px, so click(x: px × %.3f, y: py × %.3f).", cssPerPixel, cssPerPixel, cssPerPixel)
        }
        if let path = args.string("path"), !path.isEmpty {
            // Only image files in a temporary folder or ~/Downloads: an agent must not
            // be able to overwrite arbitrary files (shell profiles, app data…).
            if let url = Self.screenshotDestination(path) {
                do { try data.write(to: url, options: .atomic); text += " Saved to \(url.path)." }
                catch { text += " Could not save to \(url.path): \(error.localizedDescription)" }
            } else {
                text += " Not saved: `path` must be a .png/.jpg file in ~/Downloads or a temporary folder (/tmp, $TMPDIR). The image is returned above."
            }
        }
        return Output(content: [["type": "image", "data": base64, "mimeType": "image/\(format)"],
                                ["type": "text", "text": text]])
    }

    /// Files `upload_file` may hand to a page: the kind a user would pick themselves.
    /// An absolute (or ~) path to a regular file inside the home folder, after
    /// resolving symlinks, outside ~/Library and with no hidden path component
    /// (~/.ssh, ~/.aws, ~/.config…).
    nonisolated static func uploadableFile(_ path: String) -> URL? {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let real = resolved(URL(fileURLWithPath: expanded))
        let home = resolved(FileManager.default.homeDirectoryForCurrentUser)
        guard real.hasPrefix(home + "/") else { return nil }
        let inside = real.dropFirst(home.count + 1).split(separator: "/")
        guard let first = inside.first, first != "Library", !inside.contains(where: { $0.hasPrefix(".") }) else { return nil }
        guard (try? FileManager.default.attributesOfItem(atPath: real))?[.type] as? FileAttributeType == .typeRegular else { return nil }
        return URL(fileURLWithPath: real)
    }

    nonisolated static func resolved(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }

    /// Where `screenshot(path:)` may write: an image file in ~/Downloads or a temporary
    /// folder. An existing file there is replaced only if it is a regular image file.
    static func screenshotDestination(_ path: String) -> URL? { fileDestination(path, extensions: ["png", "jpg", "jpeg"]) }

    /// A file of one of `extensions` in ~/Downloads or a temporary folder (screenshot,
    /// save_pdf): agents can't overwrite arbitrary files (shell profiles, app data…).
    static func fileDestination(_ path: String, extensions: [String]) -> URL? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        guard url.path.hasPrefix("/"), extensions.contains(url.pathExtension.lowercased()) else { return nil }
        let folder = resolved(url.deletingLastPathComponent())
        let files = FileManager.default
        let roots = [files.temporaryDirectory, URL(fileURLWithPath: "/tmp"), URL(fileURLWithPath: "/private/var/tmp"),
                     files.urls(for: .downloadsDirectory, in: .userDomainMask)[0]].map(resolved)
        guard roots.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }) else { return nil }
        let target = URL(fileURLWithPath: folder).appendingPathComponent(url.lastPathComponent)
        if let attributes = try? files.attributesOfItem(atPath: target.path),
           attributes[.type] as? FileAttributeType != .typeRegular { return nil }   // no symlinks, folders…
        return target
    }

    func takeSnapshot(_ webView: WKWebView, rect: CGRect?) async throws -> CGImage {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        if let rect { configuration.rect = rect }
        let value = try await evaluateRaw(timeout: 10) { done in
            webView.takeSnapshot(with: configuration) { image, error in
                if let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) { done(.success(cg)) }
                else { done(.failure(error ?? Failure("Snapshot failed."))) }
            }
        }
        return value as! CGImage
    }

    func renderPDF(_ webView: WKWebView, rect: CGRect?, maxSize: CGFloat) async throws -> CGImage {
        let configuration = WKPDFConfiguration()
        if let rect { configuration.rect = rect }
        let value = try await evaluateRaw(timeout: 20) { done in
            webView.createPDF(configuration: configuration) { done($0.map { $0 as Any }) }
        }
        guard let data = value as? Data else { throw Failure("Rendering the page failed.") }
        // Drawing a heavy page takes hundreds of milliseconds: not on the main thread.
        return try await Task.detached(priority: .userInitiated) { try Self.draw(pdf: data, maxSize: maxSize) }.value
    }

    nonisolated private static func draw(pdf data: Data, maxSize: CGFloat) throws -> CGImage {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider), let pdfPage = document.page(at: 1) else {
            throw Failure("Rendering the page failed.")
        }
        let box = pdfPage.getBoxRect(.mediaBox)
        let scale = min(2, maxSize / max(box.width, box.height) * 1.0001, 16384 / max(box.width, box.height))
        let width = max(1, Int(box.width * scale)), height = max(1, Int(box.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure("Out of memory.") }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(pdfPage)
        guard let image = context.makeImage() else { throw Failure("Rendering the page failed.") }
        return image
    }

    func evaluateRaw(timeout: Double, _ start: @escaping (@escaping (Result<Any, Error>) -> Void) -> Void) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once<Any>(continuation)
            start { once.finish($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once.finish(.failure(Failure("Timed out rendering the page."))) }
        }
    }

    nonisolated static func fit(_ image: CGImage, maxSize: CGFloat) -> CGImage {
        let longest = CGFloat(max(image.width, image.height))
        guard longest > maxSize else { return image }
        let scale = maxSize / longest
        let width = max(1, Int((CGFloat(image.width) * scale).rounded())), height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    nonisolated static func encode(_ image: CGImage, format: String, quality: Double) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return format == "jpeg" ? rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
                                : rep.representation(using: .png, properties: [:])
    }

    // MARK: Actions

    func modifiers(_ args: Args) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for m in args.strings("modifiers") {
            switch m.lowercased() {
            case "cmd", "command", "meta": flags.insert(.command)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "option": flags.insert(.option)
            case "shift": flags.insert(.shift)
            default: break
            }
        }
        return flags
    }

    func useNative(_ args: Args, _ webView: WKWebView) -> Bool {
        (args.bool("native") ?? true) && inputAvailable(webView)
    }

    func click(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let state = before(tab)
        let description = try await acting(tab, state, done: "Clicked.") {
            try await performClick(tab, args, target: targetArgs(args))
        }
        return .text(description + (await settle(tab, state, wait: args.double("timeout") ?? 10)))
    }

    /// Clicks a ref/selector/text target or x,y; returns what was clicked.
    func performClick(_ tab: Tab, _ args: Args, target: [String: Any]) async throws -> String {
        let webView = try live(tab)
        let flags = modifiers(args)
        let count = args.bool("double") == true ? 2 : 1
        let button = args.string("button") ?? "left"
        var jsArgs: [String: Any] = ["button": button, "count": count, "meta": flags.contains(.command),
                                     "ctrl": flags.contains(.control), "shift": flags.contains(.shift), "alt": flags.contains(.option)]
        if target.isEmpty {
            guard let x = args.double("x"), let y = args.double("y") else {
                throw Failure("Pass `ref` (from snapshot), `selector`, `text`, or viewport coordinates `x` and `y`.")
            }
            let info = try await page(tab, "pointInfo", ["x": x, "y": y])
            let what = (info["desc"] as? String).map { "\($0) [ref=\(info["ref"] as? String ?? "")]" } ?? "nothing"
            if useNative(args, webView) && button == "left" {
                await pointerClick(webView, css: CGPoint(x: x, y: y), viewportWidth: info["vw"] as? Double ?? 0, flags: flags, count: count)
                return "Clicked at (\(Int(x)), \(Int(y))) on \(what)."
            }
            jsArgs["x"] = x; jsArgs["y"] = y
            try await page(tab, "jsClick", jsArgs)
            return "Clicked at (\(Int(x)), \(Int(y))) on \(what) (script events)."
        }
        var query = target
        query["scroll"] = true
        let p = try await page(tab, "resolve", query)
        let desc = p["desc"] as? String ?? "element"
        let covered = p["covered"] as? String
        let frame = (p["_frame"] as? AgentFrames.Frame).map { " in frame \($0.id)" } ?? ""
        let at = try await mainPoint(tab, p)
        try Self.checkSession()
        var target = target
        if let ref = p["ref"] as? String { target = ["ref": ref] }   // the element found (also in a frame)
        let toggle = p["toggle"] as? Bool == true
        if useNative(args, webView), button == "left", covered == nil, at.inView {
            // The pointer arriving can change the layout (a hover menu closes elsewhere,
            // a tooltip opens): move first, then press where the element is now.
            var point = at
            await pointerMove(webView, css: at.point, viewportWidth: at.vw, flags: flags)
            await sleep(0.03)
            if let again = try? await page(tab, "resolve", ["ref": target["ref"] ?? "", "scroll": false]),
               let moved = try? await mainPoint(tab, again), moved.inView { point = moved }
            try Self.checkSession()
            await pointerClick(webView, css: point.point, viewportWidth: point.vw, flags: flags, count: count)
            return "Clicked \(desc)\(frame)." + (toggle ? await toggleState(tab, target) : "")
        }
        jsArgs.merge(target) { $1 }
        try await page(tab, "jsClick", jsArgs)
        var text = "Clicked \(desc)\(frame) (script events"
        if let covered { text += "; it is covered by \(covered), so a real click would hit that instead" }
        return text + ")." + (toggle ? await toggleState(tab, target) : "")
    }

    /// " It is now checked." for checkboxes, radios and switches.
    func toggleState(_ tab: Tab, _ target: [String: Any]) async -> String {
        await sleep(0.03)
        guard let info = try? await page(tab, "info", target) else { return "" }
        return (info["checked"] as? Bool == true) ? " It is now checked." : " It is now unchecked."
    }

    func type(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        guard let text = args.string("text") else { throw Failure("Pass `text`.") }
        let state = before(tab)
        var result = try await acting(tab, state, done: "Typed.") {
            try await performType(tab, args, target: targetArgs(args), text: text, clear: args.bool("clear") ?? true)
        }
        let submit = args.bool("submit") == true || text.hasSuffix("\n")
        if args.bool("submit") == true {
            let webView = try live(tab)
            if useNative(args, webView), let enter = AgentInput.named["enter"] { await keyPress(webView, enter) }
            else { try await page(tab, "jsKey", ["key": "Enter", "code": "Enter"]) }
            result += " Pressed Enter."
        }
        return .text(result + (await settle(tab, state, wait: args.double("timeout") ?? 10, window: submit ? 0.3 : 0.05)))
    }

    func performType(_ tab: Tab, _ args: Args, target: [String: Any], text: String, clear: Bool) async throws -> String {
        let webView = try live(tab)
        var query = target
        query["clear"] = clear
        if target.isEmpty { throw Failure("Pass `ref` (from snapshot) or `selector` of the field to type into.") }
        let focus = try await page(tab, "focusForTyping", query)
        guard let ref = focus["ref"] as? String else { throw Failure("Could not focus the field.") }
        let desc = focus["desc"] as? String ?? "field"
        if focus["select"] as? Bool == true {
            // A <select>: choose the option whose label or value is `text`.
            let r = try await page(tab, "selectOption", ["ref": ref, "values": [text]])
            return "Selected “\((r["selected"] as? [String] ?? []).joined(separator: ", "))” in \(desc) [ref=\(ref)]."
        }
        if let kind = focus["setValue"] as? String {
            // Date, time, color, range…: WebKit's native pickers don't take typed text; set the value.
            let r = try await page(tab, "setValue", ["ref": ref, "value": text])
            let value = r["value"] as? String ?? ""
            if value.isEmpty && !text.isEmpty {
                let formats = ["date": "YYYY-MM-DD", "time": "HH:MM or HH:MM:SS", "datetime-local": "YYYY-MM-DDTHH:MM",
                               "month": "YYYY-MM", "week": "YYYY-Www (e.g. 2026-W05)", "color": "#rrggbb", "range": "a number"]
                throw Failure("\(desc) rejected “\(text)”: a \(kind) input takes \(formats[kind] ?? "another format").")
            }
            return "Set \(desc) [ref=\(ref)] to “\(value)”."
        }
        let initial = focus["value"] as? String ?? ""
        var how = ""
        if text.isEmpty {
            if clear { try await page(tab, "clearValue", ["ref": ref]) }
        } else if useNative(args, webView) {
            if !(webView is ChromiumWebView), webView.window?.firstResponder !== webView { webView.window?.makeFirstResponder(webView) }
            await typeText(webView, text)
            await sleep(0.03)
            let after = try await page(tab, "readValue", ["ref": ref])
            if (after["value"] as? String ?? "") == initial {
                try await page(tab, "insertText", ["ref": ref, "text": text, "replace": clear])
                how = " (script fallback)"
            }
        } else {
            try await page(tab, "insertText", ["ref": ref, "text": text, "replace": clear])
            how = " (script)"
        }
        let value = (try? await page(tab, "readValue", ["ref": ref]))?["value"] as? String ?? ""
        // Password fields never echo their value (it may be a saved password Kite filled).
        let secret = focus["secret"] as? Bool == true || desc.lowercased().contains("password")
        let shown = secret ? "" : " Value is now “\(value.count > 200 ? String(value.prefix(200)) + "…" : value)”."
        return "Typed into \(desc) [ref=\(ref)]\(how).\(shown)"
    }

    func pressKey(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        guard let name = args.string("key"), let key = AgentInput.parse(name, modifiers: args.strings("modifiers")) else {
            throw Failure("Unknown key. Use names like Enter, Tab, Escape, Backspace, Delete, ArrowDown, PageDown, Home, F5, a single character, or combos like cmd+a / Shift+Tab.")
        }
        let webView = try live(tab)
        let state = before(tab)
        let target = targetArgs(args)
        if !target.isEmpty { try await page(tab, "focus", target) }
        let times = min(max(args.int("times") ?? 1, 1), 100)
        if useNative(args, webView) {
            if !(webView is ChromiumWebView), webView.window?.firstResponder !== webView { webView.window?.makeFirstResponder(webView) }
            for _ in 0..<times { await keyPress(webView, key) }
        } else {
            _ = try await acting(tab, state, done: "") {
                for _ in 0..<times {
                    try await page(tab, "jsKey", ["key": key.name, "code": key.domCode, "shift": key.flags.contains(.shift),
                                                  "ctrl": key.flags.contains(.control), "alt": key.flags.contains(.option),
                                                  "meta": key.flags.contains(.command)])
                }
                return ""
            }
        }
        let mayNavigate = ["enter", "return", "space", " "].contains(key.name.lowercased()) || key.flags.contains(.command)
        return .text("Pressed \(name)\(times > 1 ? " ×\(times)" : "")." + (await settle(tab, state, wait: args.double("timeout") ?? 10, window: mayNavigate ? 0.3 : 0.05)))
    }

    func scroll(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query = targetArgs(args)
        if let d = args.string("direction") { query["direction"] = d.lowercased() }
        if let a = args.int("amount") { query["amount"] = a }
        if let to = args.string("to") { query["to"] = to.lowercased() }
        let r = try await page(tab, "scroll", query)
        if let desc = r["desc"] as? String, query["direction"] == nil, query["to"] == nil { return .text("Scrolled \(desc) into view.") }
        var text = "Scrolled \(r["container"] as? String ?? "page") to y=\(r["scrollY"] as? Int ?? 0)"
        if let h = r["scrollHeight"] as? Int, let vh = r["viewportHeight"] as? Int { text += " of \(max(0, h - vh))" }
        if r["atBottom"] as? Bool == true { text += " (at the bottom)" } else if r["atTop"] as? Bool == true { text += " (at the top)" }
        return .text(text + ".")
    }

    func hover(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        let target = targetArgs(args)
        if target.isEmpty, let x = args.double("x"), let y = args.double("y") {
            let info = try await page(tab, "pointInfo", ["x": x, "y": y])
            if inputAvailable(webView) {
                await pointerMove(webView, css: CGPoint(x: x, y: y), viewportWidth: info["vw"] as? Double ?? 0)
            }
            return .text("Moved the pointer to (\(Int(x)), \(Int(y))) over \(info["desc"] as? String ?? "nothing").")
        }
        var query = try requireTarget(args)
        query["scroll"] = true
        let p = try await page(tab, "resolve", query)
        let at = try await mainPoint(tab, p)
        try Self.checkSession()
        if useNative(args, webView), at.inView {
            await pointerMove(webView, css: at.point, viewportWidth: at.vw)
        }
        // Also fire hover events: native moves don't hover in a window without the pointer.
        let r = try await page(tab, "jsHover", (p["ref"] as? String).map { ["ref": $0] } ?? target)
        await sleep(0.15)
        let emulated = r["emulated"] as? Bool == true ? " (CSS :hover applied by Kite: WebKit only tracks hover in the active app's front window)" : ""
        return .text("Hovering over \(p["desc"] as? String ?? "element")\(emulated). Take a snapshot to see menus or tooltips it revealed.")
    }

    func selectOption(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        var query = try requireTarget(args)
        let values = args.strings("values") + (args.string("value").map { [$0] } ?? [])
        guard !values.isEmpty else { throw Failure("Pass `values` (option values or visible labels).") }
        query["values"] = values
        let state = before(tab)
        var r: [String: Any] = [:]
        _ = try await acting(tab, state, done: "") { r = try await page(tab, "selectOption", query); return "" }
        let chosen = (r["selected"] as? [String] ?? []).map { "“\($0)”" }.joined(separator: ", ")
        return .text("Selected \(chosen) in \(r["desc"] as? String ?? "select")." + (await settle(tab, state, wait: 5, window: 0.1)))
    }

    func fillForm(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let fields = args.raw["fields"] as? [[String: Any]] ?? []
        guard !fields.isEmpty else { throw Failure("Pass `fields`: [{ref or selector, value}].") }
        let state = before(tab)
        var lines: [String] = []
        for field in fields {
            let f = Args(field)
            let target = targetArgs(f)
            guard !target.isEmpty else { lines.append("- skipped a field without ref/selector"); continue }
            do {
                let info = try await page(tab, "info", target)
                let desc = info["desc"] as? String ?? "field"
                let value = field["value"]
                if info["isSelect"] as? Bool == true {
                    var query = target
                    query["values"] = (value as? [Any])?.map { "\($0)" } ?? [value.map { "\($0)" } ?? ""]
                    let r = try await page(tab, "selectOption", query)
                    lines.append("- \(desc): selected \((r["selected"] as? [String] ?? []).joined(separator: ", "))")
                } else if ["checkbox", "radio"].contains(info["type"] as? String ?? "") || ["checkbox", "radio", "switch"].contains(info["role"] as? String ?? "") {
                    let want = (value as? Bool) ?? ["true", "yes", "on", "1", "checked"].contains("\(value ?? "true")".lowercased())
                    if (info["checked"] as? Bool ?? false) != want {
                        _ = try await performClick(tab, f, target: target)
                    }
                    lines.append("- \(desc): \(want ? "checked" : "unchecked")")
                } else if info["isFile"] as? Bool == true {
                    lines.append("- \(desc): use upload_file for file inputs")
                } else {
                    let text = value.map { "\($0)" } ?? ""
                    lines.append("- " + (try await performType(tab, f, target: target, text: text, clear: true)))
                }
            } catch let failure as Failure {
                lines.append("- error: \(failure.message)")
            }
        }
        if let submit = args.raw["submit"] as? [String: Any] ?? (args.string("submit_ref").map { ["ref": $0] }) {
            lines.append("- " + (try await performClick(tab, Args(submit), target: targetArgs(Args(submit)))))
        }
        let hasSubmit = args.raw["submit"] != nil || args.raw["submit_ref"] != nil
        return .text("Filled \(fields.count) field(s):\n" + lines.joined(separator: "\n") + (await settle(tab, state, wait: 10, window: hasSubmit ? 0.3 : 0.05)))
    }

    func uploadFile(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        let webView = try live(tab)
        let target = try requireTarget(args)
        let paths = args.strings("paths") + (args.string("path").map { [$0] } ?? [])
        guard !paths.isEmpty else { throw Failure("Pass `paths`: absolute paths of local files.") }
        // Off the main thread: reading a file in a protected folder (Downloads, Documents…)
        // can wait on macOS's privacy prompt, which must not freeze the browser.
        let checked = await Task.detached(priority: .userInitiated) {
            paths.map { path -> (String, URL?, Bool) in
                let url = AgentTools.uploadableFile(path)
                return (path, url, url.map { FileManager.default.isReadableFile(atPath: $0.path) } ?? false)
            }
        }.value
        var urls: [URL] = []
        for (path, url, readable) in checked {
            guard let url else {
                throw Failure("Can't upload \(path): only regular files in your home folder (not in ~/Library or hidden folders) can be uploaded, given as absolute paths.")
            }
            guard readable else { throw Failure("Can't read \(url.path).") }
            urls.append(url)
        }
        let info = try await page(tab, "info", target)
        // 1. A real click, answering the file chooser it opens (works for custom upload buttons too).
        // (Chromium: the engine asks the tab's delegate for the files, ChromiumAgent.answerFileChooser.)
        if inputAvailable(webView) {
            var query = target
            query["scroll"] = true
            let p = try await page(tab, "resolve", query)
            let at = try await mainPoint(tab, p)
            try Self.checkSession()
            if p["covered"] as? String == nil, at.inView, (p["w"] as? Double ?? 0) > 0 {
                AgentHooks.queueUpload(urls, for: tab)
                await pointerClick(webView, css: at.point, viewportWidth: at.vw)
                for _ in 0..<30 where !AgentHooks.uploadConsumed(for: tab) { await sleep(0.05) }
                if AgentHooks.uploadConsumed(for: tab) {
                    await sleep(0.2)
                    return .text("Chose \(urls.map(\.lastPathComponent).joined(separator: ", ")) in the file chooser of \(info["desc"] as? String ?? "element").")
                }
                AgentHooks.cancelUpload(for: tab)
            }
        }
        // 2. Set the input's files directly (check total size before reading, and read off MainActor).
        guard info["isFile"] as? Bool == true || (info["tag"] as? String) != nil else { throw Failure("Not a file input.") }
        var total = 0
        for url in urls {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size >= 0, total + size < 50_000_000 else {
                throw Failure("Files too large for a direct upload (50 MB limit).")
            }
            total += size
        }
        let files: [[String: Any]] = try await Task.detached(priority: .userInitiated) {
            var out: [[String: Any]] = []
            var readTotal = 0
            for url in urls {
                let data = try Data(contentsOf: url)
                readTotal += data.count
                guard readTotal < 50_000_000 else { throw Failure("Files too large for a direct upload (50 MB limit).") }
                let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType?.preferredMIMEType) ?? nil
                out.append(["name": url.lastPathComponent, "type": type ?? "application/octet-stream", "b64": data.base64EncodedString()])
            }
            return out
        }.value
        var query = target
        query["files"] = files
        let r = try await page(tab, "setFiles", query, timeout: 30)
        return .text("Set \((r["files"] as? [String] ?? []).joined(separator: ", ")) on \(r["desc"] as? String ?? "file input").")
    }

    func evaluateJS(_ args: Args) async throws -> Output {
        let tab = try self.tab(args)
        guard let script = args.string("script") ?? args.string("expression"), !script.isEmpty else { throw Failure("Pass `script`.") }
        let pageWorld = (args.string("world") ?? "isolated").lowercased() == "page"
        let world: WKContentWorld = pageWorld ? .page : AgentPageScript.world
        if !pageWorld { try await page(tab, "ping") }   // defines kiteRef()
        // Saved passwords stay hidden from agents (AgentHooks.DocumentMark): no script
        // where one was filled, and no fill where a script ran.
        let target = try live(tab)
        if let blocked = dialogBlocked(tab) { throw Failure(blocked) }   // the page is paused
        if await AgentHooks.isMarkedSameOrigin(target, .secret) {
            throw Failure("evaluate_js is off on this page: a saved password was filled into it (fill_saved_login or autofill). Submit or navigate first.")
        }
        guard await AgentHooks.mark(target, .scripted), !(await AgentHooks.isMarkedSameOrigin(target, .secret)) else {
            throw Failure("The page isn't responding, or fill_saved_login is filling a saved password in it; try again after it navigates.")
        }
        let timeout = args.double("timeout") ?? 15
        let asFunction = script.range(of: #"\b(return|await)\b"#, options: .regularExpression) != nil
        // Refuses to run if the tab committed one of Kite's own pages meanwhile (an `if`
        // statement first keeps the script's completion value as its result).
        let guarded = AgentPageScript.ownPagesGuard + script
        let state = before(tab)
        var text: String
        var result: Any = NSNull()
        do {
            let value = try await evaluate(tab, timeout: timeout) { webView, done in
                if let chromium = webView as? ChromiumWebView {
                    Task { @MainActor in
                        do {
                            let value = asFunction
                                ? try await ChromiumAgent.call(chromium, guarded, arguments: [:], frame: nil, pageWorld: pageWorld, exact: true)
                                : try await ChromiumAgent.evaluate(chromium, guarded, frame: nil, pageWorld: pageWorld, awaitPromise: false, exact: true)
                            done(.success(value))
                        } catch { done(.failure(error)) }
                    }
                    return
                }
                if asFunction {
                    webView.callAsyncJavaScript(guarded, arguments: [:], in: nil, in: world) { done($0.map { $0 }) }
                } else {
                    webView.evaluateJavaScript(guarded, in: nil, in: world) { done($0.map { $0 }) }
                }
            }
            text = value.map { Self.jsonText($0) } ?? "undefined"
            if let value { result = value }
        } catch let failure as Failure where failure.message == Self.unsupportedResult {
            // The script ran; only its value (a Window, DOM node, function…) has no JSON form.
            text = "The script ran, but its result (a DOM node, window, function…) can't be returned as JSON; return plain data to see it."
        } catch let failure as Failure where !state.dialog && dialogBlocked(tab) != nil {
            _ = failure
            text = "The script opened a dialog."
        }
        if text.count > 50_000 { text = String(text.prefix(50_000)) + "\n… (truncated)" }
        var output = Output.text(text + (await settle(tab, state, wait: 0, window: 0.02)))
        output.value = result
        return output
    }

    func askUser(_ args: Args) async throws -> Output {
        guard let message = args.string("message")?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            throw Failure("Pass `message`: what the user should do, in a sentence or two.")
        }
        guard message.count <= AgentHelp.maxMessage else { throw Failure("Keep `message` under \(AgentHelp.maxMessage) characters.") }
        let tab = args.int("tab") != nil ? try self.tab(args) : defaultTab(args)
        let timeout = min(max(args.double("timeout") ?? AgentHelp.defaultTimeout, 5), AgentHelp.maxTimeout)
        let answer = await AgentHelp.ask(message, client: args.client, tab: tab, wantsReply: args.bool("reply") ?? false, timeout: timeout)
        try Self.checkSession()
        switch answer {
        case .done(let reply)?:
            return .text(reply.isEmpty ? "The user says it's done. Take a new snapshot: the page may have changed." : "The user answered: \(reply)")
        case .declined?: return .text("The user can't do it. Go on without it, or tell them what you couldn't finish.")
        case .unanswered?: return .text("No answer after \(Int(timeout)) s; the question is closed. Ask again if you still need it, or tell the user in your reply.")
        case nil: throw Failure("Another question is waiting for the user. Try again once it is answered.")
        }
    }

    func handleDialog(_ args: Args) async throws -> Output {
        if let auto = args.string("auto")?.lowercased() {
            switch auto {
            case "accept": AgentHooks.autoAnswer = true
            case "dismiss": AgentHooks.autoAnswer = false
            case "off": AgentHooks.autoAnswer = nil
            default: throw Failure("`auto` is accept, dismiss or off.")
            }
            AgentHooks.autoText = AgentHooks.autoAnswer == true ? args.string("text") : nil
            // Also answers a dialog that is open now, if any.
            // Never one in a tab of the user's: those take an answer of their own.
            if let open = AgentHooks.dialogs.first(where: { $0.cause == nil && mayAnswer($0, args) }), let accept = AgentHooks.autoAnswer {
                open.answer(accept: accept, text: AgentHooks.autoText)
            }
            return .text(auto == "off" ? "Dialogs wait for handle_dialog again." : "Future JavaScript dialogs will be \(auto == "accept" ? "accepted" : "dismissed") automatically in agents' own tabs (reported in tool results); in the user's tabs they wait for an answer.")
        }
        let dialog: AgentDialog?
        let named = args.int("tab") != nil ? try self.tab(args) : nil
        dialog = AgentHooks.dialogs.first { (named == nil || $0.tab === named) && mayAnswer($0, args) }
        if dialog == nil, let named, let blocked = dialogBlocked(named) { throw Failure(blocked) }   // the user's to answer
        guard let dialog, let tab = dialog.tab else { return try await answerPrompt(named, args) }
        let accept = args.bool("accept") ?? true
        let summary = dialog.summary
        let state = before(tab)
        AgentHooks.work(in: tab)   // the page runs on, and may ask the next thing
        dialog.answer(accept: accept, text: args.string("text"))
        let verb = dialog.kind == .alert ? "Dismissed" : (accept ? "Accepted" : "Cancelled")
        return .text("\(verb) \(summary)." + (await settle(tab, state, wait: 10)))
    }

    /// handle_dialog for an HTTP sign-in or a permission request (AgentPrompt).
    func answerPrompt(_ named: Tab?, _ args: Args) async throws -> Output {
        let prompt = AgentHooks.prompts.first { prompt in
            (named == nil || prompt.tab === named) && AgentHooks.mayAnswer(prompt.tab, cause: prompt.cause, client: args.client)
        }
        guard let prompt, let tab = prompt.tab else {
            return .error("Nothing to answer: no JavaScript dialog, sign-in or permission prompt is open\(named.map { " in tab \(number($0))" } ?? "").")
        }
        let summary = prompt.summary
        let state = before(tab)
        switch prompt.kind {
        case .auth:
            let username = args.string("username"), password = args.string("password")
            let accept = args.bool("accept") ?? (username != nil)
            if accept, username == nil { throw Failure("Pass `username` and `password` for \(summary), or accept: false to cancel.") }
            AgentHooks.work(in: tab)   // a rejected password asks again
            prompt.respond(accept: accept, username: username, password: password ?? "")
            return .text((accept ? "Answered the \(summary) as “\(username ?? "")”." : "Cancelled the \(summary).")
                         + (await settle(tab, state, wait: args.double("timeout") ?? 15)))
        case .permission:
            var accept = args.bool("accept") ?? true
            if accept {
                // Granting a site camera, microphone or location is the user's call.
                guard let ok = await AgentApproval.confirm(
                    "Allow “\(args.client)” to let \(prompt.host) \(prompt.detail)?",
                    detail: "A page the agent is using asks for this. It is allowed once, for this page.")
                else { throw Failure("Another approval prompt is open; try again shortly.") }
                try Self.checkSession()
                accept = ok
            }
            prompt.respond(accept: accept)
            return .text("\(accept ? "Allowed" : "Blocked") once: \(summary)\(args.bool("accept") != false && !accept ? " (the user did not allow it)" : "")."
                         + (await settle(tab, state, wait: 5, window: 0.1)))
        }
    }

    // MARK: Data

    func download(_ args: Args) async throws -> Output {
        guard let text = args.string("url"), let url = URL(string: text), url.scheme != nil else { throw Failure("Pass an absolute `url`.") }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw Failure("Only http and https URLs can be downloaded.") }
        let tab = try self.tab(args)
        let webView = try live(tab)
        let isPrivate = tab.isPrivate
        if webView.isChromium {
            // Chromium downloads it with the tab's profile (ChromiumDownloads lists it like any other).
            guard let item = try await ChromiumDownloads.shared.startAgentDownload(url, from: tab) else {
                throw Failure("The download of \(url.absoluteString) didn't start (the server may have sent a page instead of a file).")
            }
            let id = downloadNumber(item)
            return .text("Download \(id) of \(url.absoluteString) started into ~/Downloads. manage_download(id: \"\(id)\", action: \"wait\") waits for it.")
        }
        let download: WKDownload = await withCheckedContinuation { continuation in
            webView.startDownload(using: URLRequest(url: url)) { download in
                // Started by the agent itself: it can list and manage it, also from a private tab.
                DownloadManager.shared.track(download, isPrivate: isPrivate, agentVisible: true, webView: webView, skipPrompt: true)
                continuation.resume(returning: download)
            }
        }
        let id = DownloadManager.shared.agentItems.first { $0.download === download }.map(downloadNumber) ?? ""
        return .text("Download \(id) of \(url.absoluteString) started into ~/Downloads. manage_download(id: \"\(id)\", action: \"wait\") waits for it.")
    }

    func listDownloads() -> Output {
        // Downloads of the user's private windows stay private.
        .json(DownloadManager.shared.agentItems.map(downloadInfo))
    }

    func historySearch(_ args: Args) async -> Output {
        let query = args.string("query") ?? ""
        let limit = min(max(args.int("limit") ?? 20, 1), 200)
        let entries: [HistoryStore.Entry] = await withCheckedContinuation { continuation in
            HistoryStore.shared.list(query: query, limit: limit, offset: 0) { continuation.resume(returning: $0) }
        }
        let formatter = ISO8601DateFormatter()
        return .json(entries.map { ["url": $0.url.absoluteString, "title": $0.title, "visits": $0.visits,
                                    "lastVisit": formatter.string(from: $0.lastVisit)] })
    }

    func bookmarksList(_ args: Args) -> Output {
        let query = (args.string("query") ?? "").lowercased()
        var rows: [[String: Any]] = []
        func walk(_ node: BookmarkStore.Node, _ path: String) {
            if node.isFolder {
                let inside = path.isEmpty ? node.title : path + " / " + node.title
                let isRoot = node === BookmarkStore.shared.bar || node === BookmarkStore.shared.other
                if !isRoot, query.isEmpty || node.title.lowercased().contains(query) {
                    rows.append(["id": bookmarkNumber(node), "folder": path, "title": node.title, "isFolder": true])
                }
                for child in node.children ?? [] { walk(child, inside) }
            } else if let url = node.url {
                if query.isEmpty || node.title.lowercased().contains(query) || url.absoluteString.lowercased().contains(query) {
                    rows.append(["id": bookmarkNumber(node), "title": node.title, "url": url.absoluteString, "folder": path])
                }
            }
        }
        walk(BookmarkStore.shared.bar, "")
        walk(BookmarkStore.shared.other, "")
        return .json(rows)
    }

    func bookmarksAdd(_ args: Args) throws -> Output {
        let folder = try bookmarkFolder(args.string("folder"))
        guard let text = args.string("url"), !text.isEmpty else {
            // No URL: a new folder named `title`.
            guard let title = args.string("title"), !title.isEmpty else { throw Failure("Pass `url` (or `title` alone to create a folder).") }
            BookmarkStore.shared.addFolder(title: title, to: folder)
            let created = (folder ?? BookmarkStore.shared.bar).children?.last { $0.isFolder && $0.title == title }
            return .text("Created folder “\(title)”\(created.map { " [id=\(bookmarkNumber($0))]" } ?? "").")
        }
        guard let url = URL(string: text), url.scheme != nil else { throw Failure("Pass an absolute `url`.") }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw Failure("Only http and https pages can be bookmarked by agents.") }
        if let existing = BookmarkStore.shared.node(for: url) { return .text("Already bookmarked: \(url.absoluteString) [id=\(bookmarkNumber(existing))]") }
        BookmarkStore.shared.add(url: url, title: args.string("title") ?? "", to: folder)
        let id = BookmarkStore.shared.node(for: url).map { " [id=\(bookmarkNumber($0))]" } ?? ""
        return .text("Bookmarked \(url.absoluteString)\(id).")
    }

    func cookies(_ args: Args) async throws -> Output {
        // The tab decides the cookie store only when named (or when no URL is given).
        let tab: Tab? = (args.int("tab") != nil || args.string("url") == nil) ? try self.tab(args) : nil
        let urlText = args.string("url") ?? tab?.url?.absoluteString ?? ""
        guard let parsed = URL(string: urlText),
              let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased(), !host.isEmpty else { throw Failure("Pass an http or https `url`.") }
        let all: [HTTPCookie]
        if let engine = chromiumProfile(for: tab, url: parsed) {
            all = try await ChromiumAgent.cookies(engine.view)
        } else {
            let store = dataStore(for: tab)
            all = await withCheckedContinuation { continuation in
                store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
            }
        }
        let matching = all.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
        let formatter = ISO8601DateFormatter()
        return .json(matching.map { c -> [String: Any] in
            var row: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
                                      "secure": c.isSecure, "httpOnly": c.isHTTPOnly]
            if let expires = c.expiresDate { row["expires"] = formatter.string(from: expires) }
            if let policy = c.sameSitePolicy { row["sameSite"] = policy.rawValue }
            return row
        })
    }

    // MARK: Helpers

    nonisolated static func jsonText(_ value: Any) -> String {
        if let string = value as? String { return string }
        if value is NSNull { return "null" }
        if let date = value as? Date { return ISO8601DateFormatter().string(from: date) }
        let clean = sanitize(value)
        guard JSONSerialization.isValidJSONObject([clean]),
              let data = try? JSONSerialization.data(withJSONObject: clean, options: [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "\(value)" }
        return text
    }

    nonisolated private static func sanitize(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]: return dict.mapValues(sanitize)
        case let array as [Any]: return array.map(sanitize)
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case is NSNull, is String, is NSNumber: return value
        default: return "\(value)"
        }
    }
}

/// Typed access to tool arguments (accepts numbers sent as strings and vice versa).
struct Args {
    let raw: [String: Any]
    /// The MCP client making the call (its own tabs: AgentWorkspace).
    var client = "AI agent"
    init(_ raw: [String: Any], client: String = "AI agent") { self.raw = raw; self.client = client }

    func string(_ key: String) -> String? {
        switch raw[key] {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }
    /// Only finite numbers inside ±1e9 are accepted for ordinary arguments.
    static let numberLimit = 1e9

    func targetID(_ key: String) -> Int? {
        if let n = raw[key] as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.rounded() == n.doubleValue else { return nil }
        } else if let s = raw[key] as? String {
            let text = s.trimmingCharacters(in: .whitespaces)
            let digits = text.hasPrefix("t") && key == "tab" ? text.dropFirst() : text[...]
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        }
        guard let id = int(key), id > 0 else { return nil }
        return id
    }

    func int(_ key: String) -> Int? {
        let value: Double?
        switch raw[key] {
        case let n as NSNumber: value = n.doubleValue
        case let s as String: value = Int(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "t", with: "")).map(Double.init)
        default: value = nil
        }
        guard let value, value.isFinite, abs(value) <= Self.numberLimit else { return nil }
        return Int(value)
    }
    /// `limit`: a wider range for values that need one (Unix timestamps are above 1e9).
    func double(_ key: String, limit: Double = Args.numberLimit) -> Double? {
        let value: Double?
        switch raw[key] {
        case let n as NSNumber: value = n.doubleValue
        case let s as String: value = Double(s.trimmingCharacters(in: .whitespaces))
        default: value = nil
        }
        guard let value, value.isFinite, abs(value) <= limit else { return nil }
        return value
    }
    func bool(_ key: String) -> Bool? {
        switch raw[key] {
        case let n as NSNumber: return n.boolValue
        case let s as String: return ["true", "yes", "1"].contains(s.lowercased())
        default: return nil
        }
    }
    func strings(_ key: String) -> [String] {
        if let list = raw[key] as? [Any] { return list.map { "\($0)" } }
        if let s = raw[key] as? String { return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        return []
    }
}

final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
