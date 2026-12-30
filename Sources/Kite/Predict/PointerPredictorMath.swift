import Foundation

/// The arithmetic of Net B (docs/predictive-preload.md, "Net B: pointer landing"): the
/// pointer's recent path, the canonical frame both layouts share, the 36 features, the
/// kinematic endpoint estimate, the hard pre-gate, the cold-start baseline and the tab
/// probabilities. Pure functions and fixed-size state, no AppKit: the self-test checks every
/// number here by hand.
enum PointerMath {
    /// Feature layout version (TinyNet files and sample rows of another layout are ignored).
    /// 1: 30 features. 2: + the kinematic endpoint estimate, the cold-start baseline and the
    /// strip's size (36).
    /// 3 since Dec 30: the same 36 features, but μ is a correction to the baseline's.
    static let schemaVersion: UInt32 = 3
    static let featureCount = 36
    /// Output layouts: one Gaussian [μ, log σ, gate logit] (shipped), or a two-component
    /// mixture [μ₁, log σ₁, μ₂, log σ₂, mix logit, gate logit] (`PointerMixture`, benched).
    static let singleSizes = [featureCount, 32, 16, 3]
    static let mixtureSizes = [featureCount, 32, 16, PointerMixture.outputCount]
    static let sizes = singleSizes

    // Movement segmentation.
    /// Faster than this is moving; at most this is still (pt/s).
    static let stillSpeed: Double = 50
    /// Still this long (or no event this long) is rest (s).
    static let restTime: Double = 0.1
    /// Speed is measured over this window (s).
    static let speedWindow: Double = 0.024

    // Samples.
    /// Gated points of a movement kept for logging: at least this far apart (s), at most
    /// `PointerPredictor.traceRows` of them; at the movement's end up to `rowsPerMovement`
    /// spread evenly over them are logged.
    static let sampleSpacing: Double = 0.016
    static let rowsPerMovement = 12

    // Pre-gate.
    /// Any real movement toward the strip (the owner's rule, Dec 11: the net runs on every
    /// pointer event it can say something about; it was ≥ 250 pt/s after ≥ 40 pt travelled).
    /// The heading stays: moving away from the tabs, there is no landing to predict.
    static let gateSpeed: Double = 50
    static let gateCos: Double = cos(70 * Double.pi / 180)
    static let gatePath: Double = 0

    // Features.
    static let resampleStep: Double = 0.012
    static let resampleCount = 10
    static let offsetScale: Double = 400
    static let distanceScale: Double = 1000
    static let speedScale: Double = 3000
    static let pathScale: Double = 1500

    // Decision.
    static let actGate: Double = 0.6
    static let wakeProbability: Double = 0.20
    static let hintProbability: Double = 0.10
    /// A tab wakes once it was the most likely one for this many decisions in a row, over at
    /// least this long; a second wake in the same movement needs this probability, and a
    /// movement wakes at most this many tabs.
    /// Since Dec 11 (the owner's rule: act on every change of the prediction, no waiting): the
    /// first guess wakes at once, a new first guess replaces it at once (the one before sleeps
    /// again), with no cap per movement. It was 4 decisions over 60 ms, 0.6 to switch, 2 a movement.
    static let wakeStablePoints = 1
    static let wakeStableTime: Double = 0
    static let switchProbability: Double = wakeProbability
    static let maxWakesPerMovement = Int.max

    /// When a decision wakes its #1 (the constants above), per layout (`PointerPredictor`;
    /// self-tests try others).
    struct WakeRule: Equatable, Sendable {
        var probability = PointerMath.wakeProbability
        var stablePoints = PointerMath.wakeStablePoints
        var stableTime = PointerMath.wakeStableTime
        var switchProbability = PointerMath.switchProbability
        var maxWakes = PointerMath.maxWakesPerMovement

