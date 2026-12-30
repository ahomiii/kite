import AppKit
import os
import WebKit

/// Keystrokes reach the page the moment a Kite window is in front, by any route, as in
/// Chrome and Brave: a Space switch (fullscreen Spaces too), ⌘Tab, the Dock, Mission
/// Control, closing or minimizing another window, a link from another app, waking the
/// Mac, a display change. Space plays a video, typing lands in the document, without a
/// click first. The page gets back the element it had (WebKit restores it once its view
/// is the key window's first responder), or the chrome field the user was editing.
///
/// What used to need a click:
/// - the key window's first responder was not the page: the window itself (a page view
///   removed while it had the focus: the outgoing page kept over a new tab until that one
///   painted, a split or fullscreen move), a chrome view that took it from a mouse-down (the
///   tab strip, Arc's root view) or another tab's page;
/// - the key window was not a window the user can see: an agent's off-screen window, or a
///   window on another Space (Kite active, several windows on several Spaces);
/// - the click that brought the window back did nothing but activate it (no first mouse).
///
/// `install()` repairs both at once when the app becomes active, the Space changes, a
/// window comes back from the Dock and the Mac or its displays wake, again on the next
/// turns (AppKit picks the key window after some of these notifications). A window
/// becoming key repairs itself (`BrowserWindowController.windowDidBecomeKey`), and so does a key press that finds
/// the page not listening (`willType`). A swipe to a full-screen Kite is a case of its own: macOS often leaves the
/// app the user came from active, so Kite takes the keyboard itself (`arrive`). Nothing
/// is moved that the user put there: a chrome field being edited, a Peek, the command bar.
@MainActor
enum KeyboardFocus {
    private static var observers: [NSObjectProtocol] = []

