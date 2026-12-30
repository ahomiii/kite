#if DEBUG || KITE_BENCH
import AppKit

/// Background test runs (`-KiteBackground YES`; debug and bench builds, not in shipping ones): nothing
/// Kite or AppKit opens may ever be ordered in on a display. Kite's own windows look after themselves (`BrowserWindow.hiddenSafe`);
/// this covers the rest: a test's plain windows, alerts, popovers and menus, which AppKit itself moves onto
/// the nearest screen when their parent is far off-screen. The user is working on this Mac.
///
/// A window that would touch a display is moved past all of them first and keeps its size. A menu goes
/// through everything opening and closing it does (filling, validation, its delegate, the tracking
/// notifications) except being drawn, and closes with nothing chosen: its tracking loop would also block
/// the test. Each case is recorded with the code that asked.
@MainActor
enum TestWindowGuard {
    /// What tried to appear on a display: class, title, frame and who asked.
    private(set) static var caught: [String] = []
    private static var installed = false

    static func install() {
        guard !installed, AppDelegate.isTestBackground, !AgentHeadless.capturable else { return }
        installed = true
        replaceFrames()
        replaceOrdering()
        replaceMenus()
        hideEngineWidgets()
    }

    /// Chromium's own windows (its JavaScript dialogs, bubbles, the hidden engine windows) are views widgets that
    /// place themselves on the nearest display after AppKit ordered them in, past the frame guards above. In a test
    /// run they are never drawn: fully transparent from the start, whatever the engine sets.
    private static func hideEngineWidgets() {
        guard let cls = NSClassFromString("NativeWidgetMacNSWindow") else { return }
        let selector = #selector(setter: NSWindow.alphaValue)
        guard let inherited = class_getInstanceMethod(cls, selector) else { return }
        typealias Function = @convention(c) (NSWindow, Selector, CGFloat) -> Void
        let call = unsafeBitCast(method_getImplementation(inherited), to: Function.self)
        let block: @convention(block) (NSWindow, CGFloat) -> Void = { window, _ in call(window, selector, 0) }
        let imp = imp_implementationWithBlock(block)
        // Its own override (never NSWindow's, which every other window uses).
        if !class_addMethod(cls, selector, imp, method_getTypeEncoding(inherited)) { method_setImplementation(inherited, imp) }
        for window in NSApp.windows where window.isKind(of: cls) { window.alphaValue = 0 }
    }

    static func isEngineWidget(_ window: NSWindow) -> Bool {
        NSStringFromClass(type(of: window)).contains("NativeWidgetMacNSWindow")
    }

    private static func touchesDisplay(_ rect: NSRect) -> Bool {
        NSScreen.screens.contains { $0.frame.intersects(rect.insetBy(dx: -24, dy: -24)) }
    }