        static let horizontal = WakeRule()
        /// The sidebar's rows are 41 pt (a Horizontal tab is ~90 pt wide), so the landing
        /// spreads over more of them and a first place holds less long: 3 decisions over 40 ms.
        /// Synthetic bench (300 movements to a tab, 200 elsewhere): right tab woken before the
        /// click 59 → 84, wrong-tab wakes 19 → 41, wakes in movements that ended elsewhere
        /// 24 → 28 (right / all wakes 58 % → 55 %). Horizontal with the same rule: 207 → 223
        /// for 72 → 127 wrong and 99 → 121 elsewhere (55 % → 47 %): it keeps 4 over 60 ms.
        static let vertical = WakeRule()   // was 3 decisions over 40 ms (see above)
    }
    /// No events for ≥ `restTime` and then farther than this from the last point: the pointer
    /// was elsewhere (another window), it did not move here.
    static let jumpDistance: Double = 60
    /// A movement that ends this close to where the pointer rested on the strip belongs to the
    /// movement that brought it there (settling on the tab before the click).
    static let nudgeDistance: Double = 30

    // MARK: Canonical frame

    /// One strip in window coordinates (y up). "Along" runs from the strip's first tab to
    /// its last (Horizontal: left → right; Vertical: top → bottom), "toward" points at the
    /// strip (Horizontal: up; Vertical: left). Vertical = Horizontal turned a quarter
    /// turn and mirrored so that both start at the first tab: the same gesture relative to
    /// the strip gives the same numbers.
    struct Frame {
        let minX: Double, minY: Double, maxX: Double, maxY: Double
        let vertical: Bool
        /// A vertical strip on the window's right (the page is on its left): "toward" it is +x.
        /// Everything the features see is in the strip's own terms, so the nets need no new input.
        let trailing: Bool

        init(x: Double, y: Double, width: Double, height: Double, vertical: Bool, trailing: Bool = false) {
            minX = x
            minY = y
            maxX = x + width
            maxY = y + height
            self.vertical = vertical
            self.trailing = vertical && trailing
        }

        var length: Double { vertical ? maxY - minY : maxX - minX }
        /// The strip's size across (sidebar width / strip height).
        var depth: Double { vertical ? maxX - minX : maxY - minY }

        /// Position along the strip, in points from its start.
        func along(_ x: Double, _ y: Double) -> Double { vertical ? maxY - y : x - minX }

        /// Distance across to the strip's edge, positive on the page's side.
        func distance(_ x: Double, _ y: Double) -> Double { vertical ? (trailing ? minX - x : x - maxX) : minY - y }

        func contains(_ x: Double, _ y: Double) -> Bool { x >= minX && x < maxX && y >= minY && y < maxY }

        /// A window-coordinate displacement as (along, toward).
        func canonical(_ dx: Double, _ dy: Double) -> (along: Double, toward: Double) {
            vertical ? (-dy, trailing ? dx : -dx) : (dx, dy)
        }

        /// A rectangle's extent across the strip, as depth inside it from the page's side (pt; the
        /// kinematic endpoint's `inside` is in the same terms).
        func depthExtent(x: Double, y: Double, width: Double, height: Double) -> (lo: Double, hi: Double) {
            if !vertical { return (y - minY, y + height - minY) }
            return trailing ? (x - minX, x + width - minX) : (maxX - (x + width), maxX - x)
        }

        /// A rectangle's extent along the strip, in strip lengths (0…1 inside it).
        func extent(x: Double, y: Double, width: Double, height: Double) -> (lo: Double, hi: Double) {
            let length = max(self.length, 1)
            return vertical ? ((maxY - (y + height)) / length, (maxY - y) / length)
                            : ((x - minX) / length, (x + width - minX) / length)
        }
    }

    // MARK: Pre-gate and baseline

    /// The hard pre-gate (cheap arithmetic, before any inference): in a movement, outside
    /// the strip, ≥ 250 pt/s, heading within 70° of straight at the strip, ≥ 40 pt travelled.
    static func preGate(inside: Bool, distance: Double, speed: Double, cosToward: Double, path: Double) -> Bool {
        !inside && distance > 0 && speed >= gateSpeed && cosToward >= gateCos && path >= gatePath
    }

