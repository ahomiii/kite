#if DEBUG
import AppKit
import WebKit

/// Self-test of the PointerPredictor (owner: pointer prediction): `-KitePointerPredictSelfTest YES`
/// in a background run (`-KiteBackground YES -KiteDataDir <tmp>`). Prints "  ok   …" /
/// "  FAIL …" lines, "  ..   …" measurements and "POINTER PREDICT SELFTEST: n passed, m failed";
/// exits 0 only when nothing failed. Every default it changes (performance mode, layout,
/// counters) is put back.
///
/// It never moves the real pointer and posts no event anywhere: pointer samples (time,
/// location) go straight into `PointerPredictor.pointerMoved` / `mouseDown`, the rest timer
/// is driven through `tick(now:)`, and the Preloader's grace is shortened. Pages come from a
/// loopback server.
@MainActor
enum PointerPredictSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KitePointerPredictSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let defaults = UserDefaults.standard
        let keys = [PerformanceMode.defaultsKey, "interface"] + Predict.Counter.allCases.map(\.key)
        let saved = keys.map { defaults.object(forKey: $0) }
        let interface = Preferences.shared.interface
        let runner = Runner(app)
        let finish = { (reason: String?) in
            Preferences.shared.interface = interface
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            if let reason { runner.check(false, reason) }
            print("POINTER PREDICT SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 420) { MainActor.assumeIsolated { finish("timed out") } }
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { MainActor.assumeIsolated { finish("terminated") } }
        term.resume()
        Runner.signalSource = term
        Task { @MainActor in
            await runner.run()
            finish(nil)
        }
    }

    // MARK: Helpers

    /// A strip of the test's own: fixed rectangles, real tabs.
    final class FakeStrip: PointerTabStrip {
        var frame: NSRect?
        let vertical: Bool
        /// A sidebar on the window's right.
        var trailing = false
        var pointerStripIsTrailing: Bool { trailing }
        var tabs: [PointerTabFrame] = []
        init(frame: NSRect?, vertical: Bool) {
            self.frame = frame
            self.vertical = vertical
        }
        var pointerStripIsVertical: Bool { vertical }
        var pointerStripFrame: NSRect? { frame }
        func pointerTabFrames() -> [PointerTabFrame] { frame == nil ? [] : tabs }
    }

    struct Sample { var t: Double, x: Double, y: Double }

    /// One synthetic gesture: from a rest at `start`, the path, then a click or a rest.
    struct Gesture {
        var start: Sample
        var events: [Sample]
        var click: Sample?
        var target: Tab?
        var end: Double { events.last?.t ?? start.t }
    }

    struct Random {
        var source: TinyNet.Random
        init(seed: UInt64) { source = TinyNet.Random(seed: seed) }
        mutating func uniform(_ low: Double, _ high: Double) -> Double { low + (high - low) * Double(source.nextFloat()) }
        mutating func normal() -> Double {
            let u = max(1e-7, Double(source.nextFloat())), v = Double(source.nextFloat())
            return (-2 * log(u)).squareRoot() * cos(2 * Double.pi * v)
        }
    }

    /// A human-like aimed movement: minimum-jerk speed profile (Flash & Hogan), duration from
    /// Fitts' law with jitter, a curved path, sometimes an overshoot and a corrective
    /// sub-movement, 120 Hz events with timing jitter and 0.35 pt of sensor noise.
    static func humanPath(from s: (x: Double, y: Double), to e: (x: Double, y: Double), at t0: Double,
                          random: inout Random, skew: Double = 1) -> [Sample] {
        let dx = e.x - s.x, dy = e.y - s.y
        let distance = max(1, (dx * dx + dy * dy).squareRoot())
        let duration = (0.18 + 0.11 * log2(1 + distance / 40)) * random.uniform(0.85, 1.2)
        let curvature = random.uniform(-0.12, 0.12)
        let overshoot = random.uniform(0, 1) < 0.3 ? random.uniform(0.03, 0.10) : 0
        var samples: [Sample] = []
        var t = t0
        func segment(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double), _ length: Double, _ bend: Double) {
            let sx = b.x - a.x, sy = b.y - a.y
            let span = max(1e-6, (sx * sx + sy * sy).squareRoot())
            let start = t
            while true {
                t += 1.0 / 120 + random.uniform(-0.0008, 0.0008)
                // skew < 1 warps time so that the speed peaks early and the deceleration is long.
                let tau = pow(min(1, (t - start) / length), skew)
                let m = tau * tau * tau * (10 - 15 * tau + 6 * tau * tau)
                let off = bend * span * sin(Double.pi * m)
                samples.append(Sample(t: t, x: a.x + sx * m - sy / span * off + 0.35 * random.normal(),
                                      y: a.y + sy * m + sx / span * off + 0.35 * random.normal()))
                if tau >= 1 { break }
            }
        }
        if overshoot > 0 {
            let far = (x: e.x + dx * overshoot, y: e.y + dy * overshoot)
            segment(s, far, duration * 0.85, curvature)
            segment(far, e, duration * 0.22, 0)
        } else {
            segment(s, e, duration, curvature)
        }
        return samples
    }

    @MainActor private final class Runner {
        static var signalSource: DispatchSourceSignal?
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        var server: SelfTestHTTPServer!
        var port: UInt16 = 0
        var predictor: PointerPredictor { PointerPredictor.shared }
        var preloader: Preloader { Preloader.shared }
        /// The time of the event being fed (the engine recorder reads it).
        var now = 1000.0
        var calls: [(time: Double, tabs: [Tab], wake: Bool)] = []
        var lefts = 0

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  ..   \(text)"); fflush(stdout) }
        func f(_ value: Double, _ digits: Int = 3) -> String { String(format: "%.\(digits)f", value) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.02) }
            return condition()
        }

        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

        func recordEngine() {
            calls.removeAll()
            lefts = 0
            predictor.engine = PointerPredictor.Engine(
                preloadTabs: { [unowned self] tabs, _, wake, _ in self.calls.append((self.now, tabs, wake)) },
                pointerLeft: { [unowned self] _ in self.lefts += 1 })
        }

        /// Runs a gesture through the predictor; `until`: stop feeding after this time.
        func feed(_ gesture: Gesture, strip: PointerTabStrip?, model: BrowserModel?, until cutoff: Double = .infinity) {
            predictor.attachForTesting(strip: strip, model: model)
            now = gesture.start.t
            predictor.pointerMoved(x: gesture.start.x, y: gesture.start.y, time: gesture.start.t)
            for sample in gesture.events where sample.t <= cutoff {
                now = sample.t
                predictor.pointerMoved(x: sample.x, y: sample.y, time: sample.t)
                predictor.tick(now: sample.t)
            }
            guard cutoff >= gesture.end else { return }
            if let click = gesture.click {
                now = click.t
                predictor.tick(now: click.t)
                predictor.mouseDown(x: click.x, y: click.y, time: click.t)
            } else {
                now = gesture.end + 0.15
                predictor.tick(now: now)
                now = gesture.end + PointerPredictor.labelWait + 0.2
                predictor.tick(now: now)
            }
        }

        /// A straight gesture at constant velocity (vx, vy) pt/s for `count` 8 ms events, after a rest at `start`.
        func straight(from start: (x: Double, y: Double), velocity: (x: Double, y: Double), count: Int, at t0: Double) -> Gesture {
            let events = (1...count).map { k -> Sample in
                let t = t0 + 0.008 * Double(k)
                return Sample(t: t, x: start.x + velocity.x * (t - t0), y: start.y + velocity.y * (t - t0))
            }
            return Gesture(start: Sample(t: t0 - 0.5, x: start.x, y: start.y), events: events, click: nil, target: nil)
        }

        // MARK: Run

        func run() async {
            server = try? SelfTestHTTPServer(route: { path in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("<!doctype html><title>\(path)</title><body><h1>\(path)</h1>".utf8)
                return response
            })
            guard let server else { check(false, "test server"); return }
            port = await server.start()
            defer { server.stop() }
            predictor.runsTimer = false
            predictor.autoTrains = false
            predictor.missesPerKept = 1   // the checks below look at every movement   // no training but the ones the test asks for
            NetWriter.interval = 0         // the file is read after each of them
            PointerPredictor.start()
            Predict.forget()
            Preferences.shared.performanceMode = .performance
            guard Predict.modelsAllowed else {
                let process = ProcessInfo.processInfo
                check(false, "Predict.modelsAllowed in Performance (low power \(process.isLowPowerModeEnabled), thermal \(process.thermalState.rawValue); a constrained or expensive network also stops it)")
                return
            }
            check(predictor.isActive && !predictor.isMonitorInstalled, "Performance: active, no monitor without a key browser window")
            await sleep(0.5)   // the switch's own load (and training check) is done before anything is logged

            math()
            let synthetic = SyntheticLayouts(url: url)
            if LaunchArguments.string("KitePointerPredictOnly") == "bench" { features(); await learning(synthetic); return }
            if LaunchArguments.string("KitePointerPredictOnly") == "favorites" { await favorites(); return }
            await realWindows()
            segmentation(synthetic)
            preGate(synthetic)
            features()
            decisions(synthetic)
            await learning(synthetic)
            await schedule()
            edgeCases(synthetic)
            await geometryHorizontal()
            await geometryVertical()
            await endToEnd()
            timing(synthetic)
            await forgetting()
            await favorites()   // last: it forgets what was learned between its sweeps
        }

        // MARK: Real windows (the regression of Dec 7)

        /// Realistic page-to-tab movements through the real code path: a real window of each
        /// layout (off screen, never shown), the strip and rows read from its views, every move
        /// and click an NSEvent handed to the predictor as its tracking area / monitor would.
        /// Before the fix the Vertical strip was the whole window (the sidebar's `visibleRect`
        /// is not limited to its bounds), so no point ever passed the pre-gate and nothing was
        /// logged: 0 rows from 100 such movements (Horizontal: 351).
        func realWindows() async {
            for interface in [Interface.arc, .brave] {
                let name = interface == .arc ? "Vertical" : "Horizontal"
                let (controller, model) = await window(interface)
                for i in 0..<12 { _ = model.newTab(url: url("/r\(i)"), select: false) }
                await sleep(0.5)
                guard let window = controller.window, let content = window.contentView, let strip = controller.pointerTabStrip,
                      let rect = strip.pointerStripFrame else { check(false, "\(name): a real window with a strip"); continue }
                if let arc = controller.chrome as? ArcChrome, let sidebar = arc.sidebar {
                    let docked = sidebar.convert(sidebar.bounds, to: nil)
                    check(rect == docked && rect.width < content.bounds.width / 2,
                          "Vertical, real window: the strip is the docked sidebar (\(rect)), not more of the window (its visibleRect: \(sidebar.visibleRect))")
                } else {
                    check(rect.height <= 60 && rect.width < content.bounds.width, "Horizontal, real window: the strip is the tab row (\(rect))")
                }
                predictor.attachForTesting(strip: nil, model: nil)
                predictor.track(controller)
                let frames = strip.pointerTabFrames()
                func event(_ type: NSEvent.EventType, _ p: (x: Double, y: Double), _ t: Double) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: p.y), modifierFlags: [], timestamp: t,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .mouseMoved ? 0 : 1)
                }
                // The owner and the monitor both hand over the same move: it counts once.
                let t0 = ProcessInfo.processInfo.systemUptime + 5
                if let e = event(.mouseMoved, (700, 300), t0) {
                    let before = predictor.movesHandled
                    predictor.deliverForTesting(e)
                    predictor.deliverForTesting(e)
                    check(predictor.movesHandled == before + 1, "\(name): a move that arrives twice (tracking area and monitor) is handled once")
                }
                let store = predictor.sampleStore
                predictor.learning.queue.sync {}
                let rowsBefore = store.totalAppended
                var random = Random(seed: 42)
                var t = t0 + 1
                let n = 60
                for _ in 0..<n {
                    let target = frames[Int(random.uniform(0, Double(frames.count) - 1e-9))].frame
                    let w = content.bounds
                    let start = interface == .arc ? (random.uniform(rect.maxX + 150, w.maxX - 40), random.uniform(60, w.maxY - 60))
                                                  : (random.uniform(60, w.maxX - 60), random.uniform(80, rect.minY - 200))
                    let end = (Double(target.midX) + random.uniform(-0.3, 0.3) * Double(target.width),
                               Double(target.midY) + random.uniform(-0.3, 0.3) * Double(target.height))
                    t += 1
                    if let e = event(.mouseMoved, start, t) { predictor.deliverForTesting(e) }
                    let path = PointerPredictSelfTest.humanPath(from: start, to: end, at: t + 0.3, random: &random)
                    for sample in path {
                        if let e = event(.mouseMoved, (sample.x, sample.y), sample.t) { predictor.deliverForTesting(e) }
                        predictor.tick(now: sample.t)
                    }
                    let last = path.last!
                    t = last.t + random.uniform(0.03, 0.4)   // a click right away, or after resting on the tab
                    predictor.tick(now: t)
                    if let e = event(.leftMouseDown, (last.x, last.y), t) { predictor.deliverForTesting(e) }
                    if let e = event(.leftMouseUp, (last.x, last.y), t + 0.08) { predictor.deliverForTesting(e) }
                    t += 0.1
                }
                predictor.track(nil)
                predictor.learning.queue.sync {}
                let (rows, values) = store.readAll()
                let added = store.totalAppended - rowsBefore
                var movements = 0, onTab = 0
                for row in max(0, rows - added)..<rows {
                    let target = row * PointerLearning.width + PointerLearning.inputWidth
                    guard values[target + PointerLearning.Target.firstOfMovement] > 0 else { continue }
                    movements += 1
                    if values[target + PointerLearning.Target.ended] > 0 { onTab += 1 }
                }
                check(movements >= n * 3 / 4 && onTab >= movements * 9 / 10,
                      "\(name), real window: \(n) page-to-tab movements and clicks log \(added) rows from \(movements) movements, \(onTab) labelled \"ended on a tab\"")
                window.close()
                await sleep(0.3)
            }
        }

        // MARK: Pure math

        func math() {
            let tol = 1e-4
            let p = PointerMath.tabProbabilities(extents: [(0, 0.1), (0.1, 0.2), (0.2, 0.3)], priors: [1, 1, 1].map { $0 / 3.0 },
                                                 mu: 0.15, sigma: 0.05)
            let m1 = PointerMath.phi(-1) - PointerMath.phi(-3), m2 = PointerMath.phi(1) - PointerMath.phi(-1)
            check(abs(m2 - 0.682689) < 1e-5 && abs(m1 - 0.157305) < 1e-5, "Φ: ±1σ holds 68.27 %, 1σ…3σ 15.73 %")
            // Equal priors: what misses every tab weighs like one more tab, so each P is its own mass.
            check(abs(p[0] - m1) < tol && abs(p[1] - m2) < tol && abs(p[2] - p[0]) < tol,
                  "Gaussian integral over each tab's extent, normalised with the mass on no tab (\(p.map { f($0, 4) }))")
            // Heading 0.5 strip lengths past the last tab: that tab is not likely just because it is nearest.
            let past = PointerMath.tabProbabilities(extents: [(0, 0.1), (0.1, 0.2), (0.2, 0.3)], priors: [1, 1, 1].map { $0 / 3.0 },
                                                    mu: 0.8, sigma: 0.1)
            check(past[2] < 0.001 && past[2] > 0 && past[2] > past[1], "a landing far from every tab leaves them all unlikely (\(past.map { f($0, 6) }))")
            let q = PointerMath.tabProbabilities(extents: [(0, 0.1), (0.1, 0.2), (0.2, 0.3)], priors: [0.5, 0.25, 0.25],
                                                 mu: 0.15, sigma: 0.05)
            let w = [0.5 * m1, 0.25 * m2, 0.25 * m1]
            let qTotal = w.reduce(0, +) + (1 - (2 * m1 + m2)) / 3
            check(zip(q, w.map { $0 / qTotal }).allSatisfy { abs($0 - $1) < tol }, "the prior multiplies (\(q.map { f($0, 4) }))")
            // Favourites grid: four tiles share an extent with a row of equal mass next to it.
            let grid = PointerMath.tabProbabilities(extents: [(0, 0.1), (0, 0.1), (0, 0.1), (0, 0.1), (0.1, 0.2)],
                                                    priors: [0.2, 0.2, 0.2, 0.2, 0.2], mu: 0.1, sigma: 0.05)
            let half = PointerMath.phi(0) - PointerMath.phi(-2)   // each extent's mass; the rest is on no tab
            check(grid.prefix(4).allSatisfy { abs($0 - half / 4) < tol } && abs(grid[4] - half) < tol,
                  "favourites grid: the shared extent's mass is split, not counted per tile (\(grid.map { f($0, 3) }))")
            let unequal = PointerMath.tabProbabilities(extents: [(0, 0.1), (0, 0.1), (0.1, 0.2)], priors: [0.6, 0.2, 0.2], mu: 0.1, sigma: 0.05)
            check(abs(unequal[0] / unequal[1] - 3) < 1e-6 && abs(unequal[0] + unequal[1] - unequal[2] * 2) < tol,
                  "…split between the tiles by prior (\(unequal.map { f($0, 3) }))")
            let mixedGrid = PointerMath.tabProbabilities(extents: [(0, 0.1), (0.1, 0.2), (0, 0.1), (0, 0.1), (0, 0.1)],
                                                     priors: [0.2, 0.2, 0.2, 0.2, 0.2], mu: 0.1, sigma: 0.05)
            check(zip(mixedGrid, [0, 4, 1, 2, 3]).allSatisfy { abs($0 - grid[$1]) < tol },
                  "nonadjacent tiles with the same extent share the row's mass")
            let far = PointerMath.tabProbabilities(extents: [(0, 0.1)], priors: [1], mu: 50, sigma: 0.01)
            check(far == [0], "no mass anywhere: no probability")

            let day = 24 * 3600.0, now = 1e9
            check(abs(PointerMath.priorWeight(selections: [now - 7 * day], now: now) - (1 + exp(-1))) < 1e-12
                  && PointerMath.priorWeight(selections: [now, now], now: now) == 3 && PointerMath.priorWeight(selections: [], now: now) == 1,
                  "prior weight: 1 + Σ exp(−age / 7 days)")
            var priors = PointerPriors()
            let id = UUID()
            for i in 0..<40 { priors.record(id, at: now - Double(i)) }
            priors.record(UUID(), at: now - 90 * day)
            check(priors.times(for: id)?.count == PointerPriors.perTab, "priors: at most 16 selections per tab")
            let decoded = PointerPriors.decode(priors.encoded(now: now))
            let file = priors.encoded(now: now)
            let raw = withUnsafeBytes(of: id.uuid) { Data($0) }
            check(file.range(of: raw) == nil && priors.selections[id] == nil, "priors: the tab id itself is neither a key nor in the file (salted hash)")
            check(decoded?.times(for: id) == priors.times(for: id) && decoded?.selections.count == 1,
                  "priors file round-trips (selections older than 60 days are not written)")
            var corrupt = priors.encoded(now: now)
            corrupt[corrupt.count / 2] ^= 0xFF
            check(PointerPriors.decode(corrupt) == nil && PointerPriors.decode(Data()) == nil, "a damaged priors file is ignored")

            // Kinematic endpoint on a minimum-jerk movement of 600 pt (120 Hz): the fit's zero
            // at 50 % and 60 % of the time (0.89 and 0.97 of the length by the same fit in Python).
            for (fraction, expected) in [(0.5, 0.89), (0.6, 0.97)] {
                var k = PointerMath.Kinematics()
                let duration = 0.5, steps = Int(duration * fraction * 120)
                for i in 1...steps {
                    let tau = Double(i) / 120 / duration
                    let d = 600 * (10 * pow(tau, 3) - 15 * pow(tau, 4) + 6 * pow(tau, 5))
                    let v = 600 / duration * 30 * tau * tau * (1 - tau) * (1 - tau)
                    k.add(distance: d, speed: v)
                }
                let total = (k.totalDistance ?? 0) / 600
                check(abs(total - expected) < 0.03, "kinematic endpoint at \(Int(fraction * 100)) % of a minimum-jerk movement: \(f(total, 3)) of its length (≈ \(expected))")
            }
            var still = PointerMath.Kinematics()
            for i in 1...10 { still.add(distance: Double(i) * 8, speed: 1000) }
            check(still.endpoint(path: 80, x: 0, y: 0, vx: 0, vy: 1000, speed: 1000, peak: 1000,
                                 frame: PointerMath.Frame(x: 0, y: 500, width: 100, height: 40, vertical: false)).confidence == 0,
                  "…not before the speed falls below its peak (confidence 0)")
            // The mixture's loss: its gradient against finite differences, and it reduces to the
            // single Gaussian's NLL when both components are the same.
            var maxError: Float = 0
            for trial in 0..<20 {
                var r = Random(seed: UInt64(100 + trial))
                var out = (0..<6).map { _ in Float(r.uniform(-1.5, 1.5)) }
                out[1] = Float(r.uniform(-3, 0)); out[3] = Float(r.uniform(-3, 0))
                let target: [Float] = [trial % 4 == 0 ? 0 : 1, Float(r.uniform(0, 1)), 0, 0, 0]
                var gradient = [Float](repeating: 0, count: 6), scratch = [Float](repeating: 0, count: 6)
                _ = PointerMixture.loss(out, target, &gradient)
                for i in 0..<6 {
                    var plus = out, minus = out
                    plus[i] += 1e-3; minus[i] -= 1e-3
                    let numeric = (PointerMixture.loss(plus, target, &scratch) - PointerMixture.loss(minus, target, &scratch)) / 2e-3
                    maxError = max(maxError, abs(numeric - gradient[i]) / max(1, abs(numeric)))
                }
            }
            check(maxError < 2e-2, "mixture loss: analytic gradient = finite differences (largest relative difference \(f(Double(maxError), 4)))")
            var g1 = [Float](repeating: 0, count: 3), g2 = [Float](repeating: 0, count: 6)
            _ = Trainer.landingLoss([0.4, -2, 0.3], [1, 0.45, 0, 0, 0], &g1)
            let z = 0.05 / Foundation.exp(Float(-2))   // the gate's loss and one Gaussian's
            let single = 0.3 - 0.3 + Foundation.log1p(Foundation.exp(Float(-0.3))) - 2 + 0.5 * z * z + 0.918_938_5
            let doubled = PointerMixture.loss([0.4, -2, 0.4, -2, 0.7, 0.3], [1, 0.45, 0, 0, 0], &g2)
            check(abs(single - doubled) < 1e-4, "…two equal components: the single Gaussian's loss (\(f(Double(single), 4)) / \(f(Double(doubled), 4)))")
            let mixed = PointerMath.Landing(mu1: 0.15, sigma1: 0.05, mu2: 0.25, sigma2: 0.05, w1: 0.7)
            let pm = PointerMath.tabProbabilities(extents: [(0.1, 0.2), (0.2, 0.3)], priors: [0.5, 0.5], landing: mixed)
            let m = PointerMath.phi(1) - PointerMath.phi(-1), out1 = PointerMath.phi(-1) - PointerMath.phi(-3) + PointerMath.phi(3) - PointerMath.phi(1)
            let w0 = 0.7 * m + 0.3 * (PointerMath.phi(-1) - PointerMath.phi(-3)), w1 = 0.3 * m + 0.7 * (PointerMath.phi(3) - PointerMath.phi(1))
            let off = 1 - (w0 + w1)
            check(abs(pm[0] - w0 / (w0 + w1 + off)) < 1e-6 && abs(pm[1] - w1 / (w0 + w1 + off)) < 1e-6 && out1 > 0,
                  "tab probabilities integrate both components over each tab (\(pm.map { f($0, 3) }))")

            let ranked = PointerMath.rank([0.5, 0.2, 0.15, 0.1, 0.05], candidates: [true, true, true, true, true])
            check(ranked.indices == [0, 1, 2] && ranked.wakeFirst, "P₁ 0.50 ≥ 0.20: wake #1, #2 and #3 get process + connection")
            let unsure = PointerMath.rank([0.19, 0.15, 0.11, 0.06], candidates: [true, true, true, true])
            check(unsure.indices == [0, 1, 2] && !unsure.wakeFirst, "P₁ 0.19 < 0.20: nothing woken, hints only")
            let filtered = PointerMath.rank([0.6, 0.3, 0.09], candidates: [false, true, true])
            check(filtered.indices == [1] && filtered.wakeFirst, "the sleeping tab at 0.30 qualifies, the tab at 0.09 is ignored")
        }

        // MARK: Synthetic strips

        /// Both layouts as fixed rectangles in a 1280 × 820 window, each with its own model of
        /// sleeping tabs (the first one selected, never a target).
        @MainActor final class SyntheticLayouts {
            let horizontal = FakeStrip(frame: NSRect(x: 90, y: 780, width: 1080, height: 40), vertical: false)
            let vertical = FakeStrip(frame: NSRect(x: 0, y: 0, width: 260, height: 820), vertical: true)
            let horizontalModel = BrowserModel(isPrivate: false)
            let verticalModel = BrowserModel(isPrivate: false)

            init(url: (String) -> URL) {
                for i in 0..<12 {
                    let tab = horizontalModel.newTab(url: url("/h\(i)"), select: i == 0)
                    horizontal.tabs.append(PointerTabFrame(tab: tab, frame: NSRect(x: 90 + Double(i) * 90 + 2, y: 780, width: 86, height: 40)))
                }
                for i in 0..<4 {   // the favourites grid: one row of four tiles
                    let tab = verticalModel.newTab(url: url("/f\(i)"), select: i == 0)
                    vertical.tabs.append(PointerTabFrame(tab: tab, frame: NSRect(x: 10 + Double(i) * 60, y: 700, width: 56, height: 44)))
                }
                for i in 0..<14 {
                    let tab = verticalModel.newTab(url: url("/v\(i)"), select: false)
                    vertical.tabs.append(PointerTabFrame(tab: tab, frame: NSRect(x: 10, y: 690 - Double(i) * 41 - 36, width: 240, height: 36)))
                }
            }

            func strip(vertical: Bool) -> FakeStrip { vertical ? self.vertical : horizontal }
            func model(vertical: Bool) -> BrowserModel { vertical ? verticalModel : horizontalModel }

            /// A random gesture: 60 % to a tab (click inside it), 40 % elsewhere (next to the strip
            /// or on the page; half of them clicked, half just stopping).
            func gesture(vertical: Bool, at t0: Double, random: inout Random, toTab: Bool? = nil, skew: Double = 1) -> Gesture {
                let strip = self.strip(vertical: vertical)
                let onTab = toTab ?? (random.uniform(0, 1) < 0.6)
                let start: (x: Double, y: Double) = vertical
                    ? (random.uniform(350, 1250), random.uniform(40, 780))
                    : (random.uniform(100, 1250), random.uniform(60, 640))
                var end: (x: Double, y: Double)
                var target: Tab?
                if onTab {
                    let entry = strip.tabs[1 + Int(random.uniform(0, Double(strip.tabs.count - 1) - 1e-9))]
                    target = entry.tab
                    end = (entry.frame.midX + random.uniform(-0.3, 0.3) * entry.frame.width,
                           entry.frame.midY + random.uniform(-0.3, 0.3) * entry.frame.height)
                } else if random.uniform(0, 1) < 0.5 {   // just short of the strip: toolbar / page edge
                    end = vertical ? (random.uniform(268, 330), random.uniform(40, 780)) : (random.uniform(100, 1250), random.uniform(735, 772))
                } else {   // on the page, somewhere toward the strip
                    end = vertical ? (random.uniform(300, max(310, start.x - 80)), random.uniform(40, 780))
                                   : (random.uniform(100, 1250), random.uniform(min(start.y + 80, 700), 720))
                }
                // A maximised window: the screen's edges stop an overshoot past the strip.
                let events = PointerPredictSelfTest.humanPath(from: start, to: end, at: t0, random: &random, skew: skew)
                    .map { Sample(t: $0.t, x: min(max($0.x, 0), 1279), y: min(max($0.y, 0), 819)) }
                let last = events.last!
                let clicks = onTab || random.uniform(0, 1) < 0.5
                return Gesture(start: Sample(t: t0 - 0.3, x: start.x, y: start.y), events: events,
                               click: clicks ? Sample(t: last.t + random.uniform(0.03, 0.25), x: last.x, y: last.y) : nil,
                               target: target)
            }
        }

        // MARK: Segmentation and pre-gate

        func segmentation(_ s: SyntheticLayouts) {
            recordEngine()
            let strip = s.horizontal, model = s.horizontalModel
            predictor.attachForTesting(strip: strip, model: model)
            predictor.pointerMoved(x: 500, y: 200, time: 10)
            predictor.pointerMoved(x: 500.3, y: 200, time: 10.008)
            check(!predictor.isMoving, "40 pt/s after a rest is not a movement (≤ 50 pt/s is still)")
            predictor.pointerMoved(x: 503, y: 200, time: 10.016)
            check(predictor.isMoving, "> 50 pt/s after ≥ 100 ms still starts a movement")
            predictor.tick(now: 10.016 + 0.09)
            check(predictor.isMoving, "…no event for 90 ms: still moving")
            predictor.tick(now: 10.016 + 0.101)
            check(!predictor.isMoving, "…no event for 100 ms: at rest (the timer notices without an event)")
            predictor.pointerMoved(x: 520, y: 200, time: 10.2)
            predictor.pointerMoved(x: 530, y: 200, time: 10.208)
            check(predictor.isMoving, "a new movement after the rest")
            var t = 10.208
            for _ in 0..<20 { t += 0.008; predictor.pointerMoved(x: 530, y: 200, time: t) }
            check(!predictor.isMoving, "still events for ≥ 100 ms end it")
            predictor.pointerMoved(x: 540, y: 200, time: t + 0.2)
            predictor.pointerMoved(x: 550, y: 200, time: t + 0.208)
            predictor.mouseDown(x: 550, y: 200, time: t + 0.21)
            check(!predictor.isMoving, "a mouse-down ends a movement")
            predictor.pointerMoved(x: 560, y: 200, time: t + 0.218)
            predictor.pointerMoved(x: 570, y: 200, time: t + 0.226)
            check(!predictor.isMoving, "moving on right after a click is not a movement (it never left rest)")
        }

        func preGate(_ s: SyntheticLayouts) {
            let strip = s.horizontal, model = s.horizontalModel
            func gated(_ gesture: Gesture) -> Int {
                let before = predictor.gatedPoints
                feed(gesture, strip: strip, model: model)
                return predictor.gatedPoints - before
            }
            recordEngine()
            let good = gated(straight(from: (600, 200), velocity: (0, 1000), count: 40, at: 20))
            check(good > 20, "a fast, straight movement at the strip passes the pre-gate (\(good) of 40 points)")
            check(gated(straight(from: (600, 200), velocity: (0, 40), count: 60, at: 30)) == 0, "too slow (40 pt/s < \(Int(PointerMath.gateSpeed))): no point passes")
            check(gated(straight(from: (600, 200), velocity: (0, 240), count: 60, at: 35)) > 30, "…240 pt/s passes (it took 250 before Dec 11)")
            let a75 = 75 * Double.pi / 180, a65 = 65 * Double.pi / 180
            check(gated(straight(from: (300, 400), velocity: (1000 * sin(a75), 1000 * cos(a75)), count: 40, at: 40)) == 0,
                  "wrong heading (75° off straight at the strip): no point passes")
            check(gated(straight(from: (300, 400), velocity: (1000 * sin(a65), 1000 * cos(a65)), count: 40, at: 50)) > 20,
                  "…65° off: passes")
            check(gated(straight(from: (600, 200), velocity: (0, -1000), count: 40, at: 60)) == 0, "moving away: no point passes")
            check(gated(straight(from: (600, 200), velocity: (0, 1000), count: 4, at: 70)) > 0, "a short one (32 pt) passes too: no minimum path since Dec 11")
            check(gated(straight(from: (200, 782), velocity: (1000, 0.0001), count: 40, at: 80)) == 0,
                  "already inside the strip: no point passes")
            strip.frame = nil
            check(gated(straight(from: (600, 200), velocity: (0, 1000), count: 40, at: 90)) == 0, "no strip on screen: nothing")
            strip.frame = NSRect(x: 90, y: 780, width: 1080, height: 40)
        }

        // MARK: Features

        /// A hand-built trace: rest at (300, 100), then 25 events 8 ms apart at (600, 800) pt/s
        /// (1000 pt/s, 36.87° off straight up). Every feature has an exact value.
        func features() {
            let horizontal = FakeStrip(frame: NSRect(x: 100, y: 760, width: 1000, height: 40), vertical: false)
            // As deep as the Horizontal one (40 pt): the baseline aims a third of the depth in.
            let vertical = FakeStrip(frame: NSRect(x: 200, y: -180, width: 40, height: 1000), vertical: true)
            recordEngine()
            func run(_ strip: FakeStrip, map: (Double, Double) -> (Double, Double)) -> [Float] {
                predictor.attachForTesting(strip: strip, model: nil)
                let p0 = map(300, 100)
                predictor.pointerMoved(x: p0.0, y: p0.1, time: 9.5)
                for k in 1...25 {
                    let t = 10 + 0.008 * Double(k)
                    let p = map(300 + 600 * (t - 10), 100 + 800 * (t - 10))
                    predictor.pointerMoved(x: p.0, y: p.1, time: t)
                }
                return predictor.featuresForTesting
            }
            let h = run(horizontal) { ($0, $1) }
            // The same gesture relative to the sidebar: along = down, toward = left.
            let v = run(vertical) { x, y in (240 + (760 - y), 820 - (x - 100)) }
            var expected = [Float](repeating: 0, count: PointerMath.featureCount)
            for i in 0..<10 {
                expected[2 * i] = -0.018 * Float(i + 1)
                expected[2 * i + 1] = -0.024 * Float(i + 1)
            }
            // Constant speed: never past its peak, so no kinematic estimate (30–33 are 0). The
            // baseline's ray: 500 pt to the edge + 40 / 3 in, at 600 along per 800 toward → 385 pt along.
            let tail: [Float] = [0.32, 0.5, 1.0 / 3, 1.0 / 3, 0.192, 200.0 / 1500, 0.8, 0.6, 1, 0, 0, 0, 0, 0, 0.385, 0.5]
            for (i, value) in tail.enumerated() { expected[20 + i] = value }
            let names = ["offsets 0–19", "position along", "distance across", "speed", "peak speed", "time since start",
                         "path length", "heading toward", "heading along", "speed / peak", "layout", "endpoint along",
                         "endpoint remaining", "endpoint inside", "endpoint confidence", "baseline", "strip length"]
            let count = PointerMath.featureCount
            let hOK = (0..<count).allSatisfy { abs(h[$0] - expected[$0]) < 2e-5 }
            check(hOK, "Horizontal: the \(count) features have their exact values")
            if !hOK {
                for i in 0..<count where abs(h[i] - expected[i]) >= 2e-5 {
                    note("feature \(i) (\(names[max(0, i - 19)])): \(h[i]) expected \(expected[i])")
                }
            }
            check((0..<count).allSatisfy { $0 == 29 || abs(v[$0] - h[$0]) < 2e-5 } && v[29] == 1,
                  "Vertical, the same gesture turned toward the sidebar: identical features but #29 (layout 1)")
        }

        // MARK: Decisions

        /// A constant net: every output its bias (μ, log σ, gate logit).
        func constantNet(mu: Float, sigma: Float, gate: Float) -> TinyNet {
            var parameters = [Float](repeating: 0, count: TinyNet.parameterCount(sizes: PointerMath.sizes))
            let n = parameters.count
            parameters[n - 3] = mu
            parameters[n - 2] = log(sigma)
            parameters[n - 1] = log(gate / (1 - gate))
            return TinyNet(sizes: PointerMath.sizes, parameters: parameters)!
        }

        func useNet(_ net: TinyNet?, takeover: Bool) {
            predictor.net = net
            predictor.netTakesOver = takeover
            // `constantNet`: only its three biases are set.
            predictor.netIsAbsolute = net.map { $0.parameters.dropLast(3).allSatisfy { $0 == 0 } } ?? false
            if predictor.netIsAbsolute { predictor.verdict = nil }
        }

        func decisions(_ s: SyntheticLayouts) {
            let strip = s.horizontal, model = s.horizontalModel
            let tab5 = strip.tabs[5]
            let center = (Double(tab5.frame.midX) - 90) / 1080
            let gesture = straight(from: (600, 200), velocity: (0, 1000), count: 40, at: 100)
            recordEngine()
            useNet(constantNet(mu: Float(center), sigma: 0.01, gate: 0.59), takeover: true)
            feed(gesture, strip: strip, model: model)
            check(calls.isEmpty && predictor.lastPrediction.map { abs($0.gate - 0.59) < 1e-4 } == true, "gate output 0.59 < 0.6: no decision")
            recordEngine()
            useNet(constantNet(mu: Float(center), sigma: 0.01, gate: 0.61), takeover: true)
            feed(gesture, strip: strip, model: model)
            check(calls.count == 1 && calls.first?.wake == true && calls.first?.tabs.first === tab5.tab,
                  "gate 0.61: the tab under μ wakes at the first decision; no further call for an unchanged ranking (\(calls.count) calls)")
            // A broad landing distribution leaves three candidates in the connection tier.
            recordEngine()
            useNet(constantNet(mu: Float(center), sigma: 0.20, gate: 0.9), takeover: true)
            feed(gesture, strip: strip, model: model)
            let top = calls.first?.tabs ?? []
            check(calls.count == 1 && calls.first?.wake == false && top.count == 3 && top.contains { $0 === tab5.tab },
                  "uncertain (P₁ < 0.20): #1–#3 get process + connection only")
            // Sleeping only: a live tab under μ is not a candidate, nor the selected one, an agent's or a private one.
            let live = strip.tabs[3].tab
            live.loadInBackground(size: NSSize(width: 400, height: 300))
            let agent = strip.tabs[4].tab
            agent.agentClient = "selftest-agent"
            check(live.isLive && !PointerPredictor.isCandidate(live, in: model, selected: model.selectedTab)
                  && !PointerPredictor.isCandidate(model.selectedTab!, in: model, selected: model.selectedTab)
                  && !PointerPredictor.isCandidate(agent, in: model, selected: model.selectedTab)
                  && PointerPredictor.isCandidate(tab5.tab, in: model, selected: model.selectedTab),
                  "candidates: sleeping tabs of the user's own only")
            let privateModel = BrowserModel(isPrivate: true)
            let privateTab = privateModel.newTab(url: URL(string: "https://p.example/")!, select: false)
            check(!PointerPredictor.isCandidate(privateTab, in: privateModel, selected: nil), "never a private tab")
            recordEngine()
            let liveCenter = (Double(strip.tabs[3].frame.midX) - 90) / 1080
            useNet(constantNet(mu: Float(liveCenter), sigma: 0.01, gate: 0.9), takeover: true)
            feed(gesture, strip: strip, model: model)
            check(calls.isEmpty, "μ on a live tab: nothing woken (its neighbours are unlikely)")
            live.discard()
            agent.agentClient = nil
            // Baseline: straight up from x = 600 lands at x = 600.
            recordEngine()
            useNet(nil, takeover: false)
            feed(gesture, strip: strip, model: model)
            let landing = strip.tabs.first { $0.frame.contains(NSPoint(x: 600, y: 790)) }?.tab
            check(predictor.lastPrediction.map { abs($0.mu - (600 - 90) / 1080.0) < 1e-6 && $0.gate == 1 } == true
                  && calls.last?.tabs.first === landing && calls.last?.wake == true,
                  "cold start: the straight ray decides (μ on x = 600, gate = the pre-gate)")
            if let prediction = predictor.lastPrediction {
                // Last gated point: y just under 780 → σ = 0.18 · remaining + 20 pt.
                check(prediction.sigma * 1080 >= 20 && prediction.sigma * 1080 < 20 + 0.18 * 600, "baseline σ = 0.18 · ray + 20 pt (\(f(prediction.sigma * 1080, 1)) pt)")
            }
            // Movement ends elsewhere: the engine hears "pointer left".
            recordEngine()
            var away = straight(from: (600, 200), velocity: (0, 1000), count: 30, at: 200)
            away.events.append(Sample(t: away.end + 0.008, x: 600, y: away.events.last!.y))
            feed(away, strip: strip, model: model)
            check(!calls.isEmpty && lefts == 1, "a movement that stops off the strip after a wake: pointerLeft")
            recordEngine()
            var onto = straight(from: (600, 200), velocity: (0, 1000), count: 76, at: 300)
            onto.events.append(Sample(t: onto.end + 0.008, x: 600, y: 700))
            feed(onto, strip: strip, model: model)
            check(lefts == 1, "…and when the pointer leaves the strip without a click")
        }

        // MARK: Learning

        /// One logged run of gestures; returns the movements that ended on a tab.
        func play(_ s: SyntheticLayouts, count: Int, seed: UInt64) -> Int {
            var random = Random(seed: seed)
            var onTab = 0
            for i in 0..<count {
                let vertical = i % 2 == 1
                now += 1
                let gesture = s.gesture(vertical: vertical, at: now, random: &random)
                if gesture.target != nil { onTab += 1 }
                feed(gesture, strip: s.strip(vertical: vertical), model: s.model(vertical: vertical))
                now = max(now, gesture.click?.t ?? gesture.end)
            }
            predictor.attachForTesting(strip: nil, model: nil)
            predictor.learning.queue.sync {}
            return onTab
        }

        /// The rows of the 3,000-gesture run (benches train other nets on them).
        var learnedRows: (rows: Int, values: [Float]) = (0, [])

        func trainNow() async -> PointerLearning.Verdict? {
            await withCheckedContinuation { done in predictor.train { done.resume(returning: $0) } }
        }

        /// Net vs baseline error and gate means on the holdout, per layout.
        func holdoutByLayout(_ net: TinyNet, _ samples: Trainer.Samples) -> [(vertical: Bool, net: Double, base: Double, gateOn: Double, gateOff: Double)] {
            let holdout = samples.holdout
            let outputs = Trainer.outputs(of: net, on: samples, rows: holdout)
            return [false, true].map { vertical in
                var n = 0.0, b = 0.0, on = 0.0, off = 0.0, count = 0, offCount = 0
                for (i, row) in holdout.enumerated() {
                    let base = row * PointerLearning.width
                    guard (samples.values[base + 29] == 1) == vertical else { continue }
                    let target = base + PointerLearning.inputWidth
                    let gate = Double(TinyNet.sigmoid(outputs[i * 3 + 2]))
                    if samples.values[target] > 0 {
                        let position = Double(samples.values[target + 1])
                        n += abs(Double(outputs[i * 3]) - position)
                        b += abs(position)   // from the baseline's guess
                        on += gate
                        count += 1
                    } else {
                        off += gate
                        offCount += 1
                    }
                }
                return (vertical, n / Double(max(1, count)), b / Double(max(1, count)), on / Double(max(1, count)), off / Double(max(1, offCount)))
            }
        }

        func learning(_ s: SyntheticLayouts) async {
            recordEngine()
            useNet(nil, takeover: false)
            let store = predictor.sampleStore
            let started = Date()
            let onTab = play(s, count: 3000, seed: 7)
            learnedRows = store.readAll()
            let (rows, values) = store.readAll()
            note("logged \(rows) rows from 3,000 synthetic gestures (\(onTab) ended on a tab) in \(f(Date().timeIntervalSince(started), 1)) s")
            let samples = PointerLearning.samples(values: values, rows: rows).samples
            var perMovement = 0, firstRows = 0, ended = 0
            for row in 0..<rows {
                let target = row * PointerLearning.width + PointerLearning.inputWidth
                if values[target + PointerLearning.Target.firstOfMovement] > 0 { firstRows += 1; if values[target] > 0 { perMovement += 1 } }
                if values[target] > 0 { ended += 1 }
            }
            let wrapped = store.totalAppended > rows
            // A gesture can make more than one movement (a correction after a stop), and since Dec 11
            // every one heading for the strip is judged: count the movements, not the gestures.
            check(rows > 0 && rows <= PointerMath.rowsPerMovement * firstRows + PointerMath.rowsPerMovement,
                  "at most \(PointerMath.rowsPerMovement) rows per movement (\(store.totalAppended) rows logged, \(rows) kept, \(firstRows) movements kept)")
            let share = Double(perMovement) / Double(max(1, firstRows)), aimed = Double(onTab) / 3000
            check(wrapped ? abs(share - aimed) < 0.1 : (perMovement <= onTab && perMovement >= onTab * 8 / 10),
                  "labels: \(perMovement) of \(firstRows) logged movements ended on a tab (\(onTab) of 3,000 aimed at one)")
            let positionsOK = (0..<rows).allSatisfy { row in
                let target = row * PointerLearning.width + PointerLearning.inputWidth
                return values[target] == 0 || (values[target + 1] >= 0 && values[target + 1] <= 1)
            }
            check(positionsOK && ended > 0, "landing positions are 0…1 along the strip")

            // Too few movements: the baseline stays in charge whatever the errors say.
            let few = min(rows, 600)
            let fewVerdict: PointerLearning.Verdict? = await withCheckedContinuation { done in
                let slice = Array(values.prefix(few * PointerLearning.width))
                DispatchQueue.global(qos: .utility).async {
                    done.resume(returning: PointerLearning.train(values: slice, rows: few, current: nil)?.verdict)
                }
            }
            if let fewVerdict {
                // No minimum count (owner's rule, Dec 11): the net leads exactly when its holdout error beats the baseline's.
                check(fewVerdict.takeover == (fewVerdict.netError < fewVerdict.baselineError),
                      "\(fewVerdict.movementsOnTab) movements on a tab: the net leads exactly when its holdout error is lower (\(fewVerdict.takeover))")
            } else {
                check(false, "training on few rows")
            }

            let trainStart = Date()
            guard let verdict = await trainNow(), let net = predictor.net else { check(false, "training"); return }
            note("trained on \(rows) rows in \(f(Date().timeIntervalSince(trainStart), 1)) s (debug build), adopted \(verdict.adopted)")
            note("holdout μ error: net \(f(Double(verdict.netError), 4)), ray baseline \(f(Double(verdict.baselineError), 4)) strip lengths")
            note("gate output on the holdout: ends on a tab \(f(Double(verdict.gateOnTab))), ends elsewhere \(f(Double(verdict.gateElsewhere)))")
            for layout in holdoutByLayout(net, samples) {
                note("\(layout.vertical ? "Vertical" : "Horizontal"): μ error net \(f(layout.net, 4)) vs baseline \(f(layout.base, 4)); gate on tab \(f(layout.gateOn)), elsewhere \(f(layout.gateOff))")
            }
            check(verdict.netError < verdict.baselineError, "the net's holdout error of μ beats the ray baseline's")
            check(verdict.takeover && predictor.netTakesOver, "better on the holdout: the take-over gate opens")
            // Thin on the synthetic gestures (0.65 against 0.46 measured): the pre-gate has already taken the easy cases.
            check(verdict.gateOnTab - verdict.gateElsewhere >= 0.15, "the gate separates ends-on-a-tab from ends-elsewhere (\(f(Double(verdict.gateOnTab - verdict.gateElsewhere))))")
            let saved = TinyNet.load(contentsOf: predictor.netURL, schemaVersion: PointerMath.schemaVersion, sizes: PointerMath.sizes)
            check(saved?.extras["takeover"] == 1 && saved?.sampleCount == UInt64(store.totalAppended) && saved?.net == net,
                  "weight file written: schema \(PointerMath.schemaVersion), sample count, verdict in its extras")

            // A worse net never takes over.
            let random = TinyNet(sizes: PointerMath.sizes, seed: 99)
            let worse = PointerLearning.evaluate(random, on: samples, rows: samples.holdout)
            check(!worse.takeover && worse.netError > worse.baselineError,
                  "an untrained net (error \(f(Double(worse.netError)))) is no better than the baseline: no take-over")
            let goodLoss = Trainer.meanLoss(of: net, on: samples, rows: samples.holdout, loss: Trainer.landingLoss)
            let fake = Trainer.Result(net: random, trainLoss: 0, holdoutLoss: Trainer.meanLoss(of: random, on: samples, rows: samples.holdout, loss: Trainer.landingLoss),
                                      initialHoldoutLoss: goodLoss, epochs: 1, holdout: samples.holdout)
            check(!Trainer.shouldAdopt(fake, over: net, samples: samples, loss: Trainer.landingLoss), "never regress: a worse candidate is not adopted")
            predictor.install(TinyNet.Saved(net: random, sampleCount: 1, extras: ["takeover": 0]))
            check(!predictor.netTakesOver, "a net whose verdict is 0 leaves the baseline in charge")
            recordEngine()
            feed(straight(from: (600, 200), velocity: (0, 1000), count: 40, at: now + 1), strip: s.horizontal, model: s.horizontalModel)
            now += 2
            check(predictor.lastPrediction?.gate == 1, "…predictions are the baseline's")
            if let saved { predictor.install(saved) }

            await evaluate(s)
        }

        struct Outcome {
            var right = 0, endedRight = 0, wrong = 0, wrongWakes = 0, wrongEarly = 0, elsewhereWakes = 0
            var leads: [Double] = []
            var median: Double { leads.isEmpty ? 0 : leads[leads.count / 2] }
        }

        /// The decisions of the predictor as it is set up now (net, take-over, baseline) on
        /// `gestures` (to a tab, clicked) and `elsewhere`, under `rule`. Nothing is logged.
        func measure(vertical: Bool, _ s: SyntheticLayouts, gestures: [Gesture], elsewhere: [Gesture],
                     rule: PointerMath.WakeRule) -> Outcome {
            let strip = s.strip(vertical: vertical), model = s.model(vertical: vertical)
            predictor.logsSamples = false
            if vertical { predictor.verticalWake = rule } else { predictor.horizontalWake = rule }
            defer { predictor.verticalWake = .vertical; predictor.horizontalWake = .horizontal; predictor.logsSamples = true }
            var o = Outcome()
            for gesture in gestures {
                recordEngine()
                feed(gesture, strip: strip, model: model)
                guard let click = gesture.click else { continue }
                if let first = calls.first(where: { $0.wake && $0.tabs.first === gesture.target }) {
                    o.leads.append((click.t - first.time) * 1000)
                }
                let start = gesture.events.first!.t
                // A wake: a call that wakes another tab than the one before it (the engine keeps a woken tab).
                var wokenTab: Tab?
                var wrongCalls: [(time: Double, tabs: [Tab], wake: Bool)] = []
                for call in calls where call.wake && call.tabs.first !== wokenTab {
                    wokenTab = call.tabs.first
                    if wokenTab !== gesture.target { wrongCalls.append(call) }
                }
                if !wrongCalls.isEmpty { o.wrong += 1 }
                o.wrongWakes += wrongCalls.count
                o.wrongEarly += wrongCalls.filter { ($0.time - start) / (gesture.end - start) < 0.3 }.count
                if wokenTab === gesture.target { o.endedRight += 1 }
            }
            for gesture in elsewhere {
                recordEngine()
                feed(gesture, strip: strip, model: model)
                var wokenTab: Tab?
                for call in calls where call.wake && call.tabs.first !== wokenTab { wokenTab = call.tabs.first; o.elsewhereWakes += 1 }
            }
            predictor.attachForTesting(strip: nil, model: nil)
            o.right = o.leads.count
            o.leads.sort()
            return o
        }

        func row(_ o: Outcome) -> String {
            "right tab woken before the click \(o.right) (median \(f(o.median, 0)) ms ahead), right at the click \(o.endedRight), wrong wakes \(o.wrongWakes) in \(o.wrong) movements, \(o.elsewhereWakes) wakes in movements that ended elsewhere"
        }

        /// Trains a net of `sizes` on `rows` of `values` off the main thread.
        func trainOff(_ values: [Float], rows: Int, sizes: [Int], seed: UInt64 = 0x5049_4E42) async -> (net: TinyNet, verdict: PointerLearning.Verdict)? {
            await withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async {
                    done.resume(returning: PointerLearning.train(values: values, rows: rows, current: nil, sizes: sizes, seed: seed))
                }
            }
        }

        /// The predictor set up as one contender of the bench.
        enum Contender: CaseIterable {
            case edgeRay, coldStart, single, noEndpoint, mixture
            var name: String {
                switch self {
                case .noEndpoint: return "net, one Gaussian, without the kinematic endpoint features (ablation)"
                case .edgeRay: return "cold start, ray to the strip's edge (schema 1)"
                case .coldStart: return "cold start, ray to the middle line + kinematic endpoint (schema 2)"
                case .single: return "net, one Gaussian (shipped)"
                case .mixture: return "net, two-component mixture"
                }
            }
        }

        var ablated: TinyNet?

        func use(_ contender: Contender, single: TinyNet?, mixture: TinyNet?) {
            predictor.masksEndpoint = contender == .noEndpoint
            switch contender {
            case .noEndpoint: predictor.baselineKind = .coldStart; useNet(ablated, takeover: true)
            case .edgeRay: predictor.baselineKind = .edgeRay; useNet(single, takeover: false)
            case .coldStart: predictor.baselineKind = .coldStart; useNet(single, takeover: false)
            case .single: predictor.baselineKind = .coldStart; useNet(single, takeover: true)
            case .mixture: predictor.baselineKind = .coldStart; useNet(mixture, takeover: true)
            }
        }

        /// Fresh gestures: at 50 % of each, is the true tab in the top 3? Then the bench: for
        /// each contender, right tab woken before the click, wrong wakes, wakes in movements
        /// that ended elsewhere, lead time. Then the take-over threshold's learning curve and
        /// movements whose speed peaks early (not minimum-jerk).
        func evaluate(_ s: SyntheticLayouts) async {
            let single = predictor.net
            let (rows, values) = learnedRows
            let mixture = await trainOff(values, rows: rows, sizes: PointerMath.mixtureSizes)
            var masked = values
            for row in 0..<rows { for i in 30...33 { masked[row * PointerLearning.width + i] = 0 } }
            ablated = await trainOff(masked, rows: rows, sizes: PointerMath.sizes)?.net
            if let mixture {
                note("mixture net trained on the same \(rows) rows: holdout μ error \(f(Double(mixture.verdict.netError), 4)) (one Gaussian: \(f(Double(predictor.verdict?.netError ?? 0), 4))), baseline \(f(Double(mixture.verdict.baselineError), 4))")
            }
            defer { use(.single, single: single, mixture: nil) }
            for vertical in [false, true] {
                let strip = s.strip(vertical: vertical), model = s.model(vertical: vertical)
                let name = vertical ? "Vertical" : "Horizontal"
                var random = Random(seed: vertical ? 1001 : 1000)
                var gestures: [Gesture] = []
                for _ in 0..<300 {
                    now += 1
                    gestures.append(s.gesture(vertical: vertical, at: now, random: &random, toTab: true))
                }
                var elsewhere: [Gesture] = []
                for _ in 0..<200 {
                    now += 1
                    elsewhere.append(s.gesture(vertical: vertical, at: now, random: &random, toTab: false))
                }
                func topThreeRate() -> Double {
                    var hits = 0
                    for gesture in gestures {
                        recordEngine()
                        let half = gesture.events.first!.t + 0.5 * (gesture.end - gesture.events.first!.t)
                        feed(gesture, strip: strip, model: model, until: half)
                        guard let prediction = predictor.lastPrediction, prediction.time >= gesture.events.first!.t,
                              let landing = predictor.lastLanding, let rect = strip.frame else { continue }
                        let frame = PointerMath.Frame(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height, vertical: vertical)
                        let extents = strip.tabs.map { frame.extent(x: $0.frame.minX, y: $0.frame.minY, width: $0.frame.width, height: $0.frame.height) }
                        let p = PointerMath.tabProbabilities(extents: extents, priors: [Double](repeating: 1.0 / Double(extents.count), count: extents.count),
                                                             landing: landing)
                        let top = p.indices.sorted { p[$0] > p[$1] }.prefix(3)
                        if top.contains(where: { strip.tabs[$0].tab === gesture.target }) { hits += 1 }
                    }
                    predictor.attachForTesting(strip: nil, model: nil)
                    return Double(hits) / Double(gestures.count)
                }
                var rates: [String] = []
                for contender in Contender.allCases where (contender != .mixture || mixture != nil) && (contender != .noEndpoint || ablated != nil) {
                    use(contender, single: single, mixture: mixture?.net)
                    rates.append("\(contender) \(f(topThreeRate() * 100, 1)) %")
                }
                note("\(name): true tab in the top 3 at 50 % of the movement: \(rates.joined(separator: ", "))")

                let shipped = vertical ? PointerMath.WakeRule.vertical : PointerMath.WakeRule.horizontal
                var outcomes: [Contender: Outcome] = [:]
                for contender in Contender.allCases where (contender != .mixture || mixture != nil) && (contender != .noEndpoint || ablated != nil) {
                    use(contender, single: single, mixture: mixture?.net)
                    let o = measure(vertical: vertical, s, gestures: gestures, elsewhere: elsewhere, rule: shipped)
                    outcomes[contender] = o
                    note("\(name) bench, \(contender.name): \(row(o))")
                }
                if let o = outcomes[.single] {
                    let leads = o.leads
                    note("\(name): a correct wake fired before the click in \(leads.count) of \(gestures.count) movements, median \(f(o.median, 0)) ms before it (25th–75th: \(f(leads.isEmpty ? 0 : leads[leads.count / 4], 0))–\(f(leads.isEmpty ? 0 : leads[3 * leads.count / 4], 0)) ms); \(o.wrongEarly) of the wrong wakes in the first 30 % of the movement")
                    check(!leads.isEmpty && o.median >= 100, "\(name): when the right tab wakes, it is well before the click (median ≥ 100 ms)")
                }
                if let cold = outcomes[.coldStart], let edge = outcomes[.edgeRay] {
                    // Precision: right wakes over all wakes (every other one costs a page load for nothing).
                    func precision(_ o: Outcome) -> Double { Double(o.right) / Double(max(1, o.right + o.wrongWakes + o.elsewhereWakes)) }
                    check(precision(cold) >= precision(edge),
                          "\(name): the schema-2 cold start wastes fewer wakes than the schema-1 ray (right / all wakes \(f(precision(cold) * 100, 0)) % vs \(f(precision(edge) * 100, 0)) %)")
                }
                // Other wake rules, the shipped net.
                use(.single, single: single, mixture: nil)
                for (label, rule) in [("P ≥ 0.45, 4 over 60 ms", PointerMath.WakeRule()),
                                      ("P ≥ 0.45, 3 over 40 ms", PointerMath.WakeRule(stablePoints: 3, stableTime: 0.04)),
                                      ("P ≥ 0.50, 3 over 40 ms", PointerMath.WakeRule(probability: 0.50, stablePoints: 3, stableTime: 0.04))] {
                    note("\(name) bench, net, wake at \(label): \(row(measure(vertical: vertical, s, gestures: gestures, elsewhere: elsewhere, rule: rule)))")
                }
                // The tab-hover path: the pointer rests `dwell` on a sleeping tab → it wakes. Offline, on
                // the same movements: when would it fire, and on which tab?
                for dwell in [0.08] {
                    var caught = 0, wrongHover = 0
                    var hoverLeads: [Double] = []
                    for gesture in gestures {
                        guard let click = gesture.click else { continue }
                        var current: Int?, entered = 0.0, fired: Set<Int> = []
                        var firedRightAt: Double?
                        let samples = gesture.events + [Sample(t: click.t, x: click.x, y: click.y)]
                        for (k, sample) in samples.enumerated() {
                            let index = strip.tabs.firstIndex { $0.frame.contains(NSPoint(x: sample.x, y: sample.y)) }
                            if index != current { current = index; entered = sample.t }
                            let nextT = k + 1 < samples.count ? samples[k + 1].t : click.t
                            if let index, index != 0, !fired.contains(index), entered + dwell <= nextT, entered + dwell <= click.t {
                                fired.insert(index)
                                if strip.tabs[index].tab === gesture.target { firedRightAt = entered + dwell } else { wrongHover += 1 }
                            }
                        }
                        if let at = firedRightAt { caught += 1; hoverLeads.append((click.t - at) * 1000) }
                    }
                    hoverLeads.sort()
                    let hoverMedian = hoverLeads.isEmpty ? 0 : hoverLeads[hoverLeads.count / 2]
                    note("\(name) bench, tab hover \(Int(dwell * 1000)) ms: the right tab wakes before the click in \(caught) of \(gestures.count) movements (median \(f(hoverMedian, 0)) ms ahead), \(wrongHover) wrong tabs woken on the way")
                }

                // Movements whose speed peaks early (skew 0.7–0.9: a long deceleration, as many real ones).
                var skewed: [Gesture] = []
                for _ in 0..<200 {
                    now += 1
                    skewed.append(s.gesture(vertical: vertical, at: now, random: &random, toTab: true, skew: random.uniform(0.7, 0.9)))
                }
                for contender in Contender.allCases where (contender != .mixture || mixture != nil) && (contender != .noEndpoint || ablated != nil) {
                    use(contender, single: single, mixture: mixture?.net)
                    note("\(name) bench, early-peaking movements (200), \(contender.name): \(row(measure(vertical: vertical, s, gestures: skewed, elsewhere: [], rule: shipped)))")
                }
            }
            use(.single, single: single, mixture: nil)
            await learningCurve()
        }

        /// How many movements to a tab before the net is better than the cold start? Nets trained
        /// on the first N of the 3,000-gesture run, judged on its last quarter (never trained on).
        func learningCurve() async {
            let (rows, values) = learnedRows
            let width = PointerLearning.width, inputs = PointerLearning.inputWidth
            var starts: [Int] = [], endedMovements: [Int] = []   // row where each movement starts; running count on a tab
            var onTab = 0
            for row in 0..<rows where values[row * width + inputs + PointerLearning.Target.firstOfMovement] > 0 {
                starts.append(row)
                if values[row * width + inputs + PointerLearning.Target.ended] > 0 { onTab += 1 }
                endedMovements.append(onTab)
            }
            guard starts.count > 100 else { check(false, "learning curve: movements"); return }
            let evalStart = starts[starts.count * 3 / 4]
            let evalSamples = PointerLearning.samples(values: Array(values[(evalStart * width)...]), rows: rows - evalStart).samples
            for n in [50, 100, 150, 200, 300, 400, 800] {
                guard let k = endedMovements.firstIndex(where: { $0 >= n }), k + 1 < starts.count, starts[k + 1] < evalStart else { break }
                let end = starts[k + 1]
                guard let trained = await trainOff(Array(values[0..<(end * width)]), rows: end, sizes: PointerMath.sizes) else { continue }
                let judged = PointerLearning.evaluate(trained.net, on: evalSamples, rows: 0..<evalSamples.rows)
                note("learning curve: \(n) movements on a tab (\(end) rows): μ error on fresh movements net \(f(Double(judged.netError), 4)) vs cold start \(f(Double(judged.baselineError), 4)); its own holdout says take over: \(trained.verdict.takeover ? "yes" : "no") (\(f(Double(trained.verdict.netError), 4)) vs \(f(Double(trained.verdict.baselineError), 4)))")
            }
        }

        // MARK: Schedule, files

        func schedule() async {
            check(PointerLearning.trainingDue(newRows: 1) && !PointerLearning.trainingDue(newRows: 0),
                  "training due as soon as one new row was logged (no waiting for a batch since Dec 11)")

            // The predictor follows it: rows come in → one training a debounce later, off the main thread.
            predictor.trainingWanted?.cancel()
            predictor.trainingWanted = nil
            let s0 = SyntheticLayouts(url: url)
            predictor.autoTrains = true
            predictor.trainingDebounce = 0.3
            let trainedBefore = predictor.trainedSampleCount
            _ = play(s0, count: 30, seed: 22)
            await sleep(0.1)
            check(predictor.trainingWanted != nil || predictor.trainingRunning, "new rows: a training is due, after the debounce")
            check(await until(60) { predictor.trainedSampleCount > trainedBefore && !predictor.trainingRunning && predictor.trainingWanted == nil },
                  "…it ran (on a utility queue) and records the rows it saw (\(predictor.trainedSampleCount))")
            predictor.autoTrains = false
            predictor.trainingDebounce = PointerLearning.debounce

            // Leaving Performance while a training runs keeps what it learned.
            predictor.train(completion: nil)
            Preferences.shared.performanceMode = .efficiency
            _ = await until(60) { !self.predictor.trainingRunning }
            check(TinyNet.load(contentsOf: predictor.netURL, schemaVersion: PointerMath.schemaVersion, sizes: PointerMath.sizes) != nil,
                  "leaving Performance during a training keeps the weight file")
            Preferences.shared.performanceMode = .performance
            _ = await until(5) { self.predictor.net != nil }
            let stored = predictor.net

            // Switching to Performance trains once when rows were logged since (the weight file is rewritten).
            let s = SyntheticLayouts(url: url)
            let tab = s.horizontal.tabs[2].tab, other = s.horizontal.tabs[3].tab
            predictor.noteSelection(tab, in: s.horizontalModel)
            _ = play(s, count: 60, seed: 11)   // ≥ 50 new rows
            let netURL = predictor.netURL
            let written = { (try? netURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
            let before = written()
            await sleep(0.05)
            Preferences.shared.performanceMode = .efficiency
            check(!predictor.isActive && predictor.net == nil, "Efficiency: the net is not in memory")
            Preferences.shared.performanceMode = .performance
            predictor.noteSelection(other, in: s.horizontalModel)   // while the files are being read
            check(await until(60) { written() != before && !predictor.trainingRunning }, "switching to Performance trains once")
            check(predictor.priors.times(for: tab.id)?.count == 1 && predictor.priors.times(for: other.id)?.count == 1,
                  "a selection made while the priors load is added to them, not instead of them")
            let (rows, values) = predictor.sampleStore.readAll()
            let samples = PointerLearning.samples(values: values, rows: rows).samples
            let loss = { (net: TinyNet) in Trainer.meanLoss(of: net, on: samples, rows: samples.holdout, loss: Trainer.landingLoss) }
            check(stored != nil && predictor.net.map { Trainer.isNoWorse(candidateLoss: loss($0), currentLoss: loss(stored!)) } == true,
                  "…from the stored net: no worse than it was")
            let settled = written()
            Preferences.shared.performanceMode = .efficiency
            Preferences.shared.performanceMode = .performance
            await sleep(1.5)
            check(written() == settled && !predictor.trainingRunning, "…and not again when nothing was logged since")

            // Schema mismatch: a file of another feature layout is ignored, not misread.
            guard let good = predictor.net else { check(false, "net after training"); return }
            let total = predictor.sampleStore.totalAppended
            try? good.write(to: predictor.netURL, schemaVersion: 1, sampleCount: UInt64(total), extras: ["takeover": 1])
            Preferences.shared.performanceMode = .efficiency
            Preferences.shared.performanceMode = .performance
            await sleep(0.5)
            check(predictor.net == nil && !predictor.netTakesOver, "a weight file of another schema version (1: 30 features) is ignored")
            try? good.write(to: predictor.netURL, schemaVersion: PointerMath.schemaVersion, sampleCount: UInt64(total), extras: ["takeover": 1])
            Preferences.shared.performanceMode = .efficiency
            Preferences.shared.performanceMode = .performance
            check(await until(5) { predictor.net == good && predictor.netTakesOver }, "…and one of this version is loaded at the switch")
        }

        /// Labelling and movement edge cases found in review.
        func edgeCases(_ s: SyntheticLayouts) {
            let strip = s.horizontal, model = s.horizontalModel
            let (netBefore, takeoverBefore) = (predictor.net, predictor.netTakesOver)
            defer { useNet(netBefore, takeover: takeoverBefore) }
            useNet(nil, takeover: false)
            recordEngine()
            /// The ring is full by now: rows are counted by `totalAppended`, the newest are last.
            func storedRows() -> (rows: Int, values: [Float]) {
                predictor.learning.queue.sync {}
                let (rows, values) = predictor.sampleStore.readAll()
                return (predictor.sampleStore.totalAppended, Array(values.suffix(rows * PointerLearning.width)))
            }
            func newest(_ stored: (rows: Int, values: [Float]), since before: Int) -> [Float] {
                let kept = stored.values.count / PointerLearning.width
                let added = min(stored.rows - before, kept)
                return ((kept - added)..<kept).map { stored.values[$0 * PointerLearning.width + PointerLearning.inputWidth + PointerLearning.Target.ended] }
            }
            // Of the movements that end elsewhere one in eight is stored, and it says so.
            predictor.missesPerKept = PointerLearning.missesPerKept
            let beforeMisses = storedRows().rows
            for _ in 0..<PointerLearning.missesPerKept {
                now += 10
                feed(straight(from: (600, 200), velocity: (0, 1000), count: 12, at: now), strip: strip, model: model)
                predictor.tick(now: now + 5)
            }
            let misses = storedRows()
            let missRow = misses.values.suffix(PointerLearning.width)
            check(misses.rows > beforeMisses && misses.rows - beforeMisses <= PointerMath.rowsPerMovement
                    && missRow[missRow.startIndex + PointerLearning.inputWidth + PointerLearning.Target.position] == Float(PointerLearning.missesPerKept),
                  "eight movements that end elsewhere: one is stored, standing for eight (\(misses.rows - beforeMisses) rows)")
            predictor.missesPerKept = 1
            // The pointer comes to rest on a tab, shifts a little, then clicks: still "ended on that tab".
            let tab = strip.tabs[5]
            let x = Double(tab.frame.midX), y = Double(tab.frame.midY)
            let before = storedRows().rows
            now += 10
            let gesture = straight(from: (x, 200), velocity: (0, 1000), count: Int((y - 200) / 8), at: now)
            predictor.attachForTesting(strip: strip, model: model)
            predictor.pointerMoved(x: gesture.start.x, y: gesture.start.y, time: gesture.start.t)
            for sample in gesture.events {
                predictor.pointerMoved(x: sample.x, y: sample.y, time: sample.t)
                predictor.tick(now: sample.t)
            }
            let last = gesture.events.last!
            predictor.tick(now: gesture.end + 0.15)   // at rest on the tab: its rows wait for the click
            check(!predictor.isMoving, "the movement came to rest on the tab")
            var t = gesture.end + 0.3
            for k in 1...3 {
                t += 0.008
                predictor.pointerMoved(x: last.x + 2 * Double(k), y: last.y, time: t)
            }
            check(predictor.isMoving, "a small shift on the tab is a movement of its own…")
            predictor.mouseDown(x: last.x + 6, y: last.y, time: t + 0.004)
            predictor.attachForTesting(strip: nil, model: nil)
            let stored = storedRows()
            let added = stored.rows - before
            let ended = newest(stored, since: before)
            check(added >= 1 && added <= PointerMath.rowsPerMovement && ended.allSatisfy { $0 == 1 },
                  "…but the click after it labels the movement before it \"ended on a tab\" (\(added) rows)")
            now = t + 5

            /// A straight approach to tab `index` that comes to rest on it; returns where and when.
            func rest(on index: Int) -> (x: Double, y: Double, end: Double) {
                let frame = strip.tabs[index].frame
                let x = Double(frame.midX), y = Double(frame.midY)
                now += 10
                let gesture = straight(from: (x, 200), velocity: (0, 1000), count: Int((y - 200) / 8), at: now)
                predictor.attachForTesting(strip: strip, model: model)
                predictor.pointerMoved(x: gesture.start.x, y: gesture.start.y, time: gesture.start.t)
                for sample in gesture.events {
                    predictor.pointerMoved(x: sample.x, y: sample.y, time: sample.t)
                    predictor.tick(now: sample.t)
                }
                predictor.tick(now: gesture.end + 0.15)
                now = gesture.end + 0.15
                return (gesture.events.last!.x, gesture.events.last!.y, gesture.end)
            }
            func endedLabels(since first: Int) -> [Float] {
                predictor.attachForTesting(strip: nil, model: nil)
                return newest(storedRows(), since: first)
            }
            // Resting on one tab, then along the strip to another and a click there: the approach did not end on that tab.
            var first = storedRows().rows
            var at = rest(on: 1)
            let far = Double(strip.tabs[9].frame.midX)
            var time = at.end + 0.3
            let steps = Int(abs(far - at.x) / 8)
            for k in 1...steps {
                time += 0.008
                predictor.pointerMoved(x: at.x + (far - at.x) * Double(k) / Double(steps), y: at.y, time: time)
                predictor.tick(now: time)
            }
            predictor.mouseDown(x: far, y: at.y, time: time + 0.004)
            var labels = endedLabels(since: first)
            check(!labels.isEmpty && labels.allSatisfy { $0 == 0 },
                  "the pointer rests on a tab, slides \(Int(abs(far - at.x))) pt along the strip and clicks another: the approach is not labelled with that tab (\(labels.count) rows)")
            now = time + 5
            // A nudge late in the 2 s wait renews it: the click right after still counts.
            first = storedRows().rows
            at = rest(on: 4)
            time = at.end + 1.9
            for k in 1...3 {
                time += 0.008
                predictor.pointerMoved(x: at.x + 2 * Double(k), y: at.y, time: time)
            }
            predictor.tick(now: time + 0.15)   // the nudge came to rest
            predictor.tick(now: at.end + 2.2)   // past the first rest's 2 s
            predictor.mouseDown(x: at.x + 6, y: at.y, time: at.end + 2.4)
            labels = endedLabels(since: first)
            check(!labels.isEmpty && labels.allSatisfy { $0 == 1 }, "a nudge on the tab renews the wait for the click (\(labels.count) rows, ended on a tab)")
            now = at.end + 8
            // A quick click (down 50 ms after arriving, up 80 ms later) and off again 40 ms after: the pointer was still for 170 ms.
            predictor.attachForTesting(strip: strip, model: model)
            predictor.pointerMoved(x: 300, y: 300, time: now)
            for k in 1...20 { predictor.pointerMoved(x: 300 + 10 * Double(k), y: 300, time: now + 0.5 + 0.008 * Double(k)) }
            let arrived = now + 0.5 + 0.16
            predictor.mouseDown(x: 500, y: 300, time: arrived + 0.05)
            predictor.pointerJumped(x: 500, y: 300, time: arrived + 0.13)   // mouse-up at the same place
            predictor.pointerMoved(x: 503, y: 300, time: arrived + 0.17)
            check(predictor.isMoving, "moving off 170 ms after arriving, with a quick click in between, starts a movement")
            predictor.attachForTesting(strip: nil, model: nil)
            now += 5

            // No events for a while, then far away (the pointer left the window and came back): not one fast step.
            predictor.attachForTesting(strip: strip, model: model)
            predictor.pointerMoved(x: 100, y: 100, time: now)
            var gated = predictor.gatedPoints
            predictor.pointerMoved(x: 600, y: 740, time: now + 0.5)
            check(!predictor.isMoving && predictor.gatedPoints == gated, "a jump after a pause is not a movement toward the tabs")
            predictor.pointerMoved(x: 600, y: 742, time: now + 0.508)
            check(predictor.isMoving && predictor.gatedPoints <= gated + 1, "…the next real step starts one, measured from where the pointer is now (the jump is not a step toward the tabs)")
            // A drag sends no mouse-moved events: its end is where the next movement starts.
            now += 5
            predictor.attachForTesting(strip: strip, model: model)
            predictor.pointerMoved(x: 100, y: 100, time: now)
            predictor.mouseDown(x: 100, y: 100, time: now + 0.2)
            predictor.pointerJumped(x: 600, y: 740, time: now + 0.6)
            gated = predictor.gatedPoints
            recordEngine()
            predictor.pointerMoved(x: 600, y: 742, time: now + 0.608)
            check(predictor.gatedPoints == gated && calls.isEmpty, "after a drag the next event is measured from the drag's end, not from the mouse-down")
            predictor.attachForTesting(strip: nil, model: nil)
            now += 5

            // A training whose holdout has no movement that ended on a tab still has a verdict the weight file takes.
            let none = Trainer.Samples(values: [Float](repeating: 0, count: 12 * PointerLearning.width), rows: 12,
                                       inputWidth: PointerLearning.inputWidth, targetWidth: PointerLearning.targetWidth)
            let net = TinyNet(sizes: PointerMath.sizes, seed: 5)
            let verdict = PointerLearning.evaluate(net, on: none, rows: 0..<12)
            let file = Predict.directory.appendingPathComponent("verdict-selftest.net")
            let written = (try? net.write(to: file, schemaVersion: PointerMath.schemaVersion, sampleCount: 12, extras: verdict.extras)) != nil
            try? FileManager.default.removeItem(at: file)
            check(!verdict.takeover && verdict.extras.values.allSatisfy(\.isFinite) && written,
                  "no holdout row on a tab: no take-over, and the verdict can be written (training is not repeated)")
        }

        func forgetting() async {
            let s = SyntheticLayouts(url: url)
            predictor.noteSelection(s.horizontal.tabs[2].tab, in: s.horizontalModel)
            predictor.savePriors()
            _ = play(s, count: 10, seed: 3)
            predictor.learning.queue.sync {}
            let names = [PointerLearning.netFile, PointerLearning.samplesFile, PointerLearning.priorsFile]
            let exists = { names.map { FileManager.default.fileExists(atPath: Predict.directory.appendingPathComponent($0).path) } }
            check(exists() == [true, true, true], "learned files exist (net, samples, priors)")
            Predict.forget()
            check(exists() == [false, false, false] && predictor.net == nil && !predictor.netTakesOver
                  && predictor.priors.selections.isEmpty && predictor.sampleStore.count == 0,
                  "Predict.forget(): files deleted, net, samples and priors dropped from memory")

            // A training running and writes queued when forget() comes write nothing back.
            _ = play(s, count: 60, seed: 5)
            predictor.noteSelection(s.horizontal.tabs[3].tab, in: s.horizontalModel)
            var finished = false
            predictor.train { _ in finished = true }
            predictor.savePriors()
            Predict.forget()
            _ = await until(60) { finished }
            predictor.learning.queue.sync {}
            await sleep(0.1)
            // (The sample file may be there again, empty: the store opens it when the training reads.)
            let files = exists()
            check(finished && !files[0] && !files[2] && predictor.sampleStore.count == 0 && predictor.net == nil && predictor.priors.selections.isEmpty,
                  "forget() during a training and with a priors write queued: nothing is written back (files \(files), \(predictor.sampleStore.count) rows)")
            // The priors file never grows past its limit, or the next launch would refuse it.
            var full = PointerPriors()
            for i in 0..<PointerPriors.maxTabs { full.record(UUID(), at: Double(i)) }
            var fresh = PointerPriors()
            fresh.record(UUID(), at: 5_000)
            fresh.merge(earlier: PointerPriors.decode(full.encoded(now: 6_000))!)
            check(fresh.selections.count == PointerPriors.maxTabs && PointerPriors.decode(fresh.encoded(now: 6_000)) != nil,
                  "priors: merging a full file with a new selection stays within \(PointerPriors.maxTabs) tabs (and is readable again)")
        }

        // MARK: Geometry (real windows)

        func clickableTab(at point: NSPoint, in window: NSWindow) -> Tab? {
            var view = window.contentView?.superview?.hitTest(point)
            while let current = view {
                if let item = current as? ArcTabItemView { return item.tab }
                if let split = current as? ArcSplitRowView {
                    let half = current.convert(point, from: nil).x < current.bounds.width / 2 ? 0 : 1
                    return split.group.tabs.indices.contains(half) ? split.group.tabs[half] : nil
                }
                view = current.superview
            }
            return nil
        }

        /// Every point of a fine grid over the strip: the tab my rectangles give = the tab a click there hits.
        func compare(_ controller: BrowserWindowController, _ name: String, hit: (NSPoint) -> Tab?) {
            guard let strip = controller.pointerTabStrip, let rect = strip.pointerStripFrame else { check(false, "\(name): a strip"); return }
            let frames = strip.pointerTabFrames()
            var points = 0, mismatches = 0, onTabs = 0
            for x in stride(from: rect.minX + 0.37, to: rect.maxX, by: strip.pointerStripIsVertical ? 4 : 1.5) {
                for y in stride(from: rect.minY + 0.41, to: rect.maxY, by: strip.pointerStripIsVertical ? 1.5 : 4) {
                    let point = NSPoint(x: x, y: y)
                    let mine = frames.first { $0.frame.contains(point) }?.tab
                    let real = hit(point)
                    points += 1
                    if real != nil { onTabs += 1 }
                    if mine !== real { mismatches += 1 }
                }
            }
            check(mismatches == 0 && onTabs > 0, "\(name): \(frames.count) tab rectangles match the rows a click hits (\(points) points, \(onTabs) on tabs, \(mismatches) differ)")
        }

        func window(_ interface: Interface) async -> (BrowserWindowController, BrowserModel) {
            Preferences.shared.interface = interface
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            model.newTab(url: nil)
            await sleep(0.3)
            return (controller, model)
        }

        func delivery(_ controller: BrowserWindowController, _ name: String) {
            guard let window = controller.window, let content = window.contentView else { return }
            check(content.frame.size == window.frame.size,
                  "\(name): the content view (where the predictor's tracking area goes) covers the whole window")
        }

        func geometryHorizontal() async {
            let (controller, model) = await window(.brave)
            defer { controller.window?.close() }
            guard let chrome = controller.chrome as? BraveChrome, let strip = chrome.strip else { check(false, "Horizontal chrome"); return }
            let hit = { (point: NSPoint) in strip.tabLayer(at: strip.convert(point, from: nil))?.tab }
            delivery(controller, "Horizontal")
            var tabs: [Tab] = []
            for i in 0..<12 { tabs.append(model.newTab(url: url("/g\(i)"), select: false)) }
            await sleep(0.3)
            compare(controller, "Horizontal, 13 tabs", hit: hit)
            model.togglePin(tabs[0])
            model.togglePin(tabs[1])
            model.move(tabs[2], to: .favorites, index: 0)
            await sleep(0.3)
            compare(controller, "Horizontal, pinned tabs and a favourite", hit: hit)
            let group = model.createGroup(with: [tabs[5], tabs[6], tabs[7]])
            model.setCollapsed(group, true)
            await sleep(0.4)
            let frames = controller.pointerTabStrip?.pointerTabFrames() ?? []
            check(!frames.contains { $0.tab === tabs[6] } && frames.contains { $0.tab === tabs[8] }, "Horizontal: a collapsed group's tabs have no rectangle")
            compare(controller, "Horizontal, collapsed group", hit: hit)
            for i in 0..<70 { tabs.append(model.newTab(url: url("/m\(i)"), select: false)) }
            model.select(tabs.last!)
            await sleep(0.4)
            let scrolled = controller.pointerTabStrip?.pointerTabFrames() ?? []
            check(!scrolled.contains { $0.tab === tabs[3] } && scrolled.contains { $0.tab === tabs.last! },
                  "Horizontal, 83 tabs scrolled to the end: the first ones are out of sight, the last in")
            compare(controller, "Horizontal, scrolled", hit: hit)
            if let middle = scrolled.dropFirst(scrolled.count / 2).first {
                let point = strip.convert(NSPoint(x: middle.frame.midX, y: middle.frame.midY), from: nil)
                strip.scrollTabs(by: 0, at: point)
                check(Preconnect.hoveredTabNow === middle.tab, "horizontal hover follows the predictor frame")
                strip.scrollTabs(by: 32, at: point)
                let underPointer = strip.tabLayer(at: point)?.tab
                check(underPointer != nil && underPointer !== middle.tab && Preconnect.hoveredTabNow === underPointer,
                      "scrolling changes the preload target under a stationary pointer")
            }
        }

        func geometryVertical() async {
            let (controller, model) = await window(.arc)
            defer { controller.window?.close() }
            guard let chrome = controller.chrome as? ArcChrome, let window = controller.window else { check(false, "Vertical chrome"); return }
            let hit = { (point: NSPoint) in self.clickableTab(at: point, in: window) }
            delivery(controller, "Vertical")
            var tabs: [Tab] = []
            for i in 0..<10 { tabs.append(model.newTab(url: url("/a\(i)"), select: false)) }
            for i in 0..<6 { model.move(tabs[i], to: .favorites, index: i) }
            await sleep(0.4)
            let favorites = (controller.pointerTabStrip?.pointerTabFrames() ?? []).filter { frame in tabs.prefix(6).contains { $0 === frame.tab } }
            let rows = Set(favorites.map { Int($0.frame.minY.rounded()) })
            check(favorites.count == 6 && rows.count == 2, "Vertical: six favourites as a grid (2 rows of tiles sharing extents)")
            compare(controller, "Vertical, favourites grid and rows", hit: hit)
            model.togglePin(tabs[6])
            model.togglePin(tabs[7])
            let folder = model.arcNewFolder(with: [tabs[6], tabs[7]])
            await sleep(0.3)
            compare(controller, "Vertical, pinned tabs in a folder", hit: hit)
            model.arcSetCollapsed(folder, true)
            let group = model.createGroup(with: [tabs[8], tabs[9]])
            model.setCollapsed(group, true)
            await sleep(0.6)
            let collapsed = controller.pointerTabStrip?.pointerTabFrames() ?? []
            check(!collapsed.contains { $0.tab === tabs[6] || $0.tab === tabs[9] }, "Vertical: a collapsed folder's and group's tabs have no rectangle")
            compare(controller, "Vertical, collapsed folder and group", hit: hit)
            for i in 0..<40 { tabs.append(model.newTab(url: url("/b\(i)"), select: false)) }
            model.select(tabs[10])
            await sleep(0.6)
            let scrolled = controller.pointerTabStrip?.pointerTabFrames() ?? []
            check(scrolled.contains { $0.tab === tabs[10] } && !scrolled.contains { $0.tab === tabs.last! },
                  "Vertical, 50 tabs, scrolled to an old one: rows out of sight have no rectangle")
            compare(controller, "Vertical, scrolled", hit: hit)
            chrome.setSidebarHidden(true, animated: false)
            await sleep(0.2)
            check(controller.pointerTabStrip?.pointerStripFrame == nil && controller.pointerTabStrip?.pointerTabFrames().isEmpty == true,
                  "Vertical, sidebar hidden: no strip")
            chrome.showOverlay()
            await sleep(0.4)
            check(controller.pointerTabStrip?.pointerStripFrame == nil, "…shown as the hover overlay: still none")
            chrome.setSidebarHidden(false, animated: false)
            await sleep(0.3)
            check(controller.pointerTabStrip?.pointerStripFrame != nil, "…docked again: back")
        }

        // MARK: End to end

        func endToEnd() async {
            let (controller, model) = await window(.brave)
            defer { controller.window?.close() }
            let sleepers = (0..<6).map { model.newTab(url: url("/s\($0)"), select: false) }
            await sleep(0.4)
            preloader.timings.tabGrace = 0.6
            predictor.engine = .preloader
            predictor.attachForTesting(strip: nil, model: nil)
            predictor.netTakesOver = false   // the ray: deterministic on a straight gesture
            predictor.track(controller)
            check(predictor.isMonitorInstalled && predictor.trackedController === controller, "Performance, a normal window: the monitor is installed")
            if let window = controller.window, let content = window.contentView, let area = predictor.moveTrackingArea {
                check(content.trackingAreas.contains(area) && area.options.contains([.mouseMoved, .activeInKeyWindow, .inVisibleRect]),
                      "…and the predictor's own .mouseMoved tracking area is on the window's content view")
                let before = predictor.movesHandled
                for (index, x) in [300.0, 320.0].enumerated() {
                    if let event = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: x, y: 200), modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime + Double(index) * 0.008,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                        (area.owner as? NSObject)?.perform(#selector(NSResponder.mouseMoved(with:)), with: event)
                    }
                }
                check(predictor.movesHandled == before + 2, "a mouse-moved event sent to the area's owner reaches the predictor")
            } else {
                check(false, "the predictor's tracking area")
            }
            guard let strip = controller.pointerTabStrip else { check(false, "strip"); return }
            func center(_ tab: Tab) -> NSPoint? {
                strip.pointerTabFrames().first { $0.tab === tab }.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) }
            }
            /// Straight up at 1200 pt/s from y = 150 to `point`, a click 50 ms after arriving.
            func gesture(to point: NSPoint, at t0: Double) -> Gesture {
                let count = Int((Double(point.y) - 150) / (1200 * 0.008))
                var g = straight(from: (Double(point.x), 150), velocity: (0, 1200), count: count, at: t0)
                g.click = Sample(t: g.end + 0.05, x: Double(point.x), y: Double(point.y))
                return g
            }
            /// Feeds the gesture's events in (from, through]; `from` nil: from its start (the rest first).
            func run(_ gesture: Gesture, from: Double? = nil, through: Double = .infinity) {
                if from == nil { predictor.pointerMoved(x: gesture.start.x, y: gesture.start.y, time: gesture.start.t) }
                for sample in gesture.events where sample.t > (from ?? -.infinity) && sample.t <= through {
                    predictor.pointerMoved(x: sample.x, y: sample.y, time: sample.t)
                    predictor.tick(now: sample.t)
                }
            }
            /// The time of the last event still below the strip (y < 770).
            func belowStrip(_ gesture: Gesture) -> Double { gesture.events.last { $0.y < 770 }?.t ?? gesture.end }
            let before = Predict.stats
            let target = sleepers[2]
            guard let point = center(target) else { check(false, "target on the strip"); return }
            let g = gesture(to: point, at: 5000)
            run(g, through: belowStrip(g))
            check(target.isLive && preloader.woken === target, "a movement toward a sleeping tab wakes it before the pointer reaches the strip")
            run(g, from: belowStrip(g))
            predictor.mouseDown(x: Double(point.x), y: Double(point.y), time: g.click!.t)
            model.select(target)   // what the click does
            await sleep(preloader.timings.tabGrace + 0.3)
            let after = Predict.stats
            check(target.isLive && after["tabsPreloaded"] == (before["tabsPreloaded"] ?? 0) + 1 && after["tabsUsed"] == (before["tabsUsed"] ?? 0) + 1,
                  "…selecting it keeps it awake; tabsPreloaded and tabsUsed go up by one")

            let other = sleepers[4]
            guard let otherPoint = center(other) else { check(false, "second target"); return }
            var away = gesture(to: otherPoint, at: 6000)
            away.events = away.events.filter { $0.y < 600 }
            let turn = away.events.last!
            run(away)
            check(other.isLive && preloader.woken === other, "a movement toward another sleeping tab wakes it")
            // It turns back down to the page and stops there.
            let back = Gesture(start: turn, events: (1...12).map { Sample(t: turn.t + 0.008 * Double($0), x: turn.x, y: turn.y - 12 * Double($0)) },
                               click: nil, target: nil)
            run(back, from: turn.t)
            predictor.tick(now: back.end + 0.15)
            check(other.isLive, "…the pointer stops on the page: awake during the grace period")
            check(await until(preloader.timings.tabGrace + 1) { !other.isLive }, "…then asleep again (grace \(preloader.timings.tabGrace) s, injected)")

            // A live tab is never touched.
            let live = sleepers[5]
            live.loadInBackground(size: NSSize(width: 800, height: 600))
            await sleep(0.3)
            var forwarded: [[Tab]] = []
            predictor.engine = PointerPredictor.Engine(preloadTabs: { tabs, model, wake, probability in
                forwarded.append(tabs)
                Preloader.shared.preloadTabs(tabs, in: model, wakeFirst: wake, probability: probability)
            }, pointerLeft: { Preloader.shared.pointerLeft(in: $0) })
            guard let livePoint = center(live) else { check(false, "live tab"); return }
            let toLive = gesture(to: livePoint, at: 7000)
            run(toLive, through: belowStrip(toLive))
            check(!forwarded.contains { $0.contains { $0 === live } } && preloader.woken !== live, "a movement toward a live tab: never handed to the engine")
            predictor.tick(now: toLive.end + 0.5)
            predictor.engine = .preloader

            // Private window, Efficiency, Performance.
            let privateModel = BrowserModel(isPrivate: true)
            let privateController = app.openWindow(model: privateModel)
            privateModel.newTab(url: nil)
            predictor.track(privateController)
            check(!predictor.isMonitorInstalled && predictor.trackedController == nil, "a private window: no monitor")
            privateController.window?.close()
            predictor.track(controller)
            check(predictor.isMonitorInstalled, "back to the normal window: monitor")
            Preferences.shared.performanceMode = .efficiency
            check(!predictor.isActive && !predictor.isMonitorInstalled && predictor.trackedController == nil, "Efficiency: the monitor is removed")
            predictor.track(controller)
            check(!predictor.isMonitorInstalled, "…and is not installed for a key window")
            let hovered = sleepers[0]
            Preconnect.hoverTab(hovered, in: model)
            await sleep(0.3)
            check(!hovered.isLive, "Efficiency: resting on a sleeping tab only warms its process and connection, as before")
            Preconnect.hoverTab(nil, in: nil)

            Preferences.shared.performanceMode = .performance
            predictor.track(controller)
            Preconnect.hoverTab(hovered, in: model)
            check(!hovered.isLive, "Performance: hover is dispatched on the next run loop")
            check(await until(1) { hovered.isLive } && preloader.woken === hovered, "Performance: hovering a sleeping tab wakes it")
            Preconnect.hoverTab(nil, in: nil)
            check(hovered.isLive, "…the pointer leaves it: awake during the grace period")
            check(await until(preloader.timings.tabGrace + 1) { !hovered.isLive }, "…then asleep again")
            let refused = model.newTab(url: url("/cart/checkout"), select: false)
            check(!PointerPredictor.wakeRestingTab(refused, in: model) && !refused.isLive,
                  "a tab the engine may not wake (rule 4): not woken, and the hover path warms up as before")
            model.close(refused)

            predictor.track(controller)
            now += 1000
            let n = 20_000, t0 = now
            predictor.pointerMoved(x: 600, y: 700, time: t0 - 0.5)
            let start = DispatchTime.now().uptimeNanoseconds
            for k in 1...n { predictor.pointerMoved(x: 200 + 2 * Double(k % 400), y: 500, time: t0 + 0.008 * Double(k)) }   // 250 pt/s along the strip
            note("monitor path in a real Horizontal window (strip read from the views, pre-gate fails): \(f(Double(DispatchTime.now().uptimeNanoseconds - start) / Double(n) / 1000, 2)) µs per pointer event (debug build)")
            now += 0.008 * Double(n) + 1
            predictor.tick(now: now)
            Preconnect.hoverTab(sleepers[1], in: model)
            check(await until(1) { sleepers[1].isLive }, "Performance, after the monitor ran: resting on a sleeping tab still wakes it")
            Preconnect.hoverTab(nil, in: nil)
            _ = await until(preloader.timings.tabGrace + 1) { !sleepers[1].isLive }
            predictor.track(nil)
        }

        // MARK: Favourites (the owner, Dec 21: preloading must work for the favourite spots, the pointer above all)

        /// Real windows of both layouts with favourites that never loaded: human-like movements toward
        /// each tile wake that favourite before the pointer gets there (a row of tiles told apart by
        /// where the pointer stops across the sidebar), hover wakes one after 50 ms, a sidebar on the
        /// right works the same mirrored, and Balanced and Efficiency wake and warm nothing (Balanced
        /// still logs the movement). The tab hover card's memory line: "Asleep", then a number.
        func favorites() async {
            Preferences.shared.performanceMode = .performance
            preloader.timings.tabGrace = 0.05
            predictor.engine = .preloader
            predictor.netTakesOver = false   // the cold-start baseline, the same on every machine
            let (controller, model) = await window(.arc)
            defer { controller.window?.close() }
            guard let chrome = controller.chrome as? ArcChrome, let sidebar = chrome.sidebar, let content = controller.window?.contentView else {
                check(false, "favourites: a Vertical window"); return
            }
            var favorites: [Tab] = []
            for i in 0..<6 {
                let tab = model.newTab(url: url("/fav\(i)"), select: false)
                model.move(tab, to: .favorites, index: i)
                favorites.append(tab)
            }
            for i in 0..<5 { _ = model.newTab(url: url("/row\(i)"), select: false) }
            await sleep(0.5)
            check(favorites.allSatisfy { !$0.isLive }, "favourites: six favourites that never loaded (asleep)")
            guard let strip = controller.pointerTabStrip, let rect = strip.pointerStripFrame else { check(false, "favourites: a strip"); return }
            let tiles = favorites.compactMap { tab in strip.pointerTabFrames().first { $0.tab === tab } }
            check(tiles.count == 6 && !strip.pointerStripIsTrailing, "favourites: every tile is a target of the pointer (\(tiles.count) of 6), sidebar on the left")
            guard tiles.count == 6 else { return }
            predictor.attachForTesting(strip: nil, model: nil)
            predictor.track(controller)

            /// Feeds a human-like movement from the page to `tile`'s middle; the time of its last
            /// event outside the sidebar, and whether `target` was awake then.
            /// `seed` nil: a straight movement at 1500 pt/s to the tile's middle; else a human-like one to near it.
            func approach(_ target: Tab, frame: NSRect, from start: (x: Double, y: Double), seed: UInt64?,
                          outside: (Double, Double) -> Bool) -> (awake: Bool, others: Int, events: Int) {
                now += 10
                var path: [Sample]
                var end = (Double(frame.midX), Double(frame.midY))
                if let seed {
                    var random = Random(seed: seed)
                    end = (end.0 + random.uniform(-0.2, 0.2) * Double(frame.width), end.1 + random.uniform(-0.2, 0.2) * Double(frame.height))
                    path = PointerPredictSelfTest.humanPath(from: start, to: end, at: now + 0.3, random: &random)
                } else {
                    let dx = end.0 - start.x, dy = end.1 - start.y, length = (dx * dx + dy * dy).squareRoot()
                    let count = max(2, Int(length / (1500 * 0.008)))
                    path = (1...count).map { k in
                        let f = Double(k) / Double(count)
                        return Sample(t: now + 0.3 + 0.008 * Double(k), x: start.x + dx * f, y: start.y + dy * f)
                    }
                }
                predictor.pointerMoved(x: start.x, y: start.y, time: now)
                var awake = false, others = 0, events = 0
                var reached = false
                for sample in path {
                    if !reached, !outside(sample.x, sample.y) {
                        reached = true
                        awake = target.isLive
                        others = favorites.filter { $0 !== target && $0.isLive }.count
                    }
                    predictor.pointerMoved(x: sample.x, y: sample.y, time: sample.t)
                    predictor.tick(now: sample.t)
                    events += 1
                }
                let last = path.last!
                now = last.t + 0.05
                predictor.tick(now: now)
                predictor.mouseDown(x: last.x, y: last.y, time: now)   // ends the movement: what it woke gets its (short) grace
                now += 0.1
                return (awake, others, events)
            }
            func settle() async {
                predictor.tick(now: now + PointerPredictor.labelWait + 1)
                Preloader.shared.pointerLeft(in: model)
                _ = await until(2) { favorites.allSatisfy { !$0.isLive } }
                SlotAllocator.shared.resetRatesForTesting()   // every favourite is on 127.0.0.1: the per-site limit is not what is tested
            }
            let stripFrame = PointerMath.Frame(x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width), height: Double(rect.height), vertical: true)
            /// The middle of a tile's row along the strip (strip lengths): what a net that learned the user's movements would say.
            func rowAlong(_ frame: NSRect, in strip: PointerMath.Frame) -> Float {
                let extent = strip.extent(x: Double(frame.minX), y: Double(frame.minY), width: Double(frame.width), height: Double(frame.height))
                return Float((extent.lo + extent.hi) / 2)
            }
            /// Every tile, with and without telling a row's tiles apart. `knowsRow`: a net that lands on the
            /// tile's row and straight, slanted movements; else the cold-start rule and human-like movements
            /// from three places on the page.
            func sweep(splitting: Bool, knowsRow: Bool) async -> (hits: Int, wrong: Int, total: Int) {
                predictor.splitsAcross = splitting
                Predict.forget()   // the same start for both: no priors, no outcomes of the other sweep's wakes
                await sleep(0.2)
                var hits = 0, wrong = 0, total = 0
                for (index, tile) in tiles.enumerated() {
                    for seed in (knowsRow ? [0] : [11, 23, 37]) as [UInt64] {
                        let result: (awake: Bool, others: Int, events: Int)
                        if knowsRow {
                            useNet(constantNet(mu: rowAlong(tile.frame, in: stripFrame), sigma: 0.02, gate: 0.99), takeover: true)
                            result = approach(tile.tab, frame: tile.frame, from: (Double(tile.frame.midX) + 480, Double(tile.frame.midY) - 280),
                                              seed: nil) { x, _ in x >= Double(rect.maxX) }
                        } else {
                            useNet(nil, takeover: false)
                            var random = Random(seed: seed &* 31 &+ UInt64(index))
                            let start = (random.uniform(Double(rect.maxX) + 260, Double(content.bounds.maxX) - 80),
                                         Double(tile.frame.midY) - random.uniform(80, 260))
                            result = approach(tile.tab, frame: tile.frame, from: start, seed: seed &+ UInt64(index)) { x, _ in x >= Double(rect.maxX) }
                        }
                        total += 1
                        if result.awake { hits += 1 }
                        wrong += result.others
                        await settle()
                    }
                }
                predictor.splitsAcross = true
                useNet(nil, takeover: false)
                return (hits, wrong, total)
            }
            let known = await sweep(splitting: true, knowsRow: true)
            let preloaded = Predict.stats["tabsPreloaded"] ?? 0   // counted since the sweep's forget
            let knownShared = await sweep(splitting: false, knowsRow: true)
            check(known.hits == known.total && known.wrong == 0,
                  "Vertical: a slanted movement toward any favourite tile (a net that knows the row) wakes that tile, not a neighbour, before the pointer reaches the sidebar (\(known.hits) of \(known.total), \(known.wrong) wrong; by prior alone \(knownShared.hits), \(knownShared.wrong) wrong)")
            check(preloaded >= known.hits && preloaded > 0, "…favourites that never loaded wake; counted as tabs preloaded (\(preloaded))")
            let addresses = favorites.map { $0.url?.path ?? "nil" }
            check(addresses == (0..<6).map { "/fav\($0)" }, "…and every favourite woken and put back to sleep keeps its address (\(addresses))")
            let human = await sweep(splitting: true, knowsRow: false)
            let humanShared = await sweep(splitting: false, knowsRow: false)
            note("Vertical favourites, human-like movements, cold-start rule (no net yet): the right favourite awake when the pointer reached the sidebar \(human.hits) of \(human.total) (other favourites awake then: \(human.wrong)); by prior alone \(humanShared.hits) of \(humanShared.total) (\(humanShared.wrong))")
            check(human.hits >= humanShared.hits, "…telling a row's tiles apart never does worse than the prior alone (\(human.hits) ≥ \(humanShared.hits))")

            // Hover: resting on a favourite tile wakes it once the 50 ms hover delay has passed.
            if let tile = sidebar.favoriteTile(for: favorites[4]) as? ArcTabItemView {
                tile.setHovered(true)
                HoverCard.shared.hide()   // never a card window in a test run
                check(!favorites[4].isLive, "hover on a favourite: nothing before the 50 ms hover delay")
                check(await until(1) { favorites[4].isLive } && preloader.woken === favorites[4], "…then it wakes")
                tile.setHovered(false)
                check(await until(1) { !favorites[4].isLive }, "…and sleeps again once the pointer left (grace \(preloader.timings.tabGrace) s, injected)")
            } else {
                check(false, "a favourite tile view")
            }

            // Woken in the spare web view and put back to sleep before its page arrived: it keeps its address
            // (it came back as about:blank, which no wake and no click could fix). A favourite never woken
            // before: one the sweeps above woke may have committed its page then, and rightly keeps that history.
            let quick = model.newTab(url: url("/fav6"), select: false)
            model.move(quick, to: .favorites, index: favorites.count)
            await sleep(0.1)
            WebEngine.shared.prepareSpareWebView(for: model)
            _ = await until(1) { WebEngine.shared.hasSpareWebView }
            await sleep(0.2)   // the spare's blank page has committed
            Preloader.shared.preloadTabs([quick], in: model, wakeFirst: true)
            let wokeInSpare = quick.isLive && !WebEngine.shared.hasSpareWebView
            quick.discard()
            check(wokeInSpare && quick.url?.path == "/fav6" && Preloader.isWakeable(quick) && quick.record.state == nil,
                  "a favourite woken in the spare web view and put to sleep before its page arrived keeps its address and saves no blank history (\(quick.url?.absoluteString ?? "nil"), woke in the spare \(wokeInSpare), history \(quick.record.state == nil ? "none" : "kept"))")
            Preloader.shared.preloadTabs([quick], in: model, wakeFirst: true)
            check(await until(3) { quick.webView?.url?.path == "/fav6" && quick.webView?.isLoading == false }, "…and its next wake loads that page")
            Preloader.shared.pointerLeft(in: model)
            _ = await until(2) { !quick.isLive }
            SlotAllocator.shared.resetRatesForTesting()

            // The hover card: a sleeping favourite says so; an awake tab shows its process's memory, read in the background.
            TabMemory.resetForTesting()
            let card = HoverCard.shared
            _ = card.layoutForTesting(favorites[0], appearance: NSAppearance(named: .aqua))
            check(card.memoryLine == "Asleep" && TabMemory.reads == 0, "hover card of a sleeping favourite: \"\(card.memoryLine)\", nothing read")
            let live = favorites[1]
            live.loadInBackground(size: NSSize(width: 800, height: 600))
            _ = await until(3) { live.webView.map { TaskManager.webProcessID($0) != nil } ?? false }
            let valueFrame = card.memoryValueFrameForTesting
            _ = card.layoutForTesting(live, appearance: NSAppearance(named: .aqua))
            let first = card.memoryLine
            check(await until(2) { card.memoryLine.hasPrefix("Memory usage: ") && card.memoryLine.hasSuffix("MB") },
                  "hover card of an awake tab: \"\(card.memoryLine)\" (was \"\(first)\" until the background read came back)")
            check(card.engineLine == "WebKit" && card.memoryTitleFitsForTesting, "…\"\(card.engineLine)\" under it, \"Memory usage:\" drawn whole")
            check(card.memoryValueFrameForTesting == valueFrame, "…the number sits in the same fixed slot (\(valueFrame))")
            let reads = TabMemory.reads
            _ = card.layoutForTesting(live, appearance: NSAppearance(named: .aqua))
            _ = card.layoutForTesting(live, appearance: NSAppearance(named: .aqua))
            check(TabMemory.reads == reads && card.memoryLine.hasSuffix("MB"), "…shown again within \(TabMemory.refreshInterval) s: the cached number, no new read")
            if let folder = LaunchArguments.string("KiteHoverCardShots") {
                for (name, tab, appearance) in [("awake-light", live, NSAppearance.Name.aqua), ("awake-dark", live, .darkAqua),
                                                ("asleep-light", favorites[0], .aqua), ("asleep-dark", favorites[0], .darkAqua)] {
                    let view = card.layoutForTesting(tab, appearance: NSAppearance(named: appearance))
                    _ = await until(1) { tab !== live || card.memoryLine.hasSuffix("MB") }
                    view.layoutSubtreeIfNeeded()
                    let scale: CGFloat = 2
                    if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale),
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                        rep.size = view.bounds.size
                        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                            view.cacheDisplay(in: view.bounds, to: rep)
                        }
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("hovercard-\(name).png"))
                    }
                }
                note("hover card shots in \(folder)")
            }
            live.discard()
            await sleep(0.2)

            // A sidebar on the right: the same movements mirrored, from the same start as the sweeps
            // (no priors or outcomes of the wakes above, whose timing varies from run to run).
            Predict.forget()
            await settle()
            let mirrored = FakeStrip(frame: NSRect(x: 1040, y: 60, width: 240, height: 700), vertical: true)
            mirrored.trailing = true
            let row = favorites.prefix(3)
            for (i, tab) in row.enumerated() {
                mirrored.tabs.append(PointerTabFrame(tab: tab, frame: NSRect(x: 1050 + Double(i) * 76, y: 690, width: 72, height: 46)))
            }
            predictor.track(nil)
            predictor.attachForTesting(strip: mirrored, model: model)
            let mirroredFrame = PointerMath.Frame(x: 1040, y: 60, width: 240, height: 700, vertical: true, trailing: true)
            var mirroredHits = 0, mirroredWrong = 0
            var mirroredRuns: [String] = []
            for (i, tab) in row.enumerated() {
                let frame = mirrored.tabs[i].frame
                useNet(constantNet(mu: rowAlong(frame, in: mirroredFrame), sigma: 0.02, gate: 0.99), takeover: true)
                let before = favorites.indices.filter { favorites[$0].isLive }
                let result = approach(tab, frame: frame, from: (Double(frame.midX) - 480, Double(frame.midY) - 280), seed: nil) { x, _ in x < 1040 }
                if result.awake { mirroredHits += 1 }
                mirroredWrong += result.others
                mirroredRuns.append("\(i): awake \(result.awake), others \(result.others), live before \(before)")
                await settle()
            }
            check(mirroredHits == 3 && mirroredWrong == 0, "a sidebar on the right: slanted movements toward each of its favourite tiles wake that tile (\(mirroredHits) of 3, \(mirroredWrong) wrong; \(mirroredRuns.joined(separator: "; ")))")
            mirrored.trailing = false   // read as a left sidebar, these movements head away from it
            let away = approach(row[1], frame: mirrored.tabs[1].frame, from: (Double(mirrored.tabs[1].frame.midX) - 480, Double(mirrored.tabs[1].frame.midY) - 280),
                                seed: nil) { x, _ in x < 1040 }
            check(!away.awake && away.others == 0, "…(the same strip taken for a left one: nothing, as before the fix)")
            await settle()
            useNet(nil, takeover: false)
            predictor.attachForTesting(strip: nil, model: nil)

            // Horizontal: favourites are the first tiles of the tab strip.
            do {
                let (horizontal, other) = await window(.brave)
                let tiles = (0..<3).map { other.newTab(url: url("/hfav\($0)"), select: false) }
                for (i, tab) in tiles.enumerated() { other.move(tab, to: .favorites, index: i) }
                await sleep(0.4)
                predictor.track(horizontal)
                if let strip = horizontal.pointerTabStrip, let top = strip.pointerStripFrame,
                   let frame = strip.pointerTabFrames().first(where: { $0.tab === tiles[1] })?.frame {
                    let result = approach(tiles[1], frame: frame, from: (Double(frame.midX), 150), seed: nil) { _, y in y < Double(top.minY) }
                    check(result.awake && !tiles[0].isLive && !tiles[2].isLive,
                          "Horizontal: a movement up to a favourite in the tab strip wakes it (and not its neighbours) before the pointer gets there")
                } else {
                    check(false, "Horizontal: favourites in the tab strip are targets of the pointer")
                }
                predictor.tick(now: now + PointerPredictor.labelWait + 1)
                Preloader.shared.pointerLeft(in: other)
                _ = await until(2) { tiles.allSatisfy { !$0.isLive } }
                predictor.track(nil)
                horizontal.window?.close()
                await sleep(0.2)
            }

            // Balanced: no wake, no warm-up, but the movement still teaches the net. Efficiency: nothing.
            Preferences.shared.performanceMode = .balanced
            predictor.track(controller)
            check(predictor.isActive && predictor.isMonitorInstalled, "Balanced: the predictor still follows the pointer (to learn)")
            var engineCalls = 0
            predictor.engine = PointerPredictor.Engine(preloadTabs: { _, _, _, _ in engineCalls += 1 }, pointerLeft: { _ in })
            let store = predictor.sampleStore
            predictor.learning.queue.sync {}
            let rowsBefore = store.totalAppended
            let tile = tiles[2]
            let balanced = approach(tile.tab, frame: tile.frame, from: (Double(rect.maxX) + 400, Double(tile.frame.midY) - 200), seed: 7,
                                    outside: { x, _ in x >= Double(rect.maxX) })
            predictor.tick(now: now + PointerPredictor.labelWait + 1)
            predictor.learning.queue.sync {}
            await sleep(0.1)
            predictor.learning.queue.sync {}
            check(!balanced.awake && balanced.others == 0 && engineCalls == 0 && favorites.allSatisfy { !$0.isLive },
                  "Balanced: a movement toward a favourite wakes nothing and asks the engine nothing")
            check(store.totalAppended > rowsBefore, "Balanced: …but it is logged for learning (\(store.totalAppended - rowsBefore) rows)")
            predictor.engine = .preloader
            Preconnect.resetForTesting()
            if let view = sidebar.favoriteTile(for: favorites[3]) as? ArcTabItemView {
                view.setHovered(true)
                HoverCard.shared.hide()
                await sleep(0.3)
                check(!favorites[3].isLive && Preconnect.count == 0, "Balanced: resting on a favourite wakes it not and opens no connection")
                view.setHovered(false)
                Preferences.shared.performanceMode = .efficiency
                predictor.track(controller)
                check(!predictor.isMonitorInstalled, "Efficiency: no monitor")
                view.setHovered(true)
                HoverCard.shared.hide()
                await sleep(0.3)
                check(!favorites[3].isLive, "Efficiency: resting on a favourite does not wake it (only its connection is warmed, as before)")
                view.setHovered(false)
            }
            Preferences.shared.performanceMode = .performance
            predictor.track(nil)
            HoverCard.shared.hide()
        }

        // MARK: Timing

        func timing(_ s: SyntheticLayouts) {
            let n = 20_000
            func perEvent(_ strip: PointerTabStrip?, gate: Bool, _ name: String) {
                predictor.attachForTesting(strip: strip, model: s.horizontalModel)
                now += 1000
                let t0 = now
                // Gated: straight at a far strip at 1000 pt/s, every point passes. Not gated: away from it.
                let vy = gate ? 1000.0 : -1000.0
                predictor.pointerMoved(x: 600, y: 0, time: t0 - 0.5)
                var stats = malloc_statistics_t()
                malloc_zone_statistics(nil, &stats)
                let blocks = stats.blocks_in_use
                let start = DispatchTime.now().uptimeNanoseconds
                for k in 1...n {
                    let t = t0 + 0.008 * Double(k)
                    predictor.pointerMoved(x: 600, y: vy * (t - t0), time: t)
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / Double(n) / 1000
                now += 0.008 * Double(n)
                malloc_zone_statistics(nil, &stats)
                note("\(name): \(f(elapsed, 2)) µs per pointer event (debug build), heap blocks in use \(Int(stats.blocks_in_use) - Int(blocks) >= 0 ? "+" : "")\(Int(stats.blocks_in_use) - Int(blocks)) over \(n) events")
            }
            let far = FakeStrip(frame: NSRect(x: 0, y: 1_000_000, width: 1280, height: 40), vertical: false)
            far.tabs = s.horizontal.tabs.map { PointerTabFrame(tab: $0.tab, frame: $0.frame.offsetBy(dx: 0, dy: 1_000_000 - 780)) }
            perEvent(far, gate: false, "monitor path without inference (pre-gate fails)")
            useNet(constantNet(mu: 0.5, sigma: 0.05, gate: 0.01), takeover: true)
            perEvent(far, gate: true, "features + inference (pre-gate passes, gate output < 0.6)")
            recordEngine()
            useNet(constantNet(mu: 0.5, sigma: 0.05, gate: 0.99), takeover: true)
            perEvent(far, gate: true, "features + inference + tab probabilities (gate ≥ 0.6; one engine call)")
            useNet(nil, takeover: false)
            predictor.attachForTesting(strip: nil, model: nil)
        }
    }
}
#endif
