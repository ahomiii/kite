import AppKit
import WebKit

extension NSWindow {
    /// True when the window owns or occupies a dedicated macOS full-screen Space.
    var inFullScreenSpace: Bool {
        styleMask.contains(.fullScreen) || (self as? BrowserWindow)?.edgeFullScreen?.covering == true
    }

    /// Native full-screen Space or edge-to-edge full screen.
    var isFullScreenPresentation: Bool { inFullScreenSpace }
}

/// Borderless-looking window whose traffic lights the chrome can move (into
/// Brave's tab strip or Arc's sidebar) or hide.
final class BrowserWindow: NSWindow {
    var edgeFullScreen: EdgeFullScreen?
    // Background test mode and agents' headless windows stay off-screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        AppDelegate.isBackground || edgeFullScreen?.covering == true || AgentHeadless.isHiddenWindow(self) ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    /// Hidden windows (test mode, agents' windows) never touch a display: a frame
    /// that would show any part of the window is moved past the right edge of all
    /// screens (keeping its size and its offset to other windows).
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(Self.hiddenSafe(frameRect, for: self), display: flag)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(Self.hiddenSafe(NSRect(origin: point, size: frame.size), for: self).origin)
    }

    static func hiddenSafe(_ rect: NSRect, for window: NSWindow) -> NSRect {
        guard AppDelegate.isTestBackground || AgentHeadless.isHiddenWindow(window), !AgentHeadless.capturable else { return rect }
        let screens = NSScreen.screens.map(\.frame)
        let all = screens.reduce(NSRect.zero) { $0.union($1) }
        guard screens.contains(where: { $0.intersects(rect.insetBy(dx: -24, dy: -24)) }) else { return rect }
        return rect.offsetBy(dx: all.maxX + AgentHeadless.offscreenDistance - min(rect.minX, all.minX), dy: 0)
    }

    // Agents' off-screen headless windows count as key for WebKit (page focus, :hover).
    override var isKeyWindow: Bool { super.isKeyWindow || AgentHeadless.actsAsKey(self) }

    /// …but AppKit never makes one the key window: the user's keystrokes would go to a
    /// window nobody sees (AppKit picks the next window to make key when one closes or
    /// Kite becomes active, and an agent's window is ordered in on every Space).
    override var canBecomeKey: Bool { !AgentHeadless.isHiddenWindow(self) && (edgeFullScreen?.covering == true || super.canBecomeKey) }
    override var canBecomeMain: Bool { !AgentHeadless.isHiddenWindow(self) && (edgeFullScreen?.covering == true || super.canBecomeMain) }

    // MARK: Sheets nobody can see

    /// Sheets on windows nobody sees (self-tests, agents' windows) never start an AppKit
    /// modal session: on macOS 26+ a modal NSAlert activates the app (a Space switch and
    /// the user's keyboard). The sheet is kept, unshown, as the attached sheet; its
    /// buttons and `endSheet` end it as usual.
    private var heldSheet: (sheet: NSWindow, handler: ((NSApplication.ModalResponse) -> Void)?)?
    private var holdsSheets: Bool { AppDelegate.isTestBackground || AgentHeadless.isHiddenWindow(self) }
    /// Agent page dialogs on hidden windows: the agent answers them (AgentDialog).
    static let agentDialogIdentifier = NSUserInterfaceItemIdentifier("kite.agentDialog")

    override func beginSheet(_ sheet: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        guard holdsSheets else { super.beginSheet(sheet, completionHandler: handler); return }
        hold(sheet, handler)
    }

    override func beginCriticalSheet(_ sheet: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        guard holdsSheets else { super.beginCriticalSheet(sheet, completionHandler: handler); return }
        hold(sheet, handler)
    }

    override var attachedSheet: NSWindow? { heldSheet?.sheet ?? super.attachedSheet }

    override func endSheet(_ sheet: NSWindow) { endSheet(sheet, returnCode: .stop) }

    override func endSheet(_ sheet: NSWindow, returnCode: NSApplication.ModalResponse) {
        guard let held = heldSheet, held.sheet === sheet else { super.endSheet(sheet, returnCode: returnCode); return }
        heldSheet = nil
        DispatchQueue.main.async { held.handler?(returnCode) }
    }

    private func hold(_ sheet: NSWindow, _ handler: ((NSApplication.ModalResponse) -> Void)?) {
        if let held = heldSheet { endSheet(held.sheet, returnCode: .abort) }
        heldSheet = (sheet, handler)
        // NSAlert's buttons end its modal session; without one they end the held sheet.
        let buttons = (sheet.delegate as? NSAlert)?.buttons ?? []
        for button in buttons {
            button.target = self
            button.action = #selector(heldSheetButton(_:))
        }
        // Nobody sees an agent's window: other prompts there are declined (the agent
        // answers its page's dialogs itself).
        if !AppDelegate.isTestBackground, sheet.identifier != Self.agentDialogIdentifier {
            DispatchQueue.main.async { [weak self, weak sheet] in
                if let self, let sheet { self.endSheet(sheet, returnCode: .abort) }
            }
        }
    }

    @objc private func heldSheetButton(_ sender: NSButton) {
        guard let sheet = heldSheet?.sheet else { return }
        let index = (sheet.delegate as? NSAlert)?.buttons.firstIndex(of: sender) ?? 0
        endSheet(sheet, returnCode: NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
    }

    /// A page becoming first responder keeps its own focused element unless Tab moved the
    /// focus into it (KeyboardFocus.selectionDirection).
    override var keyViewSelectionDirection: NSWindow.SelectionDirection {
        KeyboardFocus.selectionDirection(super.keyViewSelectionDirection)
    }

    #if DEBUG
    /// The real-launch probe's normal Kite must not take over the user's screen (a new
    /// Space): macOS full screen is recorded instead (App/RealLaunchProbe.swift).
    static var backgroundFullScreenRequests = 0
    #endif
    override func toggleFullScreen(_ sender: Any?) {
        if PageFullscreen.shared.exit(in: self, waitForPage: true) { return }
        // An agent's window never goes full screen (a Space of its own on the user's screen).
        if AgentHeadless.isHiddenWindow(self) { return }
        if let edgeFullScreen { edgeFullScreen.requestExit(); return }
        #if DEBUG
        if RealLaunchProbe.isRunning { RealLaunchProbe.systemFullScreenRequests += 1; return }
        // Background self-tests never take a window into macOS full screen (a new Space on the
        // owner's screen); recorded instead.
        if AppDelegate.isTestBackground { Self.backgroundFullScreenRequests += 1; return }
        #endif
        if !styleMask.contains(.fullScreen), UserDefaults.standard.bool(forKey: EdgeFullScreen.key),
           EdgeFullScreen.available(on: screen) {
            edgeFullScreen = EdgeFullScreen(self)
            edgeFullScreen?.enter()
            return
        }
        super.toggleFullScreen(sender)
    }

    // AppKit rejects performClose on a borderless window, including the last tab's ⌘W.
    override func performClose(_ sender: Any?) {
        edgeFullScreen?.finish(closing: true)
        super.performClose(sender)
    }

    override func close() {
        edgeFullScreen?.finish(closing: true)
        super.close()
    }

    /// NSWindow privately answers -toggleSidebar: (for split-view sidebars), so
    /// ⌘S stopped at the window and never reached the controller. Forward it.
    @objc func toggleSidebar(_ sender: Any?) {
        (windowController as? BrowserWindowController)?.toggleSidebar(sender)
    }

    /// Shared shortcuts (⌃⇧= split, ⌃` switcher, ⌘O Peek…) go before the menu bar
    /// and the views, in every preset (BrowserWindowController.handleSharedKeyEquivalent),
    /// then the reserved ones (⌘T, ⌘W, ⌘N, ⇧⌘T, tab switching, ⌘Q) before the page
    /// (App/ShortcutCommands.swift). Other shortcuts reach the page first; WebKit
    /// hands back the ones it doesn't use, and the menu bar gets them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Setup over the window: ⌘W closes it; browser shortcuts wait until it is done.
        if let setup = Onboarding.overlay(on: self) { return setup.handleKeyEquivalent(event) ?? super.performKeyEquivalent(with: event) }
        let controller = windowController as? BrowserWindowController
        if controller?.handleSharedKeyEquivalent(event) == true { return true }
        if controller?.performReservedKeyEquivalent(event) == true { return true }
        if super.performKeyEquivalent(with: event) { return true }
        return controller?.performRewrittenKeyEquivalent(event) == true
    }

    /// Keys no view used: Esc stops loading, ⌘←/→ back/forward (handleUnhandledKey).
    override func keyDown(with event: NSEvent) {
        if (windowController as? BrowserWindowController)?.handleUnhandledKey(event) == true { return }
        super.keyDown(with: event)
    }

    /// Mouse buttons 4/5 go back/forward (handleNavigationMouseButton).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, PageFullscreen.shared.exit(in: self, waitForPage: true) { return }
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           let controller = windowController as? BrowserWindowController,
           let bar = controller.commandBar, !bar.hasMarkedText {
            controller.dismissCommandBar()
            return
        }
        if event.type == .otherMouseDown || event.type == .otherMouseUp,
           (windowController as? BrowserWindowController)?.handleNavigationMouseButton(event) == true { return }
        if event.type == .leftMouseDown, FocusClick.selectAllIfActivating(event, in: self) { return }
        super.sendEvent(event)
    }

    /// …and NSWindow would disable that menu item (it has no split-view sidebar).
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if edgeFullScreen != nil, menuItem.action == #selector(performClose(_:)) { return true }
        if edgeFullScreen != nil, menuItem.action == #selector(toggleFullScreen(_:)) {
            menuItem.title = "Exit Full Screen"
            return true
        }
        if menuItem.action == #selector(undo(_:)) || menuItem.action == #selector(redo(_:)) {
            return validateUndoItem(menuItem)
        }
        if menuItem.action == #selector(toggleSidebar(_:)) {
            return (windowController as? BrowserWindowController)?.validateMenuItem(menuItem) ?? true
        }
        return super.validateMenuItem(menuItem)
    }

    var trafficLightsHidden = false { didSet { layoutTrafficLights() } }
    /// Titlebar height override (nil → AppKit's). AppKit then centers and spaces
    /// the traffic lights itself, like Chromium's 40 pt tab strip (Brave) or
    /// Arc's 48 pt top nav row, so re-tiling on title changes or zoom-button
    /// hover never snaps them back to the top-left corner.
    var titlebarHeight: CGFloat? {
        didSet {
            guard titlebarHeight != oldValue else { return }
            contentView?.superview?.needsLayout = true
            contentView?.superview?.layoutSubtreeIfNeeded()
            updateTitlebarButtonPositions()
        }
    }

    /// Traffic-light x positions (first button's x, pitch) with `titlebarHeight`; nil → AppKit's.
    var trafficLightsX: (first: CGFloat, pitch: CGFloat)? {
        didSet {
            guard trafficLightsX?.first != oldValue?.first || trafficLightsX?.pitch != oldValue?.pitch else { return }
            updateTitlebarButtonPositions()
        }
    }

    /// Layout alone doesn't move the traffic lights: a window created with its
    /// tabs (Move tab to new window, tear-off) kept AppKit's default spots until
    /// something else re-tiled the titlebar. Ask the theme frame to re-place them.
    private func updateTitlebarButtonPositions() {
        let selector = NSSelectorFromString("_updateButtonPositions")
        if let frame = contentView?.superview, frame.responds(to: selector) { frame.perform(selector) }
    }

    /// Private AppKit hook (also used by Chromium): pick a theme-frame subclass
    /// whose `_titlebarHeight` honors `titlebarHeight`.
    @objc(frameViewClassForStyleMask:)
    class func kiteFrameViewClass(forStyleMask mask: UInt) -> AnyClass {
        let selector = NSSelectorFromString("frameViewClassForStyleMask:")
        typealias Original = @convention(c) (AnyClass, Selector, UInt) -> AnyClass
        guard let method = class_getClassMethod(NSWindow.self, selector) else { return NSView.self }
        let base: AnyClass = unsafeBitCast(method_getImplementation(method), to: Original.self)(self, selector, mask)
        return TitlebarFrame.subclass(of: base)
    }

    func layoutTrafficLights() {
        applyTrafficLightsVisibility()
        if titlebarHeight != nil || trafficLightsX != nil, !styleMask.contains(.fullScreen) {
            updateTitlebarButtonPositions()
        }
    }

    fileprivate func applyTrafficLightsVisibility() {
        let hidden = trafficLightsHidden && !styleMask.contains(.fullScreen)
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(type)?.isHidden = hidden
        }
    }
}