    /// The schema-1 baseline: the straight ray along the current heading to the strip's
    /// edge; σ = 0.18 · that ray's length + 20 pt. Both in strip lengths.
    static func baseline(along: Double, distance: Double, vAlong: Double, vToward: Double, length: Double) -> (mu: Double, sigma: Double) {
        rayBaseline(along: along, distance: distance, vAlong: vAlong, vToward: vToward, length: length, depth: 0)
    }

    /// The straight ray along the current heading to the line `depth` points into the strip
    /// (its edge at 0); σ = 0.18 · that ray's length + 20 pt. Both in strip lengths.
    static func rayBaseline(along: Double, distance: Double, vAlong: Double, vToward: Double, length: Double,
                            depth: Double) -> (mu: Double, sigma: Double) {
        let length = max(length, 1)
        let speed = (vAlong * vAlong + vToward * vToward).squareRoot()
        let across = max(0, distance) + depth
        guard vToward > 0, speed > 0 else { return (along / length, (0.18 * across + 20) / length) }
        let hit = along + across * vAlong / vToward
        let remaining = across * speed / vToward
        return (hit / length, (0.18 * remaining + 20) / length)
    }

    /// The schema-2 cold-start baseline. μ, σ: the ray aims at the strip's middle line (a
    /// third of its depth in, at most 60 pt: a Vertical row is clicked on its title, well
    /// inside the sidebar, so the ray to the edge stops short wherever the heading is slanted).
    /// Once the kinematic estimate is confident (≥ 0.5: the pointer has shed a quarter of its
    /// peak speed), it decides whether the pointer gets there at all: landing more than 15 pt
    /// short of the strip → `reach` 0 (no decision: it is stopping on the page or the toolbar);
    /// landing in it → its point is blended in by inverse variance. Strip lengths.
    static let coldStartConfidence = 0.5
    static let shortOfStrip: Double = 15
    static func coldStart(along: Double, distance: Double, vAlong: Double, vToward: Double, length: Double, depth: Double,
                          endpoint: Kinematics.Endpoint) -> (mu: Double, sigma: Double, reach: Double) {
        let ray = rayBaseline(along: along, distance: distance, vAlong: vAlong, vToward: vToward, length: length,
                              depth: min(depth / 3, 60))
        guard endpoint.confidence >= coldStartConfidence else { return (ray.mu, ray.sigma, 1) }
        if endpoint.inside < -shortOfStrip { return (ray.mu, ray.sigma, 0) }
        let length = max(length, 1)
        // The estimate's own spread: 25 % of what is left plus 12 pt.
        let kepSigma = (0.25 * endpoint.remaining + 12) / length
        let kepMu = endpoint.along / length
        let wRay = 1 / (ray.sigma * ray.sigma), wKep = 1 / (kepSigma * kepSigma)
        return ((wRay * ray.mu + wKep * kepMu) / (wRay + wKep), (1 / (wRay + wKep)).squareRoot(), 1)
    }

    // MARK: Kinematic endpoint

    /// Kinematic endpoint prediction (after Lank, Cheng & Ruiz, "Endpoint prediction using
    /// motion kinematics", CHI 2007): an aimed movement's speed falls to zero where it ends,
    /// so a curve of speed over distance travelled, fitted to the movement so far, crosses
    /// zero near its end. Fitted here: v^1.5 = b·d + c·d² (through the start, least squares).
    /// The 1.5 power makes the minimum-jerk profile close to that parabola (v ∝ d^⅔ at the
    /// start): on a minimum-jerk movement the zero lands at 76 % of the true length at 40 %
    /// of the time, 89 % at half, 97 % at 60 %. The net learns the rest of the correction.
    /// Five running sums: constant work per event, no allocation.
    struct Kinematics {
        private var dd = 0.0, ddd = 0.0, dddd = 0.0, wd = 0.0, wdd = 0.0
        private(set) var count = 0

        mutating func reset() { self = Kinematics() }

