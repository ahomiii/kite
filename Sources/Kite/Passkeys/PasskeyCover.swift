import AppKit
import WebKit

/// Hides the helper Chrome while it runs a passkey request: a Kite window over Chrome's that shows Kite's window as it
/// was, with clear holes where the user has something to see. In a window it lies over all of Kite's window,
/// so Kite keeps its active look while Chrome is the active app. It is not opaque to the window server (Chrome
/// would count itself hidden and drop the request), though everything it draws is. Clicks in a hole reach what is
/// under it; a click on the rest cancels. In full screen the request happens on the desktop Space, so the cover goes
/// into a Space of its own above all others (OverlaySpace), stays put while the display slides between Spaces below
/// it, and fills the display at a level above the menu bar and the Dock.
///
/// Holes open over every window that appeared after the cover did and belongs to the request: Chrome's windows other
/// than its main one (the system passkey sheet, Chrome's own dialogs and bubbles) and windows of other processes
/// (the system's "Allow Google Chrome to access your accounts with saved passkeys?" alert, password and keychain
/// prompts). `reveal()` also opens one over Chrome's main window, so whatever Chrome draws there can be seen.
@MainActor final class PasskeyCover {
    private let window: NSWindow
    private let view = CoverView()
    private var tracker: Timer?
    private let fullScreen: Bool
    /// Windows on screen when the cover appeared; they are not the request's.
    private let before: Set<Int>
    private var revealed = false
    private var moved = false
    /// The first time something of the request became visible through a hole: what, and where (screen points).
    var onVisible: ((String, CGRect) -> Void)?
    private(set) var visible = false

    /// `frame` in screen points (bottom left origin). `snapshot` shows Kite's window, which is at `kiteFrame`.
    init(frame: NSRect, fullScreen: Bool, snapshot: NSImage?, kiteFrame: NSRect, background: NSColor, onClick: @escaping () -> Void) {
        self.fullScreen = fullScreen
        // Every window that exists now, on any Space: from full screen the request happens on another Space,
        // whose windows are not on screen yet.
        let all = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        before = Set(all.compactMap { $0[kCGWindowNumber as String] as? Int })
        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        window.level = fullScreen ? NSWindow.Level(Int(CGWindowLevelForKey(.mainMenuWindow)) + 2) : .floating
        // In full screen the cover goes into a Space of its own above all others (OverlaySpace), the only kind of
        // window seen to stay put while macOS slides to the desktop Space and back: a full screen auxiliary window
        // slides out with Kite's Space, and one on every Space slides in with the desktop's (window list at
        // 100 samples a second on a test Mac). On every Space is the fallback.
        window.collectionBehavior = fullScreen ? [.canJoinAllSpaces, .stationary, .ignoresCycle]
                                               : [.ignoresCycle, .fullScreenAuxiliary]
        view.image = snapshot
        view.imageRect = NSRect(x: kiteFrame.minX - frame.minX, y: kiteFrame.minY - frame.minY,
                                width: kiteFrame.width, height: kiteFrame.height)
        // In a window Kite's own content shows around the cover, so only the snapshot is drawn; in full screen
        // the whole display is Kite's.
        view.background = fullScreen ? background : nil
        view.onClick = onClick
        window.contentView = view
    }

    /// Puts the cover up and returns once the window server shows it, plus a frame: Chrome, asked to show itself
    /// right after, otherwise came on screen 19 ms before the cover did (window list on a test Mac).
    func show() async {
        window.orderFrontRegardless()
        window.display()
        CATransaction.flush()
        if fullScreen {
            // The log says which kind of cover the user saw: the one in its own Space stays put, the fallback slides.
            let started = ProcessInfo.processInfo.systemUptime
            let made = OverlaySpace.make(holding: window)
            var why = made.why
            if let overlay = made.space {
                if await overlay.holds(within: 0.5) {
                    self.overlay = overlay
                } else {
                    overlay.end()
                    why = "the window server did not put the cover into it within 0.5s"
                }
            }
            if self.overlay != nil {
                PasskeyHelper.trace("cover: own Space after \(String(format: "%.3fs", ProcessInfo.processInfo.systemUptime - started))")
            } else {
                PasskeyHelper.trace("cover: on every Space (slides with the desktop), own Space failed: \(why ?? "?")")
                window.orderFrontRegardless()
            }
        }
        if !(await onScreen(within: 0.2)), let overlay {
            // In its Space but not on screen: back to the cover on every Space.
            overlay.end()
            self.overlay = nil
            PasskeyHelper.trace("cover: own Space not shown, on every Space instead")
            window.orderFrontRegardless()
            _ = await onScreen(within: 0.2)
        }
        let fps = max(window.screen?.maximumFramesPerSecond ?? 60, 30)
        try? await Task.sleep(nanoseconds: UInt64(1_000_000_000 / fps) + 2_000_000)
    }

