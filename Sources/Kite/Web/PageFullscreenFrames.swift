#if DEBUG
import AppKit
import ImageIO

/// Samples the WindowServer backing store of just the isolated off-screen test
/// window, including while its main thread is in AppKit/WebKit. The poster has a
/// known 16:9 green field. Its edges, interior and letterbox must agree with the
/// independent inline or fullscreen geometry for the dimensions of EACH image.
final class PageFullscreenFrames: @unchecked Sendable {
    private typealias Capture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
    private static let capture = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray")
        .map { unsafeBitCast($0, to: Capture.self) }
    private let diagnostic: URL?
    private let selection = NSLock()
    private let browserID: UInt32
    private var fullscreenID: UInt32?
    @MainActor func select(_ window: NSWindow) {
        selection.withLock { fullscreenID = UInt32(window.windowNumber) }
    }
    private let inlineLocal: CGRect
    private let inlineSize: CGSize
    private let fullVideo: CGRect
    private let fullSize: CGSize
    private let queue = DispatchQueue(label: "Kite fullscreen frame verification")
    private var timer: DispatchSourceTimer?
    private var inlineCount = 0, fullCount = 0, badCount = 0
    private var firstBad = ""
    private var orderChangesDuringCapture = 0
    private var signature: UInt64?
    private var enterKey: Double?, exitKey: Double?
    private var firstFull: Double?, firstInline: Double?

    func markInput(entering: Bool) {
        queue.sync {
            if entering { enterKey = CACurrentMediaTime() } else { exitKey = CACurrentMediaTime() }
        }
    }

    @MainActor
    init(window: NSWindow, inlineSize: CGSize, inlineVideo: CGRect, fullSize: CGSize, fullViewport: CGRect? = nil, name: String) {
        diagnostic = LaunchArguments.string("KiteFullscreenFrameOutput").map { URL(fileURLWithPath: $0).appendingPathComponent(name + ".png") }
        browserID = UInt32(window.windowNumber)
        inlineLocal = inlineVideo
        self.inlineSize = inlineSize
        self.fullSize = fullSize
        let vp = fullViewport ?? CGRect(origin: .zero, size: fullSize)
        let scale = min(vp.width / 16, vp.height / 9)
        fullVideo = CGRect(x: vp.minX + (vp.width - scale * 16) / 2, y: vp.minY + (vp.height - scale * 9) / 2,
                           width: scale * 16, height: scale * 9)
    }

    /// Quartz may redact a hardware video plane even in an app-owned window.
    /// Measure this before changing the viewport. If the moving picture is
    /// capturable, run the very same whole-window checker on it.
    func canReadInlineMovie() async -> Bool {
        var signatures: Set<UInt64> = []
        for _ in 0..<4 {
            queue.sync {
                signature = nil
                sample()
                if let signature { signatures.insert(signature) }
            }
            try? await Task.sleep(nanoseconds: 45_000_000)
        }
        return queue.sync {
            let readable = signatures.count >= 2 && badCount == 0
            inlineCount = 0; badCount = 0; firstBad = ""
            return readable
        }
    }