        /// One point of the movement: `distance` travelled since its start (pt) at `speed` (pt/s).
        mutating func add(distance d: Double, speed: Double) {
            guard d > 0, speed.isFinite, d.isFinite else { return }
            let w = speed * speed.squareRoot()
            let d2 = d * d
            dd += d2
            ddd += d2 * d
            dddd += d2 * d2
            wd += w * d
            wdd += w * d2
            count += 1
        }

        /// The total distance the fit predicts (nil while it has no zero ahead).
        var totalDistance: Double? {
            guard count >= 4 else { return nil }
            let det = dd * dddd - ddd * ddd
            guard det > 1e-9 * dd * dddd, det.isFinite else { return nil }
            let b = (wd * dddd - ddd * wdd) / det
            let c = (dd * wdd - ddd * wd) / det
            guard b > 0, c < 0 else { return nil }
            return -b / c
        }

        struct Endpoint {
            /// Path still to go (pt), where it lands along the strip (pt from its start, not
            /// clamped) and how far into or short of the strip's edge (pt, positive inside).
            var remaining = 0.0, along = 0.0, inside = 0.0
            /// 0 (no estimate) … 1: how far the movement is past its peak speed.
            var confidence = 0.0
            static let none = Endpoint()
        }

        /// The endpoint from (x, y) on: what is left of the fitted distance, along the current
        /// heading (vx, vy), in `frame`. Confidence = how much of the peak speed is shed
        /// (1 − speed / peak), doubled and capped at 1: before the peak the fit only extrapolates.
        func endpoint(path: Double, x: Double, y: Double, vx: Double, vy: Double, speed: Double, peak: Double,
                      frame: Frame) -> Endpoint {
            // Not before the speed has fallen 5 % below its peak (rounding and sensor noise).
            guard let total = totalDistance, speed > 0, peak > 0, speed < 0.95 * peak else { return .none }
            let remaining = min(max(0, total - path), 4000)
            let ex = x + vx / speed * remaining, ey = y + vy / speed * remaining
            return Endpoint(remaining: remaining, along: frame.along(ex, ey), inside: -frame.distance(ex, ey),
                            confidence: min(1, 2 * (1 - speed / peak)))
        }
    }

    // MARK: Features

    /// Writes the 36 features (schema version 2) to `out`. `trace` holds the pointer's
    /// samples up to `now` (window coordinates), (x, y) the current point; `endpoint` the
    /// kinematic estimate and `base` the cold-start baseline (strip lengths) at this point.
    /// 0–29 as in schema 1; 30: estimated landing along the strip − position along (strip
    /// lengths, ±1.5); 31: estimated path still to go (/ 1000 pt, ≤ 2); 32: how far the
    /// estimate lands inside the strip (/ 400 pt, ±1); 33: its confidence (0…1); 34: the
    /// baseline's μ − position along (±1.5); 35: the strip's length (/ 2000 pt).
    static func features(trace: PointerTrace, now: Double, x: Double, y: Double, frame: Frame,
                         vx: Double, vy: Double, peakSpeed: Double, elapsed: Double, path: Double,
                         endpoint: Kinematics.Endpoint, base: (mu: Double, sigma: Double),
                         into out: UnsafeMutablePointer<Float>) {
        for i in 0..<resampleCount {
            let past = trace.position(at: now - resampleStep * Double(i + 1))
            let offset = frame.canonical(past.x - x, past.y - y)
            out[2 * i] = Float(clamp(offset.along / offsetScale, -1, 1))
            out[2 * i + 1] = Float(clamp(offset.toward / offsetScale, -1, 1))
        }
        let speed = (vx * vx + vy * vy).squareRoot()
        let velocity = frame.canonical(vx, vy)
        out[20] = Float(clamp(frame.along(x, y) / max(frame.length, 1), 0, 1))
        out[21] = Float(max(0, frame.distance(x, y)) / distanceScale)
        out[22] = Float(speed / speedScale)
        out[23] = Float(peakSpeed / speedScale)
        out[24] = Float(elapsed)
        out[25] = Float(path / pathScale)
        out[26] = Float(speed > 0 ? velocity.toward / speed : 0)
        out[27] = Float(speed > 0 ? velocity.along / speed : 0)
        out[28] = Float(peakSpeed > 0 ? speed / peakSpeed : 0)
        out[29] = frame.vertical ? 1 : 0
        let length = max(frame.length, 1)
        let alongNow = frame.along(x, y) / length
        if endpoint.confidence > 0 {
            out[30] = Float(clamp(endpoint.along / length - alongNow, -1.5, 1.5))
            out[31] = Float(min(endpoint.remaining / distanceScale, 2))
            out[32] = Float(clamp(endpoint.inside / offsetScale, -1, 1))
        } else {
            out[30] = 0
            out[31] = 0
            out[32] = 0
        }
        out[33] = Float(endpoint.confidence)
        out[34] = Float(clamp(base.mu - alongNow, -1.5, 1.5))
        out[35] = Float(min(frame.length / 2000, 2))
    }