    static func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let app: [Notification.Name] = [NSApplication.didBecomeActiveNotification, NSApplication.didUnhideNotification,
                                        NSApplication.didChangeScreenParametersNotification]
        let windows: [Notification.Name] = [NSWindow.didDeminiaturizeNotification]
        let system: [Notification.Name] = [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                                           NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
        for name in app + windows {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { repairSoon(note.name.rawValue) }
            })
        }
        for name in system {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    if note.name == NSWorkspace.activeSpaceDidChangeNotification { spaceChanged() }
                    repairSoon(note.name.rawValue)
                }
            })
        }
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow else { return }
                if let controller = controller(for: window) { inFront.insert(ObjectIdentifier(controller)) }
                PageFullscreen.shared.nativeOwner(of: window)?.restoreKeyboardFocus(in: window)
            }
        })
        // Remembers the chrome field being edited when a window stops being key.
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow else { return }
                controller(for: window)?.rememberKeyboardFocus(in: window)
            }
        })
    }

    /// Repairs now and on the next turns: AppKit may pick the key window, or the window
    /// server finish the Space switch, after the notification.
    static func repairSoon(_ reason: String = "") {
        repair(reason)
        DispatchQueue.main.async { MainActor.assumeIsolated { repair(reason) } }
        for delay in [0.1, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { repair(reason) } }
        }
    }

    // MARK: A swipe to a full-screen Kite

    /// Browser windows whose full screen was on the Space in front when last looked at. One that wasn't and now is,
    /// is where the user just went. (With two displays the other display's Space changes too: a full-screen Kite
    /// that was there all along takes nothing from the app the user types in.)
    private static var inFront: Set<ObjectIdentifier> = []
    private static var visit = 0
    private static let logger = Logger(subsystem: "com.arturberkovics.kite", category: "Focus")
    /// When to look after a Space change: the swipe may still be under way at the first look, and an activation
    /// takes a moment or can be turned down.
    static let looks: [TimeInterval] = [0, 0.05, 0.12, 0.25, 0.4, 0.6, 0.9, 1.3, 1.8]

    static func spaceChanged() {
        visit += 1
        let current = visit, from = frontApp
        for (index, delay) in looks.enumerated() {
            let look = { @MainActor in if visit == current { arrive(from: from, look: index) } }
            if delay == 0 { look() } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { look() } }
            }
        }
    }

    /// The user is on a full-screen Kite's Space now: Kite becomes the active app and the page gets the keys,
    /// whichever app they came from. Tried again at each look until it is so.
    private static func arrive(from origin: pid_t?, look: Int) {
        let hosts = fullscreenHosts()
        inFront.formIntersection(hosts.compactMap { controller(for: $0).map(ObjectIdentifier.init) })
        guard let host = hosts.first(where: { controller(for: $0).map { !inFront.contains(ObjectIdentifier($0)) } ?? false }),
              let controller = controller(for: host) else { return }
        if isActive, isKey(host) {
            controller.restoreKeyboardFocus(in: host)
            inFront.insert(ObjectIdentifier(controller))
            if look > 0 { logger.notice("full-screen Space: keyboard taken at look \(look)") }
            return
        }
        guard !isBackground, host.attachedSheet == nil, NSApp.modalWindow == nil, !isCovered(host, origin: origin) else { return }
        if look == looks.count - 1 { logger.error("full-screen Space: macOS kept the keyboard with \(frontApp ?? 0)") }
        takeKeyboard(host, insist: look > 1)
        controller.restoreKeyboardFocus(in: host)
    }

    /// Full-screen windows on the Space in front, front to back: macOS full screen, edge to edge, or a page's.
    private static func fullscreenHosts() -> [NSWindow] {
        NSApp.orderedWindows.filter { window in
            let isFullScreen = (window as? BrowserWindow)?.inFullScreenSpace ?? (PageFullscreen.shared.nativeOwner(of: window) != nil)
            return isFullScreen && window.canBecomeKey && isEligibleKey(window) && controller(for: window) != nil
        }
    }

    /// Another app's window is in front of `host` on its display: a video over a desktop shared with other apps, a
    /// Split View neighbour, or something the user opened since the swipe (Spotlight, a launcher).
    private static func isCovered(_ host: NSWindow, origin: pid_t?) -> Bool {
        #if DEBUG
        if let testCovered { return testCovered(host) }
        #endif
        guard let screen = host.screen,
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                     CGWindowID(host.windowNumber)) as? [[String: Any]] else { return true }
        let bounds = CGDisplayBounds(display.uint32Value), front = frontApp
        return above.contains { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0 || (pid == front && pid != origin),
                  let box = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: box) else { return false }
            return bounds.intersects(rect)
        }
    }

    /// `activate()` only asks since macOS 14: with another app active that didn't yield, macOS may do nothing. So Kite
    /// asks the older way, which links from other apps already need (`kiteBringForward`), and if that didn't do it
    /// says what is true: the user went to this window (what the window server is told for a click on it).
    private static func takeKeyboard(_ host: NSWindow, insist: Bool) {
        #if DEBUG
        if let testTakeKeyboard { testTakeKeyboard(host, insist); return }
        #endif
        if insist { bringToFront(host) }
        NSApp.kiteBringForward(host)
    }

    private static func bringToFront(_ window: NSWindow) {
        typealias ProcessFor = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
        typealias SetFront = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let setFront = dlsym(skyLight, "_SLPSSetFrontProcessWithOptions"),
              let processFor = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") else { return }
        var process = ProcessSerialNumber()
        guard unsafeBitCast(processFor, to: ProcessFor.self)(getpid(), &process) == noErr else { return }
        let byUser: UInt32 = 0x200
        _ = unsafeBitCast(setFront, to: SetFront.self)(&process, UInt32(window.windowNumber), byUser)
    }

    private static var frontApp: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    // MARK: A key press

    /// Before a key goes to `window`: if the page should have it but isn't listening (the window itself has the
    /// focus, a page view the engine replaced, Chromium's page without its renderer), it is given the focus first,
    /// so the press that would have been lost counts.
    static func willType(_ event: NSEvent, in window: NSWindow?) {
        guard event.type == .keyDown, !event.isARepeat, event.modifierFlags.intersection([.command, .control]).isEmpty,
              let window, window.attachedSheet == nil, let controller = controller(for: window),
              !controller.keepsKeyboardFocus(window.firstResponder, in: window) else { return }
        let lost = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"
        controller.restoreKeyboardFocus(in: window)
        logger.notice("key press: \(lost, privacy: .public) had the focus, now \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing", privacy: .public)")
    }

    /// The key window is one the user sees, and its keystrokes go where they should.
    static func repair(_ reason: String = "") {
        guard isActive, NSApp.modalWindow == nil else { return }
        var key = NSApp.keyWindow
        if key == nil || !isEligibleKey(key!) {
            // Never another app's turn: only while Kite is active, only Kite's own windows.
            if let front = frontmostUserWindow() {
                makeKey(front)
                key = front
            }
        }
        // The page is in its own full-screen window: that one gets its keys, not the browser window behind it.
        if let browser = key, let full = controller(for: browser)?.keyboardPage?.window as? FullscreenWindow, full !== browser,
           browser is BrowserWindow, full.canBecomeKey, isEligibleKey(full) {
            makeKey(full)
            key = full
        }
        guard let key, key.attachedSheet == nil else { return }
        controller(for: key)?.restoreKeyboardFocus(in: key)
        #if DEBUG
        if logs { log(reason, key) }
        #endif
    }

    /// A window keystrokes may go to: on screen in the current Space, not an agent's.
    static func isEligibleKey(_ window: NSWindow) -> Bool {
        window.isVisible && window.alphaValue > 0 && !window.isMiniaturized && !AgentHeadless.isHiddenWindow(window) && isOnActiveSpace(window)
            && !isSystemAuxiliary(window)
    }

    /// AppKit's own windows around a fullscreen window (the titlebar shown at the top).
    private static func isSystemAuxiliary(_ window: NSWindow) -> Bool {
        guard controller(for: window) == nil else { return false }
        return NSStringFromClass(type(of: window)).contains("FullScreen")
    }

    /// The front browser window (or page fullscreen window) in the current Space.
    static func frontmostUserWindow() -> NSWindow? {
        NSApp.orderedWindows.first { window in
            (window is BrowserWindow || PageFullscreen.shared.nativeOwner(of: window) != nil)
                && window.canBecomeKey && isEligibleKey(window) && window.attachedSheet == nil && controller(for: window) != nil
        }
    }

    static func controller(for window: NSWindow) -> BrowserWindowController? {
        (window.windowController as? BrowserWindowController) ?? PageFullscreen.shared.nativeOwner(of: window)
    }

    /// A mouse button is going down: chrome views that take the focus for keyboard
    /// navigation (the tab strip, toolbar buttons, Arc's root) don't take it from a click,
    /// which leaves it in the page (Chromium's tab strip and toolbar never take it either).
    static var isMouseDown: Bool {
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: true
        default: false
        }
    }

    /// What `keyViewSelectionDirection` tells a view becoming first responder (browser and
    /// page fullscreen windows). AppKit orders in a window whose first responder is the
    /// window itself by selecting its first key view as if Tab had been pressed
    /// (`_setUpFirstResponder` → `_selectFirstKeyView`, `.selectingNext`), and WebKit then
    /// moves the page's focus to its first focusable element (`setInitialFocus`): entering
    /// page fullscreen put YouTube's focus in its search field, so Space typed a space there
    /// instead of pausing. Only a real Tab / ⇧Tab moves the focus into a page from its edge.
    static func selectionDirection(_ direction: NSWindow.SelectionDirection) -> NSWindow.SelectionDirection {
        guard direction != .directSelection else { return direction }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 48 { return direction }
        return .directSelection
    }

    // MARK: Seams (tests replace them; background test runs are never active)

    static var isActive: Bool {
        #if DEBUG
        if let testActive { return testActive }
        #endif
        return NSApp.isActive
    }

    private static func isKey(_ window: NSWindow) -> Bool { NSApp.keyWindow === window }

    private static var isBackground: Bool {
        #if DEBUG
        if testTakeKeyboard != nil { return false }
        #endif
        return AppDelegate.isBackground
    }

    static func makeKey(_ window: NSWindow) {
        #if DEBUG
        if let testMakeKey { testMakeKey(window); return }
        #endif
        window.makeKey()
    }

    static func isOnActiveSpace(_ window: NSWindow) -> Bool {
        #if DEBUG
        if let testOnActiveSpace { return testOnActiveSpace(window) }
        #endif
        return window.isOnActiveSpace || (window as? BrowserWindow)?.edgeFullScreen?.isOnActiveSpace == true
    }

    #if DEBUG
    static var testActive: Bool?
    static var testMakeKey: ((NSWindow) -> Void)?
    static var testOnActiveSpace: ((NSWindow) -> Bool)?
    static var testTakeKeyboard: ((NSWindow, Bool) -> Void)?
    static var testCovered: ((NSWindow) -> Bool)?

    /// `-KiteFocusLog YES`: prints each repair (debugging on a real screen).
    static let logs = LaunchArguments.bool("KiteFocusLog")

    private static func log(_ reason: String, _ key: NSWindow) {
        let responder = key.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        print("focus: \(reason) key=\(key.windowNumber) \(type(of: key)) responder=\(responder) active=\(NSApp.isActive)")
    }
    #endif
}

