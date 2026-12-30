#if DEBUG || KITE_BENCH
import AppKit

/// Bench only (the `perceived` scenario): what the window server shows of one of Kite's
/// windows, sampled continuously on a background thread while an action runs. Works with
/// the window fully off-screen (`CGWindowListCreateImage` on the app's own window: the
/// window server's backing store, the image WebKit takes for its swipe snapshots; no
/// screen-recording permission, nothing on any display).
///
/// Each sample keeps a small grayscale copy of two regions: the page area and the whole
/// window (chrome feedback such as the tab's spinner or the address bar).
final class BenchFrameSampler: @unchecked Sendable {
    struct Frame {
        /// `BenchScenario.now()` clock (ms of uptime) when the capture started.
        let time: Double
        let page: [UInt8]
        let window: [UInt8]
    }

    static let width = 160, height = 100

    private let windowNumber: UInt32
    /// Page area in window points, top-left origin.
    private let pageRect: CGRect
    private let windowSize: CGSize
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var running = true
    private let done = DispatchSemaphore(value: 0)

    private typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static let create: Create? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")
        .map { unsafeBitCast($0, to: Create.self) }

    @MainActor
    init?(window: NSWindow, page: NSView) {
        guard Self.create != nil, window.windowNumber > 0 else { return nil }
        windowNumber = UInt32(window.windowNumber)
        let size = window.frame.size
        windowSize = size
        let inWindow = page.convert(page.bounds, to: nil)   // bottom-left origin, content view coordinates
        let contentHeight = window.contentView?.frame.height ?? size.height
        // The image covers the frame; content sits at the bottom of it (titlebar above).
        let top = size.height - contentHeight
        pageRect = CGRect(x: inWindow.minX, y: top + contentHeight - inWindow.maxY, width: inWindow.width, height: inWindow.height)
    }

    func start() {
        let thread = Thread { [self] in
            while true {
                lock.lock(); let go = running; lock.unlock()
                guard go else { break }
                let t = Double(DispatchTime.now().uptimeNanoseconds) / 1e6
                // kCGWindowListOptionIncludingWindow; nominal resolution | bounds ignore framing.
                if let image = Self.create?(.null, 8, windowNumber, 1 | 16)?.takeRetainedValue(),
                   let frame = sample(image, time: t) {
                    lock.lock(); frames.append(frame); lock.unlock()
                }
                usleep(1000)
            }
            done.signal()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() -> [Frame] {
        lock.lock(); running = false; lock.unlock()
        done.wait()
        lock.lock(); defer { lock.unlock() }
        return frames
    }

    private func sample(_ image: CGImage, time: Double) -> Frame? {
        guard image.bitsPerPixel == 32, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return nil }
        let row = image.bytesPerRow, length = CFDataGetLength(data)
        let scale = Double(image.width) / Double(max(1, windowSize.width))
        func thumb(_ rect: CGRect) -> [UInt8] {
            let w = Self.width, h = Self.height
            var px = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h {
                let py = Int((rect.minY + (Double(y) + 0.5) * rect.height / Double(h)) * scale)
                for x in 0..<w {
                    let pxX = Int((rect.minX + (Double(x) + 0.5) * rect.width / Double(w)) * scale)
                    let o = py * row + pxX * 4
                    guard py >= 0, pxX >= 0, pxX < image.width, py < image.height, o + 2 < length else { continue }
                    px[y * w + x] = UInt8((Int(bytes[o]) + Int(bytes[o + 1]) + Int(bytes[o + 2])) / 3)
                }
            }
            return px
        }
        return Frame(time: time, page: thumb(pageRect), window: thumb(CGRect(origin: .zero, size: windowSize)))
    }

    // MARK: Analysis

    /// Fraction of pixels that differ by more than a small threshold.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var changed = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 12 { changed += 1 }
        return Double(changed) / Double(a.count)
    }

    /// Mean and standard deviation of a thumbnail's brightness.
    static func stats(_ a: [UInt8]) -> (mean: Double, sd: Double) {
        guard !a.isEmpty else { return (0, 0) }
        let mean = a.reduce(0.0) { $0 + Double($1) } / Double(a.count)
        let variance = a.reduce(0.0) { $0 + (Double($1) - mean) * (Double($1) - mean) } / Double(a.count)
        return (mean, variance.squareRoot())
    }

    /// What the user saw after an action at `start`: when the page area first changed,
    /// first showed content (not a uniform fill), became visually complete (equal to the
    /// last frame from then on), and how long it showed a uniform fill meanwhile (blank)
    /// and how much of that was bright while the final page is dark (a white flash).
    static func analyze(_ frames: [Frame], start: Double) -> [String: Any] {
        let threshold = 0.004
        guard let before = frames.last(where: { $0.time < start }), let final = frames.last,
              let firstAfter = frames.firstIndex(where: { $0.time >= start }) else { return ["frames": frames.count] }
        let after = Array(frames[firstAfter...])
        var out: [String: Any] = ["frames": after.count]
        if after.count > 1 {
            let span = (after.last!.time - after.first!.time) / Double(after.count - 1)
            out["frameInterval"] = span
        }
        if let change = after.first(where: { difference($0.window, before.window) > 0.0005 }) {
            out["windowChange"] = change.time - start
        }
        if let change = after.first(where: { difference($0.page, before.page) > threshold }) {
            out["pageChange"] = change.time - start
        }
        let finalStats = stats(final.page)
        // Visually complete: from this frame on, everything matches the last frame.
        var complete = after.count - 1
        while complete > 0, difference(after[complete - 1].page, final.page) <= threshold { complete -= 1 }
        out["complete"] = after[complete].time - start
        var blank = 0.0, flash = 0.0
        var contentful: Double?
        for (index, frame) in after.enumerated() where index <= complete {
            let next = index + 1 < after.count ? after[index + 1].time : frame.time
            let s = stats(frame.page)
            let changed = difference(frame.page, before.page) > threshold
            if s.sd < 4, changed || stats(before.page).sd < 4 {
                blank += next - frame.time
                if s.mean > 160, finalStats.mean < 110 { flash += next - frame.time }
            } else if changed, contentful == nil {
                contentful = frame.time - start
            }
        }
        if let contentful { out["contentful"] = contentful }
        out["blank"] = blank
        out["flash"] = flash
        out["finalMean"] = finalStats.mean
        return out
    }
}
#endif