    @inline(__always)
    static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double { min(max(value, low), high) }

    // MARK: Tabs

    /// Standard normal CDF.
    static func phi(_ z: Double) -> Double { 0.5 * erfc(-z / 2.squareRoot()) }

    /// P(tab i) ∝ prior(i) · ∫ N(μ, σ²) over tab i's extent along the strip (strip lengths),
    /// normalised over all the given tabs (live ones too: the pointer heading to a live tab
    /// makes its sleeping neighbours unlikely) and over "no tab": the mass that lands on none
    /// of them (the rest of the strip, a toolbar button beside it), weighed like an average
    /// tab. Without it a pointer heading 400 pt past the last tab made that tab certain.
    /// Tabs sharing an extent (the Vertical favourites grid, a split's halves) share its mass,
    /// split between them by prior, and by where across the strip the pointer is expected to stop
    /// when that is known (`Cross`). All zero when no tab gets any mass.
    static func tabProbabilities(extents: [(lo: Double, hi: Double)], priors: [Double], mu: Double, sigma: Double) -> [Double] {
        tabProbabilities(extents: extents, priors: priors, landing: Landing(mu: mu, sigma: sigma))
    }

    /// Where across the strip the pointer is expected to stop (depth from the page's side, pt):
    /// the kinematic endpoint once it is confident. Each tab's extent across, in the same terms.
    /// Only splits the mass of tabs that share an extent along (the favourites grid's tiles of one
    /// row): the landing along cannot tell them apart.
    struct Cross {
        var extents: [(lo: Double, hi: Double)]
        var mu: Double, sigma: Double

        /// Two estimates, blended by inverse variance when both exist: the kinematic endpoint once
        /// it is confident (its spread: 25 % of what is left plus 12 pt, as `coldStart`), and the
        /// current heading followed to the landing along (`landingAlong`, pt), where it is that far
        /// across (a slanted approach; spread 25 % of that ray plus 12 pt). Positions are the
        /// pointer's along (pt) and depth (pt inside the strip, negative outside), velocity in the
        /// strip's terms. Nil when neither says anything.
        init?(endpoint: Kinematics.Endpoint, along: Double, depth: Double, vAlong: Double, vToward: Double,
              landingAlong: Double, extents: [(lo: Double, hi: Double)]) {
            var estimates: [(mu: Double, sigma: Double)] = []
            if endpoint.confidence >= PointerMath.coldStartConfidence {
                estimates.append((endpoint.inside, 0.25 * endpoint.remaining + 12))
            }
            let speed = (vAlong * vAlong + vToward * vToward).squareRoot()
            let ahead = landingAlong - along
            // Heading along the strip enough to say where across it meets the landing (≥ 15° off straight at it).
            if speed > 0, abs(vAlong) >= 0.25 * speed, ahead * vAlong > 0, vToward > 0 {
                let t = ahead / vAlong
                estimates.append((depth + vToward * t, 0.25 * speed * t + 12))
            }
            guard !estimates.isEmpty else { return nil }
            let weights = estimates.map { 1 / ($0.sigma * $0.sigma) }
            let total = weights.reduce(0, +)
            let mu = zip(estimates, weights).reduce(0) { $0 + $1.0.mu * $1.1 } / total
            self.init(extents: extents, mu: mu, sigma: (1 / total).squareRoot())
        }