extension BrowserWindowController {
    /// The view keystrokes go to when no chrome field has them: the Peek's page, the page in
    /// page fullscreen, the focused split pane's page, else the selected tab's page.
    var keyboardPage: NSView? {
        guard let page = targetTab?.webView, page.window != nil, !page.isHiddenOrHasHiddenAncestor else { return nil }
        return page
    }

    /// Whether `responder` (the first responder of `host`) is where keys should go: a page,
    /// or something the user deliberately focused (a chrome text field, the command bar, a
    /// Peek, keyboard navigation of the tab strip). Not: the window itself, a view out of
    /// the window or hidden, another tab's page, a container of the page.
    func keepsKeyboardFocus(_ responder: NSResponder?, in host: NSWindow) -> Bool {
        let page = keyboardPage.flatMap { $0.window === host ? $0 : nil }
        // While a popover has the keyboard (the space editor's name field), AppKit still calls the browser window the
        // key window and answers with the popover's first responder: the keys are the popover's.
        if let popover = (responder as? NSView)?.window, popover !== host, popover.parent === host, popover.isVisible { return true }
        guard let view = responder as? NSView, view.window === host, !view.isHiddenOrHasHiddenAncestor else { return false }
        // Chromium's page is only a frame around the renderer, which is what takes keys.
        if let page = page as? ChromiumWebView, view === page { return !page.canFocusRenderer }
        if let page, view === page || view.isDescendant(of: page) { return true }
        // The outgoing page is still attached when we decide whether focus follows a tab
        // switch. Chromium's first responder is its inner renderer, not the WKWebView.
        if view is WKWebView || ArdiaCore.pageViewStatics?.isPageView?(view) == true { return false }
        if let editor = view as? NSText {
            // A field being edited: the field must be in the window and visible.
            guard let field = (editor.delegate as? NSView) ?? editor.superview else { return true }
            return field.window === host && !field.isHiddenOrHasHiddenAncestor
        }
        if let page, page.isDescendant(of: view) { return false }   // Arc's root, the page area
        // The chrome's root or the page area with no page in it yet: right only in a
        // window without a page (Arc's empty window).
        if view === chrome?.view || view === webContainer || view === host.contentView { return targetTab?.webView == nil }
        if view is BraveTabStrip || view is BraveButton { return NSApp.isFullKeyboardAccessEnabled }
        return true
    }

