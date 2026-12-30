import AppKit

/// Pointer prediction (docs/predictive-preload.md, "Net B: pointer landing"): while the
/// pointer is still moving toward the tab strip (Horizontal) or sidebar (Vertical), predict
/// where along it the pointer will stop, turn that into the most likely sleeping tabs and
/// hand them to the Preloader, which wakes #1 before the click.
///
/// - Efficiency: nothing (no instance, no monitor, no timer). The tab-hover hook reads a
///   cached mode only.
/// - Balanced: the monitor runs and movements are logged and learned from (as in Low Power
///   Mode), but nothing is predicted, woken or warmed.
/// - Performance: a local event monitor while a normal browser window is key. Per mouse
///   event (`pointerMoved`): the sample goes into a fixed ring, the movement state is
///   updated and the hard pre-gate evaluated, all constant work without allocation. Only
///   when the pre-gate passes are the 36 features built (with the kinematic endpoint
///   estimate, five running sums) and the net run (TinyNet's hot path), or, until the net has
///   earned it, the cold-start baseline (`PointerMath.coldStart`). Gate ≥ 0.6 →
///   tab probabilities → `Preloader.preloadTabs` when the ranked list changes. Also, the
///   pointer resting on a sleeping tab can wake it immediately via `Preconnect.hoverTab`.
///
/// Mouse-moved events: Kite's windows leave `acceptsMouseMovedEvents` off (pages would get
/// each move twice). The predictor puts a `.mouseMoved` tracking area of its own over the
/// followed window's content view (the whole window: full-size content view), active while
/// the window is key, and is that area's owner: AppKit asks the window server for the events
/// and hands each one to `PointerMoveReceiver`. The local monitor sees the same moves as they
/// pass `NSApp.sendEvent` (a second path, so delivery never hangs on one AppKit routing
/// detail; `handle` takes each move once) and the mouse-down that ends a movement.
///
/// Learning (Balanced and Performance, PointerPredictorLearning.swift): each movement is labelled at
/// its end (mouse-down on a tab, with its position along the strip, or not) and up to 12 of
/// its pre-gated points are logged; the net trains on a utility queue whenever 50 new rows
/// have come in and takes over from the baseline only once it beats it on the holdout.
///
/// Measured (PointerPredictSelfTest, debug build, schema 2): 1.1 µs per mouse event when the
/// pre-gate fails (most events; 1.6 µs with the strip read from a real window's views), no
/// heap growth; 15 µs when it passes (36 features + inference); 87 µs when the gate also says
/// act (tab rectangles from the views, probabilities, ranking).
@MainActor
final class PointerPredictor {
    private(set) static var instance: PointerPredictor?
    static var shared: PointerPredictor {
        if let instance { return instance }
        let made = PointerPredictor()
        instance = made
        return made
    }

    // MARK: Mode

    private static var started = false
    /// The mode as last announced by `Predict.onModeChange` (the hover hook reads this
    /// instead of the defaults).
    private(set) static var mode: PerformanceMode = .efficiency
    private static var announcedMode: PerformanceMode?