/// Runtime subclass of AppKit's theme frame overriding `_titlebarHeight` and button origins.
private enum TitlebarFrame {
    nonisolated(unsafe) private static var classes: [ObjectIdentifier: AnyClass] = [:]

    static func subclass(of base: AnyClass) -> AnyClass {
        if let existing = classes[ObjectIdentifier(base)] { return existing }
        let selector = NSSelectorFromString("_titlebarHeight")
        guard let original = class_getInstanceMethod(base, selector),
              let subclass = objc_allocateClassPair(base, "Kite" + NSStringFromClass(base), 0) else { return base }
        typealias Getter = @convention(c) (AnyObject, Selector) -> CGFloat
        let originalIMP = unsafeBitCast(method_getImplementation(original), to: Getter.self)
        let block: @convention(block) (NSView) -> CGFloat = { view in
            if let height = (view.window as? BrowserWindow)?.titlebarHeight, !(view.window?.styleMask.contains(.fullScreen) ?? false) {
                return height
            }
            return originalIMP(view, selector)
        }
        class_addMethod(subclass, selector, imp_implementationWithBlock(block), method_getTypeEncoding(original))
        // …and center the traffic lights vertically in that taller titlebar.
        for name in ["_shouldCenterTrafficLights"] {
            let flag = NSSelectorFromString(name)
            guard let flagMethod = class_getInstanceMethod(base, flag) else { continue }
            typealias Flag = @convention(c) (AnyObject, Selector) -> Bool
            let flagIMP = unsafeBitCast(method_getImplementation(flagMethod), to: Flag.self)
            let flagBlock: @convention(block) (NSView) -> Bool = { view in
                if (view.window as? BrowserWindow)?.titlebarHeight != nil, !(view.window?.styleMask.contains(.fullScreen) ?? false) {
                    return true
                }
                return flagIMP(view, flag)
            }
            class_addMethod(subclass, flag, imp_implementationWithBlock(flagBlock), method_getTypeEncoding(flagMethod))
        }
        // Horizontal placement: `trafficLightsX` = (first button x, pitch).
        for (index, name) in ["_closeButtonOrigin", "_collapseButtonOrigin", "_zoomButtonOrigin"].enumerated() {
            let originSelector = NSSelectorFromString(name)
            guard let originMethod = class_getInstanceMethod(base, originSelector) else { continue }
            typealias Origin = @convention(c) (AnyObject, Selector) -> NSPoint
            let originIMP = unsafeBitCast(method_getImplementation(originMethod), to: Origin.self)
            let originBlock: @convention(block) (NSView) -> NSPoint = { view in
                var point = originIMP(view, originSelector)
                if let x = (view.window as? BrowserWindow)?.trafficLightsX, !(view.window?.styleMask.contains(.fullScreen) ?? false) {
                    point.x = x.first + CGFloat(index) * x.pitch
                }
                return point
            }
            class_addMethod(subclass, originSelector, imp_implementationWithBlock(originBlock), method_getTypeEncoding(originMethod))
        }
        // Keep hidden traffic lights hidden when AppKit re-places them (e.g. title changes, hover).
        let updateSelector = NSSelectorFromString("_updateButtonPositions")
        if let updateMethod = class_getInstanceMethod(base, updateSelector) {
            typealias Update = @convention(c) (AnyObject, Selector) -> Void
            let updateIMP = unsafeBitCast(method_getImplementation(updateMethod), to: Update.self)
            let updateBlock: @convention(block) (NSView) -> Void = { view in
                updateIMP(view, updateSelector)
                if Thread.isMainThread, let window = view.window as? BrowserWindow {
                    MainActor.assumeIsolated { window.applyTrafficLightsVisibility() }
                }
            }
            class_addMethod(subclass, updateSelector, imp_implementationWithBlock(updateBlock), method_getTypeEncoding(updateMethod))
        }
        objc_registerClassPair(subclass)
        classes[ObjectIdentifier(base)] = subclass
        return subclass
    }
}