        init(extents: [(lo: Double, hi: Double)], mu: Double, sigma: Double) {
            self.extents = extents
            self.mu = mu
            self.sigma = sigma
        }

        func mass(_ i: Int) -> Double {
            let s = max(sigma, 1e-6)
            return phi((extents[i].hi - mu) / s) - phi((extents[i].lo - mu) / s)
        }
    }

    /// A predicted landing along the strip (strip lengths): one Gaussian, or a mixture of two
    /// (weight `w1` on the first).
    struct Landing {
        var mu1: Double, sigma1: Double
        var mu2 = 0.0, sigma2 = 1.0, w1 = 1.0
        init(mu: Double, sigma: Double) { mu1 = mu; sigma1 = sigma }
        init(mu1: Double, sigma1: Double, mu2: Double, sigma2: Double, w1: Double) {
            self.mu1 = mu1; self.sigma1 = sigma1; self.mu2 = mu2; self.sigma2 = sigma2; self.w1 = w1
        }
        func shifted(by offset: Double) -> Landing {
            Landing(mu1: mu1 + offset, sigma1: sigma1, mu2: mu2 + offset, sigma2: sigma2, w1: w1)
        }
        /// The mass between lo and hi.
        func mass(_ lo: Double, _ hi: Double) -> Double {
            let s1 = max(sigma1, 1e-6)
            let m1 = phi((hi - mu1) / s1) - phi((lo - mu1) / s1)
            guard w1 < 1 else { return m1 }
            let s2 = max(sigma2, 1e-6)
            return w1 * m1 + (1 - w1) * (phi((hi - mu2) / s2) - phi((lo - mu2) / s2))
        }
        /// The more probable component's centre (the point estimate).
        var mode: Double { w1 >= 0.5 ? mu1 : mu2 }
        var modeSigma: Double { w1 >= 0.5 ? sigma1 : sigma2 }
    }

    static func tabProbabilities(extents: [(lo: Double, hi: Double)], priors: [Double], landing: Landing, cross: Cross? = nil) -> [Double] {
        precondition(extents.count == priors.count)
        var weights = [Double](repeating: 0, count: extents.count)
        // Adjacent tabs with the same extent (to 1e-4) share one probability mass.
        // Build a lookup only if the strip arrives out of order, keeping that case linear too.
        struct Extent: Hashable { let lo: Int, hi: Int }
        struct Group { let extent: Extent, mass: Double; var count = 0 }
        var groups: [Group] = []
        groups.reserveCapacity(extents.count)
        var groupOf = [Int](repeating: 0, count: extents.count)
        var lookup: [Extent: Int]?
        var onTabs = 0.0
        for i in extents.indices {
            let lo = Int((extents[i].lo * 1e4).rounded()), hi = Int((extents[i].hi * 1e4).rounded())
            let extent = Extent(lo: lo, hi: hi)
            var group: Int?
            if let last = groups.last {
                if last.extent == extent {
                    group = groups.count - 1
                } else {
                    if lookup == nil, lo <= last.extent.lo {
                        lookup = Dictionary(uniqueKeysWithValues: groups.indices.map { (groups[$0].extent, $0) })
                    }
                    group = lookup?[extent]
                }
            }
            if group == nil {
                lookup?[extent] = groups.count
                let mass = landing.mass(extents[i].lo, extents[i].hi)
                onTabs += mass
                groups.append(Group(extent: extent, mass: mass))
            }
            groupOf[i] = group ?? groups.count - 1
            groups[groupOf[i]].count += 1
        }
        for i in extents.indices {
            let group = groups[groupOf[i]]
            weights[i] = priors[i] * group.mass / Double(group.count)
        }
        // A shared extent's mass (unchanged in total) goes to its tabs by prior × the mass of the
        // stop across over each one, instead of by prior alone.
        if let cross, cross.extents.count == extents.count, groups.count < extents.count {
            var priorSum = [Double](repeating: 0, count: groups.count), crossSum = priorSum
            var crossMass = [Double](repeating: 0, count: extents.count)
            for i in extents.indices where groups[groupOf[i]].count > 1 {
                crossMass[i] = cross.mass(i)
                priorSum[groupOf[i]] += priors[i]
                crossSum[groupOf[i]] += priors[i] * crossMass[i]
            }
            for i in extents.indices {
                let g = groupOf[i], group = groups[g]
                guard group.count > 1, crossSum[g] > 1e-9 else { continue }
                weights[i] = group.mass * priorSum[g] / Double(group.count) * priors[i] * crossMass[i] / crossSum[g]
            }
        }
        let meanPrior = extents.isEmpty ? 0 : priors.reduce(0, +) / Double(extents.count)
        let tabs = weights.reduce(0, +)
        guard tabs > 0, tabs.isFinite else { return [Double](repeating: 0, count: extents.count) }
        let total = tabs + max(0, 1 - onTabs) * meanPrior
        return weights.map { $0 / total }
    }

