import AppKit
import QuartzCore
import WebKit

/// Instant presentation stage for page fullscreen transitions.
///
/// WebKit + site JS can take 50–400 ms to re-layout and repaint a complex page
/// (YouTube Polymer, Twitch, streaming players) after entering or leaving
/// fullscreen. Rather than freezing the screen until layout finishes — or
/// transforming `WKWebView.layer` while WebKit concurrently mutates it — Kite
/// mirrors the live GPU video surface (`CALayerHost` with the same `contextId`)
/// in an isolated sibling overlay at the exact destination geometry on frame 1,
/// keeps it atomically synchronized across `WebAVPlayerLayer.resolveBounds`,
/// and hands off to WebKit's own layer tree in a single disabled-actions
/// transaction once the page's layout matches pixel-for-pixel.
@MainActor
enum PageFullscreenStage {
    struct HostedVideo {
        let box: CALayer
        let host: CALayer
        let contextId: UInt32
        let aspect: CGFloat
        /// Visible picture rect in `webView.layer` coordinates (top-left origin).
        let picture: CGRect
        let cornerRadius: CGFloat
        let preservesFlip: Bool
        let isCover: Bool
        let isFill: Bool
    }

    static func fit(_ aspect: CGFloat, in box: CGRect) -> CGRect {
        guard aspect > 0, box.width > 0, box.height > 0 else { return .zero }
        let width = min(box.width, box.height * aspect)
        let height = width / aspect
        return CGRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
    }

    static func videos(in page: WKWebView, presented: Bool = false) -> [HostedVideo] {
        guard let root = page.layer,
              let hostClass: AnyClass = NSClassFromString("CALayerHost") else { return [] }
        let targetRoot = presented ? (root.presentation() ?? root) : root
        let dimensionsSel = NSSelectorFromString("videoDimensions")
        let gravitySel = NSSelectorFromString("videoGravity")
        let rootBounds = root.bounds
        let flipped = page.isFlipped
        var out: [HostedVideo] = []

        func toTopLeft(_ r: CGRect) -> CGRect {
            flipped ? r : CGRect(x: r.minX, y: rootBounds.height - r.maxY, width: r.width, height: r.height)
        }

        func walk(_ layer: CALayer, depth: Int) {
            guard depth < 96 else { return }
            for sub in layer.sublayers ?? [] {
                if sub.isHidden || sub.opacity <= 0 { continue }
                if sub.isKind(of: hostClass),
                   let box = sub.superlayer, box.responds(to: dimensionsSel),
                   let cid = sub.value(forKey: "contextId") as? UInt32, cid != 0 {
                    let sourceHost = presented ? (sub.presentation() ?? sub) : sub
                    let hb = sourceHost.bounds
                    guard hb.width >= 1, hb.height >= 1 else { continue }
                    let dims = (box.value(forKey: "videoDimensions") as? NSSize) ?? .zero
                    guard dims.width >= 1, dims.height >= 1 else { continue }
                    let aspect: CGFloat = dims.width / dims.height
                    let gravity = box.responds(to: gravitySel) ? (box.value(forKey: "videoGravity") as? String ?? "") : ""
                    let isCover = gravity == "AVLayerVideoGravityResizeAspectFill"
                    let isFill = gravity == "AVLayerVideoGravityResize"
                    let inner = (isCover || isFill) ? hb : fit(aspect, in: hb)
                    let raw = toTopLeft(sourceHost.convert(inner, to: targetRoot))
                    guard raw.width >= 1, raw.height >= 1 else { continue }

                    // Clip against visible ancestor masksToBounds & detect player corner radius.
                    var visible = raw.intersection(CGRect(origin: .zero, size: rootBounds.size))
                    var radius: CGFloat = 0
                    var cur: CALayer? = box
                    var steps = 0
                    while let l = cur, l !== root, steps < 32 {
                        let ref = presented ? (l.presentation() ?? l) : l
                        if l.masksToBounds {
                            let lr = toTopLeft(ref.convert(ref.bounds, to: targetRoot))
                            visible = visible.intersection(lr)
                            if radius == 0, l.cornerRadius > 0,
                               abs(lr.minX - raw.minX) <= 2, abs(lr.minY - raw.minY) <= 2,
                               abs(lr.maxX - raw.maxX) <= 2, abs(lr.maxY - raw.maxY) <= 2 {
                                radius = l.cornerRadius
                            }
                        }
                        cur = l.superlayer
                        steps += 1
                    }
                    guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
                    let preservesFlip = (sub.value(forKey: "preservesFlip") as? Bool) ?? false
                    out.append(HostedVideo(box: box, host: sub, contextId: cid, aspect: aspect,
                                           picture: visible, cornerRadius: radius,
                                           preservesFlip: preservesFlip, isCover: isCover, isFill: isFill))
                } else {
                    walk(sub, depth: depth + 1)
                }
            }
        }
        walk(root, depth: 0)
        return out
    }