    /// Puts the keyboard focus back where it belongs in `host` (the key window) when it
    /// is lost: the chrome field the user was editing when the window stopped being key,
    /// else the page. A focus that is still right is left alone.
    func restoreKeyboardFocus(in host: NSWindow) {
        guard host.attachedSheet == nil, NSApp.modalWindow == nil, !isClosing else { return }
        if keepsKeyboardFocus(host.firstResponder, in: host) { return }
        // The field only right after the window came back (it was being edited then).
        if let field = rememberedField, ProcessInfo.processInfo.systemUptime - becameKeyAt < 1,
           field.window === host, !field.isHiddenOrHasHiddenAncestor, field.acceptsFirstResponder, host.makeFirstResponder(field) {
            if let range = rememberedSelection, let editor = field.currentEditor() as? NSTextView,
               NSMaxRange(range) <= (editor.string as NSString).length {
                editor.setSelectedRange(range)
            }
            return
        }
        if let page = keyboardPage, page.window === host {
            if let chromium = page as? ChromiumWebView, host.firstResponder === page { chromium.focusRenderer() }
            else { host.makeFirstResponder(page) }
        } else if host.firstResponder == nil || host.firstResponder === host, let view = chrome?.view, view.acceptsFirstResponder {
            host.makeFirstResponder(view)   // no page (Arc's empty window): menus still reach the controller
        }
    }

    /// The window stops being key: remember the chrome field being edited (restored by
    /// `restoreKeyboardFocus` if the focus is lost meanwhile). A page focus is not
    /// remembered: the page is the default.
    func rememberKeyboardFocus(in window: NSWindow) {
        guard window === self.window || PageFullscreen.shared.nativeOwner(of: window) === self else { return }
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
           let field = editor.delegate as? NSTextField, field.window === window {
            rememberedField = field
            rememberedSelection = editor.selectedRange()
        } else if let field = window.firstResponder as? NSTextField, field.window === window {
            rememberedField = field
            rememberedSelection = nil
        } else {
            rememberedField = nil
            rememberedSelection = nil
        }
    }
}
