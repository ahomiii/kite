import AppKit
import WebKit

extension Onboarding {
    /// InternalPages: `onboarding.*` commands, honored only from the welcome window's
    /// own web view (never from a tab, so never from a page an agent drives).
    static func handle(_ cmd: String, _ args: [String: Any], webView: WKWebView?,
                       reply: @escaping @MainActor (Any?, String?) -> Void) -> Bool {
        // The settings page's own commands (Reset what Kite learned): first in InternalPages' chain, like welcome.show.
        if SettingsStore.handle(cmd, webView: webView, reply: reply) { return true }
        if cmd == "welcome.show" {   // Settings ▸ Welcome to Kite…
            show()
            reply(true, nil)
            return true
        }
        guard cmd.hasPrefix("onboarding.") else { return false }
        guard hosts(webView), let controller else { reply(nil, "forbidden"); return true }
        controller.session.handle(String(cmd.dropFirst("onboarding.".count)), args, reply: reply)
        return true
    }
}

/// The welcome page's choices and import session. Closing the window stops the import.
@MainActor
final class OnboardingSession {
    typealias Reply = @MainActor (Any?, String?) -> Void
    weak var controller: OnboardingHost?
    private var engine: ImportEngine?
    private(set) var sources: [BrowserImport.Source] = []
    /// Last import report (self-test).
    private(set) var lastReport: ImportEngine.Report?
    private(set) var scans = 0
    /// "Allow Access" clicks in test runs (System Settings isn't opened there).
    private(set) var fullDiskAccessRequests = 0

    #if DEBUG
    /// Self-tests: adjusts every import's options (non-persistent cookie store, settings not written).
    static var testOptions: ((inout ImportEngine.Options) -> Void)?
    #endif

    private final class FolderGrant {
        let url: URL
        init?(_ url: URL) {
            guard url.startAccessingSecurityScopedResource() else { return nil }
            self.url = url
        }
        deinit { url.stopAccessingSecurityScopedResource() }
    }
    private var grantedFolder: FolderGrant?
    private var choosingFolder = false
    #if DEBUG
    static var testFolderChoice: ((NSOpenPanel, URL) -> URL?)?
    #endif

    func cancel() {
        engine?.cancel()
        grantedFolder = nil
    }