    /// Registers with `Predict` once: from `Predict.start` at launch (and from the tab-hover
    /// hook, whichever runs first).
    static func start() {
        guard !started else { return }
        started = true
        Predict.onModeChange { mode in PointerPredictor.modeChanged(mode) }
        Predict.onForget { PointerPredictor.instance?.forget() }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PointerPredictor.syncActivation(trainNow: false) }
        }
    }

    private static var shouldTrackPointer: Bool {
        guard !AgentHeadless.isHidden else { return false }
        if mode.learns { return true }
        return !AppDelegate.isBackground && ImproveKite.shared.isEnabled && !ImproveKite.shared.needsPrivacyUpdateConsent
    }

    private static func syncActivation(trainNow: Bool) {
        if shouldTrackPointer {
            if instance?.isActive != true { shared.activate(trainNow: trainNow) }
        } else {
            instance?.deactivate()
        }
    }

    private static func modeChanged(_ mode: PerformanceMode) {
        let startedLearning = announcedMode.map { !$0.learns } == true && mode.learns
        announcedMode = mode
        self.mode = mode
        syncActivation(trainNow: startedLearning)
        // Balanced ⇄ Performance keeps the monitor: whether movements act changes with the next one.
        if !mode.preloads { instance?.stopActing() }
    }

    // MARK: Hover (Preconnect.hoverTab)

    /// The pointer moved from tab `previous` to `tab` (either nil: none). In Performance,
    /// leaving a tab starts the woken tab's grace period.
    static func tabHoverChanged(from previous: Tab?, to tab: Tab?) {
        // Tier 1 compacted tab: pre-warm immediately on hover in every mode (local, zero network).
        if let tab, tab.isCompacted { tab.resumeIfCompacted(prewarmed: true) }
        start()
        // Started headless, opened by the user since: the monitor starts now.
        if mode.learns, instance?.isActive != true, !AgentHeadless.isHidden { shared.activate(trainNow: false) }
        guard mode.preloads else { return }
        // The pointer is on another tab or on none: the woken tab's grace starts. Entering comes
        // second, so going straight from a neighbour onto the woken tab keeps it awake.
        if let model = (previous ?? tab)?.owner { Preloader.shared.pointerLeft(in: model) }
        if let tab { Preloader.pointerEntered(tab) }
    }

    /// The pointer rested on sleeping `tab` (`Preconnect.tabRestDelay`): in Performance it wakes
    /// (true); in Efficiency, or when preloading is off for now, false and the hover path
    /// only warms the process and connection, as before (Balanced: not even that).
    static func wakeRestingTab(_ tab: Tab, in model: BrowserModel) -> Bool {
        guard mode.preloads, Predict.allowed else { return false }
        Preloader.shared.preloadTabs([tab], in: model, wakeFirst: true)
        return Preloader.isWoken(tab)   // refused (rule 4, an agent's tab…): the hover path warms up as before
    }

    // MARK: Injected (self-tests replace these)

    /// What a decision calls: the Preloader.
    struct Engine {
        var preloadTabs: @MainActor ([Tab], BrowserModel, Bool, Float) -> Void
        var pointerLeft: @MainActor (BrowserModel) -> Void
        /// The prediction changed: woken tabs other than the new first guess (nil: none) sleep.
        var predictionChanged: @MainActor (BrowserModel, Tab?) -> Void = { _, _ in }

        static let preloader = Engine(preloadTabs: { Preloader.shared.preloadTabs($0, in: $1, wakeFirst: $2, probability: $3) },
                                      pointerLeft: { Preloader.shared.pointerLeft(in: $0) },
                                      predictionChanged: { Preloader.shared.pointerPredictionChanged(in: $0, keeping: $1) })
    }
    var engine = Engine.preloader
    /// When a decision wakes its #1, per layout (`decide`).
    var horizontalWake = PointerMath.WakeRule.horizontal
    var verticalWake = PointerMath.WakeRule.vertical
    /// Movements are logged for learning (self-tests' benches turn it off).
    var logsSamples = true
    /// Tabs sharing an extent along (a row of favourite tiles) are told apart by where the
    /// pointer stops across (self-tests compare without).
    var splitsAcross = true
    /// Event time base (NSEvent.timestamp: seconds since boot).
    var clock: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var wallClock: @MainActor () -> Date = { Date() }
    /// Logged rows start trainings by themselves (self-tests turn it off and train when they ask).
    var autoTrains = true
    /// How long a training waits after the rows that made it due (`PointerLearning.debounce`).
    var trainingDebounce = PointerLearning.debounce
    /// The rest/label timer runs on the real clock; self-tests call `tick(now:)` themselves.
    var runsTimer = true

    // MARK: Window

    private(set) var isActive = false
    private weak var controller: BrowserWindowController?
    private weak var window: NSWindow?
    private var monitor: Any?
    private let receiver = PointerMoveReceiver()
    private var trackingArea: NSTrackingArea?
    private weak var trackedView: NSView?
    private var keyObservers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var timerArmed = false
    /// Self-tests: a strip and model of their own instead of a window's.
    private var fixedStrip: PointerTabStrip?
    private weak var fixedModel: BrowserModel?

    var isMonitorInstalled: Bool { monitor != nil }
    /// Mouse-moved events of the followed window that arrived (self-tests).
    private(set) var movesHandled = 0
    var trackedController: BrowserWindowController? { controller }
    private var strip: PointerTabStrip? { fixedStrip ?? controller?.pointerTabStrip }
    private var model: BrowserModel? { fixedModel ?? controller?.model }

    private init() {}

    private func activate(trainNow: Bool) {
        if !isActive {
            isActive = true
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { PointerPredictor.instance?.keyWindowChanged() }
                })
            }
            loadLearned(trainNow: trainNow)
            keyWindowChanged()
        }
    }

    private func deactivate() {
        guard isActive else { return }
        isActive = false
        for observer in keyObservers { NotificationCenter.default.removeObserver(observer) }
        keyObservers.removeAll()
        track(nil)
        fixedStrip = nil
        fixedModel = nil
        unloadLearned()
    }

    private func keyWindowChanged() {
        track(NSApp.keyWindow?.windowController as? BrowserWindowController)
    }

    /// Follow `controller`'s window (the key window; self-tests pass a background one).
    /// Only a normal window of the user's in Performance gets the monitor (rules 2, 3).
    func track(_ controller: BrowserWindowController?) {
        if let controller, isActive, Self.mode.learns, let window = controller.window,
           !controller.model.isPrivate, !AgentHeadless.isAgentModel(controller.model), !AgentHeadless.isHiddenWindow(window) {
            if controller !== self.controller { resetMovement() }
            self.controller = controller
            self.window = window
            observeSelections(in: controller.model)
            installMonitor()
        } else {
            resetMovement()
            self.controller = nil
            window = nil
            removeMonitor()
        }
    }

    #if DEBUG
    /// Self-tests: drive the predictor with a strip of their own (no window, no monitor).
    func attachForTesting(strip: PointerTabStrip?, model: BrowserModel?) {
        resetMovement()
        fixedStrip = strip
        fixedModel = model
    }

    /// The features of the last point that passed the pre-gate.
    var featuresForTesting: [Float] { Array(UnsafeBufferPointer(start: features, count: PointerMath.featureCount)) }

    /// Self-tests: an event as the tracking area's owner or the local monitor would hand it over.
    func deliverForTesting(_ event: NSEvent) { handle(event) }
    #endif

    /// The area that makes the pointer's moves over the followed window arrive here.
    var moveTrackingArea: NSTrackingArea? { trackingArea }

    private func installTrackingArea() {
        guard let view = window?.contentView, view !== trackedView || trackingArea == nil else { return }
        removeTrackingArea()
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: receiver, userInfo: nil)
        view.addTrackingArea(area)
        trackingArea = area
        trackedView = view
    }

    private func removeTrackingArea() {
        if let trackingArea { trackedView?.removeTrackingArea(trackingArea) }
        trackingArea = nil
        trackedView = nil
    }

    private func installMonitor() {
        installTrackingArea()
        guard monitor == nil else { return }
        // Mouse-moved too: whatever path AppKit hands a move to the area's owner by, every
        // move the window server sends goes through `NSApp.sendEvent`, where this sees it
        // (`handle` drops the second copy of a move the owner got as well).
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .mouseMoved]) { event in
            MainActor.assumeIsolated { PointerPredictor.instance?.handle(event) }
            return event
        }
        if runsTimer, timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler {
                MainActor.assumeIsolated {
                    guard let predictor = PointerPredictor.instance else { return }
                    // After a stall the timer can fire before the mouse events that queued up
                    // meanwhile: they come first, or a movement still going would look ended.
                    if NSApp.nextEvent(matching: .mouseMoved, until: nil, inMode: .default, dequeue: false) != nil { return }
                    predictor.tick(now: predictor.clock())
                }
            }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            self.timer = timer
            timerArmed = false
        }
    }

    private func removeMonitor() {
        removeTrackingArea()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.cancel()
        timer = nil
        timerArmed = false
    }

    fileprivate func handle(_ event: NSEvent) {
        guard let window, event.window === window else { return }
        let point = event.locationInWindow
        if event.type == .leftMouseDown {
            mouseDown(x: Double(point.x), y: Double(point.y), time: event.timestamp)
        } else if event.type == .leftMouseUp {
            pointerJumped(x: Double(point.x), y: Double(point.y), time: event.timestamp)
        } else {
            let x = Double(point.x), y = Double(point.y)
            // The same move from the tracking area's owner and from the monitor: once.
            if hasLast, event.timestamp == lastTime, x == lastX, y == lastY { return }
            movesHandled += 1
            pointerMoved(x: x, y: y, time: event.timestamp)
        }
    }

    /// While a movement runs or a label waits for a click: every 50 ms (rest is noticed
    /// without an event); otherwise not at all. Armed once per movement, not per event.
    private func setTimerArmed(_ armed: Bool) {
        guard runsTimer, let timer, armed != timerArmed else { return }
        timerArmed = armed
        if armed {
            timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        } else {
            timer.schedule(deadline: .distantFuture)
        }
    }

    // MARK: Per-event state (fixed storage)

    private let trace = PointerTrace()
    private var hasLast = false
    private var lastTime = 0.0, lastX = 0.0, lastY = 0.0
    /// Since when the pointer has been still (nil: it is moving).
    private var slowSince: Double?
    private(set) var isMoving = false
    private var startTime = 0.0, pathLength = 0.0, peakSpeed = 0.0
    /// The movement's speed over distance, for the kinematic endpoint estimate.
    private var kinematics = PointerMath.Kinematics()
    private var wasInside = false
    /// Read at the movement's first pre-gated point: whether it is traced for training
    /// (`Predict.collects`, also in Low Power Mode) and whether it may wake or hint anything
    /// (`Predict.modelsAllowed`).
    private var allowedThisMovement: Bool?
    private var actsThisMovement = false
    /// A decision woke or hinted something that the pointer has not yet left or clicked.
    private var acted = false
    private var lastRanked: [ObjectIdentifier] = []
    private var lastWake = false
    private var lastStep = 0
    /// The tab the last decisions put first, since when and for how many decisions in a
    /// row; the tab this movement already woke, and how many it woke (see `decide`).
    private var topTab: ObjectIdentifier?
    private var topSince = 0.0, topCount = 0
    private var wokenThisMovement: ObjectIdentifier?
    private var wakesThisMovement = 0

    /// The movement's pre-gated points kept for logging (≥ `PointerMath.sampleSpacing` apart):
    /// features + baseline (μ, σ), and their times.
    static let traceRows = 96
    static let traceWidth = PointerMath.featureCount + 2
    private let traceValues = UnsafeMutablePointer<Float>.allocate(capacity: traceRows * traceWidth)
    private let traceTimes = UnsafeMutablePointer<Double>.allocate(capacity: traceRows)
    private var traceCount = 0
    private var wakeRow: Int?
    /// The features of the current point (the net's input is copied from here).
    private let features: UnsafeMutablePointer<Float> = {
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: PointerMath.featureCount)
        buffer.initialize(repeating: 0, count: PointerMath.featureCount)
        return buffer
    }()
    /// Sized for the installed net's layout (`install`); the shipped one until then.
    private(set) var workspace = TinyNet.Workspace(sizes: PointerMath.sizes)
    private var workspaceSizes = PointerMath.sizes
    /// Cold-start baseline: the schema-2 one (ray to the strip's middle line + kinematic
    /// endpoint), or the schema-1 ray to the edge (self-tests' benches compare them).
    enum BaselineKind { case coldStart, edgeRay }
    var baselineKind = BaselineKind.coldStart
    #if DEBUG
    /// Bench ablation: the kinematic endpoint features (30–33) read 0.
    var masksEndpoint = false
    #endif

    /// Rows of the last movement waiting for their label (a rest on the strip: a click may follow).
    var pendingRows: [Float] = []
    /// Movements that ended elsewhere: one in `missesPerKept` is stored (self-tests keep them all).
    var missesPerKept = PointerLearning.missesPerKept
    private var missesSinceKept = 0
    #if DEBUG
    /// Self-tests: a constant net says where the pointer lands, not how far from the baseline's guess.
    var netIsAbsolute = false
    #endif
    var pendingSince: Double?
    /// Where the pointer rested when the rows started waiting.
    var pendingX = 0.0, pendingY = 0.0
    static let labelWait: Double = 2

    // Learned state (PointerPredictorLearning.swift).
    var net: TinyNet? {
        didSet {
            // A net of another output layout (the benches' mixture) gets a workspace of its own,
            // allocated here, never per event.
            guard let net, net.sizes != workspaceSizes else { return }
            workspace = TinyNet.Workspace(for: net)
            workspaceSizes = net.sizes
        }
    }
    var netTakesOver = false
    var verdict: PointerLearning.Verdict?
    var lastTrained: Date?
    var trainedSampleCount = 0
    var feedbackExtras: [String: Float] = [:]
    var trainingRunning = false
    var trainingWanted: DispatchSourceTimer?
    var lastLoggedTotal = 0
    var priorsSave: DispatchWorkItem?
    var priorsLoaded = false
    var generation = 0
    var priors = PointerPriors()
    var selectionTokens: [ObjectIdentifier: (model: WeakModel, token: BrowserModel.Token)] = [:]
    let learning = PointerLearning.Store()

    final class WeakModel {
        weak var model: BrowserModel?
        init(_ model: BrowserModel) { self.model = model }
    }

    /// Left Performance: what the current movement woke gets its grace, and it acts no more.
    private func stopActing() {
        actsThisMovement = false
        if acted, let model { engine.pointerLeft(model) }
        acted = false
        lastRanked = []
        lastWake = false
    }

    private func resetMovement() {
        if acted, let model { engine.pointerLeft(model) }   // the window is no longer followed
        acted = false
        isMoving = false
        hasLast = false
        slowSince = nil
        trace.reset()
        traceCount = 0
        wakeRow = nil
        wasInside = false
        lastRanked = []
        if !pendingRows.isEmpty { flushPending(ended: false, position: 0) }
        setTimerArmed(false)
    }

    // MARK: Events

    /// A mouse-moved event at (x, y) in window coordinates, at `time` (seconds, the event
    /// clock). Constant work and no allocation unless the pre-gate passes.
    func pointerMoved(x: Double, y: Double, time t: Double) {
        let gap = hasLast ? t - lastTime : .infinity
        if isMoving, gap >= PointerMath.restTime { endMovement(at: lastTime, x: lastX, y: lastY, click: false) }
        // No events for a while and now somewhere else (it left the window and came back at
        // another place): the pointer did not travel here in one step, so nothing is measured
        // from the old point.
        if hasLast, gap >= PointerMath.restTime {
            let dx = x - lastX, dy = y - lastY
            if dx * dx + dy * dy > PointerMath.jumpDistance * PointerMath.jumpDistance {
                hasLast = false
                trace.reset()
            }
        }
        // After a pause the pointer sat at its last point until just before this event.
        if hasLast, gap > 0.05 { trace.append(time: t - 0.016, x: lastX, y: lastY) }
        trace.append(time: t, x: x, y: y)
        let back = trace.position(at: t - PointerMath.speedWindow)
        let vx = (x - back.x) / PointerMath.speedWindow, vy = (y - back.y) / PointerMath.speedWindow
        let speed = (vx * vx + vy * vy).squareRoot()
        let dx = x - lastX, dy = y - lastY
        let step = hasLast ? (dx * dx + dy * dy).squareRoot() : 0
        let rested = gap >= PointerMath.restTime || slowSince.map { t - $0 >= PointerMath.restTime } == true
        hasLast = true
        lastTime = t
        lastX = x
        lastY = y

        if isMoving {
            pathLength += step
            peakSpeed = max(peakSpeed, speed)
            kinematics.add(distance: pathLength, speed: speed)
            if speed <= PointerMath.stillSpeed {
                let since = slowSince ?? t
                slowSince = since
                if t - since >= PointerMath.restTime { endMovement(at: since, x: x, y: y, click: false) }
            } else {
                slowSince = nil
            }
        } else if speed > PointerMath.stillSpeed {
            if rested { beginMovement(at: t, step: step, speed: speed) }
            slowSince = nil
        } else if slowSince == nil {
            slowSince = gap >= PointerMath.restTime ? t - gap : t   // still since the last event (or ever)
        }

        guard let strip, let rect = strip.pointerStripFrame else {
            if wasInside { pointerLeftStrip() }
            wasInside = false
            return
        }
        let vertical = strip.pointerStripIsVertical
        let frame = PointerMath.Frame(x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width),
                                      height: Double(rect.height), vertical: vertical, trailing: vertical && strip.pointerStripIsTrailing)
        let inside = frame.contains(x, y)
        if wasInside, !inside { pointerLeftStrip() }
        wasInside = inside
        guard isMoving else { return }
        let distance = frame.distance(x, y)
        let velocity = frame.canonical(vx, vy)
        let cosToward = speed > 0 ? velocity.toward / speed : 0
        guard PointerMath.preGate(inside: inside, distance: distance, speed: speed, cosToward: cosToward, path: pathLength) else { return }
        if allowedThisMovement == nil {
            allowedThisMovement = Predict.collects && Predict.mode.learns
            actsThisMovement = Predict.modelsAllowed
        }
        guard allowedThisMovement == true else { return }
        passedGate(time: t, x: x, y: y, frame: frame, vx: vx, vy: vy, distance: distance, velocity: velocity)
    }

    /// The pointer is at (x, y) after moving without mouse-moved events (a drag ended here):
    /// the next event is measured from this point.
    func pointerJumped(x: Double, y: Double, time t: Double) {
        // Still where the last event left it (a click without a drag): the time it has been still counts on.
        if hasLast, abs(x - lastX) <= 2, abs(y - lastY) <= 2 { return }
        trace.reset()
        hasLast = true
        lastTime = t
        lastX = x
        lastY = y
    }

    /// A left mouse-down at (x, y): ends the movement and labels it.
    func mouseDown(x: Double, y: Double, time t: Double) {
        defer { pointerJumped(x: x, y: y, time: t) }
        if isMoving {
            endMovement(at: t, x: x, y: y, click: true)
        } else if !pendingRows.isEmpty {
            labelClick(x: x, y: y)
        }
        // A click on the woken tab selects it (the Preloader keeps it); anything else: it
        // sleeps again after the grace period.
        if acted, let model { engine.pointerLeft(model) }
        acted = false
        lastRanked = []
    }

    /// The timer (or a self-test): a movement whose pointer stopped sending events has
    /// come to rest; a label that waited long enough for a click gets "not on a tab".
    func tick(now: Double) {
        if isMoving, now - lastTime >= PointerMath.restTime { endMovement(at: lastTime, x: lastX, y: lastY, click: false) }
        if let since = pendingSince, now - since >= Self.labelWait { flushPending(ended: false, position: 0) }
        if !isMoving, pendingSince == nil { setTimerArmed(false) }
    }

    private func beginMovement(at t: Double, step: Double, speed: Double) {
        isMoving = true
        startTime = t
        pathLength = step
        peakSpeed = speed
        kinematics.reset()
        kinematics.add(distance: step, speed: speed)
        traceCount = 0
        wakeRow = nil
        allowedThisMovement = nil
        lastRanked = []
        topTab = nil
        topCount = 0
        wokenThisMovement = nil
        wakesThisMovement = 0
        setTimerArmed(true)
    }

    private func pointerLeftStrip() {
        if !pendingRows.isEmpty { flushPending(ended: false, position: 0) }
        if acted, let model { engine.pointerLeft(model) }
        acted = false
        lastRanked = []
    }

    private func endMovement(at end: Double, x: Double, y: Double, click: Bool) {
        isMoving = false
        slowSince = click ? nil : end
        lastRanked = []
        if !pendingRows.isEmpty {
            // An earlier movement came to rest on the strip and waits for its click, and the
            // pointer has not left the strip since (`pointerLeftStrip` would have labelled it):
            // a small movement near where it rested is its last part, not a new one. Farther
            // along the strip (looking through the tabs) the pointer went on to something else.
            let dx = x - pendingX, dy = y - pendingY
            if dx * dx + dy * dy <= PointerMath.nudgeDistance * PointerMath.nudgeDistance {
                traceCount = 0
                wakeRow = nil
                if click { labelClick(x: x, y: y) } else { pendingSince = end }   // the click may still come
                return
            }
            flushPending(ended: false, position: 0)
        }
        collectSamples(duration: end - startTime)
        if click {
            labelClick(x: x, y: y)
            return
        }
        let onStrip: Bool = {
            guard let rect = strip?.pointerStripFrame else { return false }
            return rect.contains(NSPoint(x: x, y: y))
        }()
        if onStrip, !pendingRows.isEmpty {
            pendingSince = end   // resting on the strip: a click may still come
            pendingX = x
            pendingY = y
            return
        }
        if !pendingRows.isEmpty { flushPending(ended: false, position: 0) }
        // Stopped somewhere that is not the strip.
        if !onStrip, acted, let model {
            engine.pointerLeft(model)
            acted = false
        }
    }

    // MARK: Prediction

    private func passedGate(time t: Double, x: Double, y: Double, frame: PointerMath.Frame, vx: Double, vy: Double,
                            distance: Double, velocity: (along: Double, toward: Double)) {
        let speed = (vx * vx + vy * vy).squareRoot()
        let endpoint = kinematics.endpoint(path: pathLength, x: x, y: y, vx: vx, vy: vy, speed: speed, peak: peakSpeed, frame: frame)
        let along = frame.along(x, y)
        let base: (mu: Double, sigma: Double, reach: Double)
        switch baselineKind {
        case .coldStart:
            base = PointerMath.coldStart(along: along, distance: distance, vAlong: velocity.along, vToward: velocity.toward,
                                         length: frame.length, depth: frame.depth, endpoint: endpoint)
        case .edgeRay:
            let ray = PointerMath.baseline(along: along, distance: distance, vAlong: velocity.along, vToward: velocity.toward,
                                           length: frame.length)
            base = (ray.mu, ray.sigma, 1)
        }
        PointerMath.features(trace: trace, now: t, x: x, y: y, frame: frame, vx: vx, vy: vy, peakSpeed: peakSpeed,
                             elapsed: t - startTime, path: pathLength, endpoint: endpoint, base: (base.mu, base.sigma), into: features)
        #if DEBUG
        if masksEndpoint { for i in 30...33 { features[i] = 0 } }
        #endif
        if traceCount < Self.traceRows, traceCount == 0 || t - traceTimes[traceCount - 1] >= PointerMath.sampleSpacing {
            let row = traceValues + traceCount * Self.traceWidth
            row.update(from: features, count: PointerMath.featureCount)
            row[PointerMath.featureCount] = Float(base.mu)
            row[PointerMath.featureCount + 1] = Float(base.sigma)
            traceTimes[traceCount] = t
            traceCount += 1
        }
        var origin = base.mu   // the net's μ is a correction to it
        #if DEBUG
        if netIsAbsolute { origin = 0 }
        #endif
        guard actsThisMovement else { return }   // traced for training only (Low Power Mode…)
        let landing: PointerMath.Landing, gate: Double
        var gateAt = PointerMath.actGate
        if let net, netTakesOver {
            workspace.input.baseAddress!.update(from: features, count: PointerMath.featureCount)
            net.predict(workspace)
            gateAt = verdict.map { Double($0.gateAt) } ?? gateAt
            let out = UnsafePointer(workspace.output.baseAddress!)
            if net.outputCount == PointerMixture.outputCount {
                landing = PointerMixture.landing(out).shifted(by: origin)
                gate = Double(TinyNet.sigmoid(out[PointerMixture.gate]))
            } else {
                let logSigma = min(max(out[Trainer.Landing.logSigma], Trainer.Landing.logSigmaRange.lowerBound),
                                   Trainer.Landing.logSigmaRange.upperBound)
                landing = PointerMath.Landing(mu: origin + Double(out[Trainer.Landing.mu]), sigma: Double(Foundation.exp(logSigma)))
                gate = Double(TinyNet.sigmoid(out[Trainer.Landing.gate]))
            }
        } else {
            landing = PointerMath.Landing(mu: base.mu, sigma: base.sigma)
            gate = base.reach   // the pre-gate passed; the kinematic estimate may say it stops short
        }
        gatedPoints += 1
        lastPrediction = (landing.mode, landing.modeSigma, gate, t)
        lastLanding = landing
        guard gate >= gateAt else {
            topTab = nil
            topCount = 0
            if lastWake, let model { engine.predictionChanged(model, nil); lastWake = false; lastRanked = [] }
            return
        }
        decide(landing: landing, frame: frame, time: t,
               across: (endpoint, along, -distance, velocity.along, velocity.toward))
    }

    /// Points that passed the pre-gate, and the last prediction made (self-tests).
    private(set) var gatedPoints = 0
    private(set) var lastPrediction: (mu: Double, sigma: Double, gate: Double, time: Double)?
    private(set) var lastLanding: PointerMath.Landing?
    /// The last probabilities computed, per tab (self-tests).
    #if DEBUG
    private(set) var lastProbabilities: [(tab: Tab, p: Double)] = []
    #endif

    /// Re-evaluate the top three sleeping tabs on every movement toward the strip.
    /// `across`: what tells tiles sharing an extent apart (`PointerMath.Cross`): the kinematic
    /// endpoint, the pointer's along and depth (pt) and its velocity along and toward the strip.
    private func decide(landing: PointerMath.Landing, frame: PointerMath.Frame, time t: Double,
                        across: (endpoint: PointerMath.Kinematics.Endpoint, along: Double, depth: Double, vAlong: Double, vToward: Double)) {
        guard let strip, let model else { return }
        let tabs = strip.pointerTabFrames()
        guard !tabs.isEmpty else { return }
        let now = wallClock().timeIntervalSinceReferenceDate
        let extents = tabs.map { frame.extent(x: Double($0.frame.minX), y: Double($0.frame.minY),
                                              width: Double($0.frame.width), height: Double($0.frame.height)) }
        let weights = tabs.map { priors.weight($0.tab.id, now: now) }
        let total = weights.reduce(0, +)
        // The favourites grid's tiles of one row share their extent along: where across the
        // sidebar the pointer stops tells them apart.
        let cross = splitsAcross ? PointerMath.Cross(endpoint: across.endpoint, along: across.along, depth: across.depth,
                                                     vAlong: across.vAlong, vToward: across.vToward, landingAlong: landing.mode * frame.length,
                                                     extents: tabs.map {
            frame.depthExtent(x: Double($0.frame.minX), y: Double($0.frame.minY), width: Double($0.frame.width), height: Double($0.frame.height))
        }) : nil
        let probabilities = PointerMath.tabProbabilities(extents: extents, priors: weights.map { $0 / total }, landing: landing, cross: cross)
        #if DEBUG
        lastProbabilities = zip(tabs, probabilities).map { ($0.tab, $1) }
        #endif
        let selected = model.selectedTab
        // Tier 1 compacted tabs along the pointer's predicted landing: resume immediately
        // during the 200–400 ms mouse travel (local only, zero network cost).
        for (index, entry) in tabs.enumerated() where entry.tab.isCompacted && entry.tab !== selected && probabilities[index] >= 0.25 {
            entry.tab.resumeIfCompacted(prewarmed: true)
        }
        // Only Performance wakes or warms anything (`actsThisMovement` already asked `Predict.modelsAllowed`).
        guard Self.mode.preloads else { return }
        // `rank` passes over every tab below the hint threshold: their addresses needn't be checked.
        // `isWoken` is asked about them all the same, as it also lets go of woken tabs that are gone.
        let candidates = zip(tabs, probabilities).map { entry, probability in
            guard probability >= PointerMath.hintProbability else { _ = Preloader.isWoken(entry.tab); return false }
            return Self.isCandidate(entry.tab, in: model, selected: selected)
        }
        let rule = frame.vertical ? verticalWake : horizontalWake
        let ranked = PointerMath.rank(probabilities, candidates: candidates, wakeAt: rule.probability)
        guard !ranked.indices.isEmpty else {
            topTab = nil; topCount = 0
            // No prediction remains. Start the grace period for the previous one.
            if lastWake { engine.predictionChanged(model, nil); lastWake = false; lastRanked = [] }
            return
        }
        let ids = ranked.indices.map { ObjectIdentifier(tabs[$0].tab) }
        if ids[0] == topTab {
            topCount += 1
        } else {
            topTab = ids[0]
            topSince = t
            topCount = 1
        }
        var wake = ranked.wakeFirst && topCount >= rule.stablePoints && t - topSince >= rule.stableTime
        if wake, ids[0] != wokenThisMovement {
            if wokenThisMovement != nil, probabilities[ranked.indices[0]] < rule.switchProbability { wake = false }
            if wakesThisMovement >= rule.maxWakes { wake = false }
        }
        let probability = Float(probabilities[ranked.indices[0]])
        // Asked again at every 10 % step: what Kite learned may put the bar anywhere between.
        let step = Int(probability * 10)
        guard ids != lastRanked || wake != lastWake || step != lastStep else { return }
        lastStep = step
        lastRanked = ids
        lastWake = wake
        acted = true
        if wake, ids[0] != wokenThisMovement {
            wokenThisMovement = ids[0]
            wakesThisMovement += 1
        }
        // Give the previous prediction time to hand off to a hover or click.
        engine.predictionChanged(model, wake ? tabs[ranked.indices[0]].tab : nil)
        let first = tabs[ranked.indices[0]].tab
        let alreadyAwake = wake && Preloader.isWoken(first)
        engine.preloadTabs(ranked.indices.map { tabs[$0].tab }, model, wake, probability)
        if wake, !alreadyAwake, Preloader.isWoken(first), traceCount > 0 {
            // Preserve the decision that spent a wake when downsampling a long movement.
            wakeRow = traceCount - 1
            PreloadMetrics.feedback("pointer", "wake")
        }
    }

    /// Sleeping tabs of the user's own only (a live tab switches instantly; rules 2, 3).
    static func isCandidate(_ tab: Tab, in model: BrowserModel, selected: Tab?) -> Bool {
        (Preloader.isWoken(tab) || (!tab.isLive && Preloader.isWakeable(tab))) && tab !== selected && !tab.isPrivate && !model.isPrivate && tab.agentClient == nil && !model.isAgentTab(tab)
    }

    // MARK: Samples

    /// Up to `PointerMath.rowsPerMovement` (12) of the movement's kept points, spread evenly
    /// over them (all of them when there are fewer), into `pendingRows` with their targets
    /// still to be labelled. Every point the pre-gate passed is one the net is asked about,
    /// so they all teach it; schema 1 logged at most 4, at 30/45/60/75 % of the movement.
    private func collectSamples(duration: Double) {
        guard traceCount > 0, duration > 0 else { return }
        let n = min(traceCount, PointerMath.rowsPerMovement)
        var indices = (0..<n).map { ($0 * (traceCount - 1) + (n - 1) / 2) / max(n - 1, 1) }
        if let wakeRow, !indices.contains(wakeRow),
           let nearest = indices.indices.min(by: { abs(indices[$0] - wakeRow) < abs(indices[$1] - wakeRow) }) {
            indices[nearest] = wakeRow
        }
        for index in indices {
            let row = traceValues + index * Self.traceWidth
            let start = pendingRows.count
            pendingRows.append(contentsOf: UnsafeBufferPointer(start: row, count: PointerMath.featureCount))
            pendingRows.append(contentsOf: repeatElement(0, count: PointerLearning.targetWidth))
            pendingRows[start + PointerMath.featureCount + PointerLearning.Target.baselineMu] = row[PointerMath.featureCount]
            pendingRows[start + PointerMath.featureCount + PointerLearning.Target.baselineSigma] = row[PointerMath.featureCount + 1]
            if start == 0 { pendingRows[start + PointerMath.featureCount + PointerLearning.Target.firstOfMovement] = 1 }
        }
        traceCount = 0
        wakeRow = nil
    }

    private func labelClick(x: Double, y: Double) {
        guard !pendingRows.isEmpty else { return }
        let point = NSPoint(x: x, y: y)
        guard let strip, let rect = strip.pointerStripFrame,
              strip.pointerTabFrames().contains(where: { $0.frame.contains(point) }) else {
            flushPending(ended: false, position: 0)
            return
        }
        let frame = PointerMath.Frame(x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width),
                                      height: Double(rect.height), vertical: strip.pointerStripIsVertical, trailing: strip.pointerStripIsTrailing)
        flushPending(ended: true, position: PointerMath.clamp(frame.along(x, y) / max(frame.length, 1), 0, 1))
    }

    /// Labels the pending rows and hands them to the sample store (appended off the main thread).
    private func flushPending(ended: Bool, position: Double) {
        defer {
            pendingRows.removeAll(keepingCapacity: true)
            pendingSince = nil
        }
        guard !pendingRows.isEmpty, Self.mode.learns, logsSamples else { return }
        let width = PointerLearning.width
        for start in stride(from: 0, to: pendingRows.count, by: width) {
            pendingRows[start + PointerMath.featureCount + PointerLearning.Target.ended] = ended ? 1 : 0
            pendingRows[start + PointerMath.featureCount + PointerLearning.Target.position] = Float(ended ? position : 0)
        }
        PreloadMetrics.feedback("pointer", ended ? "landed" : "none")
        if !ended {
            missesSinceKept += 1
            guard missesSinceKept >= missesPerKept else { return }
            missesSinceKept = 0
            for start in stride(from: 0, to: pendingRows.count, by: width) {
                pendingRows[start + PointerMath.featureCount + PointerLearning.Target.position] = Float(missesPerKept)
            }
        }
        appendSamples(pendingRows)
    }

    deinit {
        traceValues.deallocate()
        traceTimes.deallocate()
        features.deallocate()
    }
}

/// Owner of the predictor's tracking area: AppKit sends it the followed window's mouse-moved
/// events (an owner need not be a view).
private final class PointerMoveReceiver: NSObject {
    @objc(mouseMoved:) func mouseMoved(with event: NSEvent) {
        MainActor.assumeIsolated { PointerPredictor.instance?.handle(event) }
    }
    // AppKit may send these to any tracking-area owner.
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) {}
    @objc(mouseExited:) func mouseExited(with event: NSEvent) {}
    @objc(cursorUpdate:) func cursorUpdate(with event: NSEvent) {}
}