    /// `rect` past the right edge of every display.
    private static func parked(_ rect: NSRect) -> NSRect {
        guard touchesDisplay(rect) else { return rect }
        let all = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }
        return rect.offsetBy(dx: all.maxX + AgentHeadless.offscreenDistance - min(rect.minX, all.minX), dy: 0)
    }

    private static func record(_ what: String) {
        let callers = Thread.callStackSymbols.dropFirst(2)
            .map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).joined(separator: " ") }
            .filter { !$0.contains("TestWindowGuard") && !$0.contains("assumeIsolated") }.prefix(14)
        caught.append(what)
        FileHandle.standardError.write(Data("TEST WINDOW GUARD: \(what)\n    \(callers.joined(separator: "\n    "))\n".utf8))
    }

    private static func describe(_ window: NSWindow) -> String {
        "\(type(of: window)) “\(window.title)” \(NSStringFromRect(window.frame))"
    }

    private static func replace(_ cls: AnyClass, _ name: String, isClassMethod: Bool = false, _ make: (IMP, Selector) -> Any) {
        let selector = NSSelectorFromString(name)
        guard let method = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector) else { return }
        method_setImplementation(method, imp_implementationWithBlock(make(method_getImplementation(method), selector)))
    }

    private static func replaceFrames() {
        // AppKit pulls titled windows back onto a screen; here they stay where they were put.
        replace(NSWindow.self, "constrainFrameRect:toScreen:") { _, _ in
            let block: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = { _, rect, _ in rect }
            return block
        }
        // A window already shown doesn't move onto a display either.
        replace(NSWindow.self, "setFrame:display:") { original, selector in
            typealias Function = @convention(c) (NSWindow, Selector, NSRect, Bool) -> Void
            let call = unsafeBitCast(original, to: Function.self)
            let block: @convention(block) (NSWindow, NSRect, Bool) -> Void = { window, rect, display in
                MainActor.assumeIsolated { call(window, selector, window.isVisible ? parked(rect) : rect, display) }
            }
            return block
        }
        replace(NSWindow.self, "setFrameOrigin:") { original, selector in
            typealias Function = @convention(c) (NSWindow, Selector, NSPoint) -> Void
            let call = unsafeBitCast(original, to: Function.self)
            let block: @convention(block) (NSWindow, NSPoint) -> Void = { window, point in
                MainActor.assumeIsolated {
                    call(window, selector, window.isVisible ? parked(NSRect(origin: point, size: window.frame.size)).origin : point)
                }
            }
            return block
        }
    }

    private static func replaceOrdering() {
        func park(_ window: NSWindow) {
            if isEngineWidget(window) { window.alphaValue = 0 }
            guard !window.isVisible, touchesDisplay(window.frame) else { return }
            record("window \(describe(window))")
            window.setFrameOrigin(parked(window.frame).origin)
        }
        /// AppKit placed it itself while ordering it in: off the display again.
        func recheck(_ window: NSWindow) {
            guard window.isVisible, touchesDisplay(window.frame) else { return }
            record("window moved by AppKit: \(describe(window))")
            window.setFrameOrigin(parked(window.frame).origin)
        }
        replace(NSWindow.self, "orderWindow:relativeTo:") { original, selector in
            typealias Function = @convention(c) (NSWindow, Selector, Int, Int) -> Void
            let call = unsafeBitCast(original, to: Function.self)
            let block: @convention(block) (NSWindow, Int, Int) -> Void = { window, place, other in
                MainActor.assumeIsolated {
                    if place != NSWindow.OrderingMode.out.rawValue { park(window) }
                    call(window, selector, place, other)
                    recheck(window)
                }
            }
            return block
        }
        for name in ["orderFront:", "orderBack:", "makeKeyAndOrderFront:"] {
            replace(NSWindow.self, name) { original, selector in
                typealias Function = @convention(c) (NSWindow, Selector, AnyObject?) -> Void
                let call = unsafeBitCast(original, to: Function.self)
                let block: @convention(block) (NSWindow, AnyObject?) -> Void = { window, sender in
                    MainActor.assumeIsolated { park(window); call(window, selector, sender); recheck(window) }
                }
                return block
            }
        }
        replace(NSWindow.self, "orderFrontRegardless") { original, selector in
            typealias Function = @convention(c) (NSWindow, Selector) -> Void
            let call = unsafeBitCast(original, to: Function.self)
            let block: @convention(block) (NSWindow) -> Void = { window in
                MainActor.assumeIsolated { park(window); call(window, selector); recheck(window) }
            }
            return block
        }
    }

    private static func replaceMenus() {
        // Every way to pop a menu ends in one of these (WebKit's context menu in the first).
        replace(NSMenu.self, "popUpMenuPositioningItem:atLocation:inView:") { _, _ in
            let block: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in
                MainActor.assumeIsolated { openUnseen(menu) }
                return false   // nothing chosen
            }
            return block
        }
        replace(NSMenu.self, "popUpContextMenu:withEvent:forView:", isClassMethod: true) { _, _ in
            let block: @convention(block) (AnyObject, NSMenu, NSEvent, NSView) -> Void = { _, menu, _, _ in
                MainActor.assumeIsolated { openUnseen(menu) }
            }
            return block
        }
        replace(NSMenu.self, "popUpContextMenu:withEvent:forView:withFont:", isClassMethod: true) { _, _ in
            let block: @convention(block) (AnyObject, NSMenu, NSEvent, NSView, NSFont?) -> Void = { _, menu, _, _, _ in
                MainActor.assumeIsolated { openUnseen(menu) }
            }
            return block
        }
    }

    /// What AppKit does around showing a menu, without showing it.
    private static func openUnseen(_ menu: NSMenu) {
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()   // validates the items
        menu.delegate?.menuWillOpen?(menu)
        record("menu “\(menu.title)” [\(menu.items.prefix(6).map(\.title).joined(separator: ", "))]")
        menu.delegate?.menuDidClose?(menu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
    }
}
#endif