    /// A navigation can finish before WebKit presents the fixture's poster.
    /// Require the reference picture before timing or sampling the keystroke.
    func waitForInlinePicture() async -> Bool {
        let deadline = CACurrentMediaTime() + 3
        while CACurrentMediaTime() < deadline {
            let ready = queue.sync {
                sample()
                let ready = signature != nil && inlineCount > 0 && badCount == 0
                signature = nil; inlineCount = 0; badCount = 0; firstBad = ""
                return ready
            }
            if ready { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.sample() }
        timer.resume()
    }

    func stop() -> (valid: Bool, report: String) {
        timer?.cancel()
        timer = nil
        return queue.sync {
            let enter = firstFull.flatMap { end in enterKey.map { Int((end-$0)*1000) } }
            let exit = firstInline.flatMap { end in exitKey.map { Int((end-$0)*1000) } }
            let report = "\(inlineCount) inline, \(fullCount) fullscreen, \(badCount) invalid samples, \(orderChangesDuringCapture) captures crossed a window order change; first correct enter/exit \(enter ?? -1)/\(exit ?? -1) ms. \(firstBad)"
            return (inlineCount > 0 && fullCount > 0 && badCount == 0 && enter != nil && exit != nil, report)
        }
    }

    private func sample() {
        // A single WindowServer composition of BOTH app-owned surfaces.
        // The fixed crop also records the first/last order change without a
        // race between reading Kite state and grabbing an individual window.
        // A named-window capture includes the backing of an ordered-out
        // window. Read its WindowServer visibility on both sides of the grab.
        // If ordering changed during acquisition, that list no longer describes
        // a single composition. Immediately acquire the new ordered pair.
        func visibleFullscreen() -> UInt32? {
            guard let id = selection.withLock({ fullscreenID }),
                  let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
                  let info = list.first, (info[kCGWindowIsOnscreen as String] as? Bool) == true,
                  (info[kCGWindowAlpha as String] as? Double ?? 0) > 0 else { return nil }
            return id
        }
        let full = visibleFullscreen()
        var ids = [full, browserID].compactMap { $0 }.map { UnsafeRawPointer(bitPattern: Int($0)) }
        guard let windows = CFArrayCreate(nil, &ids, ids.count, nil),
              let image = Self.capture?(.null, windows, 1 | 16)?.takeRetainedValue(),
              image.bitsPerPixel == 32, let data = image.dataProvider?.data,
              let p = CFDataGetBytePtr(data), image.bytesPerRow * image.height <= CFDataGetLength(data) else {
            if full != visibleFullscreen() { orderChangesDuringCapture += 1; sample(); return }
            fail("window group capture unavailable"); return
        }
        if full != visibleFullscreen() { orderChangesDuringCapture += 1; sample(); return }
        let size = CGSize(width: image.width, height: image.height)
        // A Space can transform each entire window in the composite. Locate
        // its opaque chrome independently of the expected video. The fullscreen
        // surface has square corners; the browser can protrude on either side.
        func span(_ length: Int, alpha: (Int) -> UInt8) -> Range<Int> {
            var lo = 0, hi = length
            while lo < hi && alpha(lo) < 240 { lo += 1 }
            while hi > lo && alpha(hi-1) < 240 { hi -= 1 }
            return lo..<hi
        }
        let rows = span(image.height) { p[$0*image.bytesPerRow + (image.width/2)*4 + 3] }
        guard rows.count > 8 else { fail("no opaque window in capture", image); return }
        func columns(_ row: Int) -> Range<Int> {
            span(image.width) { p[row*image.bytesPerRow + $0*4 + 3] }
        }
        var cols = columns((rows.lowerBound+rows.upperBound)/2)
        var showsFull = false
        if full != nil {
            let top = columns(rows.lowerBound+2), bottom = columns(rows.upperBound-3)
            let left = max(top.lowerBound, bottom.lowerBound), right = min(top.upperBound, bottom.upperBound)
            if right > left, abs(CGFloat(right-left) - CGFloat(rows.count)*fullSize.width/fullSize.height) <= 2 {
                showsFull = true
                cols = left..<right
            }
        }
        let canvas = showsFull ? fullSize : inlineSize
        let width = CGFloat(cols.count), height = CGFloat(rows.count)
        let scale = min(width/canvas.width, height/canvas.height)
        guard scale >= 0.5, abs(width - canvas.width*scale) <= 2,
              abs(height - canvas.height*scale) <= 2 else {
            fail("unexpected surface \(width)×\(height) for window \(canvas)", image); return
        }
        if showsFull { fullCount += 1 } else { inlineCount += 1 }
        let picture = showsFull ? fullVideo : inlineLocal
        let rect = picture.applying(CGAffineTransform(scaleX: scale, y: scale))
            .offsetBy(dx: CGFloat(cols.lowerBound)+(width-canvas.width*scale)/2,
                      dy: CGFloat(rows.lowerBound)+(height-canvas.height*scale)/2)

        // CGWindowList's 32-bit image is little-endian BGRA. Green dominates
        // both other channels in every fixture pixel, including the moving bar.
        func green(_ x: Int, _ y: Int) -> Bool {
            let i = y * image.bytesPerRow + x * 4
            return Int(p[i + 1]) > max(Int(p[i]), Int(p[i + 2])) + 50 && p[i + 3] > 220
        }
        // Stripes through the four quadrants catch a missing half, off-center
        // video, or a stale inline frame. Ignore only the single raster edge.
        for fy in [0.20, 0.50, 0.80] {
            let y = min(image.height - 1, max(0, Int(rect.minY + rect.height * fy)))
            for x in cols {
                let left = Double(x) + 0.5 - rect.minX, right = rect.maxX - Double(x) - 0.5
                if min(abs(left), abs(right)) <= scale { continue }
                if green(x, y) != (left > 0 && right > 0) { fail("at \(x),\(y) expected \(rect) in \(size)", image); return }
            }
        }
        for fx in [0.18, 0.70] {
            let x = min(image.width - 1, max(0, Int(rect.minX + rect.width * fx)))
            for y in rows {
                let top = Double(y) + 0.5 - rect.minY, bottom = rect.maxY - Double(y) - 0.5
                if min(abs(top), abs(bottom)) <= scale { continue }
                if green(x, y) != (top > 0 && bottom > 0) { fail("at \(x),\(y) expected \(rect) in \(size)", image); return }
            }
        }
        // The encoded bar is darker green and changes position every frame.
        // A retained poster can have the correct colors but never moves.
        var marker: UInt64 = 0
        let y = Int(rect.midY)
        for column in 0..<64 {
            let x = Int(rect.minX + rect.width * (Double(column) + 0.5)/64)
            if p[y * image.bytesPerRow + x * 4 + 1] < 190 { marker |= 1 << column }
        }
        signature = marker
        let now = CACurrentMediaTime()
        if showsFull && enterKey != nil && firstFull == nil { firstFull = now }
        if !showsFull && exitKey != nil && firstInline == nil { firstInline = now }
    }

    private func fail(_ message: String, _ image: CGImage? = nil) {
        badCount += 1
        guard firstBad.isEmpty else { return }
        let since = (exitKey ?? enterKey).map { Int((CACurrentMediaTime()-$0)*1000) } ?? -1
        firstBad = "\(exitKey == nil ? "enter" : "exit") +\(since) ms \(message)"
        if let diagnostic, let image,
           let writer = CGImageDestinationCreateWithURL(diagnostic as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(writer, image, nil)
            CGImageDestinationFinalize(writer)
        }
    }
}
#endif