@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let model: BrowserModel
    let webContainer = WebContainerView()
    private(set) var chrome: BrowserChrome!
    private var token: BrowserModel.Token?
    private var shownTab: Tab?
    /// The chrome field being edited when the window last stopped being key (KeyboardFocus).
    weak var rememberedField: NSTextField?
    var rememberedSelection: NSRange?
    /// When the window last became key (system uptime).
    private(set) var becameKeyAt: TimeInterval = 0

    // Shared features (UI/Shared), each created on first use: nothing is
    // allocated for them until a split, Peek, command bar or switcher opens.
    var splitsIfLoaded: SplitManager?
    var peekView: PeekView?
    var commandBar: CommandBar?
    var spareCommandBar: CommandBar?   // keepCommandBar
    /// The blank tab a tab strip opened because the window had none (`spaceDidChange`): switching
    /// to the sidebar layout, which shows an empty window as it is, closes it again if still untouched.
    weak var tabForEmptyWindow: Tab?
    var tabSwitcher: TabSwitcher?
    /// Recently selected tab IDs, newest first (⌃Tab switcher, Arc's previous-tab highlight).
    var recentTabIDs: [UUID] = []
    var lastUnloadCheck = Date.distantPast
    /// The window is closing: overlays go at once instead of fading out.
    private(set) var isClosing = false
    /// The window closed with its last tabs: undoing that close reopens it (UndoCenter).
    private(set) var closingUndoEntry: UndoEntry?

    var browserWindow: BrowserWindow { window as! BrowserWindow }

    init(model: BrowserModel, frame: NSRect? = nil) {
        self.model = model
        let window = BrowserWindow(
            contentRect: frame ?? NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 500, height: 360)
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        if frame == nil { window.center() }
        super.init(window: window)
        Bench.mark("windowCreated")
        TitlebarDragRegion.install()
        window.delegate = self
        window.contentView = NSView()
        window.contentView?.wantsLayer = true
        token = model.observe { [weak self] event in self?.handle(event) }
        startUndo()
        // Peek: links leaving a pinned tab's or favorite's site (every preset).
        model.peekPolicy = { [weak model] tab, url in model.map { PeekPolicy.shouldPeek(from: tab, to: url, in: $0) } ?? false }
        model.showPeek = { [weak self] tab, opener in self?.showPeek(tab, opener: opener) }
        model.openLinkInSplit = { [weak self] tab, url in self?.splits.openLink(url, from: tab) ?? false }
        installChrome()
        Bench.mark("chromeInstalled")
        // A restored window's split views come back before its page is shown.
        if !model.splitRecords.isEmpty { splits.restore(model.splitRecords) }
        NotificationCenter.default.addObserver(self, selector: #selector(interfaceChanged),
                                               name: .interfaceDidChange, object: nil)
        if model.selectedTab == nil {
            if let first = model.stripTabs.last { model.select(first) }
        }
        updateWindowTitle()   // a restored window's selection sends no event
        if let tab = model.selectedTab, !tab.isNewTabPage, !tab.isLive {
            createsWebViewOnShow = true   // see showWindow(_:)
        } else {
            showSelectedTab()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The selected tab's web view is created after the window is on screen.
    private var createsWebViewOnShow = false

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        windowDidOrderIn()
    }

    /// Call after ordering the window in by other means than showWindow(_:).
    func windowDidOrderIn() {
        guard createsWebViewOnShow else { return }
        createsWebViewOnShow = false
        // A WKWebView costs tens of ms of main-thread time (the first one in a
        // process ~65 ms: configuration, init, first load). Commit the window to
        // the window server first, so it appears while that work runs.
        window?.displayIfNeeded()
        Bench.mark("windowDisplayed")
        CATransaction.flush()
        Bench.mark("windowFlushed")
        showSelectedTab()
    }

    // MARK: Chrome

    private func installChrome() {
        // Overlays take the outgoing chrome's style: they end with it. Splits stay.
        finishSwitcher(commit: false)
        dismissCommandBar(restoreFocus: false)
        dropSpareCommandBar()
        closePeek(animated: false)
        chrome?.willUninstall()
        chrome?.view.removeFromSuperview()
        webContainer.removeFromSuperview()
        BraveSidebar.removeIfUnavailable(controller: self)   // Arc's side panel doesn't follow into Brave
        let type = Self.chromeType(for: Preferences.shared.interface)
        chrome = type.init(controller: self)
        guard let content = window?.contentView else { return }
        chrome.view.frame = content.bounds
        chrome.view.autoresizingMask = [.width, .height]
        content.addSubview(chrome.view)
        chrome.didInstall()
        Onboarding.chromeInstalled(self)   // setup stays above the chrome (and comes with a first launch's window)
        browserWindow.layoutTrafficLights()
        splitsIfLoaded?.view.applyStyle()
        DispatchQueue.main.async { [weak self] in self?.unloadIdleTabsIfNeeded(force: true) }
        #if DEBUG
        ParitySelfTest.runIfRequested(self)
        SplitSelfTest.runIfRequested(self)
        ParitySelfTest.runDemoIfRequested(self)
        MotionSelfTest.runIfRequested(self)
        MotionSelfTest.runDemoIfRequested(self)
        TabDragSelfTest.runIfRequested(self)
        SpacesSelfTest.runIfRequested(self)
        #endif
    }

    /// The chrome class for each preset.
    static func chromeType(for interface: Interface) -> BrowserChrome.Type {
        switch interface {
        case .brave: BraveChrome.self
        case .arc: ArcChrome.self
        }
    }

    @objc private func interfaceChanged() {
        // A closed window still alive for a moment must not build a chrome again, nor
        // make web views for the tabs it closed.
        guard !isClosing else { return }
        PageFullscreen.shared.exit(in: window)
        PageFullscreen.shared.finishPending()
        if !EdgeFullScreen.available(on: window?.screen) { browserWindow.edgeFullScreen?.requestExit() }
        // Crossfade the whole window (toolbar included) from the old chrome to the new one.
        if window?.isVisible == true, !isClosing {
            Motion.crossfade(window?.contentView?.superview?.layer ?? window?.contentView?.layer, duration: Motion.Duration.long)
        }
        installChrome()
        let tab = shownTab
        shownTab = nil
        if tab != nil { showSelectedTab() } else { showSelectedTab() }
        // Arc may leave a space with nothing selected (its last Today tab closed); a tab
        // strip never shows an empty window: a tab gets selected, or a New Tab Page opens.
        if !Preferences.shared.interface.hasTabStrip, let blank = tabForEmptyWindow, blank.isNewTabPage, model.allTabs.count == 1, model.allTabs.first === blank {
            model.close(blank)
        }
        tabForEmptyWindow = nil
        if !isClosing, !AgentHeadless.isAgentModel(model) { spaceDidChange() }
    }

    // MARK: Model events

    private func handle(_ event: ModelEvent) {
        switch event {
        case .selection, .structure: PageFullscreen.shared.selectionChanged(in: self)
        default: break
        }
        switch event {
        case .selection:
            if commandBar != nil { dismissCommandBar(restoreFocus: false) }
            noteSelection()
            validatePeek()
            splitsIfLoaded?.updateKeepAlive()
            showSelectedTab(beforeMakingWebView: { [unowned self] in self.showSelectionFirst() }, chromeFollows: true)
            unloadIdleTabsIfNeeded()
        case .structure:
            splitsIfLoaded?.validate()
            validatePeek()
            showSelectedTab()
        case .tab(let tab, .hover) where tab === model.selectedTab:
            webContainer.setHoveredLink(tab.hoveredLink)
        case .tab(let tab, .loading) where tab === model.selectedTab && tab.isLoading && webContainer.isFindBarVisible:
            webContainer.hideFindBar()
        case .tab(let tab, .loading) where !tab.isLive:
            // A sleeping pane stays in its split; a visible one gets its page back.
            splitsIfLoaded?.paneUnloaded(tab)
        default: break
        }
        // The Peek's tab isn't in the tab list: its site label follows its navigations.
        if case .tab(let tab, let field) = event, let peek = peekView, tab === peek.tab, field == .url || field == .security {
            peek.updateHost()
        }
        chrome.handle(event)
        // After the chrome: tabs shown besides the selected one (split panes,
        // `Tab.keepAlive`) are marked by now, and the cap must spare them.
        // The window's title (Window menu, Mission Control, Dock) follows the selected page.
        switch event {
        case .selection: updateWindowTitle()
        case .tab(let tab, .title), .tab(let tab, .url): if tab === model.selectedTab { updateWindowTitle() }
        default: break
        }
    }

    private func updateWindowTitle() {
        let title = model.selectedTab?.displayTitle ?? AppInfo.name
        if window?.title != title { window?.title = title }
    }

    /// A tab whose page isn't loaded yet (restored, slept, never shown): its web view
    /// costs ~30 ms of main thread. The tab list shows the new selection first, so the
    /// click or shortcut answers in the next frame instead of after that work; the
    /// chrome then handles the event as always.
    private func showSelectionFirst() {
        guard let window, window.isVisible else { return }
        chrome.showSelectionEarly()
        window.displayIfNeeded()
        CATransaction.flush()
        Bench.earlyFrame?()
    }

    /// `chromeFollows`: the chrome handles the same selection event right after this and takes the page's colors then.
    func showSelectedTab(beforeMakingWebView: (() -> Void)? = nil, chromeFollows: Bool = false) {
        let tab = model.selectedTab
        let custom = tab.flatMap { splitsIfLoaded?.pageView(for: $0) ?? chrome.pageView(for: $0) }
        if tab === shownTab, custom.map({ webContainer.pageView === $0 })
            ?? (tab?.webView == nil || webContainer.pageView === tab?.webView) { return }
        let previousTab = shownTab
        // The tab leaving the screen was in use until now: its idle time (tab sleep,
        // back/forward cache trimming) starts here, not when it was selected.
        if let previousTab, previousTab !== tab {
            if previousTab.webView === webContainer.pageView, !webContainer.isCovered {
                previousTab.rememberFrame()
            }
            previousTab.lastActive = Date()
            previousTab.didLeaveSelection()   // a visit (TabLifecycle: frequently visited tabs)
            Preconnect.tabLeftScreen(previousTab)
            TabLifecycle.shared.tabLeftScreen()
        }
        shownTab = tab
        hideFindBar()
        webContainer.setHoveredLink(nil)
        guard let tab else {
            webContainer.show(nil)
            return
        }
        tab.lastActive = Date()
        if tab !== previousTab { tab.didBecomeSelected() }
        tab.memoryReleased = false
        tab.resumeIfCompacted(prewarmed: false)
        if let custom {
            webContainer.show(custom)
        } else if tab.isNewTabPage {
            webContainer.show(chrome.newTabPage(for: tab))
            Preloader.newTabShown(tab, in: model)   // Performance: what is usually opened from here loads hidden
        } else {
            if !tab.isLive { beforeMakingWebView?() }
            let webView = tab.makeWebView()
            // Whether keys went to the page on screen until now (or nowhere): then they go
            // to this one. Decide before removing the outgoing first responder.
            let focusFollows = window.map { !keepsKeyboardFocus($0.firstResponder, in: $0) } ?? false
            webContainer.showPage(webView, of: tab, sameTab: previousTab === tab)
            if !chromeFollows, let arc = chrome as? ArcChrome { arc.refreshColors() }
            if previousTab !== tab { LinkPreload.shown(webView) }   // Performance: its links worth loading, offered again
            if focusFollows, let window, webView.window === window, !keepsKeyboardFocus(window.firstResponder, in: window) {
                window.makeFirstResponder(webView)
            }
        }
    }

    /// Loads typed text (URL or search) in the selected tab, or a new one.
    func navigate(_ input: String, newTab: Bool = false) {
        let url = URLFixup.navigationURL(for: input)
        open(url, newTab: newTab)
    }

    /// A bookmark (bar, menu, folder) opens `url`: the navigation journal learns it was one.
    func openBookmark(_ url: URL, newTab: Bool = false) {
        if let tab = model.selectedTab, NavJournal.mayRecord(tab: tab, in: model) { NavJournal.shared.expect(.bookmark, tabID: tab.id) }
        open(url, newTab: newTab)
    }

    func open(_ url: URL, newTab: Bool = false) {
        if Settings.isSettings(url) { Settings.open(url, newTab: newTab, from: self); return }   // one settings tab
        openDirectly(url, newTab: newTab)
    }

    /// `open` without the settings routing (Settings uses it).
    func openDirectly(_ url: URL, newTab: Bool) {
        if newTab || model.selectedTab == nil {
            let from = model.selectedTab
            let opened = model.newTab(url: url)
            // The navigation journal: typed in the bar or picked from bookmarks, whichever tab it opens in.
            if let from { NavJournal.shared.carryExpectation(from: from.id, to: opened.id) }
        } else if let tab = model.selectedTab {
            let wasNTP = tab.isNewTabPage
            tab.load(url)
            if wasNTP { showSelectedTab() }
        }
        if let webView = model.selectedTab?.webView { window?.makeFirstResponder(webView) }
    }

    // MARK: Window

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        PageFullscreen.shared.exit(in: window)
        PageFullscreen.shared.finishPending()
        // Closed with its last tab(s) (⌘W, Close Group…): ⌘Z reopens the window with them.
        if !model.allTabs.contains(where: { !model.isAgentTab($0) }) { closingUndoEntry = model.undo.takeClosingEntry() }
        model.undo.stop()
        if let token { model.removeObserver(token) }
        finishSwitcher(commit: false)
        dismissCommandBar(restoreFocus: false)
        dropSpareCommandBar()
        closePeek(animated: false)
        splitsIfLoaded?.tearDown()
        model.peekPolicy = nil
        model.showPeek = nil
        model.openLinkInSplit = nil
        chrome.willUninstall()
        for tab in model.allTabs {
            // The window's record is taken after this (the session for the last window,
            // ⇧⌘T's closed windows): each page keeps its back/forward list in it.
            if let state = TabState(tab.webView?.interactionState) { tab.interactionState = state }
            tab.close()
        }
        (NSApp.delegate as? AppDelegate)?.windowDidClose(self)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let page = model.selectedTab?.webView, page.url?.scheme == "kite", page.url?.host == "settings" else { return }
        page.evaluateJavaScript("dispatchEvent(new Event('kite:screen'))", completionHandler: nil)
    }

    func windowDidResize(_ notification: Notification) { browserWindow.layoutTrafficLights() }
    func windowWillExitFullScreen(_ notification: Notification) { PageFullscreen.shared.exit(in: window) }

    func windowDidExitFullScreen(_ notification: Notification) {
        browserWindow.layoutTrafficLights()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        browserWindow.layoutTrafficLights()
    }

    /// Any route back to this window (another app, Space, window, the Dock): keys go to
    /// the page, or the chrome field being edited, without a click (KeyboardFocus).
    func windowDidBecomeKey(_ notification: Notification) {
        if let host = notification.object as? NSWindow ?? window {
            becameKeyAt = ProcessInfo.processInfo.systemUptime
            restoreKeyboardFocus(in: host)
        }
        browserWindow.layoutTrafficLights()
        // Defer past the activating click so idle unloading never runs synchronously
        // during the mouse-down that brought this window forward.
        DispatchQueue.main.async { [weak self] in self?.unloadIdleTabsIfNeeded() }
    }

    // MARK: Find

    func find(_ text: String, backwards: Bool) {
        webContainer.findBar.find(text, backwards: backwards, in: model.selectedTab?.webView)
    }

    private func hideFindBar() {
        guard webContainer.isFindBarVisible else { return }   // never creates the bar
        webContainer.hideFindBar()
        if let webView = model.selectedTab?.webView {
            window?.makeFirstResponder(webView)
        }
    }

    // MARK: Commands (menu items reach these through the responder chain)

    /// The tab page commands act on: the Peek (not in the model) while one is
    /// open, else a page the chrome shows on top, else the selected tab.
    var targetTab: Tab? { peekView?.tab ?? chrome?.focusedTab() ?? model.selectedTab }

    @objc func newTab(_ sender: Any?) { chrome.newTabRequested() }

    /// Opens an empty tab (Brave's ⌘T) and focuses the address bar.
    func openNewTabPage() {
        model.newTab(url: nil)
        chrome.focusAddressBar()
    }

    /// ⌘W: the Peek first, then whatever the chrome closes itself, then the
    /// selected tab (in a split, its partner keeps the focus).
    @objc func closeTab(_ sender: Any?) {
        if peekView != nil { closePeek(); return }
        if chrome.closeTabRequested() { return }
        guard let tab = model.selectedTab else { window?.performClose(sender); return }
        if splitsIfLoaded?.closeKeepingPartner(tab) == true { return }
        model.close(tab)
        guard Preferences.shared.interface.closesWindowWithLastTab, model.stripTabs.isEmpty else { return }
        // Tab strips close the window with its last tab, unless another space still has tabs.
        if let other = model.spaces.firstIndex(where: { !$0.tabs.isEmpty || !$0.pinned.isEmpty }) {
            switchToSpace(at: other)
        } else {
            window?.performClose(sender)
        }
    }

    /// ⇧⌘T: this window's last closed tab, else the last closed window.
    @objc func reopenClosedTab(_ sender: Any?) {
        if model.recentlyClosed.isEmpty, let app = NSApp.delegate as? AppDelegate { ClosedWindows.reopen(app) } else { model.reopenClosedTab() }
    }
    @objc func openLocation(_ sender: Any?) {
        PageFullscreen.shared.exit(in: window)   // the address bar is under a fullscreen page
        chrome.focusAddressBar()
    }
    @objc func reloadPage(_ sender: Any?) { targetTab?.reload() }
    @objc func hardReload(_ sender: Any?) { targetTab?.reload(bypassCache: true) }
    // Own selectors: WKWebView answers goBack: / goForward: / stopLoading: itself when
    // it has the focus, which would skip Kite's handling (split panes, Peek, validation).
    @objc(kiteStopLoading:) func stopLoading(_ sender: Any?) { targetTab?.stop() }
    @objc(kiteGoBack:) func goBack(_ sender: Any?) { targetTab?.goBack() }
    @objc(kiteGoForward:) func goForward(_ sender: Any?) { targetTab?.goForward() }
    @objc func nextTab(_ sender: Any?) { model.selectTab(offset: 1) }
    @objc func previousTab(_ sender: Any?) { model.selectTab(offset: -1) }
    @objc func selectTabNumber(_ sender: NSMenuItem) { model.selectTab(number: sender.tag) }
    @objc func toggleSidebar(_ sender: Any?) { chrome.toggleSidebar() }
    @objc func toggleBookmarksBar(_ sender: Any?) { Preferences.shared.showBookmarksBar.toggle() }
    @objc func togglePin(_ sender: Any?) { if let tab = model.selectedTab { model.togglePin(tab) } }
    @objc func duplicateTab(_ sender: Any?) { if let tab = model.selectedTab { model.duplicate(tab) } }
    @objc func nextSpace(_ sender: Any?) { switchToSpace(at: (model.currentSpaceIndex + 1) % model.spaces.count) }
    @objc func previousSpace(_ sender: Any?) {
        switchToSpace(at: (model.currentSpaceIndex - 1 + model.spaces.count) % model.spaces.count)
    }

    @objc func copyURL(_ sender: Any?) {
        guard let url = targetTab?.url else { return }
        Self.clipboard.clearContents()
        Self.clipboard.setString(url.absoluteString, forType: .string)
    }

    @objc func showFindBar(_ sender: Any?) {
        guard model.selectedTab?.webView != nil else { return }
        PageFullscreen.shared.exit(in: window)
        let bar = webContainer.findBar   // created on first use
        bar.onFind = { [weak self] text, backwards in self?.find(text, backwards: backwards) }
        bar.onClose = { [weak self] in self?.hideFindBar() }
        webContainer.showFindBar()
        window?.makeFirstResponder(webContainer.findBar.field)
        webContainer.findBar.field.selectText(nil)
    }

    @objc func findNextMatch(_ sender: Any?) { findAgain(backwards: false) }
    @objc func findPreviousMatch(_ sender: Any?) { findAgain(backwards: true) }

    @objc func zoomIn(_ sender: Any?) { zoom(by: 1.1) }
    @objc func zoomOut(_ sender: Any?) { zoom(by: 1 / 1.1) }
    @objc func actualSize(_ sender: Any?) {
        guard let webView = targetTab?.webView else { return }
        webView.pageZoom = 1
        SiteSettings.shared.setZoom(1, for: webView.url?.host, isPrivate: targetTab?.isPrivate ?? false)
    }
    private func zoom(by factor: CGFloat) {
        guard let webView = targetTab?.webView else { return }
        webView.pageZoom = min(max(webView.pageZoom * factor, 0.3), 5)
        SiteSettings.shared.setZoom(webView.pageZoom, for: webView.url?.host, isPrivate: targetTab?.isPrivate ?? false)
    }

    @objc func printPage(_ sender: Any?) {
        guard let webView = targetTab?.webView, let window, !AgentHeadless.isHiddenWindow(window) else { return }
        SavePage.printWithPanel(webView, in: window)
    }

    @objc func toggleMute(_ sender: Any?) {
        guard let tab = targetTab else { return }
        tab.setMuted(!tab.isMuted)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if Onboarding.overlay(on: window) != nil { return false }   // setup covers the window
        let tab = targetTab
        switch item.action {
        case #selector(goBack(_:)): return tab?.canGoBack ?? false
        case #selector(goForward(_:)): return tab?.canGoForward ?? false
        case #selector(reloadPage(_:)), #selector(hardReload(_:)), #selector(copyURL(_:)),
             #selector(printPage(_:)), #selector(zoomIn(_:)),
             #selector(zoomOut(_:)), #selector(actualSize(_:)):
            return tab?.webView != nil
        case #selector(showFindBar(_:)), #selector(findNextMatch(_:)), #selector(findPreviousMatch(_:)):
            // The find bar belongs to the page area, which a Peek covers.
            return model.selectedTab?.webView != nil && tab === model.selectedTab
        case #selector(toggleBookmarksBar(_:)):
            // Arc shows favorites in its sidebar instead of a bookmarks bar.
            let strip = Preferences.shared.interface.hasTabStrip
            item.state = strip && Preferences.shared.showBookmarksBar ? .on : .off
            return strip
        case #selector(toggleSidebar(_:)):
            // Only Arc has a sidebar; Brave shows tabs across the top only.
            let arc = Preferences.shared.interface.isSidebarStyle
            item.isHidden = !arc
            return arc
        case #selector(duplicateTab(_:)):
            return model.selectedTab != nil
        case #selector(togglePin(_:)):
            // Tab-strip commands: the selected tab (a Peek is not in the strip).
            item.title = model.selectedTab?.kind == .normal ? "Pin Tab" : "Unpin Tab"
            return model.selectedTab != nil
        case #selector(toggleMute(_:)):
            item.title = tab?.isMuted == true ? "Unmute Tab" : "Mute Tab"
            return tab?.webView != nil
        default: return validateShortcutItem(item) ?? validateSharedItem(item) ?? true
        }
    }
}
