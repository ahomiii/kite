import AppKit
import WebKit

// Adapted from Thunder's holder window in Personal/AddressEditing.swift.
// The window that owns a full-screen Space is confined below the camera housing.
// A borderless child can use the whole display while the parent owns the Space.
// Leaving a 1 pt hairline at the physical top bezel keeps macOS's Menubar hit-testable
// immediately, while local + global mouse monitors and latched edge states lower the
// child to `.normal` for smooth menu bar and Dock reveals.
@MainActor
final class EdgeFullScreen: NSObject, NSWindowDelegate {
    static let key = "edgeFullScreen"
    static let coverLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
    static let topTriggerBand: CGFloat = 4
    static let dockTriggerBand: CGFloat = 3

    enum DockEdge: String { case bottom, left, right }

    private weak var browser: BrowserWindow?
    private let holder: NSWindow
    let originalFrame: NSRect
    private let style: NSWindow.StyleMask
    private let behavior: NSWindow.CollectionBehavior
    private let level: NSWindow.Level
    private let shadow: Bool
    private let movable: Bool
    private let mouseMoved: Bool
    private var buttons: [NSButton] = []
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var pendingGlobalUpdate = false
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var graceTimer: Timer?
    private var pollTimer: Timer?
    private var spaceActivationTimer: Timer?
    private var dockEdge: DockEdge = .bottom
    private var dockHold: CGFloat = 140
    private var wasOnActiveSpace = false
    private var awaitingSpaceActivation = false
    private var didRecheckDeactivation = false
    private var cachedOtherAppOnDisplay: (checkedAt: CFTimeInterval, value: Bool)?
    /// Web views whose occlusion detection is suppressed while `browser` owns the active
    /// full-screen Space, so transient system overlays (Menubar, Notification Center, Dock)
    /// and `25 <-> 0` level transitions never cause WebKit to freeze rendering while audio plays.
    private let occlusionSuppressed = NSHashTable<WKWebView>.weakObjects()
    private(set) var ignoresWebViewOcclusion = false
    private(set) var menuLatch = false
    private(set) var dockLatch = false
    private(set) var menuTracking = false
    private(set) var covering = false
    private var exitRequested = false
    private var exiting = false

    /// Unobstructed frame of the macOS Full-Screen Space owned by `holder`
    /// (already excludes any camera housing and matches any Split View tile).
    var spaceFrame: NSRect { holder.frame }
    /// The Space is the holder's: its borderless child can be told of it a moment later.
    var isOnActiveSpace: Bool { covering && holder.isOnActiveSpace }

    // AppKit exposes the unobscured areas on either side, not a cutout type.
    // Treat a compact camera island (up to three times its height) separately.
    static func allowsHorizontal(topInset: CGFloat, gap: CGFloat?) -> Bool {
        guard topInset > 0 else { return true }
        guard let gap, gap > 0 else { return false }
        return gap <= 3 * topInset
    }

    static func allowsHorizontal(on screen: NSScreen?) -> Bool {
        guard let screen else { return false }
        let gap = screen.auxiliaryTopLeftArea.flatMap { left in
            screen.auxiliaryTopRightArea.map { $0.minX - left.maxX }
        }
        return allowsHorizontal(topInset: screen.safeAreaInsets.top, gap: gap)
    }

    static func available(on screen: NSScreen?) -> Bool {
        Preferences.shared.interface == .arc || allowsHorizontal(on: screen)
    }

    /// Leave 1 pt at the very top bezel so macOS starts menu-bar reveal immediately
    /// when the pointer hits the top edge, without clipping any sidebar or page chrome.
    static func coverFrame(for screenFrame: NSRect) -> NSRect {
        NSRect(x: screenFrame.minX, y: screenFrame.minY,
               width: screenFrame.width, height: max(1, screenFrame.height - 1))
    }

