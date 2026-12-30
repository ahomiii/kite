import AppKit
import WebKit

/// Chromium tabs' downloads in Kite's own downloads list (docs/chromium-engine.md, "Downloads").
///
/// Chromium itself downloads every file a Chromium tab asks for (links, Content-Disposition answers, `<a download>`,
/// blob: and data: URLs, ⌥-click, the context menu), with the tab's cookies and network stack. Kite tells it never to
/// ask where to save and to write into a hidden staging folder (`ac_downloads_set_settings`), mirrors each download
/// into a `DownloadManager.Item` from the engine's `downloads.changed` events (progress, pause, failure), controls it
/// with `ac_downloads_command` (pause, resume, cancel, keep), and when it has finished moves the file to Kite's
/// download folder (or where the user chose, "Ask where to save") with Kite's naming and quarantine, exactly as a
/// WebKit download ends. Chromium's own download UI never shows: the engine has no download bubble or shelf.
@MainActor
final class ChromiumDownloads {
    static let shared = ChromiumDownloads()

    /// The Chromium side of a Kite download.
    final class Handle {
        /// Chromium's download GUID.
        let id: String
        var url: URL?
        /// The file Chromium writes (in the staging folder; final once Chromium reports it finished).
        var stagedPath: String?
        /// The folder the file goes to (Kite's download folder when it started), unless the user picked a file.
        var folder: URL
        /// The user picked this file in the save panel.
        var chosen: URL?
        /// The save panel is open, or will open once Chromium knows the file's name.
        var asking = false
        var asked = false
        /// Finished in Chromium, waiting for the save panel's answer.
        var finishedInEngine = false
        var keptDangerous = false
        var moving = false
        init(id: String, folder: URL) { self.id = id; self.folder = folder }
    }

    /// Who started a download Chromium is about to report: a Chromium tab's navigation that became one, or an agent.
    private struct Expected {
        let url: URL
        weak var tab: Tab?
        let agent: Bool
        let skipPrompt: Bool
        let at: Date
    }

    private var profileDir: String?
    private var handles: [String: DownloadManager.Item] = [:]
    /// Chromium ids seen that Kite doesn't list (history from an earlier run, finished before Kite heard of them).
    private var ignored = Set<String>()
    private var expected: [Expected] = []
    private var started = false
    private(set) var isReady = false

    /// Where Chromium writes downloads until they finish (never the user's folder: a half-written file never shows there).
    var stagingFolder: URL {
        EngineStore.userDataDirectory.deletingLastPathComponent().appendingPathComponent("Chromium Downloads", isDirectory: true)
    }

    // MARK: Start

    /// Hooks into the engine's start. Call from the boot code before the first tab loads; nothing in WebKit mode.
    func start() {
        guard EngineMode.running != .webkit, !started else { return }
        started = true
        ChromiumRuntime.shared.whenStarted { [weak self] runtime in
            guard let self, let dir = runtime.defaultProfile?.path, !dir.isEmpty else {
                NSLog("Kite: Chromium downloads: no profile directory")
                return
            }
            self.profileDir = dir
            guard ArdiaServices.has("ac_downloads_list") else {
                NSLog("Kite: this engine has no download service; Chromium downloads go to its default folder")
                return
            }
            ArdiaServices.subscribe("downloads.") { [weak self] topic, payload in self?.event(topic, payload) }
            Task { await self.configure() }
        }
    }