    func handle(_ cmd: String, _ args: [String: Any], reply: @escaping Reply) {
        let str = { (key: String) in args[key] as? String ?? "" }
        if controller?.mode == .full && !Onboarding.hasAcceptedTerms &&
            !["ready", "state", "terms", "acceptTerms", "dismiss"].contains(cmd) {
            reply(nil, "Continue from the welcome page to accept the Terms of Use.")
            return
        }
        switch cmd {
        case "terms":
            guard let data = BundledPages.data("terms.html") else { reply(nil, "Terms unavailable."); return }
            reply(String(decoding: data, as: UTF8.self), nil)
        case "acceptTerms":
            guard controller?.mode == .full, str("version") == Onboarding.termsVersion else { reply(nil, "Reopen setup to review the current terms."); return }
            if !Onboarding.hasAcceptedTerms {
                UserDefaults.standard.set(Date(), forKey: "acceptedTermsDate")
                UserDefaults.standard.set(Onboarding.termsVersion, forKey: "acceptedTermsVersion")
            }
            reply(true, nil)
        case "dismiss":
            controller?.closeNow()
            reply(true, nil)
        case "browsers":
            reply(BrowserImport.locations.map { location in
                var item: [String: Any] = ["key": location.key, "name": location.name,
                                           "readingList": BrowserImport.offersReadingList(location.key),
                                           "spaces": BrowserImport.offersSpaces(location.key)]
                item["icon"] = Self.browserIcon(key: location.key, bundles: location.bundleIDs)
                return item
            }, nil)
        case "allowFolder":
            allowFolder(str("key"), passwords: args["passwords"] as? Bool == true, reply: reply)
        case "rescan":
            // After turning on Full Disk Access (macOS 27 protects browsers' data): no folder panel again.
            guard !choosingFolder, engine == nil, BrowserImport.locations.contains(where: { $0.key == str("key") }) else {
                reply(nil, "Choose an available browser."); return
            }
            scan(str("key"), passwords: args["passwords"] as? Bool == true, reply)
        case "leaveImport":
            if engine == nil && !choosingFolder { sources = []; grantedFolder = nil }
            reply(true, nil)
        case "ready":
            controller?.pageReady()
            reply(true, nil)
        case "state":
            reply(state(), nil)
        case "setInterface":
            guard let preset = Interface(named: str("id")) else { reply(nil, "unknown interface"); return }
            Preferences.shared.interface = preset
            reply(preset.rawValue, nil)
        case "setSidebarSide":
            // Vertical: the sidebar on the left or the right of the window.
            guard let side = ["left", "right"].first(where: { $0 == str("id") }) else { reply(nil, "unknown side"); return }
            if Preferences.shared.arcSidebarOnRight != (side == "right") {
                Preferences.shared.arcSidebarOnRight = side == "right"
                NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            }
            reply(side, nil)
        case "setPerformanceMode":
            guard let mode = PerformanceMode(rawValue: str("id")) else { reply(nil, "unknown performance mode"); return }
            Preferences.shared.performanceMode = mode
            reply(mode.rawValue, nil)
        case "setColor":
            guard let model = overlayModel, let mode = ArcSidebarColor(rawValue: str("id")),
                  let color = SpaceColor(rawValue: str("color")) else { reply(nil, "unknown color"); return }
            let prefs = Preferences.shared
            if prefs.interface == .arc {
                prefs.arcSidebarColor = mode
                if mode == .space, model.currentSpace.color != color {
                    model.currentSpace.color = color
                    model.updateSpace(model.currentSpace)
                }
            } else {
                prefs.arcColorfulSidebar = mode == .page
                if mode != .page { prefs.horizontalTint = mode == .space ? color : .gray }
            }
            if mode == .page { ArcGlassMap.warm() }
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            reply(mode.rawValue, nil)
        case "checkPrimaryPassword":
            guard let source = sources.first(where: { $0.id == str("id") }) else { reply(false, nil); return }
            let password = str("password")
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = BrowserImport.checkFirefoxPrimaryPassword(source, password)
                DispatchQueue.main.async { MainActor.assumeIsolated { reply(ok, nil) } }
            }
        case "import":
            startImport(args, reply: reply)
        case "stopImport":
            engine?.cancel()
            reply(true, nil)
        case "importPasswordsFile":
            ImportAssistant.importPasswordsFile(for: controller?.window) { summary in
                if !summary.isEmpty { ImportPrompt.markImported() }
                reply(summary, nil)
            }
        case "importBookmarksFile":
            ImportAssistant.importBookmarksFile(for: controller?.window) { summary in reply(summary, nil) }
        case "fullDiskAccess":
            // Test runs never open System Settings (it would come up on the user's screen).
            if AppDelegate.isTestBackground { fullDiskAccessRequests += 1 } else { ImportAssistant.openFullDiskAccessSettings() }
            reply(true, nil)
        case "setAdBlocking":
            Preferences.shared.adBlocking = args["on"] as? Bool ?? true
            reply(Preferences.shared.adBlocking, nil)
        case "agentState":
            reply(AgentSetup.state(), nil)
        case "setAgent":
            let on = args["on"] as? Bool ?? true
            switch str("key") {
            case "enabled": Preferences.shared.agentAPIEnabled = on
            case "approval": Preferences.shared.agentRequireApproval = on
            case "tabsVisible": Preferences.shared.agentTabsVisible = on
            default: reply(nil, "unknown setting"); return
            }
            reply(on, nil)
        case "setImprove":
            let on = args["on"] as? Bool ?? false
            switch str("key") {
            case "telemetry", "usage", "models": ImproveKite.shared.telemetryChoice = on
            default: reply(nil, "unknown setting"); return
            }
            reply(Self.improveState(), nil)
        case "copyAgentPrompt":
            reply(AgentSetup.copyPrompt(), nil)
        case "openSettings":
            let section = str("section")
            controller?.finish()
            Settings.open(section: section.isEmpty ? nil : section)
            reply(true, nil)
        case "finish":
            controller?.finish()
            reply(true, nil)
        default:
            reply(nil, "unknown command")
        }
    }

    // MARK: State

    /// "Help make Kite better" (the last page): the one sharing switch (docs/telemetry.md). Until the
    /// user decided it shows on there (`chosen` false), and "Start browsing" stores what it shows:
    /// nothing is shared before that.
    static func improveState() -> [String: Bool] {
        let on = ImproveKite.shared.isEnabled
        let chosen = on || UserDefaults.standard.object(forKey: ImproveKite.telemetryKey) != nil
        return ["telemetry": on, "usage": on, "models": on, "chosen": chosen]
    }

    private func state() -> [String: Any] {
        let blocker = WebEngine.shared.blocker
        var out: [String: Any] = [
            "mode": controller?.mode.rawValue ?? "full",
            "firstLaunch": controller?.firstLaunch ?? false,
            "version": Onboarding.version,
            "termsVersion": Onboarding.termsVersion,
            "interface": Preferences.shared.interface.rawValue,
            "interfaces": Interface.allCases.map { ["id": $0.rawValue, "title": $0.title] },
            "sidebarSide": Preferences.shared.arcSidebarOnRight ? "right" : "left",
            "performanceMode": Preferences.shared.performanceMode.rawValue,
            "performanceModes": PerformanceMode.allCases.map { ["id": $0.rawValue, "title": $0.title] },
            "inWindow": controller is OnboardingOverlay,
            "verticalMode": Preferences.shared.arcSidebarColor.rawValue,
            "verticalTint": (overlayModel?.currentSpace.color ?? .gray).rawValue,
            "horizontalMode": Preferences.shared.arcColorfulSidebar ? "page" : (Preferences.shared.horizontalTint.isNeutral ? "neutral" : "space"),
            "horizontalTint": Preferences.shared.horizontalTint.rawValue,
            // The swatches: each color's ink as the dark sidebar shows it (the page is dark).
            "spaceColors": SpaceColor.allCases.map { ["id": $0.rawValue, "title": $0.title, "ink": Self.hex($0.inkHex.dark)] },
            // Setup preselects Performance (the recommended pace) until the user has picked one.
            "performanceModeChosen": UserDefaults.standard.string(forKey: PerformanceMode.defaultsKey) != nil,
            "adBlocking": Preferences.shared.adBlocking,
            "blockedTotal": blocker.totalBlocked,
            "appName": AppInfo.name,
            "agent": AgentSetup.state(),
            "improve": Self.improveState(),
        ]
        if controller?.mode == .full {
            let symbols = ["efficiency": "leaf", "balanced": "gauge.medium", "performance": "bolt.fill", "copy": "doc.on.doc"]
            out["symbols"] = symbols.compactMapValues { name in
                NSImage(systemSymbolName: name, accessibilityDescription: nil).flatMap { Self.png($0, size: 28) }
            }
        }
        if let browser = controller?.preselectedBrowser { out["browser"] = browser }
        if let key = defaultBrowserKey() { out["defaultBrowserKey"] = key }
        return out
    }

    /// The import catalog's key ("chrome", "safari"…) for the browser that opens links
    /// today, when Kite can import from it: the import step offers that one first.
    func defaultBrowserKey() -> String? {
        #if DEBUG
        if let key = Self.testDefaultBrowserKey { return key }
        #endif
        guard let app = DefaultBrowser.currentApp, let id = Bundle(url: app)?.bundleIdentifier else { return nil }
        return BrowserImport.locations.first { $0.bundleIDs.contains(id) }?.key
    }

    #if DEBUG
    /// Self-tests: the import key of the browser that is "default" in this run.
    static var testDefaultBrowserKey: String?
    #endif

    // MARK: Scan

    private func allowFolder(_ key: String, passwords: Bool, reply: @escaping Reply) {
        guard !choosingFolder, engine == nil, let window = controller?.window,
              let location = BrowserImport.locations.first(where: { $0.key == key }) else {
            reply(nil, "Choose an available browser."); return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = location.folder
        panel.prompt = "Allow Access"
        panel.message = "Allow Kite to read your \(location.name) browser folder for this import."
        choosingFolder = true
        func selected(_ url: URL?) {
            guard let url else { choosingFolder = false; reply(["cancelled": true], nil); return }
            guard url.resolvingSymlinksInPath().standardizedFileURL.path == location.folder.resolvingSymlinksInPath().standardizedFileURL.path else {
                choosingFolder = false; reply(nil, "Choose the \(location.folder.lastPathComponent) folder shown when the panel opens."); return
            }
            grantedFolder = FolderGrant(url)
            scan(key, passwords: passwords) { result, error in self.choosingFolder = false; reply(result, error) }
        }
        #if DEBUG
        if AppDelegate.isTestBackground {
            selected(Self.testFolderChoice?(panel, location.folder))
            return
        }
        #endif
        panel.beginSheetModal(for: window) { response in selected(response == .OK ? panel.url : nil) }
    }

    private func scan(_ key: String, passwords: Bool, _ reply: @escaping Reply) {
        scans += 1
        DispatchQueue.global(qos: .userInitiated).async {
            let found = BrowserImport.sources(only: key)
            let profiles = found.map { source in
                let locked = passwords && source.engine == .firefox && source.hasPasswords &&
                    BrowserImport.firefoxPrimaryPasswordState(source) == .required
                return (source, locked)
            }
            let box = UncheckedBox(profiles)
            DispatchQueue.main.async { [weak self] in
                guard let self else { reply(nil, "Setup closed."); return }
                self.sources = box.value.map { $0.0 }
                reply(["sources": box.value.map { self.json($0.0, primaryPassword: $0.1) }], nil)
            }
        }
    }

    private static var iconCache: [String: String] = [:]

    private func json(_ source: BrowserImport.Source, primaryPassword: Bool) -> [String: Any] {
        ["id": source.id, "profile": source.profile, "displayName": source.displayName,
         "engine": source.engine.rawValue, "needsAccess": source.needsAccess,
         "canBookmarks": source.hasBookmarks, "canHistory": source.hasHistory,
         "needsPrimaryPassword": primaryPassword, "hasPasswords": source.hasPasswords,
         "hasCookies": source.hasCookies, "hasSettings": source.hasSettings, "isArc": source.isArc,
         "hasSpaces": source.hasSpaces, "hasReadingList": source.hasReadingList]
    }

    private static func browserIcon(key: String, bundles: [String]) -> String? {
        if let cached = iconCache[key] { return cached }
        guard let app = bundles.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first,
              let png = png(NSWorkspace.shared.icon(forFile: app.path), size: 112) else { return nil }
        iconCache[key] = png
        return png
    }

    // MARK: Import

    private func startImport(_ args: [String: Any], reply: @escaping Reply) {
        guard engine == nil else { reply(nil, "An import is already running."); return }
        let ids = Set(args["sources"] as? [String] ?? [])
        let types = Set((args["types"] as? [String] ?? []).compactMap(ImportDataType.init(rawValue:)))
        let selected = sources.filter { ids.contains($0.id) }
        guard !selected.isEmpty, !types.isEmpty else { reply(nil, "Choose a browser and what to import."); return }
        var primary: [String: String] = [:]
        for (id, value) in args["primaryPasswords"] as? [String: Any] ?? [:] {
            if let password = value as? String, !password.isEmpty { primary[id] = password }
        }
        var options = ImportEngine.Options(sources: selected, types: types, primaryPasswords: primary,
                                           dataStore: Features.dataStore)
        options.model = ImportEngine.frontModel()
        options.defaultBrowserBundleID = DefaultBrowser.currentApp.flatMap { Bundle(url: $0)?.bundleIdentifier }
        if controller?.mode == .full {
            // An import during setup never pins sites automatically.
            options.fillsFavorites = false
            if let model = overlayModel { options.model = model }
        }
        #if DEBUG
        Self.testOptions?(&options)
        #endif
        let engine = ImportEngine(options)
        engine.onProgress = { [weak self] fraction, text in
            self?.controller?.send("importProgress", ["fraction": fraction, "text": text])
        }
        engine.onRead = { [weak self] id, type, status in
            // `category`, not `type`: `send` puts the event's name in `type`.
            self?.controller?.send("importRead", ["id": id, "category": type.rawValue, "status": status])
        }
        self.engine = engine
        ImportAssistant.markHandled()
        sources.removeAll()
        let grant = grantedFolder
        grantedFolder = nil
        engine.start { [weak self, grant] report in
            defer { withExtendedLifetime(grant) {} }
            guard let self else { return }
            self.engine = nil
            self.lastReport = report
            if report.results.contains(where: { $0.imported.contains { $0.1 > 0 } }) { ImportPrompt.markImported() }
            self.controller?.send("importDone", Self.json(report))
        }
        reply(true, nil)
    }

    static func json(_ report: ImportEngine.Report) -> [String: Any] {
        var out: [String: Any] = [
            "results": report.results.map { result -> [String: Any] in
                ["id": result.source.id, "displayName": result.source.displayName,
                 "imported": result.imported.filter { $0.1 > 0 }.map { ["type": $0.0.rawValue, "count": $0.1, "text": $0.0.count($0.1)] },
                 "skipped": result.skipped.map { ["type": $0.0.rawValue, "title": $0.0.title, "reason": $0.1] }]
            },
            "needsFullDiskAccess": report.needsFullDiskAccess,
            "safariPasswordsNeedExport": report.safariPasswordsNeedExport,
            "passwordsAdded": report.passwordsAdded, "passwordsAlreadySaved": report.passwordsAlreadySaved,
            "passwordConflicts": report.passwordConflicts, "cookiesAdded": report.cookiesAdded,
            "cookiesFromAnotherBrowser": report.cookiesFromAnotherBrowser,
            "settingsApplied": report.settingsApplied, "settingsNotApplied": report.settingsNotApplied,
            "notes": report.notes, "cancelled": report.cancelled,
        ]
        if let source = report.settingsSource { out["settingsSource"] = source }
        return out
    }

    /// The window behind the setup.
    private var overlayModel: BrowserModel? { (controller as? OnboardingOverlay)?.browser?.model }

    static func hex(_ value: UInt32) -> String { String(format: "#%06X", value) }

    // MARK: Images

    static func png(_ image: NSImage, size: CGFloat, appearance: NSAppearance? = nil) -> String? {
        let pixels = Int(size * 2)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let scale = size / max(image.size.width, image.size.height, 1)
        let width = image.size.width * scale, height = image.size.height * scale
        let rect = NSRect(x: (size - width) / 2, y: (size - height) / 2, width: width, height: height)
        let draw = { image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1) }
        if let appearance { appearance.performAsCurrentDrawingAppearance(draw) } else { draw() }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }
}