    static func findMainVideo(in page: WKWebView) -> HostedVideo? {
        let all = videos(in: page).filter { $0.picture.width >= 40 && $0.picture.height >= 40 }
        guard !all.isEmpty else { return nil }
        if all.count > 1, let window = page.window {
            let loc = window.mouseLocationOutsideOfEventStream
            let pt = page.convert(loc, from: nil)
            let p = page.isFlipped ? pt : NSPoint(x: pt.x, y: page.bounds.height - pt.y)
            if let under = all.first(where: { $0.picture.insetBy(dx: -8, dy: -8).contains(p) }) {
                return under
            }
        }
        return all.max { $0.picture.width * $0.picture.height < $1.picture.width * $1.picture.height }
    }

    static func findVideo(matching contextId: UInt32, in page: WKWebView, presented: Bool = false) -> HostedVideo? {
        let all = videos(in: page, presented: presented)
        if let exact = all.first(where: { $0.contextId == contextId }) { return exact }
        return all.max { $0.picture.width * $0.picture.height < $1.picture.width * $1.picture.height }
    }

    // MARK: - WindowServer capture (own-process window only; no Screen Recording prompt)

    nonisolated private static let windowImage: (@convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?).self)
    }()

    private static var warmed = false

    /// First capture in a process pays ~35 ms to initialize the WindowServer connection.
    /// Pre-warm once off the main thread so live captures take ~0.4–3 ms.
    static func prewarm(window: NSWindow?) {
        guard !warmed, let window, window.windowNumber > 0 else { return }
        if AppDelegate.isBackground && !AppDelegate.isTestBackground { return }
        warmed = true
        let id = UInt32(window.windowNumber)
        DispatchQueue.global(qos: .utility).async {
            _ = windowImage?(.null, 8, id, 1 | 16)?.takeRetainedValue()
        }
    }

    /// Captures the exact on-screen backing store of `webView` inside its current window.
    /// Works even when `FullscreenWindow` is already ordered above `webView.window`.
    static func capturePage(_ webView: WKWebView) -> CGImage? {
        if AppDelegate.isBackground && !AppDelegate.isTestBackground { return nil }
        guard let window = webView.window, window.windowNumber > 0, !webView.bounds.isEmpty,
              let create = windowImage,
              // kCGWindowListOptionIncludingWindow (8), kCGWindowImageBoundsIgnoreFraming (1)
              let image = create(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue() else { return nil }
        let size = window.frame.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = CGFloat(image.width) / size.width
        guard scale > 0, abs(CGFloat(image.height) / scale - size.height) < 2 else { return nil }
        let inWin = webView.convert(webView.bounds, to: nil)
        let crop = CGRect(x: inWin.minX * scale, y: (size.height - inWin.maxY) * scale,
                          width: inWin.width * scale, height: inWin.height * scale).integral
        guard let shot = image.cropping(to: crop), shot.width > 0, shot.height > 0 else { return nil }
        return shot
    }
}