    /// Chromium never asks and writes into the staging folder; what an earlier run left is dropped.
    private func configure() async {
        guard let dir = profileDir else { return }
        let staging = stagingFolder
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            _ = try await ArdiaServices.call("ac_downloads_set_settings", profile: dir, ["folder": staging.path, "askWhereToSave": false])
        } catch {
            NSLog("Kite: Chromium download settings: \(error.localizedDescription)")
        }
        // The first list starts the engine's download watch (events only come after it). Leftovers from an earlier
        // run (Kite's list isn't kept between launches) are cancelled or taken off Chromium's list.
        let listed = (try? await ArdiaServices.call("ac_downloads_list", profile: dir))?["downloads"] as? [[String: Any]] ?? []
        for entry in listed {
            guard let id = entry["id"] as? String, handles[id] == nil else { continue }
            ignored.insert(id)
            let state = entry["state"] as? String ?? ""
            _ = try? await command(state == "downloading" ? "cancel" : "remove", id)
            if state == "downloading" { _ = try? await command("remove", id) }
        }
        if handles.isEmpty, let files = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        isReady = true
    }

    private func command(_ name: String, _ id: String) async throws -> [String: Any] {
        guard let dir = profileDir else { throw ArdiaServices.Failure.missing("profile") }
        return try await ArdiaServices.call("ac_downloads_command", profile: dir, ["command": name, "id": id])
    }

    private func send(_ name: String, _ item: DownloadManager.Item) {
        guard let id = item.chromium?.id else { return }
        Task { @MainActor in
            do { _ = try await command(name, id) }
            catch { NSLog("Kite: Chromium download \(name): \(error.localizedDescription)") }
        }
    }

    // MARK: Who started it

    /// A Chromium tab's navigation became a download (`tab:navigationBecameDownload:`): the download Chromium reports
    /// next for `url` belongs to that tab.
    func noteNavigationDownload(_ url: URL, in webView: ChromiumWebView) {
        remember(Expected(url: url, tab: webView.kiteTab, agent: false, skipPrompt: false, at: Date()))
        // Already reported (the engine's order isn't fixed): attach it now.
        if let item = DownloadManager.shared.items.first(where: { $0.chromium != nil && $0.sourceURL == url && Date().timeIntervalSince($0.started) < 5 }),
           let tab = webView.kiteTab {
            attach(item, to: tab)
        }
    }

    private func remember(_ entry: Expected) {
        expected.removeAll { Date().timeIntervalSince($0.at) > 15 || $0.tab == nil && !$0.agent }
        expected.append(entry)
    }

    private func claim(_ url: URL?) -> Expected? {
        expected.removeAll { Date().timeIntervalSince($0.at) > 15 }
        guard let url, let index = expected.lastIndex(where: { $0.url == url }) else { return nil }
        return expected.remove(at: index)
    }

    /// The tab a download nobody announced came from: the selected tab of the frontmost window of its kind.
    private func frontTab(isPrivate: Bool) -> Tab? {
        let windows = (NSApp.delegate as? AppDelegate)?.windows ?? []
        let ordered = NSApp.orderedWindows
        let candidates = windows.filter { $0.model.isPrivate == isPrivate && (!isPrivate || $0.model.privateGroup == .user) }
        let front = candidates.min { (ordered.firstIndex(of: $0.window ?? NSWindow()) ?? .max) < (ordered.firstIndex(of: $1.window ?? NSWindow()) ?? .max) }
        return front?.model.selectedTab
    }

    private func window(of tab: Tab?) -> NSWindow? {
        guard let model = tab?.owner else { return nil }
        return (NSApp.delegate as? AppDelegate)?.windows.first { $0.model === model }?.window
    }

    /// Settles what the starting tab decides (like `TabWebDelegate.trackDownload`).
    private func attach(_ item: DownloadManager.Item, to tab: Tab) {
        if item.hostWindow == nil { item.hostWindow = window(of: tab) }
        // A hidden page, or a tab woken ahead of time (Predict/Preloader): nobody asked for this file.
        if Preloader.cancels(tab, .download) || Preloader.cancelsWoken(tab) {
            DownloadManager.shared.remove(item)
            return
        }
        // A blank target=_blank / window.open tab whose first navigation became a download: close it.
        if tab.committedURL == nil, tab.kind == .normal, let model = tab.owner, model.allTabs.count > 1,
           !model.isAgentTab(tab), let view = tab.webView as? ChromiumWebView, view.navigationEntries.allSatisfy({ $0.url.absoluteString == "about:blank" }) {
            DispatchQueue.main.async { [weak model] in
                guard let model, model.contains(tab), tab.committedURL == nil, model.allTabs.count > 1 else { return }
                UndoCenter.shared.withoutRecording { model.close(tab) }
            }
        }
    }

    // MARK: Starting one (agents)

    /// Downloads `url` in Chromium as `tab` would (its profile's cookies) for an agent: never asks where to save.
    /// Returns the new download once Chromium has reported it (nil: it didn't within 10 s).
    func startAgentDownload(_ url: URL, from tab: Tab) async throws -> DownloadManager.Item? {
        guard isReady || profileDir != nil else { throw PageScriptError.unsupported("downloads (the engine has no download service)") }
        let before = Set(DownloadManager.shared.items.map(ObjectIdentifier.init))
        remember(Expected(url: url, tab: tab, agent: true, skipPrompt: true, at: Date()))
        if !tab.isPrivate, ChromiumBridge.shared.extensionId != nil {
            let answer = await ChromiumBridge.shared.runAsync("kiteDownload(\(ChromiumScripts.json(url.absoluteString)))") as? [String: Any]
            if let error = answer?["error"] as? String { throw PageScriptError.failed(error) }
        } else if let view = tab.webView as? ChromiumWebView {
            // A private tab: the bridge's page belongs to the normal profile. A link of the tab's own page downloads
            // in its profile (a cross-origin `download` attribute is ignored, so only a file the server sends as one).
            _ = try await view.evaluatePage(expression: """
                (() => { const a = document.createElement('a'); a.href = \(ChromiumScripts.json(url.absoluteString));
                  a.download = ''; a.rel = 'noopener'; a.style.display = 'none'; document.documentElement.appendChild(a);
                  a.click(); a.remove(); return true; })()
                """, awaitPromise: false)
        } else {
            throw PageScriptError.failed("The tab has no page")
        }
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if let item = DownloadManager.shared.items.first(where: { $0.chromium != nil && !before.contains(ObjectIdentifier($0)) }) { return item }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    // MARK: Events

    private func event(_ topic: String, _ payload: [String: Any]) {
        switch topic {
        case "downloads.changed":
            guard let entry = payload["download"] as? [String: Any], let id = entry["id"] as? String, !ignored.contains(id) else { return }
            if let item = handles[id] { update(item, entry) } else { begin(id, entry) }
        default:
            break   // "downloads.removed": Kite's list keeps its rows until the user removes them
        }
    }

    private func begin(_ id: String, _ entry: [String: Any]) {
        let state = entry["state"] as? String ?? ""
        guard state == "downloading" else { ignored.insert(id); return }
        let url = (entry["url"] as? String).flatMap(URL.init(string:))
        let isPrivate = entry["offTheRecord"] as? Bool ?? false
        let origin = claim(url)
        let tab = origin?.tab ?? frontTab(isPrivate: isPrivate)
        let model = tab?.owner
        let agentVisible = origin?.agent == true || !isPrivate || (model.map(AgentTools.isAccessible) ?? false)
        let item = DownloadManager.Item(download: nil, isPrivate: isPrivate, agentVisible: agentVisible,
                                        privateGroup: isPrivate ? (model?.privateGroup ?? .user) : nil,
                                        hostWindow: window(of: tab), skipPrompt: origin?.skipPrompt ?? false,
                                        asksForSignIn: false)
        let handle = Handle(id: id, folder: Preferences.shared.resolvedDownloadFolder)
        handle.url = url
        item.chromium = handle
        handles[id] = item
        DownloadManager.shared.adoptExternal(item)
        if let tab, origin != nil, !(origin?.agent ?? false) { attach(item, to: tab) }
        guard DownloadManager.shared.items.contains(where: { $0 === item }) else { return }   // cancelled (preloaded page)
        update(item, entry)
    }

    private func update(_ item: DownloadManager.Item, _ entry: [String: Any]) {
        guard let handle = item.chromium else { return }
        let listed = DownloadManager.shared.items.contains { $0 === item }
        let state = entry["state"] as? String ?? ""
        if !listed {
            // Removed from Kite's list: Chromium stops too.
            if state == "downloading" { send("cancel", item) }
            handles[handle.id] = nil
            return
        }
        if let name = entry["filename"] as? String, !name.isEmpty, !handle.moving, item.destination == nil {
            item.filename = DownloadManager.safeFilename(name)
        }
        if let path = entry["path"] as? String, !path.isEmpty { handle.stagedPath = path }
        let received = Int64((entry["received"] as? NSNumber)?.int64Value ?? 0)
        let total = Int64((entry["total"] as? NSNumber)?.int64Value ?? -1)
        item.progress.totalUnitCount = total > 0 ? total : -1
        item.progress.completedUnitCount = max(0, received)
        if total > 0 { item.expectedBytes = total }

        if entry["dangerous"] as? Bool == true, !handle.keptDangerous {
            // Chromium holds a file it calls dangerous (a type it warns about, http on an https page) until the user
            // keeps it. WebKit tabs never hold one; the file is quarantined either way, so Gatekeeper checks it.
            handle.keptDangerous = true
            send("keep", item)
        }
        switch state {
        case "downloading":
            let paused = entry["paused"] as? Bool ?? false
            if paused {
                item.pausedBytes = max(0, received)
                item.pausedTotal = max(0, total)
            }
            if item.isPaused != paused || item.failed {
                item.isPaused = paused
                if item.failed, !paused { item.failed = false; item.failureMessage = nil; item.completedAt = nil; item.resumeData = nil }
            }
            askIfNeeded(item)
        case "finished":
            handle.finishedInEngine = true
            item.isPaused = false
            finish(item)
        case "cancelled":
            if !item.failed { fail(item, "Canceled") }
            handles[handle.id] = nil
        case "failed":
            guard !item.failed else { break }
            let reason = entry["error"] as? String
            item.isPaused = false
            item.failed = true
            item.completedAt = Date()
            item.failureMessage = Self.describe(reason)
            // Chromium can carry on with an interrupted download (network, server): Resume in Kite's UI.
            item.resumeData = Self.isResumable(reason) ? Data() : nil
        default:
            break
        }
        DownloadManager.shared.externalChanged()
    }

    // MARK: Asking where to save

    private func askIfNeeded(_ item: DownloadManager.Item) {
        guard let handle = item.chromium, !handle.asked, !item.filename.isEmpty else { return }
        handle.asked = true
        guard Preferences.shared.shouldAskDownloadLocation, !item.skipPrompt else { return }
        handle.asking = true
        let panel = NSSavePanel()
        panel.directoryURL = Preferences.shared.resolvedDownloadFolder
        panel.nameFieldStringValue = item.filename
        panel.canCreateDirectories = true
        let answer: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            handle.asking = false
            guard response == .OK, let chosen = panel.url else {
                self.send("cancel", item)
                self.fail(item, "Canceled")
                return
            }
            Preferences.shared.recordLastAskFolder(chosen.deletingLastPathComponent())
            item.replacing = DownloadManager.FileIdentity(chosen)
            handle.chosen = chosen
            item.filename = chosen.lastPathComponent
            if handle.finishedInEngine { self.finish(item) }
        }
        if let window = item.hostWindow ?? NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: answer) }
        else { answer(panel.runModal()) }
    }

    // MARK: Ending

    private func finish(_ item: DownloadManager.Item) {
        guard let handle = item.chromium, !item.finished, !item.failed, !handle.asking, !handle.moving else { return }
        guard let staged = handle.stagedPath, FileManager.default.fileExists(atPath: staged) else {
            fail(item, "The downloaded file is missing")
            return
        }
        handle.moving = true
        let manager = DownloadManager.shared
        let requested = handle.chosen ?? DownloadManager.uniqueDestination(in: handle.folder, for: item.filename, avoiding: manager.reservedDestinations)
        do {
            let destination = try DownloadManager.finishFile(URL(fileURLWithPath: staged), to: requested, replacing: item.replacing,
                                                             source: item.sourceURL, isPrivate: item.isPrivate,
                                                             avoiding: manager.reservedDestinations)
            item.destination = destination
            item.filename = destination.lastPathComponent
            item.finished = true
            item.completedAt = Date()
            item.progress.completedUnitCount = max(item.progress.completedUnitCount, item.progress.totalUnitCount)
            if !item.isPrivate {
                DistributedNotificationCenter.default().post(name: Notification.Name("com.apple.DownloadFileFinished"), object: destination.path)
            }
        } catch {
            fail(item, error.localizedDescription)
        }
        handle.moving = false
        // Off Chromium's list (and its history): Kite's list is the only one.
        send("remove", item)
        handles[handle.id] = nil
        manager.externalChanged()
    }

    private func fail(_ item: DownloadManager.Item, _ reason: String) {
        guard !item.finished else { return }
        item.failed = true
        item.isPaused = false
        item.resumeData = nil
        item.failureMessage = reason
        item.completedAt = Date()
        DownloadManager.shared.externalChanged()
    }

    // MARK: Control (DownloadManager calls these for items with a `chromium` handle)

    func pause(_ item: DownloadManager.Item) {
        guard !item.finished, !item.failed, !item.isPaused else { return }
        item.pausedBytes = item.completedBytes
        item.pausedTotal = item.totalBytes
        item.isPaused = true
        send("pause", item)
        DownloadManager.shared.externalChanged()
    }

    func resume(_ item: DownloadManager.Item) {
        guard !item.finished, item.isPaused || item.failed, let id = item.chromium?.id else { return }
        Task { @MainActor in
            do {
                _ = try await command("resume", id)
                item.isPaused = false
                if item.failed { item.failed = false; item.failureMessage = nil; item.completedAt = nil; item.resumeData = nil }
            } catch {
                fail(item, "The download can't continue")
            }
            DownloadManager.shared.externalChanged()
        }
    }

    /// Stops Chromium's transfer (Kite marks the item itself).
    func cancel(_ item: DownloadManager.Item) {
        guard !item.finished else { return }
        send("cancel", item)
        if let id = item.chromium?.id { handles[id] = nil; ignored.insert(id) }
    }

    /// Kite quits: nothing unfinished continues at the next launch (Kite's list isn't kept).
    func willTerminate() {
        for item in DownloadManager.shared.items where item.chromium != nil && !item.finished && !item.failed { cancel(item) }
    }

    // MARK: Reasons

    /// Chromium's interrupt reason (`DownloadInterruptReasonToString`) in the words of Kite's download list.
    static func describe(_ reason: String?) -> String {
        switch reason ?? "" {
        case "SERVER_UNAUTHORIZED": DownloadManager.failureReason(status: 401) ?? "The server needs a sign-in"
        case "SERVER_FORBIDDEN": DownloadManager.failureReason(status: 403) ?? "The server refused access"
        case "SERVER_BAD_CONTENT": DownloadManager.failureReason(status: 404) ?? "The server has no such file"
        case "SERVER_FAILED", "SERVER_UNREACHABLE": "The server has a problem"
        case "SERVER_NO_RANGE", "SERVER_CONTENT_LENGTH_MISMATCH": "The server could not continue the download"
        case "SERVER_CERT_PROBLEM": "The server's certificate isn't valid"
        case "SERVER_CROSS_ORIGIN_REDIRECT": "The server sent the download elsewhere"
        case "NETWORK_FAILED", "NETWORK_TIMEOUT", "NETWORK_DISCONNECTED", "NETWORK_SERVER_DOWN", "NETWORK_INVALID_REQUEST":
            "The network connection was lost"
        case "FILE_NO_SPACE": "The disk is full"
        case "FILE_ACCESS_DENIED": "Kite can't write to the download folder"
        case "FILE_NAME_TOO_LONG": "The file name is too long"
        case "FILE_TOO_LARGE": "The file is too large for the disk"
        case "FILE_BLOCKED", "FILE_VIRUS_INFECTED", "FILE_SECURITY_CHECK_FAILED", "LOCAL_DOWNLOAD_BLOCKED": "The download was blocked"
        case "USER_CANCELED", "USER_SHUTDOWN": "Canceled"
        case "CRASH": "The engine stopped"
        default: "The download failed"
        }
    }

    static func isResumable(_ reason: String?) -> Bool {
        guard let reason else { return false }
        return reason.hasPrefix("NETWORK_") || ["SERVER_FAILED", "SERVER_UNREACHABLE", "FILE_TRANSIENT_ERROR", "CRASH", "USER_SHUTDOWN"].contains(reason)
    }
}