    /// The spec's decision on probabilities already restricted to candidates (sleeping tabs
    /// of the user's own): the indices to hand the engine, best first (at most 3, each with
    /// P ≥ 0.10), and whether #1 qualifies to wake (P₁ ≥ 0.20).
    static func rank(_ probabilities: [Double], candidates: [Bool], wakeAt: Double = wakeProbability) -> (indices: [Int], wakeFirst: Bool) {
        let order = probabilities.indices
            .filter { candidates[$0] && probabilities[$0] >= hintProbability }
            .sorted { probabilities[$0] > probabilities[$1] }
        let top = Array(order.prefix(3))
        return (top, top.first.map { probabilities[$0] >= wakeAt } ?? false)
    }

    // MARK: Prior

    /// Weight of a tab before normalisation: 1 + Σ exp(−age / 7 days) over its past selections
    /// (times in seconds since 2001, like `Date.timeIntervalSinceReferenceDate`).
    static let priorTimeConstant: Double = 7 * 24 * 3600
    static func priorWeight(selections: [Double], now: Double) -> Double {
        1 + selections.reduce(0) { $0 + exp(-max(0, now - $1) / priorTimeConstant) }
    }
}

/// The pointer's last samples (time, x, y in window coordinates) in a fixed ring: appended
/// per event without allocation, read back at any past time by linear interpolation.
final class PointerTrace {
    static let capacity = 128
    private let times = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
    private let xs = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
    private let ys = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
    private(set) var count = 0
    private var newest = -1

    init() {
        times.initialize(repeating: 0, count: Self.capacity)
        xs.initialize(repeating: 0, count: Self.capacity)
        ys.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        times.deallocate()
        xs.deallocate()
        ys.deallocate()
    }

    func reset() {
        count = 0
        newest = -1
    }

    func append(time: Double, x: Double, y: Double) {
        newest = (newest + 1) % Self.capacity
        times[newest] = time
        xs[newest] = x
        ys[newest] = y
        count = min(count + 1, Self.capacity)
    }

    /// Where the pointer was at `time`: interpolated between the samples around it; the
    /// oldest sample before the ring's start, the newest after its end.
    func position(at time: Double) -> (x: Double, y: Double) {
        guard count > 0 else { return (0, 0) }
        var newer = newest
        if time >= times[newer] { return (xs[newer], ys[newer]) }
        for step in 1..<count {
            let older = (newest - step + Self.capacity) % Self.capacity
            if times[older] <= time {
                let span = times[newer] - times[older]
                let f = span > 0 ? (time - times[older]) / span : 1
                return (xs[older] + (xs[newer] - xs[older]) * f, ys[older] + (ys[newer] - ys[older]) * f)
            }
            newer = older
        }
        return (xs[newer], ys[newer])
    }
}