/// Sibling overlay view that displays either:
/// - Entering: pure black backdrop + live mirrored `CALayerHost` at the centered fullscreen rect.
/// - Exiting: crisp inline page snapshot + live mirrored `CALayerHost` at the inline video rect.
///
/// Never mutates `WKWebView.layer` and passes all hit-testing straight through to the page.
@MainActor
final class PageFullscreenMirrorView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    let entering: Bool
    let targetRect: CGRect
    let savedSnapshot: CGImage?
    let savedPageSize: CGSize
    let savedInlineRect: CGRect
    let savedCornerRadius: CGFloat

    private let backdropLayer = CALayer()
    private var clipLayer: CALayer?
    private var mirrorHost: CALayer?
    private weak var trackedHost: CALayer?
    private var boundsObservation: NSKeyValueObservation?
    private(set) var trackedContextId: UInt32 = 0
    private var aspect: CGFloat = 0
    private var isCover = false
    private var isFill = false
    var hasVideo: Bool { mirrorHost != nil }

    init(frame: NSRect, entering: Bool, snapshot: CGImage?, video: PageFullscreenStage.HostedVideo?,
         targetRect: CGRect, cornerRadius: CGFloat,
         savedPageSize: CGSize = .zero, savedInlineRect: CGRect = .zero, savedCornerRadius: CGFloat = 0) {
        self.entering = entering
        self.targetRect = targetRect
        self.savedSnapshot = snapshot
        self.savedPageSize = savedPageSize
        self.savedInlineRect = savedInlineRect
        self.savedCornerRadius = savedCornerRadius
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        if entering {
            backdropLayer.backgroundColor = NSColor.black.cgColor
        } else if let snapshot {
            backdropLayer.contents = snapshot
            backdropLayer.contentsGravity = .resize
            backdropLayer.backgroundColor = NSColor.black.cgColor
        }
        layer?.addSublayer(backdropLayer)

        if let video, targetRect.width >= 1, targetRect.height >= 1,
           let hostClass = NSClassFromString("CALayerHost") as? CALayer.Type {
            let clip = CALayer()
            clip.frame = targetRect
            clip.masksToBounds = true
            clip.cornerRadius = cornerRadius
            clip.backgroundColor = NSColor.black.cgColor
            let mirror = hostClass.init()
            mirror.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            clip.addSublayer(mirror)
            layer?.addSublayer(clip)
            self.clipLayer = clip
            self.mirrorHost = mirror
            attach(to: video)
        }
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
    }

    private func attach(to video: PageFullscreenStage.HostedVideo) {
        boundsObservation?.invalidate()
        trackedHost = video.host
        trackedContextId = video.contextId
        aspect = video.aspect
        isCover = video.isCover
        isFill = video.isFill
        if let mirror = mirrorHost {
            mirror.setValue(video.contextId, forKey: "contextId")
            mirror.setValue(video.preservesFlip, forKey: "preservesFlip")
        }
        syncMirrorGeometry()
        // Stay atomically synchronized if WebKit's WebAVPlayerLayer.resolveBounds()
        // changes the remote CAContext size while the mirror is still visible.
        boundsObservation = video.host.observe(\.bounds, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.syncMirrorGeometry() }
        }
    }

    func refresh(from page: WKWebView) {
        guard mirrorHost != nil else { return }
        guard let current = PageFullscreenStage.findVideo(matching: trackedContextId, in: page) else { return }
        if current.host !== trackedHost || current.contextId != trackedContextId
            || abs(current.aspect - aspect) > 0.01 || current.isCover != isCover || current.isFill != isFill {
            attach(to: current)
        } else {
            syncMirrorGeometry()
        }
    }

    private func syncMirrorGeometry() {
        guard let mirror = mirrorHost, let clip = clipLayer, let orig = trackedHost else { return }
        let hb = orig.bounds
        guard hb.width >= 1, hb.height >= 1 else { return }
        let inner = (isCover || isFill) ? hb : PageFullscreenStage.fit(aspect, in: hb)
        guard inner.width >= 1, inner.height >= 1 else { return }
        let sx = clip.bounds.width / inner.width
        let sy = clip.bounds.height / inner.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mirror.bounds = CGRect(origin: .zero, size: hb.size)
        mirror.position = CGPoint(x: clip.bounds.midX, y: clip.bounds.midY)
        if isFill {
            mirror.transform = CATransform3DMakeScale(sx, sy, 1)
        } else {
            let s = isCover ? max(sx, sy) : min(sx, sy)
            mirror.transform = CATransform3DMakeScale(s, s, 1)
        }
        CATransaction.commit()
    }

    func teardown() {
        boundsObservation?.invalidate()
        boundsObservation = nil
        trackedHost = nil
        mirrorHost?.removeFromSuperlayer()
        mirrorHost = nil
        clipLayer?.removeFromSuperlayer()
        clipLayer = nil
        removeFromSuperview()
    }

    #if DEBUG
    /// Returns the presentation-tree rect of the mirrored GPU video layer in viewport top-left points.
    func presentedVideoRect() -> CGRect? {
        guard let root = layer, let presentedRoot = root.presentation(),
              let clip = clipLayer, let pClip = clip.presentation(),
              let mirror = mirrorHost, let pMirror = mirror.presentation(),
              pMirror.bounds.width >= 1, pMirror.bounds.height >= 1, aspect > 0 else { return nil }
        let inner = (isCover || isFill) ? pMirror.bounds : PageFullscreenStage.fit(aspect, in: pMirror.bounds)
        let inClip = pMirror.convert(inner, to: pClip).intersection(pClip.bounds)
        guard !inClip.isNull, inClip.width >= 1, inClip.height >= 1 else { return nil }
        return pClip.convert(inClip, to: presentedRoot)
    }
    #endif
}
