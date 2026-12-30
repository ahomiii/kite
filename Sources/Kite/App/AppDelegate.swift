import AppKit
import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) var windows: [BrowserWindowController] = []

    /// Test mode for automated checks (`--args -KiteBackground YES`): windows open
    /// off-screen and the app never takes focus, so test runs don't disturb the user.
    /// `-KiteAppearance dark|light` forces the app's appearance without touching the system's.
    #if DEBUG || KITE_BENCH
    static let isTestBackground = LaunchArguments.bool("KiteBackground")
    #else
    /// Shipping builds: only with an isolated data folder (`-KiteDataDir` / `KITE_PROFILE_DIR`),
    /// so no launch argument can run the user's real profile hidden and off-screen.
    static let isTestBackground = LaunchArguments.bool("KiteBackground") && AppPaths.isOverridden
    #endif

    /// Background test runs answer Kite's own approval prompts themselves (a new agent
    /// client, filling a saved login, granting camera/microphone…). Debug builds only:
    /// in a release build no launch argument or environment variable skips a prompt.
    /// Otherwise any program could start the user's Kite unseen and use its saved
    /// logins and camera/microphone permission without the user ever being asked.
    #if DEBUG
    static let testSkipsPrompts = isTestBackground
    #else
    static let testSkipsPrompts = false
    #endif

    /// Never take focus or show windows on screen: background test mode, or headless
    /// (`Kite --headless`, see Agent/AgentHeadless.swift) until the user opens Kite.
    static var isBackground: Bool { isTestBackground || AgentHeadless.isHidden }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Bench.mark("willFinishLaunching")
        Profiles.launchUptime = ProcessInfo.processInfo.systemUptime
        // One process per profile folder, decided before anything opens the session,
        // history or other stores: a second launch hands over to the first and quits.
        if !Profiles.acquireInstanceLock() { Profiles.handOffToRunningInstance() }
        if !Self.isBackground, !Bench.enabled { HealthMonitor.prefetch() }
        if Self.isBackground { NSApp.setActivationPolicy(.accessory) }
        #if DEBUG || KITE_BENCH
        TestWindowGuard.install()   // before anything can open a window
        #endif
        if Self.isTestBackground {
            // A self-test must never come to the front (the owner is using the Mac): fail loudly.
            // (Some self-tests post this notification to simulate activation: only a real one counts.)
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                guard NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() else { return }
                print("ACTIVATION LEAK: a background self-test became the active app")
                fflush(stdout)
                exit(86)
            }
        }
        switch UserDefaults.standard.string(forKey: "KiteAppearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: Preferences.shared.applyAppearance()   // Settings ▸ Appearance ▸ Color mode
        }
        Onboarding.applyFirstRunDefaults()   // before the first window is built in its layout
        WhatsNew.noteLaunch()   // a new install starts with nothing unseen in Settings ▸ What's new
        // The main menu is installed right after the first window is on screen
        // (startDeferredServices): setting it here made AppKit's finishLaunching add its
        // Edit-menu items (Writing Tools, AutoFill, Dictation, Emoji), which loads the
        // Writing Tools UI library — ~30 ms before the window could appear.
        // Register for http(s) URLs opened from other apps.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURLEvent(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    /// Chromium launches can call `applicationDidFinishLaunching` themselves when AppKit is late (ChromiumBoot);
    /// AppKit's own call afterwards is then ignored.
    private var finishedLaunching = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if EngineMode.running != .webkit { NSLog("Kite: applicationDidFinishLaunching (again: \(finishedLaunching))") }
        guard !finishedLaunching else { return }
        finishedLaunching = true
        Bench.mark("didFinishLaunching")
        FocusClick.install()   // address fields: the click that brings a window back selects the URL
        KeyboardFocus.install()   // keys reach the page whenever Kite comes to the front, by any route
        TabLifecycle.shared.modelsProvider = { [weak self] in self?.windows.map(\.model) ?? [] }
        if Bench.enabled {
            // Benchmarks neither restore nor save the session (see Bench.swift).
            Bench.openWindow(self)
            startDeferredServices()
            return
        }
        SessionStore.shared.windowsProvider = { [weak self] in self?.sessionWindows ?? [] }

        if AgentHeadless.isHidden {
            // Headless: no session, no window until an agent asks for one.
            startDeferredServices()
            AgentHeadless.didFinishLaunching()
            if !Preferences.shared.agentAPIEnabled {
                FileHandle.standardError.write(Data("Kite: headless mode needs the agent API (Settings › AI agents)\n".utf8))
                NSApp.terminate(nil)
            }
            return
        }
        restoreUserSession(openDefault: false)
        // URLs passed on the command line (scripts, agents).
        let argumentURLs = CommandLine.arguments.dropFirst().compactMap { arg -> URL? in
            guard arg.hasPrefix("http://") || arg.hasPrefix("https://") || arg.hasPrefix("kite://") else { return nil }
            return URL(string: arg)
        }
        if windows.isEmpty && !argumentURLs.isEmpty { openWindow(model: BrowserModel(isPrivate: false)) }
        for url in argumentURLs { openExternal(url) }
        if windows.isEmpty { newWindow(nil) }

        startDeferredServices()
        #if DEBUG
        SecuritySelfTest.runIfRequested(self)
        AutofillSelfTest.runIfRequested(self)
        PasswordSelfTest.runIfRequested(self)
        PasskeySelfTest.runIfRequested(self)
        PageFullscreenSelfTest.runIfRequested(self)
        ImportSelfTest.runIfRequested(self)
        SettingsSelfTest.runIfRequested(self)
        WebsiteDarkSelfTest.runIfRequested(self)
        OnboardingSelfTest.runIfRequested(self)
        AgentTabsSelfTest.runIfRequested(self)
        UndoSelfTest.runIfRequested(self)
        VideoDownloadSelfTest.runIfRequested(self)
        MediaCompatSelfTest.runIfRequested(self)
        ShortcutSelfTest.runIfRequested(self)
        FocusSelfTest.runIfRequested(self)
        FileDropSelfTest.runIfRequested(self)
        NewTabLinkSelfTest.runIfRequested(self)
        Regression.runIfRequested(self)
        BlockerSelfTest.runIfRequested(self)
        ChromiumBlockerSelfTest.runIfRequested(self)
        PrivacySelfTest.runIfRequested(self)
        PerfSelfTest.runIfRequested(self)
        AppSideSelfTest.runIfRequested(self)
        EngineSelfTest.runIfRequested(self)
        ChromiumSelfTest.runIfRequested(self)
        ChromiumParitySelfTest.runIfRequested(self)
        ChromiumMediaSelfTest.runIfRequested(self)
        ChromiumPreloadSelfTest.runIfRequested(self)
        ChromiumLoginSelfTest.runIfRequested(self)
        ChromiumAgentSelfTest.runIfRequested(self)
        EngineInstallSelfTest.runIfRequested(self)
        MemorySelfTest.runIfRequested(self)
        LoginSyncSelfTest.runIfRequested(self)
        PredictSelfTests.runIfRequested(self)
        RealLaunchProbe.runIfRequested(self)
        if let controller = windows.first { ScrollProbe.runIfRequested(controller) }
        #endif
    }

    /// The saved session's windows (at launch, or when the user opens a headless
    /// Kite), else a new window when `openDefault`.
    func restoreUserSession(openDefault: Bool = true) {
        SessionStore.shared.preserveLastSession()
        let before = windows.count
        if Preferences.shared.restoreSession, let session = SessionStore.shared.load(), !session.windows.isEmpty {
            restore(session.windows)
        }
        if openDefault && windows.count == before { newWindow(nil) }
        // The last session's tabs didn't come back (restore off, or the file was
        // unreadable): offer them in one click.
        if lastSessionTabCount > 0, let controller = windows.first(where: { !$0.model.isPrivate }) {
            SessionRestoreBar.show(in: controller, tabs: lastSessionTabCount)
        }
    }

    /// Saved windows still to be restored, in the session's order (all of them behind the ones that
    /// are open), and where they belong in `windows`.
    private(set) var unrestored: [WindowRecord] = []
    private var unrestoredIndex = 0

    /// The front window (the last one) is on screen and loading before the ones behind it are built.
    func restore(_ records: [WindowRecord]) {
        finishRestoring()
        unrestored = records
        unrestoredIndex = windows.count
        restoreNextWindow()
        if !unrestored.isEmpty { restoreRemainingWindows() }
    }

    @discardableResult
    private func openWindow(record: WindowRecord, at index: Int? = nil, behind front: NSWindow? = nil) -> BrowserWindowController {
        let model = BrowserModel(record: record)
        if Preferences.shared.interface.closesWindowWithLastTab && model.stripTabs.isEmpty {
            model.newTab(url: nil)
        }
        return openWindow(model: model, frame: record.frame.map(NSRectFromString), at: index, behind: front)
    }

    private func restoreNextWindow() {
        guard let record = unrestored.popLast() else { return }
        let front = windows.indices.contains(unrestoredIndex) ? windows[unrestoredIndex].window : nil
        openWindow(record: record, at: unrestoredIndex, behind: front)
        if unrestored.isEmpty { Bench.mark("windowsRestored") }
    }

    /// One window per turn of the main queue, after the menu bar and the ad blocker's start
    /// (`startDeferredServices`, queued by then): keys, clicks and the front page's load go on in between.
    private func restoreRemainingWindows() {
        DispatchQueue.main.async {
            DispatchQueue.main.async { [self] in
                guard !isTerminating else { return }   // saved with the rest (`sessionWindows`)
                restoreNextWindow()
                if !unrestored.isEmpty { restoreRemainingWindows() }
            }
        }
    }

    /// All of them now: for what must not run with windows missing.
    private func finishRestoring() {
        while !unrestored.isEmpty { restoreNextWindow() }
    }

    /// The windows as the session file keeps them. Agents' headless windows never reach the user's
    /// session; windows still to be restored are in it as they were saved.
    var sessionWindows: [WindowRecord] {
        func records(_ windows: ArraySlice<BrowserWindowController>) -> [WindowRecord] {
            windows.filter { !$0.model.isPrivate && !AgentHeadless.isAgentModel($0.model) }.map { controller in
                var record = controller.model.record
                record.frame = controller.window.map { NSStringFromRect(controller.browserWindow.edgeFullScreen?.originalFrame ?? $0.frame) }
                return record
            }
        }
        guard !unrestored.isEmpty else { return records(windows[...]) }
        let index = min(unrestoredIndex, windows.count)
        return records(windows[..<index]) + unrestored + records(windows[index...])
    }

    // MARK: Last session

    /// Windows of the last session none of whose tabs is open now.
    private var lastSessionWindowsNotOpen: [WindowRecord] {
        guard let session = SessionStore.shared.loadLastSession() else { return [] }
        let open = openTabIDs
        return session.windows.filter { record in
            let ids = record.allTabs.map(\.id)
            return !ids.isEmpty && open.isDisjoint(with: ids)
        }
    }

    /// Tabs History ▸ Reopen All Windows from Last Session would bring back (the same windows
    /// as `lastSessionWindowsNotOpen`, from the ids SessionStore keeps: menu validation asks often).
    var lastSessionTabCount: Int {
        let open = openTabIDs
        return SessionStore.shared.lastSessionTabIDs()
            .filter { !$0.isEmpty && open.isDisjoint(with: $0) }
            .reduce(0) { $0 + $1.count }
    }

    private var openTabIDs: Set<UUID> {
        Set(windows.flatMap { $0.model.allTabs.map(\.id) } + unrestored.flatMap { $0.allTabs.map(\.id) })
    }

    @objc func reopenLastSession(_ sender: Any?) {
        for record in lastSessionWindowsNotOpen {
            openWindow(model: BrowserModel(record: record), frame: record.frame.map(NSRectFromString))
        }
        SessionRestoreBar.hideAll()
        SessionStore.shared.setNeedsSave()
    }

    private static var mainMenuInstalled = false

    /// Everything here is off the first-paint path.
    private func startDeferredServices() {
        DispatchQueue.main.async {
            Bench.mark("deferredStart")
            defer { Bench.mark("deferredEnd") }
            // The symbol masks this launch drew, warmed up at the next one (LaunchWarmup).
            if Bench.enabled { Bench.writeLine("symbolMasksWarm\t\(LaunchWarmup.hits)"); Bench.writeLine("symbolMasksDrawn\t\(LaunchWarmup.misses)") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { LaunchWarmup.finish() }
            // Before the menu bar (~13 ms): the blocker's background work has to be done by the time
            // the first page asks whether it may load.
            WebEngine.shared.blocker.onBlockedCountChanged = { webView, count in   // the app delegate lives for the whole run
                for controller in self.windows {
                    if let tab = controller.model.allTabs.first(where: { $0.webView === webView }) { tab.blockedCount = count; return }
                }
            }
            WebEngine.shared.blocker.start()
            // Not "if there is no menu yet": AppKit installs a placeholder app menu
            // ("Kite", no items) when finishLaunching finds none, and every shortcut
            // (⌘T, ⌘W, ⌘Q…) lives in the real one.
            if !Self.mainMenuInstalled {
                Self.mainMenuInstalled = true
                NSApp.mainMenu = MainMenu.build()   // see applicationWillFinishLaunching
                // The Window menu lists only windows ordered in after it exists: add the first ones.
                for window in NSApp.windows where window.windowController is BrowserWindowController
                    && !window.isExcludedFromWindowsMenu && window.isVisible {
                    NSApp.addWindowsItem(window, title: window.title, filename: false)
                }
                Bench.mark("menuBuilt")
            }
            #if DEBUG
            // `open -g --env KITE_MENU_PROBE=1 --stdout <file> build/Kite.app`: a normal (not
            // background) launch prints its menu bar, to check shortcuts exist outside tests.
            if ProcessInfo.processInfo.environment["KITE_MENU_PROBE"] != nil {
                let menu = NSApp.mainMenu
                print("MENU PROBE: \(menu?.items.map(\.title) ?? []) quit=\(menu?.items.first?.submenu?.items.contains { $0.keyEquivalent == "q" } ?? false) newTab=\(MenuKeys.items(in: menu).contains { $0.keyEquivalent == "t" && $0.keyEquivalentModifierMask == .command })")
                fflush(stdout)
            }
            #endif
            if Bench.enabled { Task { await WebEngine.shared.blocker.whenReady(); Bench.mark("blockerReady") } }
            NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.applyAdBlockingPreference() }
            }
            // Headless runs only the idle-quit timer: tab sleeping starts if the user opens Kite.
            if AgentHeadless.isHidden { AgentHeadless.deferTabLifecycle() } else { TabLifecycle.shared.start() }
            AgentServer.shared.start()   // one idle loopback socket; see Agent/
            Predict.start()   // predictive preloading; one defaults read in Efficiency mode
            UpdaterController.shared.start()   // Sparkle auto-updates (interactive runs only)
            EngineUpdater.shared.start()   // the Chromium engine's updates, only while it is installed
            ImproveKite.shared.start()   // opt-in usage statistics and trained models (interactive runs only)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { IdentifierMigration.askDefaultBrowserIfNeeded() }
            Features.didFinishLaunching()
            PartialDownloads.shared.cleanLeftovers()   // one look for a folder, off the main thread
        }
    }

    /// Turning ad blocking on/off applies to open tabs immediately (after a reload).
    private var adBlockingApplied = Preferences.shared.adBlocking
    private func applyAdBlockingPreference() {
        let enabled = Preferences.shared.adBlocking
        guard enabled != adBlockingApplied else { return }
        adBlockingApplied = enabled
        WebEngine.shared.dropSpareWebView()   // made with the old setting
        for tab in windows.flatMap(\.model.allTabs) {
            guard let controller = tab.webView?.configuration.userContentController else { continue }
            if enabled { WebEngine.shared.blocker.attach(to: controller, isPrivate: tab.isPrivate) } else { WebEngine.shared.blocker.detach(from: controller) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Dock icon / Finder / `open` while headless: become the normal app.
        if AgentHeadless.userOpened(self) {
            if !Self.isBackground { NSApp.activateKite() }
            return false
        }
        // Agents' off-screen windows don't count as visible.
        if !windows.contains(where: { $0.window?.isVisible == true && !AgentHeadless.isHiddenWindow($0.window) }) { newWindow(nil) }
        KeyboardFocus.repairSoon("reopen")   // the Dock icon of an active Kite: keys to the page all the same
        return true
    }

    /// The Dock icon's menu (Safari, Chrome, Brave, Arc): new windows; macOS adds the window list.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [("New Window", #selector(newWindow(_:))), ("New Private Window", #selector(newPrivateWindow(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// AppKit closes every window while it terminates (`-[NSApplication terminate:]`):
    /// the session is saved with all of them first, and those closes don't change it.
    private var isTerminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        SessionStore.shared.saveNow(sync: true)
        BookmarkStore.shared.flushSync()
        ReadingList.shared.flushSync()
        HistoryStore.shared.flushSync()
        Predict.flush()
        LoginSync.shared.flushToDisk()
        HealthMonitor.shared.markCleanQuit()
        isTerminating = true
        // Saved passwords not in iCloud yet go out first (a few seconds at most, no prompt).
        if PasswordSync.shared.flushBeforeQuit({ NSApp.reply(toApplicationShouldTerminate: true) }) { return .terminateLater }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        FileDrop.removeCopies()
        LaunchWarmup.finish(sync: true)
        HealthMonitor.shared.markCleanQuit()
        if !isTerminating {
            SessionStore.shared.saveNow(sync: true)
            BookmarkStore.shared.flushSync()
            ReadingList.shared.flushSync()
            HistoryStore.shared.flushSync()
            Predict.flush()
            PasswordSync.shared.flushAndPersist()
        }
        DownloadManager.shared.willTerminate()
        LoginSync.shared.flushToDisk()   // also what changed while a quit waited for the passwords
        Profiles.willTerminate()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// CloudKit's push: another device changed synced logins (Features/LoginSync.swift).
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        LoginSync.shared.didReceiveRemoteNotification(userInfo)
    }

    // MARK: Windows

    /// `index`: its place in `windows` (nil: the last). `front`: shown right behind that window, which keeps the
    /// keyboard (unless it has been closed or minimized: then this one comes to the front).
    @discardableResult
    func openWindow(model: BrowserModel, frame: NSRect? = nil, hidden: Bool = false,
                    at index: Int? = nil, behind front: NSWindow? = nil) -> BrowserWindowController {
        let controller = BrowserWindowController(model: model, frame: frame)
        let front = front?.isVisible == true ? front : nil
        windows.insert(controller, at: min(index ?? windows.count, windows.count))
        if AgentHeadless.isHidden || hidden {
            // Headless, or an AI agent's own window (AgentWorkspace) while Kite runs normally.
            AgentHeadless.place(controller)   // fully off-screen, never in the session
        } else if Self.isBackground {
            // Test mode: fully off-screen (nothing of it on any display) and behind
            // everything; its web views ignore occlusion so pages render as if visible.
            controller.window?.collectionBehavior.insert([.transient, .ignoresCycle])
            controller.window?.isExcludedFromWindowsMenu = true
            controller.window?.setFrameOrigin(AgentHeadless.offscreenOrigin)
            if let front { controller.window?.order(.below, relativeTo: front.windowNumber) } else { controller.window?.orderBack(nil) }
            controller.windowDidOrderIn()
        } else if let front {
            controller.window?.order(.below, relativeTo: front.windowNumber)
            controller.windowDidOrderIn()
        } else {
            controller.showWindow(nil)
        }
        return controller
    }

    func windowDidClose(_ controller: BrowserWindowController) {
        if !isTerminating { finishRestoring() }
        // Keep the last normal window's tabs for the next launch (not while quitting:
        // AppKit closes every window then, and the session already has them all).
        // Counted as the session counts them: an agent's off-screen window open meanwhile
        // must not skip this save (the delayed one after it would find no window to save).
        let saved = { (c: BrowserWindowController) in !c.model.isPrivate && !AgentHeadless.isAgentModel(c.model) }
        if !isTerminating && saved(controller) && windows.filter(saved).count == 1 {
            SessionStore.shared.saveNow(sync: true)
        }
        windows.removeAll { $0 === controller }
        let closed = ClosedWindows.windowDidClose(controller)   // ⇧⌘T reopens it
        UndoCenter.shared.windowDidClose(controller, closedEntry: closed, lastTabs: controller.closingUndoEntry)   // so does ⌘Z
        if controller.model.isPrivate {
            WebEngine.shared.privateWindowsChanged(open: windows.map(\.model))
            if !windows.contains(where: { $0.model.isPrivate }) { SitePermissions.forgetPrivateDecisions() }
        }
        else if !isTerminating { SessionStore.shared.setNeedsSave() }
    }

    var frontController: BrowserWindowController? {
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController { return key }
        // Agents' off-screen windows only while nothing else can be open (headless).
        return windows.last { !AgentHeadless.isHiddenWindow($0.window) } ?? (AgentHeadless.isHidden ? windows.last : nil)
    }

    @objc func newWindow(_ sender: Any?) {
        let model = BrowserModel(isPrivate: false)
        let controller = openWindow(model: model)
        if !Preferences.shared.interface.isSidebarStyle { controller.openNewTabPage() }
        else { controller.chrome.newTabRequested() }
    }

    @objc func newPrivateWindow(_ sender: Any?) {
        let controller = openWindow(model: BrowserModel(isPrivate: true))
        // Arc opens the command bar (no tab until something is picked), like newWindow.
        if !Preferences.shared.interface.isSidebarStyle { controller.openNewTabPage() }
        else { controller.chrome.newTabRequested() }
    }

    @objc func showSettings(_ sender: Any?) {
        // The kite://settings tab of the front window, in every preset: see Settings.open.
        Settings.open()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        UpdaterController.shared.checkForUpdates()
    }

    @objc func switchInterface(_ sender: NSMenuItem) {
        if let interface = sender.representedObject as? String, let value = Interface(named: interface) { Preferences.shared.interface = value }
    }

    @objc func toggleInterface(_ sender: Any?) {
        Preferences.shared.interface = Preferences.shared.interface.next
    }

    @objc func clearHistory(_ sender: Any?) {
        HistoryStore.shared.clear()
        Predict.forget()   // what Kite learned is derived from history
        PasskeyRelay.forgetSites()   // sites where a passkey was used
        Features.dataStore.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeDiskCache],
                                                modifiedSince: .distantPast) {}
        ChromiumData.clear([.cache])   // its history went with Kite's
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // Only http(s) and local files from Finder/other apps (never kite:// or data:).
        var urls = urls.filter {
            let s = $0.scheme?.lowercased()
            return s == "http" || s == "https" || s == "file"
        }
        // A test or benchmark Kite passes web links to the user's Kite (Features/Profiles.swift).
        if Profiles.passLinksToUserInstance(urls) { urls.removeAll { $0.scheme == "http" || $0.scheme == "https" } }
        guard !urls.isEmpty else { return }
        AgentHeadless.userOpened(self)   // a link or file opened with Kite: the user wants the browser
        for url in urls { openExternal(url) }
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        if Profiles.passLinksToUserInstance([url]) { return }
        AgentHeadless.userOpened(self)
        openExternal(url)
    }

    func openExternal(_ url: URL) {
        if Self.isTestBackground { FileHandle.standardError.write(Data("Kite: external link \(url.absoluteString)\n".utf8)) }
        var target: BrowserWindowController?
        // Never inject external links into a Private Window; pick the frontmost normal window.
        let normalHost: BrowserWindowController? = {
            if let front = frontmostBrowser, !front.model.isPrivate { return front }
            if let front = frontController, !front.model.isPrivate { return front }
            let open = windows.filter { !$0.model.isPrivate && !AgentHeadless.isHiddenWindow($0.window) }
            let order = NSApp.orderedWindows
            let rank = { (c: BrowserWindowController) in order.firstIndex { $0 === c.window } ?? .max }
            return open.min { rank($0) < rank($1) } ?? open.last
        }()
        if Settings.isSettings(url) { Settings.open(url, newTab: true, from: nil) }   // the settings tab
        else if LittleWindowController.opensExternalLinks, url.scheme == "http" || url.scheme == "https" {
            // Settings ▸ Default browser: a little window, for that window (or a model of its own).
            LittleWindowController.open(url, from: nil, in: normalHost?.model ?? BrowserModel(isPrivate: false), fromOtherApp: true)
            return
        }
        else if let controller = normalHost { controller.model.newTab(url: url); target = controller }
        else { target = openWindow(model: BrowserModel(isPrivate: false)); target?.model.newTab(url: url) }
        // Brought to the front with that window, even when the app the link came from didn't yield.
        if !Self.isBackground { NSApp.kiteBringForward(target?.window ?? normalHost?.window) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let valid = validateShortcutItem(item) { return valid }   // App/ShortcutCommands.swift
        if let valid = validateAppUndoItem(item) { return valid }   // UI/UndoCommands.swift
        if item.action == #selector(checkForUpdates(_:)) { return UpdaterController.shared.isAvailable }
        if item.action == #selector(reopenLastSession(_:)) { return lastSessionTabCount > 0 }
        if item.action == #selector(switchInterface(_:)) {
            item.state = item.representedObject as? String == Preferences.shared.interface.rawValue ? .on : .off
        }
        return true
    }
}
