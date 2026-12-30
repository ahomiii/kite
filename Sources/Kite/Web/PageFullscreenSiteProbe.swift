#if DEBUG
import AppKit
import WebKit

/// An optional signed-out public player probe. The caller supplies the URL. The
/// test only operates on its own off-screen window; no accounts or credentials.
@MainActor
enum PageFullscreenSiteProbe {
    static func run(_ app: AppDelegate, url: URL) async {
        guard AppDelegate.isTestBackground, AppPaths.isOverridden, WebKitPrivate.muteVerificationPages else { exit(2) }
        let controller = app.openWindow(model: BrowserModel(isPrivate: true))
        let tab = controller.model.newTab(url: nil)
        let page = tab.makeWebView()
        WebKitPrivate.setPageMuted(page, true)
        tab.load(url)
        controller.showSelectedTab()
        func js(_ body: String) async -> String {
            String(describing: (try? await page.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)) ?? "")
        }
        let deadline = CACurrentMediaTime() + 18
        while CACurrentMediaTime() < deadline {
            if await js("return !!document.querySelector('video')") == "1" { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard await js("return !!document.querySelector('video')") == "1" else {
            print("SITE \(url.host ?? "") no player. Title: " + (await js("return document.title")))
            fflush(stdout); exit(2)
        }
        // A watch page can replace the initial player while it boots or changes
        // ads. Start on a player that has actually presented a run of frames.
        let playbackDeadline = CACurrentMediaTime() + 22
        func startTime() async -> Double? {
            Double(await js("""
                const v=document.querySelector('video');
                if (!v) return -1;
                v.muted=true; v.volume=0;
                if (v.paused) { v.play().catch(()=>{}); document.getElementById('movie_player')?.playVideo?.(); }
                return v.readyState>=2 && v.videoWidth && !v.paused ? v.currentTime : -1;
                """))
        }
        var decoded = false
        var clickedPlay = false
        while CACurrentMediaTime() < playbackDeadline {
            if !clickedPlay {
                let position = await js("""
                    const v=document.querySelector('video');
                    const button=document.querySelector('.ytp-play-button,[data-a-target=player-play-pause-button]');
                    const r=button?.getBoundingClientRect();
                    return v?.paused && r?.width && r?.height ? [r.x+r.width/2,r.y+r.height/2].join(',') : '';
                    """).split(separator: ",").compactMap { Double($0) }
                if position.count == 2 {
                    PageFullscreenSelfTest.click(page, at: CGPoint(x: position[0], y: position[1]))
                    clickedPlay = true
                }
            }
            if let time = await startTime(), time >= 2 { decoded = true; break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if !decoded {
            let status = await js("""
                const v=document.querySelector('video');
                const overlay=document.querySelector('[data-a-target="player-overlay-content-message"],.ytp-error-content-wrap,.content-overlay-gate');
                return [v?.readyState,v?.networkState,v?.error?.message,overlay?.innerText?.slice(0,200)].join(' ');
                """)
            print("SITE player readiness, network, error and overlay: \(status)")
        }
        let origin = await js("return performance.timeOrigin")
        let start = Double(await js("return document.querySelector('video')?.currentTime")) ?? 0
        print("SITE \(url.host ?? "") decoded playback before the key=\(decoded), time=\(start)")
        controller.window?.makeFirstResponder(page)
        let theater = LaunchArguments.bool("KiteFullscreenTheater")
        if theater {
            _ = await js("if(!document.querySelector('ytd-watch-flexy[theater]')) document.querySelector('.ytp-size-button')?.click()")
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard await js("return !!document.querySelector('ytd-watch-flexy[theater]')") == "1" else {
                print("SITE theater mode unavailable"); fflush(stdout); exit(2)
            }
        }
        func geometry() async -> (rect: CGRect?, aspect: CGFloat) {
            let a = await js("""
                const v=document.querySelector('video'); if(!v || !v.videoWidth) return '';
                const r=v.getBoundingClientRect();return [r.x,r.y,r.width,r.height,v.videoWidth/v.videoHeight].join(',')
                """).split(separator: ",").compactMap { Double($0) }
            guard a.count == 5 else { return (nil, 0) }
            let z = page.pageZoom
            return (HostedVideoProbe.fit(a[4], in: CGRect(x: a[0]*z, y: a[1]*z, width: a[2]*z, height: a[3]*z)), a[4])
        }
        var valid = true
        for round in 1...3 {
            var priorTime = Double(await js("return document.querySelector('video')?.currentTime")) ?? start
            let before = await geometry()
            for entering in [true, false] {
                guard entering || PageFullscreen.shared.isFullscreen(page) else { valid = false; break }
                let reader = HostedVideoProbe(page: page, aspect: before.aspect)
                PageFullscreen.shared.didSwap = { observed, direction, hold in
                    if observed === page && direction == entering { reader.didSwap(hold) }
                }
                reader.start()
                PageFullscreenSelfTest.press("f", 3, in: page)
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                PageFullscreen.shared.didSwap = nil
                let current = await geometry()
                let aligned = reader.stop(expected: current.rect, label: "\(url.host ?? "") \(theater ? "theater" : "normal") \(round) \(entering ? "enter" : "exit")")
                let phase = await js("return !!document.fullscreenElement") == "1"
                let time = Double(await js("const v=document.querySelector('video');return v && !v.paused ? v.currentTime : -1")) ?? -1
                let playing = time > priorTime
                print("SITE native=\(phase) expected=\(entering) playbackAdvanced=\(playing)")
                valid = valid && aligned && phase == entering && playing
                priorTime = time
            }
        }
        let sameDocument = await js("return performance.timeOrigin") == origin
        print("SITE same document=\(sameDocument) continuous and aligned=\(valid && decoded && sameDocument)")
        fflush(stdout)
        exit(valid && decoded && sameDocument ? 0 : 2)
    }
}
/// Samples geometry of the GPU video surface every 1/120 s, independently
/// of the DOM and of the poster. Reading the presentation tree also sees
/// implicit transforms that have not yet reached their model-layer values.
@MainActor
final class HostedVideoProbe: NSObject {
    private weak var page: WKWebView?
    private var timer: Timer?
    private var samples: [CGRect?] = []
    private var keyTime = 0.0
    private var swapTime: Double?
    private var held = -1
    private let aspect: CGFloat

    init(page: WKWebView, aspect: CGFloat) { self.page = page; self.aspect = aspect }

    func start() {
        keyTime = CACurrentMediaTime()
        // A display link for an entirely off-screen app can remain suspended.
        // Sample the WindowServer presentation tree on the main run loop.
        let timer = Timer(timeInterval: 1.0/120, target: self, selector: #selector(sample), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func didSwap(_ duration: Double) { swapTime = CACurrentMediaTime(); held = Int(duration*1000) }

    static func fit(_ aspect: CGFloat, in box: CGRect) -> CGRect {
        guard aspect > 0 else { return .null }
        let width = min(box.width, box.height * aspect), height = width / aspect
        return CGRect(x: box.midX - width/2, y: box.midY - height/2, width: width, height: height)
    }

    /// The currently visible GPU video surface (`PageFullscreenMirrorView`'s live
    /// mirror while staging, else WebKit's `WebAVPlayerLayer`-backed `CALayerHost`),
    /// in viewport points measured from the top left. The reader never lays out the tree.
    static func video(in page: WKWebView, aspect: CGFloat) -> CGRect? {
        if let superview = page.superview,
           let mirror = superview.subviews.last(where: { $0 is PageFullscreenMirrorView }) as? PageFullscreenMirrorView,
           mirror.hasVideo {
            return mirror.presentedVideoRect()
        }
        guard aspect > 0, let root = page.layer, let presentedRoot = root.presentation(),
              let hostClass: AnyClass = NSClassFromString("CALayerHost") else { return nil }
        var best: CGRect?
        func walk(_ layer: CALayer) {
            for sub in layer.sublayers ?? [] where !sub.isHidden && sub.opacity > 0 {
                if sub.isKind(of: hostClass) {
                    let dimensions = NSSelectorFromString("videoDimensions")
                    guard let box = sub.superlayer, box.responds(to: dimensions),
                          let host = sub.presentation(), !host.bounds.isEmpty else { continue }
                    let bounds = host.convert(fit(aspect, in: host.bounds), to: presentedRoot)
                    let rect = page.isFlipped ? bounds : CGRect(x: bounds.minX, y: root.bounds.height - bounds.maxY,
                                                                 width: bounds.width, height: bounds.height)
                    if rect.width * rect.height > (best.map { $0.width * $0.height } ?? 0) { best = rect }
                } else { walk(sub) }
            }
        }
        walk(root)
        return best
    }

    @objc private func sample() {
        guard swapTime != nil, let page else { return }
        samples.append(Self.video(in: page, aspect: aspect))
    }

    func stop(expected: CGRect?, label: String) -> Bool {
        timer?.invalidate()
        let visible = samples.compactMap { $0 }
        let off = visible.filter { r in
            guard let e = expected else { return true }
            return max(abs(r.minX-e.minX), abs(r.maxX-e.maxX), abs(r.minY-e.minY), abs(r.maxY-e.maxY)) > 1
        }
        let hold = swapTime.map { Int(($0-keyTime)*1000) } ?? -1
        print("LAYER \(label) input-to-swap=\(hold)ms held=\(held)ms samples=\(samples.count) missing=\(samples.count-visible.count) misplaced=\(off.count) firstMisplaced=\(String(describing: off.first)) expected=\(String(describing: expected))")
        return swapTime != nil && !visible.isEmpty && off.isEmpty && visible.count == samples.count
    }
}
#endif
