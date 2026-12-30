import AppKit
import WebKit

/// The window server moves a window by its titlebar on its own: AppKit hands
/// it a *drag region* (the titlebar band minus the views that block moves),
/// and a mouse-down there drags the window before the app sees a single
/// `mouseDragged`. With `.fullSizeContentView`, content views under the
/// titlebar never block it: AppKit asks each view for
/// `_opaqueRectForWindowMoveWhenInTitlebar`, which is empty for every view but
/// `NSControl`s, whatever `mouseDownCanMoveWindow` says. So Brave's 40 pt tab
/// strip (all of it inside the 40 pt titlebar), Arc's sidebar buttons and the
/// top of Arc's page dragged the window instead of the tab, button or page.
///
/// Fix: in browser windows, a Kite view that says `mouseDownCanMoveWindow ==
/// false` (it handles the mouse itself) and web views block the drag region
/// with their bounds, as `NSControl` does. Views that want the window dragged
/// from their empty parts (tab strips, Arc's sidebar) call
/// `TitlebarDragRegion.dragWindow(with:)` on mouse-down there, which also
/// double-click zooms. (Chromium overrides the same AppKit method.)
@MainActor
enum TitlebarDragRegion {
    private static var installed = false
    private static var kiteClasses: [ObjectIdentifier: Bool] = [:]
    private static let mainImage: String? = Bundle.main.executablePath.map { ($0 as NSString).resolvingSymlinksInPath }

