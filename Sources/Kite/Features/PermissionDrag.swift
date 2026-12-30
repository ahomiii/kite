import AppKit

/// Opens a System Settings privacy list (Full Disk Access…) and parks a small
/// card with Kite's icon right under that window, by its + and − buttons. The
/// user drags the icon into the list instead of hunting for Kite in a file
/// panel. The card follows the System Settings window, shows only while System
/// Settings is in front, and goes away once the permission is granted (Kite then
/// comes back to the front so the page that asked can look again), when System
/// Settings quits, or after 15 minutes.
@MainActor
enum PermissionDrag {
    enum Pane {
        case fullDiskAccess

        var url: URL? {
            switch self {
            case .fullDiskAccess: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
            }
        }

        /// Whether Kite already has the permission.
        var isGranted: Bool {
            switch self {
            case .fullDiskAccess:
                // Only readable with Full Disk Access (a TCC check, not a Unix permission check).
                let path = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
                guard let handle = FileHandle(forReadingAtPath: path) else { return false }
                try? handle.close()
                return true
            }
        }
    }

    static let settingsBundleID = "com.apple.systempreferences"
    private static var tracker: Tracker?

    /// Opens the pane and shows the drag card under it. Test runs never get here.
    static func open(_ pane: Pane) {
        guard let url = pane.url else { return }
        NSWorkspace.shared.open(url)
        guard !pane.isGranted, !AppDelegate.isTestBackground else { return }
        tracker?.stop()
        tracker = Tracker(pane: pane)
    }

    static func stop() {
        tracker?.stop()
        tracker = nil
    }

    // MARK: Placement

    nonisolated static let cardSize = NSSize(width: 290, height: 64)

    /// Where the card goes for a System Settings window `frame` (Cocoa coordinates)
    /// on a screen whose usable area is `visible`: just below the window, its left
    /// edge under the list's + and − buttons (the right-hand pane starts about a
    /// third of the way in). If there is no room below, it sits just inside the
    /// window's bottom edge; it never leaves the screen.
    static func cardOrigin(settings frame: NSRect, visible: NSRect, size: NSSize = cardSize) -> NSPoint {
        let sidebar = min(max(frame.width * 0.34, 150), 230)
        var x = frame.minX + sidebar + 8
        var y = frame.minY - 10 - size.height
        if y < visible.minY + 4 { y = frame.minY + 12 }
        x = min(max(x, visible.minX + 4), visible.maxX - size.width - 4)
        y = min(max(y, visible.minY + 4), visible.maxY - size.height - 4)
        return NSPoint(x: x, y: y)
    }

    /// The frontmost normal window of System Settings, in Cocoa coordinates.
    /// Window bounds come without Screen Recording permission (names don't).
    static func settingsWindowFrame() -> NSRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let pid = app.processIdentifier
        // Front-to-back order: the first big layer-0 window is the settings window.
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.width > 300, rect.height > 200 else { continue }
            // CG: top-left origin on the primary screen. Cocoa: bottom-left.
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        }
        return nil
    }

    // MARK: Tracker

    @MainActor private final class Tracker {
        let pane: Pane
        let panel: NSPanel
        var timer: Timer?
        let started = Date()
        var sawSettings = false
        var lastFrame: NSRect?

        init(pane: Pane) {
            self.pane = pane
            panel = NSPanel(contentRect: NSRect(origin: .zero, size: PermissionDrag.cardSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
            panel.animationBehavior = .utilityWindow
            panel.contentView = DragCard(frame: NSRect(origin: .zero, size: PermissionDrag.cardSize),
                                         onClose: { PermissionDrag.stop() })
            let t = Timer(timeInterval: 0.2, repeats: true) { _ in
                MainActor.assumeIsolated { PermissionDrag.tracker?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func stop() {
            timer?.invalidate()
            timer = nil
            panel.orderOut(nil)
        }

        func tick() {
            if pane.isGranted {
                PermissionDrag.stop()
                NSApp.activateKite()
                return
            }
            let age = Date().timeIntervalSince(started)
            let running = !NSRunningApplication.runningApplications(withBundleIdentifier: PermissionDrag.settingsBundleID).isEmpty
            if age > 15 * 60 || (!running && (sawSettings || age > 15)) {
                PermissionDrag.stop()
                return
            }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == PermissionDrag.settingsBundleID
            let dragging = (panel.contentView as? DragCard)?.isDragging == true
            guard front || dragging, let frame = PermissionDrag.settingsWindowFrame() else {
                if !dragging { panel.orderOut(nil) }
                return
            }
            sawSettings = true
            if frame != lastFrame || !panel.isVisible {
                lastFrame = frame
                let screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
                let visible = screen?.visibleFrame ?? frame
                panel.setFrameOrigin(PermissionDrag.cardOrigin(settings: frame, visible: visible))
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    // MARK: Card

    /// The whole card is the drag handle; what it drags is Kite.app itself.
    @MainActor private final class DragCard: NSView, NSDraggingSource {
        private let onClose: () -> Void
        private(set) var isDragging = false
        private let icon = NSImageView()

        init(frame: NSRect, onClose: @escaping () -> Void) {
            self.onClose = onClose
            super.init(frame: frame)
            wantsLayer = true

            let background = NSVisualEffectView(frame: bounds)
            background.material = .popover
            background.blendingMode = .behindWindow
            background.state = .active
            background.wantsLayer = true
            background.layer?.cornerRadius = 14
            background.layer?.cornerCurve = .continuous
            background.layer?.masksToBounds = true
            background.autoresizingMask = [.width, .height]
            addSubview(background)

            let arrow = NSImageView(image: NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil) ?? NSImage())
            arrow.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
            arrow.contentTintColor = .controlAccentColor
            arrow.frame = NSRect(x: 14, y: 22, width: 20, height: 20)
            addSubview(arrow)

            icon.image = NSApp.applicationIconImage
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.frame = NSRect(x: 40, y: 10, width: 44, height: 44)
            addSubview(icon)

            let label = NSTextField(labelWithString: "Drag Kite into the list")
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            label.textColor = .labelColor
            label.frame = NSRect(x: 92, y: 22, width: frame.width - 92 - 36, height: 20)
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)

            let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close") ?? NSImage(),
                                 target: self, action: #selector(closeCard))
            close.isBordered = false
            close.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
            close.contentTintColor = .secondaryLabelColor
            close.frame = NSRect(x: frame.width - 30, y: 22, width: 20, height: 20)
            addSubview(close)

            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel("Kite. Drag into the System Settings list.")
        }

        required init?(coder: NSCoder) { fatalError() }

        @objc private func closeCard() { onClose() }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func mouseDragged(with event: NSEvent) {
            guard !isDragging else { return }
            isDragging = true
            let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
            let image = NSApp.applicationIconImage ?? NSImage()
            item.setDraggingFrame(icon.frame, contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .link, .generic] : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            isDragging = false
        }
    }
}