    init(_ window: BrowserWindow) {
        browser = window
        originalFrame = window.frame
        style = window.styleMask
        behavior = window.collectionBehavior
        level = window.level
        shadow = window.hasShadow
        movable = window.isMovable
        mouseMoved = window.acceptsMouseMovedEvents
        holder = NSWindow(contentRect: window.frame, styleMask: [.borderless, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        holder.isReleasedWhenClosed = false
        holder.isExcludedFromWindowsMenu = true
        holder.title = "Kite"
        holder.backgroundColor = .black
        holder.collectionBehavior = .fullScreenPrimary
        holder.delegate = self
    }

    func enter() {
        holder.orderFront(nil)
        holder.toggleFullScreen(nil)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let screen = holder.screen else { finish(); return }
        guard Self.available(on: screen) else { finish(); return }
        cover(screen.frame)
        if exitRequested {
            DispatchQueue.main.async { [weak self] in self?.requestExit() }
        }
    }

    func cover(_ frame: NSRect) {
        guard let window = browser, window.edgeFullScreen === self, !covering else { return }
        covering = true
        readDockConfig()
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        let focus = window.firstResponder
        window.styleMask = .borderless
        window.collectionBehavior = .fullScreenAuxiliary
        window.hasShadow = false
        window.isMovable = false
        window.setFrame(Self.coverFrame(for: frame), display: true)
        window.contentView?.needsLayout = true
        if !AppDelegate.isBackground {
            window.acceptsMouseMovedEvents = true
            holder.ignoresMouseEvents = true
            holder.addChildWindow(window, ordered: .above)
            window.makeKeyAndOrderFront(nil)
            wasOnActiveSpace = window.isOnActiveSpace || holder.isOnActiveSpace
            installObservers(for: window)
            if wasOnActiveSpace { installMouseMonitors() }
            updateLevel(click: false)
        } else {
            window.level = .normal
        }
        window.makeFirstResponder(focus)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard covering, !exiting, let screen = holder.screen else { return }
        guard Self.available(on: screen) else { requestExit(); return }
        readDockConfig()
        browser?.setFrame(Self.coverFrame(for: screen.frame), display: true)
        updateLevel(click: false)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if covering && !exiting {
            browser?.makeKey()
            updateLevel(click: false)
        }
    }

    func requestExit() {
        guard !exiting, browser?.edgeFullScreen === self else { return }
        exitRequested = true
        if covering {
            guard holder.styleMask.contains(.fullScreen) else { finish(); return }
            holder.toggleFullScreen(nil)
        }
        // AppKit sometimes ignores a second toggle during a Space transition.
        DispatchQueue.main.asyncAfter(deadline: .now() + (covering ? 2 : 6)) { [weak self] in
            guard let self, !self.exiting else { return }
            self.finish()
        }
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        exiting = true
        removeMonitorsAndObservers()
        restoreWebViewOcclusion()
        if let window = browser { applyLevel(.normal, to: window, refresh: false) }
        PageFullscreen.shared.exit(in: browser)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { finish() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { finish() }
    func windowDidExitFullScreen(_ notification: Notification) { finish() }

    func finish(closing: Bool = false) {
        removeMonitorsAndObservers()
        restoreWebViewOcclusion()
        holder.ignoresMouseEvents = false
        guard let window = browser, window.edgeFullScreen === self else {
            Self.syncPresentation()
            return
        }
        holder.delegate = nil
        window.edgeFullScreen = nil
        if window.parent === holder { holder.removeChildWindow(window) }
        holder.close()
        guard covering else {
            Self.syncPresentation()
            return
        }
        covering = false
        menuLatch = false
        dockLatch = false
        menuTracking = false
        wasOnActiveSpace = false
        awaitingSpaceActivation = false
        didRecheckDeactivation = false
        buttons.forEach { $0.removeFromSuperview() }
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
        let focus = window.firstResponder
        window.level = level
        window.styleMask = style
        window.collectionBehavior = behavior
        window.hasShadow = shadow
        window.isMovable = movable
        window.acceptsMouseMovedEvents = mouseMoved
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.setFrame(originalFrame, display: true)
        window.contentView?.needsLayout = true
        window.layoutTrafficLights()
        if !closing && window.isVisible && !AppDelegate.isBackground { window.makeKeyAndOrderFront(nil) }
        window.makeFirstResponder(focus)
        Self.syncPresentation()
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
    }

    // MARK: Presentation & Edge Reveal State Machine

    /// Coordinates `NSApp.presentationOptions` for non-Space `PageFullscreen` and
    /// re-evaluates any active `EdgeFullScreen` child window level.
    static func syncPresentation() {
        guard !AppDelegate.isBackground else { return }
        for window in NSApp.windows {
            if let edge = (window as? BrowserWindow)?.edgeFullScreen, edge.covering {
                edge.updateLevel(click: false)
            }
        }
        guard !NSApp.currentSystemPresentationOptions.contains(.fullScreen) else { return }
        let desired: NSApplication.PresentationOptions = PageFullscreen.shared.hidesSystemChrome
            ? [.hideMenuBar, .hideDock] : []
        if NSApp.presentationOptions != desired {
            NSApp.presentationOptions = desired
        }
    }

    /// Pure edge-latch transition helper (also exercised directly by `SettingsSelfTest`).
    static func evaluateEdgeState(
        pointer: NSPoint,
        screenFrame: NSRect,
        topInset: CGFloat,
        dockEdge: DockEdge,
        dockHold: CGFloat,
        menuTracking: Bool,
        wasMenuLatched: Bool,
        wasDockLatched: Bool
    ) -> (menuLatched: Bool, dockLatched: Bool) {
        let onScreenX = pointer.x >= screenFrame.minX && pointer.x <= screenFrame.maxX
        let onScreenY = pointer.y >= screenFrame.minY && pointer.y <= screenFrame.maxY
        let onScreen = onScreenX && onScreenY

        let topHold = max(topInset, 33) + 14
        let inTopTrigger = onScreen && pointer.y >= screenFrame.maxY - topTriggerBand
        let inTopHold = onScreen && pointer.y >= screenFrame.maxY - topHold
        let nextMenu = menuTracking || inTopTrigger || (wasMenuLatched && inTopHold)

        let inDockTrigger: Bool
        let inDockHold: Bool
        switch dockEdge {
        case .bottom:
            inDockTrigger = onScreen && pointer.y <= screenFrame.minY + dockTriggerBand
            inDockHold = onScreen && pointer.y <= screenFrame.minY + dockHold
        case .left:
            inDockTrigger = onScreen && pointer.x <= screenFrame.minX + dockTriggerBand
            inDockHold = onScreen && pointer.x <= screenFrame.minX + dockHold
        case .right:
            inDockTrigger = onScreen && pointer.x >= screenFrame.maxX - dockTriggerBand
            inDockHold = onScreen && pointer.x >= screenFrame.maxX - dockHold
        }
        let nextDock = inDockTrigger || (wasDockLatched && inDockHold)
        return (nextMenu, nextDock)
    }

    /// Pure window-level policy (also exercised directly by `SettingsSelfTest`).
    ///
    /// While the window lives in an inactive full-screen Space (`!onActiveSpace`), keep
    /// `coverLevel` armed (unless a sheet or page fullscreen sits above it in that Space)
    /// so macOS's Space-switch animation composites the top menu-bar strip edge-to-edge
    /// from frame 1 instead of hiding it behind the black menubar backdrop until activation.
    static func shouldSuspendCover(
        onActiveSpace: Bool,
        appActive: Bool,
        windowIsKey: Bool,
        windowIsMain: Bool,
        keyWindowAboveCover: Bool,
        otherAppOnDisplay: Bool,
        hasSheet: Bool,
        hasModal: Bool,
        pageFullscreenPresenting: Bool,
        awaitingSpaceActivation: Bool,
        passkeyPresenting: Bool = false,
        screenshotOverlay: Bool = false
    ) -> Bool {
        if hasSheet || pageFullscreenPresenting || passkeyPresenting { return true }
        guard onActiveSpace else { return false }
        if hasModal || screenshotOverlay { return true }
        if awaitingSpaceActivation { return false }
        if !appActive { return otherAppOnDisplay }
        return !(windowIsKey || (windowIsMain && keyWindowAboveCover))
    }

    /// True when the active non-Kite app (or a system overlay such as Spotlight,
    /// Control Center, Notification Center, or Screenshot markup/toolbar) has an
    /// on-screen window at or below `coverLevel` overlapping `screen`. Returns false
    /// while another app is on a different Space (e.g. during a Cmd+Tab Space
    /// transition) or another display.
    private static let overlayOwners: Set<String> = [
        "Spotlight", "Control Center", "Notification Center", "Siri",
    ]

    private func otherAppWindowOnScreen(_ screen: NSScreen) -> Bool {
        guard let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        let displayBounds = CGDisplayBounds(display.uint32Value)
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let maxLayer = Self.coverLevel.rawValue
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != selfPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer >= 0, layer <= maxLayer,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 2, rect.height >= 2,
                  (layer < maxLayer || rect.height > 44),
                  displayBounds.intersects(rect) else { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            if pid == frontPID || Self.overlayOwners.contains(owner) {
                return true
            }
            // Screenshot keeps an idle full-display placeholder at layer 24; only
            // non-full-screen Screenshot windows (markup editor, toolbar) count here.
            if owner == "Screenshot",
               rect.width < displayBounds.width * 0.9 || rect.height < displayBounds.height * 0.9 {
                return true
            }
        }
        return false
    }

    func updateLevel(click: Bool) {
        guard covering, !exiting, !AppDelegate.isBackground,
              let window = browser, let screen = holder.screen ?? window.screen else { return }

        let onActiveSpace = window.isOnActiveSpace || holder.isOnActiveSpace
        let keyWindowAboveCover = (NSApp.keyWindow?.level.rawValue ?? 0) > Self.coverLevel.rawValue
        let hasActiveFocus = NSApp.isActive && (window.isKeyWindow || (window.isMainWindow && keyWindowAboveCover))

        if onActiveSpace != wasOnActiveSpace {
            cachedOtherAppOnDisplay = nil
        }
        if !wasOnActiveSpace && onActiveSpace && !hasActiveFocus {
            beginSpaceActivationGrace()
        } else if !onActiveSpace || hasActiveFocus {
            cancelSpaceActivation()
        }
        if !onActiveSpace || NSApp.isActive {
            didRecheckDeactivation = false
            cachedOtherAppOnDisplay = nil
        }
        wasOnActiveSpace = onActiveSpace

        if onActiveSpace {
            installMouseMonitors()
            ScreenshotThumbnail.shared.follow(window) { [weak self] in self?.updateLevel(click: false) }
        } else {
            removeMouseMonitors()
            ScreenshotThumbnail.shared.unfollow(window)
        }

        let pageFullscreenPresenting = PageFullscreen.shared.isVisuallyPresenting(in: window)
        syncWebViewOcclusion(for: window, onActiveSpace: onActiveSpace, pageFullscreenPresenting: pageFullscreenPresenting)

        let screenshotActive = onActiveSpace && ScreenshotThumbnail.shared.isShowing(over: window)

        let otherAppOnDisplay: Bool
        if onActiveSpace && !NSApp.isActive && !awaitingSpaceActivation {
            let now = CACurrentMediaTime()
            if !click, let cached = cachedOtherAppOnDisplay, now - cached.checkedAt < 0.15 {
                otherAppOnDisplay = cached.value
            } else {
                let value = otherAppWindowOnScreen(screen)
                cachedOtherAppOnDisplay = (now, value)
                otherAppOnDisplay = value
            }
        } else {
            otherAppOnDisplay = false
        }

        // If another app just activated on this Space without having ordered its window
        // in yet (e.g. Spotlight or Raycast opening), recheck once shortly afterwards.
        if onActiveSpace && !NSApp.isActive && !awaitingSpaceActivation && !otherAppOnDisplay
            && !didRecheckDeactivation && spaceActivationTimer == nil {
            didRecheckDeactivation = true
            scheduleDeactivationRecheck()
        }

        let suspended = Self.shouldSuspendCover(
            onActiveSpace: onActiveSpace,
            appActive: NSApp.isActive,
            windowIsKey: window.isKeyWindow,
            windowIsMain: window.isMainWindow,
            keyWindowAboveCover: keyWindowAboveCover,
            otherAppOnDisplay: otherAppOnDisplay,
            hasSheet: window.attachedSheet != nil,
            hasModal: NSApp.modalWindow != nil,
            pageFullscreenPresenting: pageFullscreenPresenting,
            awaitingSpaceActivation: awaitingSpaceActivation,
            passkeyPresenting: PasskeyRelay.shared.isActive,
            screenshotOverlay: screenshotActive
        )

        if suspended {
            cancelGrace()
            if !menuLatch && !dockLatch { stopPollTimer() }
            applyLevel(.normal, to: window)
            return
        }

        // Off-Space: ignore pointer movements on other Spaces (such as hovering the Desktop's
        // menu bar or Dock) and keep coverLevel armed so swiping back animates edge-to-edge.
        if !onActiveSpace {
            cancelGrace()
            menuLatch = false
            dockLatch = false
            menuTracking = false
            stopPollTimer()
            applyLevel(Self.coverLevel, to: window, refresh: false)
            return
        }

        let topInset = max(screen.safeAreaInsets.top, NSApp.mainMenu?.menuBarHeight ?? 33)
        let pointer = NSEvent.mouseLocation
        let next = Self.evaluateEdgeState(
            pointer: pointer,
            screenFrame: screen.frame,
            topInset: topInset,
            dockEdge: dockEdge,
            dockHold: dockHold,
            menuTracking: menuTracking,
            wasMenuLatched: menuLatch,
            wasDockLatched: dockLatch
        )

        if next.menuLatched || next.dockLatched {
            cancelGrace()
            menuLatch = next.menuLatched
            dockLatch = next.dockLatched
            ensurePollTimer()
            applyLevel(.normal, to: window)
            return
        }

        // Pointer left the reveal zone and menu tracking ended.
        if menuLatch || dockLatch {
            if click {
                cancelGrace()
                menuLatch = false
                dockLatch = false
                stopPollTimer()
                applyLevel(Self.coverLevel, to: window)
            } else if graceTimer == nil {
                // Let the native menu bar / Dock slide-out animation finish before re-covering.
                let timer = Timer(timeInterval: 0.22, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.graceTimer = nil
                        self.menuLatch = false
                        self.dockLatch = false
                        self.stopPollTimer()
                        self.updateLevel(click: false)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                graceTimer = timer
            }
            return
        }

        stopPollTimer()
        applyLevel(Self.coverLevel, to: window)
    }

    // MARK: Occlusion & Compositor Protection

    /// Pure occlusion policy (also exercised by `SettingsSelfTest`): while `browser` covers
    /// its own active full-screen Space, no other app can occlude it — only transient system
    /// overlays (Menubar, Notification Center, Dock, Control Center) or `holder` sit near it.
    /// Suppressing WebKit's occlusion detection while active prevents SkyLight's spurious
    /// occlusion flips on `.borderless` `.fullScreenAuxiliary` windows from freezing page/video
    /// rendering while audio continues. Off-Space, occlusion detection is restored so WebKit
    /// suspends rendering normally for battery life.
    static func shouldIgnoreOcclusion(
        covering: Bool,
        exiting: Bool,
        onActiveSpace: Bool,
        miniaturized: Bool,
        pageFullscreenPresenting: Bool
    ) -> Bool {
        covering && !exiting && onActiveSpace && !miniaturized && !pageFullscreenPresenting
    }

    private static let occlusionGetterSelector = NSSelectorFromString("_windowOcclusionDetectionEnabled")
    private static let occlusionSetterSelector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
    private static let occlusionGetterIMP: IMP? = class_getInstanceMethod(WKWebView.self, occlusionGetterSelector).map(method_getImplementation)
    private static let occlusionSetterIMP: IMP? = class_getInstanceMethod(WKWebView.self, occlusionSetterSelector).map(method_getImplementation)

    private static func isOcclusionDetectionEnabled(_ webView: WKWebView) -> Bool? {
        guard let imp = occlusionGetterIMP else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(imp, to: Getter.self)(webView, occlusionGetterSelector)
    }

    private static func setOcclusionDetectionEnabled(_ enabled: Bool, on webView: WKWebView) {
        guard let imp = occlusionSetterIMP else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Setter.self)(webView, occlusionSetterSelector, enabled)
    }

    /// Called from `KiteWebView.viewDidMoveToWindow()` so newly shown tabs or split panes
    /// inherit the active full-screen Space's occlusion protection and restore it on detach.
    static func webViewDidMoveToWindow(_ webView: WKWebView) {
        if let window = webView.window as? BrowserWindow,
           let edge = window.edgeFullScreen, edge.ignoresWebViewOcclusion {
            edge.suppressOcclusion(for: webView, window: window)
            return
        }
        for window in NSApp.windows {
            if let edge = (window as? BrowserWindow)?.edgeFullScreen, edge.occlusionSuppressed.contains(webView) {
                edge.restoreOcclusion(for: webView)
            }
        }
    }

    func syncWebViewOcclusion(for window: BrowserWindow, onActiveSpace: Bool, pageFullscreenPresenting: Bool, nudgeIfOccluded: Bool = false) {
        let shouldIgnore = Self.shouldIgnoreOcclusion(
            covering: covering,
            exiting: exiting,
            onActiveSpace: onActiveSpace,
            miniaturized: window.isMiniaturized,
            pageFullscreenPresenting: pageFullscreenPresenting
        )
        ignoresWebViewOcclusion = shouldIgnore
        guard shouldIgnore else {
            restoreWebViewOcclusion()
            return
        }
        guard let content = window.contentView else { return }
        forEachWebView(in: content) { webView in
            self.suppressOcclusion(for: webView, window: window, nudgeIfOccluded: nudgeIfOccluded)
        }
    }

    private func suppressOcclusion(for webView: WKWebView, window: BrowserWindow, nudgeIfOccluded: Bool = false) {
        if !occlusionSuppressed.contains(webView) {
            guard Self.isOcclusionDetectionEnabled(webView) == true else { return }
            Self.setOcclusionDetectionEnabled(false, on: webView)
            occlusionSuppressed.add(webView)
            // If SkyLight already reported this window occluded before we suppressed detection,
            // nudge visibility once so WebKit immediately resumes visual commits.
            if !window.occlusionState.contains(.visible), !webView.isHidden {
                webView.isHidden = true
                webView.isHidden = false
            }
        } else if nudgeIfOccluded, !window.occlusionState.contains(.visible), !webView.isHidden {
            // Spurious occlusion transition while covering the active Space: ensure WebKit
            // stays visibly active and re-commits its remote layer tree.
            webView.isHidden = true
            webView.isHidden = false
        }
    }

    private func restoreOcclusion(for webView: WKWebView) {
        guard occlusionSuppressed.contains(webView) else { return }
        occlusionSuppressed.remove(webView)
        Self.setOcclusionDetectionEnabled(true, on: webView)
    }

    func restoreWebViewOcclusion() {
        ignoresWebViewOcclusion = false
        let tracked = occlusionSuppressed.allObjects
        occlusionSuppressed.removeAllObjects()
        for webView in tracked {
            Self.setOcclusionDetectionEnabled(true, on: webView)
        }
    }

    private func forEachWebView(in view: NSView, _ body: (WKWebView) -> Void) {
        if let webView = view as? WKWebView {
            body(webView)
            return
        }
        for subview in view.subviews {
            forEachWebView(in: subview, body)
        }
    }

    /// Centralizes `coverLevel <-> .normal` transitions so `browser` never slips below `holder`
    /// at `.normal` level and Core Animation / WindowServer re-commits the remote layer tree
    /// cleanly after crossing the menu-bar band.
    private func applyLevel(_ target: NSWindow.Level, to window: BrowserWindow, refresh: Bool = true) {
        guard window.level != target else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.level = target
        if target == .normal, window.parent === holder {
            window.order(.above, relativeTo: holder.windowNumber)
        }
        CATransaction.commit()
        guard refresh else { return }
        scheduleCompositorRefresh(for: window)
    }

    private func scheduleCompositorRefresh(for window: BrowserWindow) {
        DispatchQueue.main.async { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, self.covering, !self.exiting, let window, window.edgeFullScreen === self else { return }
                let onActiveSpace = window.isOnActiveSpace || self.holder.isOnActiveSpace
                guard onActiveSpace else { return }
                let pageFS = PageFullscreen.shared.isVisuallyPresenting(in: window)
                self.syncWebViewOcclusion(for: window, onActiveSpace: true, pageFullscreenPresenting: pageFS)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                window.contentView?.layer?.setNeedsLayout()
                CATransaction.commit()
                window.viewsNeedDisplay = true
            }
        }
    }

    private func cancelGrace() {
        graceTimer?.invalidate()
        graceTimer = nil
    }

    private func beginSpaceActivationGrace() {
        awaitingSpaceActivation = true
        spaceActivationTimer?.invalidate()
        let timer = Timer(timeInterval: 0.30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.spaceActivationTimer = nil
                self.awaitingSpaceActivation = false
                self.updateLevel(click: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        spaceActivationTimer = timer
    }

    private func scheduleDeactivationRecheck() {
        let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.spaceActivationTimer = nil
                self.updateLevel(click: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        spaceActivationTimer = timer
    }

    private func cancelSpaceActivation() {
        awaitingSpaceActivation = false
        spaceActivationTimer?.invalidate()
        spaceActivationTimer = nil
    }

    private func ensurePollTimer() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateLevel(click: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func readDockConfig() {
        let dock = UserDefaults(suiteName: "com.apple.dock")
        let orient = (dock?.string(forKey: "orientation") ?? "bottom").lowercased()
        dockEdge = DockEdge(rawValue: orient) ?? .bottom
        let tile = CGFloat(dock?.double(forKey: "tilesize") ?? 64)
        dockHold = max(tile + 40, 120)
    }

    private func installMouseMonitors() {
        guard localMonitor == nil, globalMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                self?.updateLevel(click: event.type == .leftMouseDown)
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let isClick = event.type == .leftMouseDown
            MainActor.assumeIsolated {
                guard let self else { return }
                if isClick {
                    self.pendingGlobalUpdate = false
                    self.updateLevel(click: true)
                    return
                }
                guard !self.pendingGlobalUpdate else { return }
                self.pendingGlobalUpdate = true
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.pendingGlobalUpdate else { return }
                        self.pendingGlobalUpdate = false
                        self.updateLevel(click: false)
                    }
                }
            }
        }
    }

    private func removeMouseMonitors() {
        pendingGlobalUpdate = false
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
    }

    private func installObservers(for window: BrowserWindow) {
        removeMonitorsAndObservers()
        let center = NotificationCenter.default
        let levelEvents: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didResignMainNotification,
            NSWindow.willBeginSheetNotification,
            NSWindow.didEndSheetNotification,
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
        ]
        for name in levelEvents {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.cachedOtherAppOnDisplay = nil
                    self?.updateLevel(click: false)
                }
            })
        }
        // SkyLight can transiently flip occlusionState when Notification Center or the Menubar
        // overlays a borderless fullScreenAuxiliary window. Re-assert visibility immediately.
        for observedWindow in [window as NSWindow, holder] {
            observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: observedWindow, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.covering, !self.exiting, let browser = self.browser else { return }
                    let onActiveSpace = browser.isOnActiveSpace || self.holder.isOnActiveSpace
                    let pageFS = PageFullscreen.shared.isVisuallyPresenting(in: browser)
                    self.syncWebViewOcclusion(for: browser, onActiveSpace: onActiveSpace, pageFullscreenPresenting: pageFS, nudgeIfOccluded: true)
                    if onActiveSpace {
                        self.scheduleCompositorRefresh(for: browser)
                    }
                }
            })
        }
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.covering, !self.exiting, let screen = self.holder.screen else { return }
                guard Self.available(on: screen) else { self.requestExit(); return }
                self.readDockConfig()
                let target = Self.coverFrame(for: screen.frame)
                if self.browser?.frame != target { self.browser?.setFrame(target, display: true) }
                self.updateLevel(click: false)
            }
        })
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? NSMenu) === NSApp.mainMenu else { return }
                self.menuTracking = true
                self.updateLevel(click: false)
            }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? NSMenu) === NSApp.mainMenu else { return }
                self.menuTracking = false
                self.updateLevel(click: false)
            }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedOtherAppOnDisplay = nil
                self?.updateLevel(click: false)
            }
        })
    }

    private func removeMonitorsAndObservers() {
        cancelGrace()
        stopPollTimer()
        cancelSpaceActivation()
        cachedOtherAppOnDisplay = nil
        removeMouseMonitors()
        if let browser { ScreenshotThumbnail.shared.unfollow(browser) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
    }

    // A borderless child has no title bar. Keep an exit button in both layouts.
    func placeButtons(in view: NSView, centerY: CGFloat) {
        guard covering else { return }
        if buttons.isEmpty {
            for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = NSWindow.standardWindowButton(type, for: style) else { continue }
                button.target = self
                button.isEnabled = type != .miniaturizeButton
                button.action = type == .closeButton ? #selector(closeBrowser) : #selector(leave)
                if type == .zoomButton { button.setAccessibilityLabel("Exit Full Screen") }
                buttons.append(button)
            }
        }
        for (i, button) in buttons.enumerated() {
            if button.superview !== view { view.addSubview(button) }
            button.setFrameOrigin(NSPoint(x: 20 + CGFloat(i) * 23 - button.frame.width / 2,
                                          y: centerY - button.frame.height / 2))
        }
    }

    @objc private func leave() { browser?.toggleFullScreen(nil) }
    @objc private func closeBrowser() { browser?.performClose(nil) }
}
