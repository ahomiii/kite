import AppKit
import ChromiumShims

/// Starts Kite on the Chromium engine (docs/chromium-engine.md, "Loading").
///
/// `main.swift` calls `runChildIfNeeded()` first (a Chromium child process started with Kite's executable runs
/// Chromium and nothing else) and, before AppKit starts, `runIfNeeded(makeDelegate:)`: when the chosen mode
/// needs Chromium and the engine is installed and usable, it never returns. The engine's `ChromeMain` runs the
/// app (`NSApp` is Chromium's `BrowserCrApplication`), Kite's NSApplication behaviour is installed on it, and
/// at `engineDidStart` Kite's AppDelegate takes over exactly as in a WebKit launch.
enum ChromiumBoot {
    /// The engine started at its last two launches without reaching `engineDidStart`: WebKit until it changes.
    static let failuresKey = "engineBootFailures"
    static let lastErrorKey = "engineBootLastError"

    // MARK: Child processes

    static func runChildIfNeeded() {
        let args = CommandLine.arguments
        guard args.dropFirst().contains(where: { $0.hasPrefix("--type=") }) else { return }
        let framework = EngineStore.bundledFramework.appendingPathComponent("Chromium Framework").path
        if KiteLoadEngine(framework) != nil { exit(1) }   // the parent verified this copy before starting
        exit(withArgv(args) { KiteRunEngineChild($0, $1) })
    }

    // MARK: Deciding

    /// The mode this launch asks for: `-KiteEngineMode <mode>` (tests) or the user's choice.
    static var requestedMode: EngineMode {
        if let raw = LaunchArguments.string("KiteEngineMode"), let mode = EngineMode(rawValue: raw) { return mode }
        return EngineMode.chosen
    }

    static var failures: Int {
        get { UserDefaults.standard.integer(forKey: failuresKey) }
        set { UserDefaults.standard.set(newValue, forKey: failuresKey) }
    }

    /// Why this launch runs on WebKit although the user chose Chromium (nil: it doesn't).
    nonisolated(unsafe) static var fallbackReason: String?

    // MARK: Running