    private var overlay: OverlaySpace?

    /// Whether the window server shows the cover, asked every 4 ms for up to `seconds`.
    private func onScreen(within seconds: TimeInterval) async -> Bool {
        let number = CGWindowID(window.windowNumber)
        let started = ProcessInfo.processInfo.systemUptime
        while true {
            let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], number) as? [[String: Any]] ?? []
            if info.first?[kCGWindowIsOnscreen as String] as? Bool == true { return true }
            if ProcessInfo.processInfo.systemUptime - started >= seconds { return false }
            try? await Task.sleep(nanoseconds: 4_000_000)
        }
    }

    /// Opens a hole over Chrome's main window too, for what Chrome shows inside it.
    func reveal() { revealed = true }

    private static func list() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    /// Processes whose windows are the system's own furniture (the Dock's Space switching layer, the menu bar,
    /// screen sharing's menu), never part of a request.
    private static let furniture: Set<String> = ["Dock", "Window Server", "WindowManager", "SystemUIServer", "Control Center",
                                                 "ControlCenter", "Notification Center", "NotificationCenter", "SSMenuAgent", "Spotlight",
                                                 "TextInputMenuAgent", "TextInputSwitcher"]

    /// Follows the request's windows. `chrome` is Chrome's main window (screen points, top left origin).
    func track(pid: pid_t, chrome: CGRect) {
        tracker?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHoles(pid: pid, chrome: chrome) }
        }
        RunLoop.main.add(timer, forMode: .common)
        tracker = timer
        updateHoles(pid: pid, chrome: chrome)
    }

    private func updateHoles(pid: pid_t, chrome: CGRect) {
        let own = Int(getpid())
        let display = window.screen?.frame.size ?? NSScreen.main?.frame.size ?? .zero
        var found: [(String, CGRect)] = []
        let list = Self.list()
        if fullScreen, !moved, let mine = list.first(where: { $0[kCGWindowNumber as String] as? Int == window.windowNumber }),
           let bounds = (mine[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
           abs(bounds.minX - window.frame.minX) > 2 {
            // Seen in the window list while the display slides between Spaces: the user saw the cover move.
            moved = true
            PasskeyHelper.trace("cover: moved with the Space switch (x \(Int(bounds.minX)))")
        }
        for info in list {
            guard let number = info[kCGWindowNumber as String] as? Int, !before.contains(number),
                  let owner = info[kCGWindowOwnerPID as String] as? Int, owner != own,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width > 40, bounds.height > 40 else { continue }
            let name = info[kCGWindowOwnerName as String] as? String ?? "?"
            if owner == Int(pid) {
                // By size: macOS may move the window Chrome opens at launch (below the menu bar, for one).
                let isMain = abs(bounds.width - chrome.width) < 8 && abs(bounds.height - chrome.height) < 8
                if isMain && !revealed { continue }
                found.append((isMain ? "chrome" : "chrome-window", bounds))
            } else {
                // Another app's window: a system prompt, unless it is furniture or fills the display.
                guard !Self.furniture.contains(name), bounds.width < display.width * 0.9 || bounds.height < display.height * 0.9 else { continue }
                found.append((name, bounds))
            }
        }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let holes = found.map { _, rect in
            NSRect(x: rect.minX - window.frame.minX, y: top - rect.maxY - window.frame.minY, width: rect.width, height: rect.height)
        }.filter { $0.intersects(view.bounds) }
        if !visible, let first = found.first(where: { $0.0 != "chrome" }) {
            visible = true
            onVisible?(first.0, first.1)
        }
        if holes != view.holes { view.holes = holes; view.needsDisplay = true }
    }

    /// Takes the cover away once Kite is active again and, from full screen, its window is on the shown Space
    /// again, with a short fade so nothing flashes.
    func dismiss(window kiteWindow: NSWindow?) {
        tracker?.invalidate()
        tracker = nil
        view.holes = []
        view.needsDisplay = true
        var observers: [NSObjectProtocol] = []
        var done = false
        let overlay = self.overlay
        self.overlay = nil
        let finish = { [window] in
            guard !done else { return }
            done = true
            observers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                window.animator().alphaValue = 0
            }, completionHandler: { window.orderOut(nil); overlay?.end() })
        }
        // A Space slide takes about half a second after it is announced; the cover, which stays put on every Space,
        // hides it until then.
        let settle = { DispatchQueue.main.asyncAfter(deadline: .now() + (self.fullScreen ? 0.35 : 0.12)) { finish() } }
        let ready = { NSApp.isActive && (!self.fullScreen || kiteWindow?.isOnActiveSpace != false) }
        if ready() {
            settle()
        } else {
            let check = { (_: Notification) in if ready() { settle() } }
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                                               object: nil, queue: .main, using: check))
            observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                    object: nil, queue: .main, using: check))
        }
        // Kite may not come back to the front, or the Space may never change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { finish() }
    }

    /// Kite's window as it looks now, exactly: the window server's picture of it (the app's own window needs no
    /// screen recording permission), with the pages, the text being typed and the rounded corners. The function
    /// is deprecated, so it is looked up at run time; without it the window's views draw themselves, with each
    /// visible page's snapshot where the page is.
    static func snapshot(of window: NSWindow) async -> NSImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if window.windowNumber > 0, let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
            // One window (optionIncludingWindow), without its shadow (boundsIgnoreFraming), at the display's scale.
            let capture = unsafeBitCast(symbol, to: Capture.self)
            if let image = capture(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue(),
               image.width > 1, image.height > 1 {
                return NSImage(cgImage: image, size: window.frame.size)
            }
        }
        guard let content = window.contentView else { return nil }
        let size = content.bounds.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        var pages: [(NSRect, NSImage)] = []
        for page in Self.pages(in: content) where !page.isHiddenOrHasHiddenAncestor && page.bounds.width >= 1 {
            let configuration = WKSnapshotConfiguration()
            configuration.afterScreenUpdates = false
            if let image = try? await page.takeSnapshot(configuration: configuration) {
                pages.append((page.convert(page.bounds, to: content), image))
            }
        }
        // The views draw themselves into the bitmap; the pages, which draw in another process, go on top.
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: rep)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for (rect, image) in pages {
            let frame = content.isFlipped ? NSRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height) : rect
            image.draw(in: frame)
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    private static func pages(in view: NSView) -> [WKWebView] {
        if let page = view as? WKWebView { return [page] }
        return view.subviews.flatMap { pages(in: $0) }
    }
}

