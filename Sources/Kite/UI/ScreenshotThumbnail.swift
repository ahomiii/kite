import AppKit

/// Tells a window that covers the menu bar when macOS's floating screenshot thumbnail is
/// under it, so it can step down for as long as the thumbnail is there.
///
/// `screencaptureui` starts with every capture and quits a few seconds after the thumbnail
/// is gone. It draws the thumbnail in a transparent window as large as the display, at the
/// menu bar's level, so neither the window's frame nor its level shows whether there is a
/// thumbnail. Which window a click would hit does: the transparent part takes no clicks.
/// (The folder it makes in TemporaryItems appears only once a thumbnail is dragged.)
/// Costs nothing until a capture: the checks run only while `screencaptureui` does.
@MainActor
final class ScreenshotThumbnail {
    static let shared = ScreenshotThumbnail()
    private static let bundleID = "com.apple.screencaptureui"

    private final class Follower {
        weak var window: NSWindow?
        var showing = false
        /// Checks in a row without the thumbnail: its slide-in misses one or two.
        var misses = 0
        let changed: () -> Void
        init(_ window: NSWindow, changed: @escaping () -> Void) {
            self.window = window
            self.changed = changed
        }
    }

    private var followers: [ObjectIdentifier: Follower] = [:]
    private var observation: NSKeyValueObservation?
    private var timer: Timer?
    private var pid: pid_t?
    /// Windows already looked up, by number: whether `screencaptureui` owns them.
    private var owned: [Int: Bool] = [:]

    /// `changed` runs whenever `isShowing(over:)` changes for `window`. Safe to call repeatedly.
    func follow(_ window: NSWindow, changed: @escaping () -> Void) {
        let id = ObjectIdentifier(window)
        if followers[id]?.window === window { return }
        followers[id] = Follower(window, changed: changed)
        guard observation == nil else { return }
        // Also reports apps without a Dock icon, which the launch notifications leave out.
        observation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.processesChanged() }
        }
        processesChanged()
    }

    func unfollow(_ window: NSWindow) {
        guard followers.removeValue(forKey: ObjectIdentifier(window)) != nil else { return }
        stopIfUnused()
    }

    func isShowing(over window: NSWindow) -> Bool {
        followers[ObjectIdentifier(window)]?.showing ?? false
    }

    private func stopIfUnused() {
        followers = followers.filter { $0.value.window != nil }
        guard followers.isEmpty else { return }
        observation = nil
        pid = nil
        stopTimer()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        owned = [:]
    }

    private func processesChanged() {
        pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.processIdentifier
        guard pid != nil else {
            stopTimer()
            check()
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func check() {
        stopIfUnused()
        for follower in Array(followers.values) {
            guard let window = follower.window else { continue }
            let showing: Bool
            if pid == nil {
                showing = false
            } else if let frame = window.screen?.frame {
                // Look beneath the window while it covers the thumbnail, from the top once it doesn't.
                let above = window.level.rawValue > Int(CGWindowLevelForKey(.mainMenuWindow)) ? window.windowNumber : 0
                let visible = Self.isThumbnail(on: frame) { point in
                    self.isOwned(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: above))
                }
                follower.misses = visible ? 0 : follower.misses + 1
                // Don't cover it in the middle of a click or at the start of a drag.
                showing = visible || (follower.showing && (follower.misses < 3 || NSEvent.pressedMouseButtons != 0))
            } else {
                showing = false
            }
            guard showing != follower.showing else { continue }
            follower.showing = showing
            follower.changed()
        }
    }

    private func isOwned(_ number: Int) -> Bool {
        guard number > 0 else { return false }
        if let known = owned[number] { return known }
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(number)) as? [[String: Any]]
        let result = pid != nil && info?.first?[kCGWindowOwnerPID as String] as? pid_t == pid
        owned[number] = result
        return result
    }

    /// The thumbnail sits in a bottom corner (the left one in right-to-left languages). On
    /// macOS 27 its clickable area starts 75 pt up and about 10 pt in, and is at least 40 pt
    /// tall and 25 pt wide there, also for a very flat or very narrow picture. A hit in the
    /// middle of the screen too means the capture controls are up, and stepping down would
    /// put a black strip in the picture.
    static func isThumbnail(on frame: NSRect, hit: (NSPoint) -> Bool) -> Bool {
        let y = frame.minY + 92
        return (hit(NSPoint(x: frame.maxX - 24, y: y)) || hit(NSPoint(x: frame.minX + 24, y: y)))
            && !hit(NSPoint(x: frame.midX, y: frame.midY))
    }
}