    @MainActor
    static func runIfNeeded(makeDelegate: @escaping @MainActor () -> NSApplicationDelegate) {
        let mode = requestedMode
        guard mode != .webkit else { return }
        if failures >= 2 {
            // The engine didn't start twice in a row: back to the previous version if there is one (a bad
            // update), else WebKit until the engine changes (Settings ▸ Browser engine shows why).
            if let previous = EngineStore.rollBack() {
                NSLog("Kite: Chromium didn't start twice; went back to engine \(previous)")
                failures = 0
            } else {
                fallbackReason = "Chromium didn't start the last two times, so Kite opened with WebKit."
                return
            }
        }
        guard let framework = EngineBundle.prepareForLaunch() else {
            fallbackReason = EngineStore.isInstalled ? "The Chromium engine couldn't be prepared (see Console)." : "The Chromium engine isn't installed."
            return
        }
        if let error = KiteLoadEngine(framework.appendingPathComponent("Chromium Framework").path) {
            fallbackReason = "The Chromium engine couldn't be loaded: \(String(cString: error))"
            UserDefaults.standard.set(fallbackReason, forKey: lastErrorKey)
            return
        }
        let missing = ArdiaCore.missingRequirements()
        guard missing.isEmpty else {
            fallbackReason = "The Chromium engine is missing \(missing.joined(separator: ", "))."
            UserDefaults.standard.set(fallbackReason, forKey: lastErrorKey)
            return
        }
        KiteApplicationHooks.install()
        #if DEBUG
        if AppDelegate.isTestBackground || LaunchArguments.bool("KiteLogExceptions") { KiteLogThrownExceptions() }
        #endif
        // Kite restores its own session; AppKit's window restoration would bring back the engine's hidden
        // windows, and after a crash it asks with a modal prompt before the engine can start.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])
        let delegate = ChromiumEngineDelegate(mode: mode, makeDelegate: makeDelegate)
        // AppKit may finish launching before the engine has started (then Kite's delegate, set at engineDidStart,
        // would never hear of it): remember it, and the delegate is told at engineDidStart.
        let launched = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                              object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                if !delegate.hasStarted { delegate.appFinishedLaunchingFirst = true }
                delegate.appFinishedLaunching = true
            }
        }
        failures += 1   // cleared at engineDidStart
        UserDefaults.standard.synchronize()
        let args = arguments()
        let code = withExtendedLifetime((delegate, launched)) { withArgv(args) { KiteRunEngine($0, $1, delegate) } }
        exit(code < 0 ? 1 : code)
    }

    /// A C argv for `args` (never freed: the engine keeps it for the life of the process).
    private static func withArgv(_ args: [String], _ body: (Int32, UnsafeMutablePointer<UnsafePointer<CChar>>) -> Int32) -> Int32 {
        let argv = UnsafeMutablePointer<UnsafePointer<CChar>>.allocate(capacity: args.count + 1)
        for (index, arg) in args.enumerated() { argv[index] = UnsafePointer(strdup(arg)!) }
        argv[args.count] = UnsafePointer(strdup("")!)   // never read: argc bounds it
        return body(Int32(args.count), argv)
    }

    /// Chromium's command line: Kite's profile folder, Ardia's performance switches (crates/ardia-engine/src/
    /// launch.rs, Apache-2.0), and what a background or test run needs.
    @MainActor
    static func arguments() -> [String] {
        #if DEBUG
        let legacy = legacySwitches   // the benchmark's "before"
        #else
        let legacy = false
        #endif
        let disabled = legacy ? disabledFeatures.filter { !addedDisabledFeatures.contains($0) } : disabledFeatures
        var enabled = legacy ? enabledFeatures.filter { !addedEnabledFeatures.contains($0) } : enabledFeatures
        #if DEBUG
        // `-KiteChromiumFeatures "A B:param/value"`: experiments. (A second --enable-features would replace this list.)
        if let extra = LaunchArguments.string("KiteChromiumFeatures") {
            let added = extra.split(separator: " ").map(String.init)
            let names = Set(added.map { $0.prefix { $0 != ":" } })
            enabled = enabled.filter { !names.contains($0.prefix { $0 != ":" }) } + added
        }
        #endif
        // The engine sends Global Privacy Control only when told to (its own setting for it is off, and Kite's script for
        // WebKit pages doesn't run in Chromium ones). It is read at the start: a change counts from the next one.
        if UserDefaults.standard.object(forKey: "globalPrivacyControl") == nil || UserDefaults.standard.bool(forKey: "globalPrivacyControl") {
            enabled.append("GlobalPrivacyControlForce")
        }
        var args = [CommandLine.arguments.first ?? "Kite"]
        let dataDir = EngineStore.userDataDirectory
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        args += [
            "--user-data-dir=\(dataDir.path)",
            "--no-first-run", "--no-default-browser-check",
            // Cookies and site data are kept like WebKit keeps them (unencrypted on disk, the user's folder only);
            // the engine's own keychain item would belong to Ardia (and prompt when Ardia is installed too).
            "--use-mock-keychain",
            "--disk-cache-size=\(512 * 1024 * 1024)",
            "--disable-features=" + disabled.joined(separator: ","),
            "--enable-features=" + enabled.joined(separator: ","),
            // Forced dark mode (WebsiteDarkMode) turns black SVG logos light at any size, not only up to 64 points.
            "--disable-blink-features=AutoDarkModeSVGSizeThreshold",
            "--energy-saver-fps-limit=9001",
        ]
        if !legacy {
            // No sampling profiler thread in any process (Ardia's launch.rs); V8 gives memory back 4 s after a page
            // goes quiet instead of waiting for its heap limit.
            args += ["--disable-stack-profiler", "--js-flags=" + jsFlags.joined(separator: " ")]
        }
        if AppDelegate.isBackground || Tab.mutesAllPages { args.append("--mute-audio") }
        if AppDelegate.isBackground { args += ["--disable-backgrounding-occluded-windows", "--disable-modal-animations"] }
        #if DEBUG
        // `-KiteChromiumHostMenus YES` (ChromiumParitySelfTest): Ardia's background instance, which hands its context
        // menus to Kite instead of opening them.
        if AppDelegate.isBackground, LaunchArguments.bool("KiteChromiumHostMenus") { args.append("--ardia-background") }
        #endif
        if let extra = LaunchArguments.string("KiteChromiumSwitches") { args += extra.split(separator: " ").map(String.init) }
        return args
    }

    static let disabledFeatures = [
        "EnableHangWatcher", "EnableHangWatcherOnGpuProcess", "MacAppCodeSignClone", "DevToolsAcceptDebuggingConnections",
        "AutofillAiWalletPrivatePasses", "SettingsGlowupJourneys", "AsyncLiveResize", "MemoryMeasurementInFreezingPolicy",
        "OptimizationGuideModelDownloading", "OptimizationGuideOnDeviceModel", "OptimizationHints", "OptimizationTargetPrediction",
        "HistoryEmbeddings", "SegmentationPlatform", "LensOverlay", "Compose", "TabOrganization", "ShoppingList",
        "BrowsingTopics", "InterestGroupStorage", "AttributionReportingCrossAppWeb", "ScalableFrameEviction", "TabHoverCardImages",
        "PartitionAllocLargeEmptySlotSpanRing", "PartitionAllocLargeThreadCacheSize", "PartitionAllocAdjustSizeWhenInForeground",
        "PrivacySandboxSettings4", "FedCm",
        "PwaNavigationCapturing",   // Ardia's macOS set: links never jump into an installed web app
        // Kite moves the native page between windows and tab containers. With a remote CALayerHost about one
        // tab switch in ten stayed white for good although Chromium had painted (ChromiumParitySelfTest's
        // freshTabs). Present the GPU's IOSurface in the local layer tree instead.
        "RemoteCoreAnimationAPI",
    ]

    static let addedDisabledFeatures: Set<String> = ["PwaNavigationCapturing"]
    static let addedEnabledFeatures: Set<String> = [
        "AlignWakeUps", "TimerSlackMac", "Canvas2dDeferredFlush",
        "InfiniteTabsFreezing", "CPUMeasurementInFreezingPolicy:freezing_visible_protection_time/0s",
    ]
    #if DEBUG
    /// `-KiteChromiumLegacySwitches YES`: the switches before Dec 21 (the preload benchmark's "before").
    static let legacySwitches = LaunchArguments.bool("KiteChromiumLegacySwitches")
    #endif

    static let jsFlags = ["--no-memory-reducer-limit-based", "--gc-memory-reducer-start-delay-ms=4000", "--memory-reducer-delay-ms=4000"]

    static let enabledFeatures = [
        "WebContentsDiscard", "BrowserInitiatedAutomaticPictureInPicture", "MacOcclusionForceShutoff",
        "HoldCompositorWhileOccluded:hold_for/120s", "V8ConcurrentSparkplug", "V8ConcurrentSparkplugHighPriorityThreads",
        "V8ConcurrentMaglevHighPriorityThreads", "V8ConcurrentMarkingHighPriorityThreads",
        "ImprovedStartupBestEffortDelay:StartupDelayStopOnLoadingTimedOut/true", "LazyKeyedServiceInstantiation",
        "DeferSpellcheckInitialization",
        // Ardia's macOS set: timers of background work wake together and late (fewer CPU wake-ups), canvas
        // drawing flushed once per frame.
        "AlignWakeUps", "TimerSlackMac", "Canvas2dDeferredFlush",
        // Hidden tabs freeze like WebKit's suspended ones: Chromium's freezing policy for every background tab
        // (Helium's and Ardia's default; Ardia's engine never freezes a page with a live connection), measured from
        // when it was hidden, not after a grace period of being visible.
        "InfiniteTabsFreezing", "CPUMeasurementInFreezingPolicy:freezing_visible_protection_time/0s",
    ]
}