/// A Space of its own above every other Space, holding one window, through SkyLight's private Space calls (looked up
/// at run time; without them the window simply stays on every Space). macOS leaves such a Space alone when it slides
/// between the desktop and a full screen Space, as it does for its own alerts and Notification Center.
@MainActor final class OverlaySpace {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Create = @convention(c) (Int32, Int32, CFDictionary?) -> UInt64
    private typealias SetLevel = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias Spaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias Windows = @convention(c) (Int32, CFArray, CFArray) -> Void
    private typealias Destroy = @convention(c) (Int32, UInt64) -> Int32

    private static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }

    private typealias CopyWindows = @convention(c) (Int32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>,
                                                     UnsafeMutablePointer<UInt64>) -> Unmanaged<CFArray>?

    private let connection: Int32
    private let space: UInt64
    private let window: Int
    private let copyWindows: CopyWindows

    private init(connection: Int32, space: UInt64, window: Int, copyWindows: CopyWindows) {
        self.connection = connection
        self.space = space
        self.window = window
        self.copyWindows = copyWindows
    }

    /// The Space holding `window`, or nil and why not. Test runs with "nospace" in -KitePasskeyTest take the
    /// fallback, as if the calls were missing.
    ///
    /// The level and show calls' answers are not checked: on macOS 27 they hand the work to the window server
    /// asynchronously and return whatever the last call inside left behind (SkyLight's code read with lldb; a test
    /// program got -1342177280 from both while the Space worked), so checking them for 0 sent the cover to the
    /// sliding fallback depending on the caller (seen in Thunder, 2026-12-08). Whether the window really is in the
    /// Space is asked of the window server instead (`holds`).
    static func make(holding window: NSWindow) -> (space: OverlaySpace?, why: String?) {
        if PasskeyHelper.test.contains("nospace") { return (nil, "test switch nospace") }
        guard window.windowNumber > 0 else { return (nil, "cover has no window number") }
        guard let main = symbol("SLSMainConnectionID", Connection.self), let create = symbol("SLSSpaceCreate", Create.self),
              let level = symbol("SLSSpaceSetAbsoluteLevel", SetLevel.self), let show = symbol("SLSShowSpaces", Spaces.self),
              let add = symbol("SLSAddWindowsToSpaces", Windows.self),
              let copy = symbol("SLSCopyWindowsWithOptionsAndTags", CopyWindows.self) else { return (nil, "a SkyLight call is missing") }
        let connection = main()
        let space = create(connection, 1, nil)
        guard space != 0 else { return (nil, "SLSSpaceCreate returned no Space") }
        _ = level(connection, space, 100)
        _ = show(connection, [NSNumber(value: space)] as CFArray)
        add(connection, [NSNumber(value: window.windowNumber)] as CFArray, [NSNumber(value: space)] as CFArray)
        return (OverlaySpace(connection: connection, space: space, window: window.windowNumber, copyWindows: copy), nil)
    }

    /// Whether the window server lists the window in the Space, asked every 2 ms for up to `seconds` (it took 2 to
    /// 14 ms on a test Mac).
    func holds(within seconds: TimeInterval) async -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        while true {
            var set: UInt64 = 0, clear: UInt64 = 0
            let list = copyWindows(connection, 0, [NSNumber(value: space)] as CFArray, 0x2, &set, &clear)?.takeRetainedValue()
            if ((list as? [NSNumber]) ?? []).contains(where: { $0.intValue == window }) { return true }
            if ProcessInfo.processInfo.systemUptime - started >= seconds { return false }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// Takes the window out and removes the Space.
    func end() {
        if let remove = Self.symbol("SLSRemoveWindowsFromSpaces", Windows.self) {
            remove(connection, [NSNumber(value: window)] as CFArray, [NSNumber(value: space)] as CFArray)
        }
        _ = Self.symbol("SLSHideSpaces", Spaces.self)?(connection, [NSNumber(value: space)] as CFArray)
        _ = Self.symbol("SLSSpaceDestroy", Destroy.self)?(connection, space)
    }
}

private final class CoverView: NSView {
    var image: NSImage?
    var imageRect = NSRect.zero
    var background: NSColor?
    var holes: [NSRect] = []
    var onClick: (() -> Void)?

    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.set()
        bounds.fill(using: .copy)
        if let background { background.setFill(); bounds.fill() }
        image?.draw(in: imageRect)
        guard !holes.isEmpty else { return }
        let paths = holes.map { NSBezierPath(roundedRect: $0, xRadius: 12, yRadius: 12) }
        // What shows through casts its own shadow on the cover, so the cover draws one.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        shadow.set()
        NSColor.black.setFill()
        paths.forEach { $0.fill() }
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .copy
        NSColor.clear.setFill()
        paths.forEach { $0.fill() }
        NSGraphicsContext.current?.compositingOperation = .sourceOver
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}