    /// Installs the override once (called when the first browser window opens).
    static func install() {
        guard !installed else { return }
        installed = true
        let selector = NSSelectorFromString("_opaqueRectForWindowMoveWhenInTitlebar")
        guard let method = class_getInstanceMethod(NSView.self, selector) else { return }   // AppKit changed: nothing to fix
        typealias Getter = @convention(c) (NSView, Selector) -> NSRect
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let block: @convention(block) (NSView) -> NSRect = { view in
            guard Thread.isMainThread else { return original(view, selector) }
            return MainActor.assumeIsolated { blocksWindowMoves(view) ? view.bounds : original(view, selector) }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    /// Whether `view` takes mouse-downs in a browser window's titlebar band itself.
    static func blocksWindowMoves(_ view: NSView) -> Bool {
        guard view.window is BrowserWindow, !view.isHiddenOrHasHiddenAncestor else { return false }
        if view is WKWebView { return true }
        return isKiteClass(type(of: view)) && !view.mouseDownCanMoveWindow
    }

    private static func isKiteClass(_ cls: AnyClass) -> Bool {
        let key = ObjectIdentifier(cls)
        if let known = kiteClasses[key] { return known }
        var result = false
        if let mainImage, let name = class_getImageName(cls) {
            result = (String(cString: name) as NSString).resolvingSymlinksInPath == mainImage
        }
        kiteClasses[key] = result
        return result
    }

    /// Mouse-down on a view's empty, window-dragging part (a tab strip's free
    /// space, Arc's sidebar): double-click does the system's titlebar action
    /// (zoom / minimize / nothing), otherwise the window follows the mouse.
    static func dragWindow(with event: NSEvent, in window: NSWindow?) {
        guard let window, (window as? BrowserWindow)?.edgeFullScreen == nil else { return }
        if event.clickCount == 2 {
            #if DEBUG
            testLog.append("double-click")
            if AppDelegate.isBackground { return }
            #endif
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize" {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
            return
        }
        #if DEBUG
        testLog.append("drag")
        if AppDelegate.isBackground { return }   // tests: no window-server drag loop
        #endif
        window.performDrag(with: event)
    }

    #if DEBUG
    /// What `dragWindow(with:in:)` did (tests).
    static var testLog: [String] = []
    #endif
}

// MARK: - Dragging tabs between strips and windows

/// A tab list that takes part in drags across windows: Brave's tab strips.
/// Inside its own list a host drags tabs itself (mouse
/// events); once a tab leaves it, `TabDragSession` owns the drag until the
/// mouse is released, and hands it to whichever host the mouse enters next.
/// Points are in screen coordinates.
@MainActor
protocol TabDragHost: AnyObject {
    var dragHostController: BrowserWindowController { get }
    /// Index into the current space's tabs where a tab entering at `point`
    /// would land; nil when `point` is not over the list.
    func dragAttachIndex(atScreenPoint point: NSPoint) -> Int?
    /// `tab`, now in this host's model, continues the drag here under the
    /// mouse; `grab` is where the mouse holds it along the list (from its leading edge).
    func adoptDrag(of tab: Tab, at point: NSPoint, grab: CGFloat)
    /// The same for a whole tab group. false: not supported here.
    func adoptDrag(ofGroup id: UUID, at point: NSPoint, grab: CGFloat) -> Bool
    /// The adopted drag moved. false: it left the list (the host let go of it;
    /// the tab or group is still in the model, in its place).
    func adoptedDragMoved(to point: NSPoint) -> Bool
    /// Released over the list: commit the drop.
    func adoptedDragEnded(at point: NSPoint)
    /// Where the mouse holds a torn-off tab in its new window (from the window's bottom-left).
    func tearOffGrab(windowSize: NSSize, grab: CGFloat) -> NSPoint
    /// The drag is over (whatever happened): clear any drag state.
    func dragSessionDidEnd()
}

extension BrowserWindowController {
    /// The tab list of this window that takes part in cross-window drags.
    var tabDragHost: TabDragHost? {
        if let brave = chrome as? BraveChrome { return brave.strip }
        return nil
    }
}

/// One drag of a tab (or a Brave tab group) that left its list: tracks the
/// mouse in its own loop (the windows involved may move, hide or close while
/// it runs), keeps the torn-off window under the mouse,
/// and attaches the tab to the list of any other window the mouse enters, where
/// the drag goes on (Chromium's TabDragController). The windows it empties are
/// hidden and closed when the mouse is released.
@MainActor
final class TabDragSession {
    enum Payload {
        case tab(Tab)
        case group(UUID)
    }

    private(set) static var current: TabDragSession?
    #if DEBUG
    /// What the last drags did (tests).
    static var trace: [String] = []
    #endif

    let payload: Payload
    private var grab: CGFloat
    /// The list the drag is in now; nil while torn off.
    private var host: TabDragHost?
    private var hosts: [TabDragHost] = []
    /// The window following the mouse (Brave, or a lone tab's own window).
    private(set) var tearOff: BraveTearOff?
    /// Emptied windows, hidden until the drag ends.
    private var emptied: [BrowserWindowController] = []
    /// Every window controller involved stays alive until the drag ends (their
    /// views are on the stack that started it).
    private var retained: [BrowserWindowController] = []
    private var lastPoint = NSPoint.zero

    private init(payload: Payload, grab: CGFloat) {
        self.payload = payload
        self.grab = grab
    }

    /// The window the drag is moving, if any (tests).
    var draggedWindow: BrowserWindowController? { tearOff?.window }

    /// A tab (or group) was dragged out of `host` at `point`: tear it off and
    /// follow the mouse until it is released. Returns when the drag is over.
    static func tearOff(_ payload: Payload, from host: TabDragHost, grab: CGFloat, at point: NSPoint) {
        guard current == nil else { return }
        let session = TabDragSession(payload: payload, grab: grab)
        current = session
        session.retained.append(host.dragHostController)
        session.hosts.append(host)
        session.lastPoint = point
        if session.detach(from: host, at: point) {
            session.run()
        }
        session.end()
    }

    // MARK: Event loop

    private func run() {
        var idle = 0
        while true {
            let event = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 0.25),
                                        inMode: .eventTracking, dequeue: true)
            guard let event else {
                // A lost mouse-up (or, in tests, no more events) must not leave the drag running.
                idle += 1
                if AppDelegate.isBackground ? idle >= Self.testIdleLimit : NSEvent.pressedMouseButtons & 1 == 0 { break }
                continue
            }
            idle = 0
            let point = Self.screenPoint(event)
            lastPoint = point
            if event.type == .leftMouseUp { break }
            moved(to: point)
        }
        finish(at: lastPoint)
    }

    /// Tests: quarter seconds without events before a drag ends by itself
    /// (`-KiteTabDragHold <seconds>` keeps a demo drag open for screenshots).
    private static var testIdleLimit: Int {
        #if DEBUG
        if let hold = LaunchArguments.string("KiteTabDragHold").flatMap(Double.init) { return Int(hold * 4) }
        #endif
        return 8
    }