/// The engine's delegate (ArdiaCoreEngineDelegate).
@MainActor
final class ChromiumEngineDelegate: NSObject {
    private let mode: EngineMode
    private let makeDelegate: @MainActor () -> NSApplicationDelegate
    private var appDelegate: NSApplicationDelegate?

    init(mode: EngineMode, makeDelegate: @escaping @MainActor () -> NSApplicationDelegate) {
        self.mode = mode
        self.makeDelegate = makeDelegate
    }

    private(set) var hasStarted = false
    var appFinishedLaunchingFirst = false
    var appFinishedLaunching = false

    @objc func engineDidStart() {
        hasStarted = true
        LaunchArguments.restoreDomainIfChanged()
        ChromiumBoot.failures = 0
        UserDefaults.standard.removeObject(forKey: ChromiumBoot.lastErrorKey)
        EngineMode.running = mode
        let delegate = makeDelegate()
        appDelegate = delegate
        NSApp.delegate = delegate
        NSApp.setActivationPolicy(AgentHeadless.requested || AppDelegate.isTestBackground ? .accessory : .regular)
        if let version = EngineBundle.bundledVersion { EngineStore.confirmLaunched(version) }
        ChromiumRuntime.shared.didStart()
        // First-run settings (including Performance mode) must be in place before building
        // the engine's scripts and configuring the profile.
        delegate.applicationWillFinishLaunching?(Notification(name: NSApplication.willFinishLaunchingNotification, object: NSApp))
        ChromiumBlocker.shared.start()                         // uBlock Origin with Kite's lists, before the first tab loads
        ChromiumBridge.shared.start(ChromiumRuntime.shared)    // Kite's page scripts, likewise
        ChromiumDownloads.shared.start()                       // downloads in Kite's list, into Kite's folder
        ChromiumPreload.start()                                // link presses, the profile's preloading per mode
        WebsiteDarkMode.applyToChromium()                      // forced dark mode, before the first tab paints
        ChromiumData.start()                                   // what was deleted while Chromium didn't run
        ChromiumPermissions.start()                            // the engine's site permissions follow Kite's
        ChromiumLogins.start(ChromiumRuntime.shared)           // the engine's own password manager off; WebKit's cookies over
        NSLog("Kite: Chromium started (AppKit finished launching \(appFinishedLaunchingFirst ? "before" : "after") the engine)")
        if appFinishedLaunchingFirst {
            delegate.applicationDidFinishLaunching?(Notification(name: NSApplication.didFinishLaunchingNotification, object: NSApp))
        } else {
            // AppKit finishes launching once the system's launch event arrives, which can take seconds (a loaded
            // Mac) or not come at all: Kite doesn't wait more than 2 s for it (AppDelegate runs it only once).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.appFinishedLaunching else { return }
                    NSLog("Kite: AppKit hadn't finished launching 2 s after Chromium started; Kite goes on")
                    self.appFinishedLaunching = true
                    delegate.applicationDidFinishLaunching?(Notification(name: NSApplication.didFinishLaunchingNotification, object: NSApp))
                }
            }
        }
    }

    @objc func engineWillShutDown() {}
    @objc func engineQuitCancelled() { KiteApplicationHooks.quitting = false }

    @objc(engineWindowForNewBrowserOfProfile:type:)
    func engineWindowForNewBrowser(ofProfile profile: AnyObject, type: String) -> AnyObject? {
        let isPrivate = ArdiaCore.cast(profile, to: ACProfile.self)?.offTheRecord ?? false
        return ChromiumRuntime.shared.windowDelegate.windowForNewBrowser(isPrivate: isPrivate)
    }

    /// The same from Ardia's engine after 0.2.53, which also says where the page wants the window.
    @objc(engineWindowForNewBrowserOfProfile:type:frame:)
    func engineWindowForNewBrowser(ofProfile profile: AnyObject, type: String, frame: NSRect) -> AnyObject? {
        engineWindowForNewBrowser(ofProfile: profile, type: type)
    }

    /// The engine calls its delegate without asking whether it has the method, and engines update by themselves: one
    /// that calls something this Kite doesn't know would end Kite. Such a call does nothing instead (nil, 0, false).
    override func forwardingTarget(for selector: Selector!) -> Any? {
        NSLog("Kite: the engine called \(NSStringFromSelector(selector)), which this Kite doesn't know")
        return UnknownEngineCalls.shared
    }

    @objc(engine:permissionRequest:tab:)
    func engine(_ engine: AnyObject, permissionRequest request: NSDictionary, tab: AnyObject) {
        ChromiumPermissions.request(request as? [String: Any] ?? [:], tab: tab)
    }

    @objc(engine:permissionRequestDismissed:)
    func engine(_ engine: AnyObject, permissionRequestDismissed requestId: String) { ChromiumPermissions.dismissed(requestId) }

    @objc(engine:extensionSidePanel:tab:)
    func engine(_ engine: AnyObject, extensionSidePanel panel: NSDictionary, tab: AnyObject) {}

    @objc(engine:extensionActionPopup:tab:)
    func engine(_ engine: AnyObject, extensionActionPopup popup: NSDictionary, tab: AnyObject) -> Bool { false }

    @objc(engine:extensionActionShortcut:tab:)
    func engine(_ engine: AnyObject, extensionActionShortcut shortcut: NSDictionary, tab: AnyObject) -> Bool { false }

    /// Kite's reserved shortcuts never reach a Chromium page (as for WebKit pages, KiteWebView).
    @objc(engineIsReservedKeyEvent:)
    func engineIsReservedKeyEvent(_ event: NSEvent) -> Bool { KiteWebView.isReservedShortcut(event) }

    @objc(engineIsReservedKey:unshiftedKey:modifiers:)
    func engineIsReservedKey(_ key: String, unshiftedKey: String, modifiers: UInt) -> Bool { false }

    @objc(engine:extensionInstallPrompt:profile:tab:)
    func engine(_ engine: AnyObject, extensionInstallPrompt prompt: NSDictionary, profile: AnyObject, tab: AnyObject?) {
        if let id = prompt["id"] as? String ?? prompt["requestId"] as? String {
            ArdiaCore.engineStatics?.resolveExtensionInstallPrompt?(id, accepted: false)
        }
    }

    @objc(engine:extensionInstallFailed:tab:)
    func engine(_ engine: AnyObject, extensionInstallFailed message: String, tab: AnyObject?) {}

    @objc(engine:deviceChooser:tab:)
    func engine(_ engine: AnyObject, deviceChooser chooser: NSDictionary, tab: AnyObject) {}

    @objc(engine:castDialog:tab:)
    func engine(_ engine: AnyObject, castDialog dialog: NSDictionary, tab: AnyObject) {}

    @objc(engine:castRoutes:profile:)
    func engine(_ engine: AnyObject, castRoutes routes: NSArray, profile: AnyObject) {}
}