    /// Screen location of a drag event. The real mouse position outside tests:
    /// the event's window may itself be moving with the drag.
    static func screenPoint(_ event: NSEvent) -> NSPoint {
        if !AppDelegate.isBackground { return NSEvent.mouseLocation }
        return event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }

    private func moved(to point: NSPoint) {
        if let host {
            if host.adoptedDragMoved(to: point) { return }
            self.host = nil
            if !detach(from: host, at: point) { host.dragSessionDidEnd() }
            return
        }
        tearOff?.follow(point)
        if let (target, index) = attachTarget(at: point) { attach(to: target, at: index, point: point) }
    }

    // MARK: Tear off / attach

    /// The payload leaves `host`: into a new window following the mouse.
    private func detach(from host: TabDragHost, at point: NSPoint) -> Bool {
        #if DEBUG
        Self.trace.append("detach")
        #endif
        let source = host.dragHostController
        retain(source)
        let size = source.window?.frame.size ?? NSSize(width: 1280, height: 820)
        let windowGrab = host.tearOffGrab(windowSize: size, grab: grab)
        switch payload {
        case .tab(let tab):
            let lone = source.model.stripTabs.count <= 1 && source.model.allTabs.count <= 1
            // A full-screen window can't follow the mouse.
            if lone && source.window?.isFullScreenPresentation == true { return false }
            tearOff = BraveTearOff.begin(tab, from: source, grab: windowGrab, mouse: point)
        case .group(let id):
            guard let group = source.model.group(id: id) else { return false }
            if source.model.allTabs.count == source.model.tabs(in: group).count,
               source.window?.isFullScreenPresentation == true { return false }
            tearOff = BraveTearOff.begin(group: group, from: source, grab: windowGrab, mouse: point)
        }
        if let window = tearOff?.window { retain(window) }
        return tearOff != nil
    }

    /// The list under `point` the payload would attach to: the frontmost
    /// browser window there (other than the one being dragged), if the point is
    /// over its tab list and the tab may move there (same data store).
    private func attachTarget(at point: NSPoint) -> (TabDragHost, Int)? {
        guard let app = NSApp.delegate as? AppDelegate else { return nil }
        let dragged = tearOff?.window
        let sourceModel = dragged?.model
        for window in NSApp.orderedWindows where window.isVisible && window.frame.contains(point) {
            guard let controller = app.windows.first(where: { $0.window === window }) else {
                if window is BrowserWindow { continue }
                return nil   // another window is in front
            }
            if controller === dragged || emptied.contains(where: { $0 === controller }) { continue }
            guard let host = controller.tabDragHost, let sourceModel, BraveTearOff.canMove(from: sourceModel, to: controller.model),
                  let index = host.dragAttachIndex(atScreenPoint: point) else { return nil }
            return (host, index)
        }
        return nil
    }

    private func attach(to target: TabDragHost, at index: Int, point: NSPoint) {
        #if DEBUG
        Self.trace.append("attach@\(index)")
        #endif
        let controller = target.dragHostController
        let source = tearOff?.window
        guard let source else { return }
        retain(controller)
        switch payload {
        case .tab(let tab):
            if source !== controller {
                guard source.model.contains(tab) else { return }
                let empties = source.model.allTabs.count == 1
                source.model.release(tab)
                tab.kind = .normal
                tab.homeURL = nil
                tab.groupID = nil
                controller.model.insert(tab, select: false)
                controller.model.move(tab, to: .tabs, index: index)
                controller.model.select(tab)
                if empties { hide(source) } else { source.closeIfOutOfTabs() }
            }
            dropDetachedVisuals()
            host = target
            hosts.append(target)
            target.adoptDrag(of: tab, at: point, grab: grab)
        case .group(let id):
            guard let group = source.model.group(id: id) else { return }
            let empties = source.model.allTabs.count == source.model.tabs(in: group).count
            TabGroupActions.moveGroup(group, from: source, to: controller, at: index, closesSource: false)
            if empties { hide(source) } else { source.closeIfOutOfTabs() }
            dropDetachedVisuals()
            host = target
            hosts.append(target)
            if !target.adoptDrag(ofGroup: id, at: point, grab: grab) { host = nil }
        }
        if !AppDelegate.isBackground { controller.window?.orderFront(nil) }
    }