/// Answers every message with nothing (ChromiumEngineDelegate.forwardingTarget).
private final class UnknownEngineCalls: NSObject {
    nonisolated(unsafe) static let shared = UnknownEngineCalls()

    override class func resolveInstanceMethod(_ selector: Selector!) -> Bool {
        let nothing: @convention(block) (AnyObject) -> UnsafeRawPointer? = { _ in nil }
        return class_addMethod(self, selector, imp_implementationWithBlock(nothing), "@@:")
    }
}

/// Kite's NSApplication behaviour (KiteApplication) on Chromium's NSApplication, and quitting through the engine.
@MainActor
enum KiteApplicationHooks {
    static var quitting = false
    private static var installed = false

    static func install() {
        guard !installed, let cls = NSClassFromString("BrowserCrApplication") else { return }
        installed = true
        let sendEvent = #selector(NSApplication.sendEvent(_:))
        var originalSend: IMP?
        originalSend = KiteSwizzle(cls, sendEvent, { (app: NSApplication, event: NSEvent) in
            KiteApplication.handle(event, in: app) { event in
                typealias Send = @convention(c) (NSApplication, Selector, NSEvent) -> Void
                if let imp = originalSend { unsafeBitCast(imp, to: Send.self)(app, sendEvent, event) }
            }
        } as @convention(block) (NSApplication, NSEvent) -> Void)

        let activate = NSSelectorFromString("_activateWithInfo:")
        var originalActivate: IMP?
        originalActivate = KiteSwizzle(cls, activate, { (app: NSApplication, info: NSDictionary?) in
            guard MainActor.assumeIsolated({ KiteApplication.allowsActivation(app) }) else { return }
            typealias Activate = @convention(c) (NSApplication, Selector, NSDictionary?) -> Void
            if let imp = originalActivate { unsafeBitCast(imp, to: Activate.self)(app, activate, info) }
        } as @convention(block) (NSApplication, NSDictionary?) -> Void)

        // ⌘Q and every other terminate: Kite's delegate decides (quit confirmation, saving), then the engine
        // quits (it closes its windows and profiles and returns from ChromeMain).
        let terminate = #selector(NSApplication.terminate(_:))
        _ = KiteSwizzle(cls, terminate, { (app: NSApplication, sender: AnyObject?) in
            MainActor.assumeIsolated { requestQuit(app) }
        } as @convention(block) (NSApplication, AnyObject?) -> Void)

        let reply = #selector(NSApplication.reply(toApplicationShouldTerminate:))
        _ = KiteSwizzle(cls, reply, { (app: NSApplication, shouldTerminate: Bool) in
            MainActor.assumeIsolated {
                if shouldTerminate { finishQuit(app) } else { quitting = false }
            }
        } as @convention(block) (NSApplication, Bool) -> Void)
    }

    private static func requestQuit(_ app: NSApplication) {
        guard !quitting else { return }
        quitting = true
        let answer = app.delegate?.applicationShouldTerminate?(app) ?? .terminateNow
        switch answer {
        case .terminateNow: finishQuit(app)
        case .terminateCancel: quitting = false
        case .terminateLater: break   // the delegate calls reply(toApplicationShouldTerminate:)
        @unknown default: finishQuit(app)
        }
    }

    private static func finishQuit(_ app: NSApplication) {
        let note = Notification(name: NSApplication.willTerminateNotification, object: app)
        app.delegate?.applicationWillTerminate?(note)
        NotificationCenter.default.post(note)
        ChromiumRuntime.shared.engine?.quit?()
    }
}