    private func dropDetachedVisuals() {
        tearOff = nil
    }

    /// A window emptied mid-drag: hidden now, closed when the drag ends.
    private func hide(_ controller: BrowserWindowController) {
        retain(controller)
        emptied.append(controller)
        controller.window?.orderOut(nil)
    }

    private func retain(_ controller: BrowserWindowController) {
        if !retained.contains(where: { $0 === controller }) { retained.append(controller) }
    }

    // MARK: Release

    private func finish(at point: NSPoint) {
        #if DEBUG
        Self.trace.append(host != nil ? "drop" : tearOff != nil ? "release window" : "end")
        #endif
        if let host {
            host.adoptedDragEnded(at: point)
        } else if let tearOff {
            if !AppDelegate.isBackground { tearOff.window.window?.makeKeyAndOrderFront(nil) }
        }
    }

    private func end() {
        for host in hosts { host.dragSessionDidEnd() }
        let emptied = self.emptied
        let retained = self.retained
        Self.current = nil
        // Closed after the views that started the drag have returned.
        DispatchQueue.main.async {
            for controller in emptied where controller.model.allTabs.isEmpty { controller.window?.performClose(nil) }
            for controller in emptied where !controller.model.allTabs.isEmpty {
                if !AppDelegate.isBackground { controller.window?.orderFront(nil) }
            }
            withExtendedLifetime(retained) {}
        }
    }
}

// MARK: - Drops between windows (Arc's sidebar drags)

extension TabDragSession {
    /// Whether `point` (screen) is over one of Kite's browser windows.
    static func isOverBrowserWindow(_ point: NSPoint) -> Bool {
        guard let app = NSApp.delegate as? AppDelegate else { return false }
        return app.windows.contains { $0.window?.isVisible == true && $0.window?.frame.contains(point) == true }
    }

    /// A tab of another window that may move into `target` (same data store).
    static func tab(id: UUID, movableInto target: BrowserWindowController) -> Tab? {
        guard let app = NSApp.delegate as? AppDelegate else { return nil }
        for source in app.windows where source !== target {
            if let tab = source.model.tab(id: id) {
                return BraveTearOff.canMove(from: source.model, to: target.model) ? tab : nil
            }
        }
        return nil
    }

    /// Moves `tab` from the window holding it into `target` (selected there,
    /// as a normal tab; the caller then puts it in place). A tab-strip window
    /// left without tabs closes; Arc's windows stay.
    @discardableResult
    static func transfer(_ tab: Tab, into target: BrowserWindowController) -> Bool {
        guard let app = NSApp.delegate as? AppDelegate,
              let source = app.windows.first(where: { $0 !== target && $0.model.contains(tab) }),
              BraveTearOff.canMove(from: source.model, to: target.model) else { return false }
        source.model.release(tab)
        tab.kind = .normal
        tab.homeURL = nil
        tab.groupID = nil
        target.model.insert(tab, select: true)
        if Preferences.shared.interface.closesWindowWithLastTab { source.closeIfOutOfTabs() }
        if !AppDelegate.isBackground { target.window?.makeKeyAndOrderFront(nil) }
        return true
    }

    /// A tab released outside every window (Arc's sidebar): it opens in a new
    /// window there. A window's only tab stays.
    static func dropOutsideWindows(_ tab: Tab, from source: BrowserWindowController, at point: NSPoint) {
        guard !isOverBrowserWindow(point), source.model.contains(tab), source.model.allTabs.count > 1,
              let size = source.window?.frame.size else { return }
        // The mouse holds the new window by its sidebar, near the top.
        let inset = min(140, size.width / 2)
        let right = Preferences.shared.interface == .arc && Preferences.shared.arcSidebarOnRight
        let grab = NSPoint(x: right ? size.width - inset : inset, y: size.height - 120)
        guard let opened = BraveTearOff.begin(tab, from: source, grab: grab, mouse: point) else { return }
        if !AppDelegate.isBackground { opened.window.window?.makeKeyAndOrderFront(nil) }
    }
}
