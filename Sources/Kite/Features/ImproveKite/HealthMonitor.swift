import AppKit
import Foundation
import StackCapture

/// Collects strictly non-personal runtime health telemetry for "Help improve Kite":
/// main-thread freezes/hangs, UI frame hitches, WebContent crashes, Tier 1 tab compaction
/// and wake latencies, memory-pressure events, and coarse diagnostic event logs.
///
/// Privacy invariant: NO URLs, domains, page titles, search queries, file names, paths,
/// or user identifiers are ever accepted or stored here — only numeric timings, counts,
/// and fixed enum/category tags.
@MainActor
final class HealthMonitor {
    static let shared = HealthMonitor()

    struct DiagnosticEvent: Codable, Sendable {
        let t: Int64        // Unix timestamp (seconds)
        let cat: String     // Coarse category (freeze, hitch, webCrash, compact, wake, preloadDrop, downloadErr, memoryPressure)
        let code: String    // Fixed tag or numeric error code (never a URL, path, or title)
        let ms: Int?        // Optional duration in milliseconds
        let n: Int?         // Optional integer value (e.g. count or status code)
    }

    struct Counters: Codable, Sendable {
        var freezes100ms = 0
        var freezes250ms = 0
        var freezes1000ms = 0
        var maxFreezeMs = 0
        var frameHitches = 0
        var maxFrameMs = 0
        var webContentCrashes = 0
        var memoryWarnings = 0
        var memoryCriticals = 0
        var tabCompactions = 0
        var compactWakesPrewarmed = 0
        var compactWakesCold = 0
        var compactWakePrewarmedMsTotal = 0
        var compactWakeColdMsTotal = 0
        var preloaderDropsHTTP = 0
        var preloaderDropsOther = 0
        var downloadFailures = 0
        var unexpectedQuits = 0
        var activeMinutes = 0
        /// Waits while macOS throttled a covered Kite (App Nap): counted apart, nobody was looking.
        var freezesNapped: Int?
    }

    private struct Stored: Codable, Sendable {
        var counters: Counters
        var events: [DiagnosticEvent]
    }

    private var counters = Counters()
    private var events: [DiagnosticEvent] = []
    private let maxEvents = 2000
    private let ioQueue = DispatchQueue(label: "kite.health.io", qos: .utility)
    private var watchdog: [CFRunLoopObserver] = []
    private var saveWork: DispatchWorkItem?
    private var started = false

    nonisolated private static var fileURL: URL { AppPaths.support.appendingPathComponent("telemetry-health.json") }
    private static let cleanQuitKey = "health.lastQuitWasClean"
    private static let watchdogV2Key = "health.watchdogV2"

    private static var pending: LaunchRead<Stored>?

    static func prefetch() { pending = LaunchRead { read() } }

    private init() {
        let stored = if let pending = Self.pending { pending.take() } else { Self.read() }
        Self.pending = nil
        guard let stored else { return }
        counters = stored.counters
        events = Array(stored.events.suffix(maxEvents))
    }

    /// Starts the background main-thread stall watchdog and active-minute counter.
    /// Interactive launches only (never headless, benchmarks, or self-tests).
    func start() {
        #if DEBUG
        // Load tests: `-KiteFreezeWatch YES` runs the real thing in a background test launch.
        let allowed = !AppDelegate.isBackground || LaunchArguments.bool("KiteFreezeWatch")
        #else
        let allowed = !AppDelegate.isBackground
        #endif
        guard !started, allowed, !Bench.enabled else { return }
        started = true
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.cleanQuitKey) != nil && !defaults.bool(forKey: Self.cleanQuitKey) {
            counters.unexpectedQuits += 1
            log(cat: "lifecycle", code: "unexpectedQuit")
        }
        defaults.set(false, forKey: Self.cleanQuitKey)
        // The freezes the first watchdog recorded were mostly Mac sleep and its own late ticks:
        // dropped once, so the numbers sent from now on are real ones.
        if !defaults.bool(forKey: Self.watchdogV2Key) {
            defaults.set(true, forKey: Self.watchdogV2Key)
            counters.freezes100ms = 0
            counters.freezes250ms = 0
            counters.freezes1000ms = 0
            counters.maxFreezeMs = 0
            events.removeAll { $0.cat == "freeze" }
        }
        scheduleSave()

        startWatchdog()
        startActiveTracking()
    }

    private var activeSince: TimeInterval?
    private var activeRemainder: TimeInterval = 0
    private var activeObservers: [NSObjectProtocol] = []

    /// Tracks active minutes via app activation notifications instead of a 24/7 repeating 60 s timer,
    /// keeping an idle background Kite at zero timer wakeups.
    private func startActiveTracking() {
        if NSApp.isActive { activeSince = ProcessInfo.processInfo.systemUptime }
        let center = NotificationCenter.default
        activeObservers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeSince == nil else { return }
                self.activeSince = ProcessInfo.processInfo.systemUptime
            }
        })
        activeObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushActiveTime(stillActive: false) }
        })
    }

    private func flushActiveTime(stillActive: Bool) {
        guard let since = activeSince else { return }
        let now = ProcessInfo.processInfo.systemUptime
        activeSince = stillActive ? now : nil
        activeRemainder += max(0, now - since)
        let whole = Int(activeRemainder / 60)
        guard whole > 0 else { return }
        activeRemainder -= TimeInterval(whole * 60)
        let prevBucket = counters.activeMinutes / 10
        counters.activeMinutes += whole
        if counters.activeMinutes / 10 > prevBucket { scheduleSave() }
    }

    /// The minute alone isn't worth rewriting the whole file: it goes along with the next event, or
    /// after ten of them.
    func countActiveMinute() {
        counters.activeMinutes += 1
        if counters.activeMinutes % 10 == 0 { scheduleSave() }
    }

    /// Called on normal app termination so the next launch doesn't count it as a crash.
    func markCleanQuit() {
        flushActiveTime(stillActive: false)
        UserDefaults.standard.set(true, forKey: Self.cleanQuitKey)
        saveNow()
    }

    // MARK: Watchdog (main-thread freezes / hangs)

    /// Finds the stretches in which the main thread ran one piece of work without getting back to
    /// its run loop. Run loop observers time them, on the uptime clock (it stops while the Mac
    /// sleeps), so nothing ever wakes to look: an idle Kite stays asleep. The watchdog before this
    /// one woke a queue and the main thread four times a second, for as long as Kite ran.
    private func startWatchdog() {
        guard watchdog.isEmpty else { return }
        var since = DispatchTime.now().uptimeNanoseconds
        let start = since + 500_000_000   // launch is measured elsewhere
        func observe(_ activities: CFRunLoopActivity, order: CFIndex, _ body: @escaping (CFRunLoopActivity) -> Void) {
            guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, order, { _, activity in body(activity) }) else { return }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            watchdog.append(observer)
        }
        // Woken: before anything else runs. What lay before was sleep, not work.
        observe(.afterWaiting, order: .min) { _ in
            since = DispatchTime.now().uptimeNanoseconds
            kite_set_busy_since(since)
        }
        // Between two pieces of work, and after everything else that runs before it sleeps again.
        observe([.beforeTimers, .beforeSources, .beforeWaiting], order: .max) { [weak self] activity in
            let now = DispatchTime.now().uptimeNanoseconds
            if let waited = Self.freeze(from: since, to: now, start: start) {
                MainActor.assumeIsolated { self?.recordFreeze(durationMs: waited) }
            }
            since = now
            kite_set_busy_since(activity == .beforeWaiting ? 0 : now)   // for FreezeRecorder: asleep from here
        }
    }

    /// Whether macOS throttles this thread because Kite is covered and idle in its eyes (App Nap):
    /// the lowest CPU and disk priority, so on a busy Mac any work takes many times longer. It
    /// ends the moment the user comes back to Kite, so a freeze they see is never counted as one.
    nonisolated static func isNapped() -> Bool {
        var state = kite_thread_state()
        return kite_get_thread_state(pthread_mach_thread_np(pthread_self()), &state) != 0 && state.base_priority <= 4
    }

    #if DEBUG
    /// Runs the watchdog alone in a test launch (`start` is for interactive ones) and returns the
    /// freezes `body` causes on the main thread (ms).
    func freezes(during body: () async -> Void) async -> [Int] {
        startWatchdog()
        defer {
            for observer in watchdog { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            watchdog = []
            kite_set_busy_since(0)
        }
        let before = events.count
        await body()
        return events.dropFirst(before).filter { $0.cat == "freeze" }.compactMap(\.ms)
    }

    var countersForTesting: Counters { counters }
    /// Pretends Kite came to the front `seconds` ago (activation notifications drive it in normal launches).
    func activeSinceForTesting(_ seconds: TimeInterval) { activeSince = ProcessInfo.processInfo.systemUptime - seconds }
    var isSavePending: Bool { saveWork != nil }
    #endif

    /// What a block sent to the main thread every 250 ms since `start` would have waited (ms)
    /// while the main thread was busy from `from` to `to`; nil under 100 ms. A freeze counts as
    /// often and as long as it did with the watchdog that really sent one, so the numbers of
    /// Kite versions stay comparable.
    nonisolated static func freeze(from: UInt64, to: UInt64, start: UInt64) -> Int? {
        guard to > from, to - from >= 100_000_000 else { return nil }
        let step: UInt64 = 250_000_000
        let sent = from <= start ? start : start + (from - start + step - 1) / step * step
        guard sent < to, to - sent >= 100_000_000 else { return nil }
        return Int((to - sent) / 1_000_000)
    }

    // MARK: Recording

    func recordFreeze(durationMs: Int, napped: Bool = HealthMonitor.isNapped()) {
        guard durationMs >= 100 else { return }
        if napped {
            counters.freezesNapped = (counters.freezesNapped ?? 0) + 1
            log(cat: "freeze", code: "napped", ms: durationMs)
            return
        }
        FreezeRecorder.shared.freezeFound(ms: durationMs)
        if durationMs >= 1000 { counters.freezes1000ms += 1 }
        else if durationMs >= 250 { counters.freezes250ms += 1 }
        else { counters.freezes100ms += 1 }
        if durationMs > counters.maxFreezeMs { counters.maxFreezeMs = durationMs }
        log(cat: "freeze", code: "main", ms: durationMs)
    }

    func recordFrameHitch(durationMs: Int, context: String) {
        guard durationMs >= 25 else { return }
        counters.frameHitches += 1
        if durationMs > counters.maxFrameMs { counters.maxFrameMs = durationMs }
        if durationMs >= 40 { log(cat: "hitch", code: context, ms: durationMs) }
    }

    func recordWebContentCrash(wasVisible: Bool) {
        counters.webContentCrashes += 1
        log(cat: "webCrash", code: wasVisible ? "visible" : "background")
    }

    func recordMemoryPressure(critical: Bool) {
        if critical { counters.memoryCriticals += 1 } else { counters.memoryWarnings += 1 }
        log(cat: "memoryPressure", code: critical ? "critical" : "warning")
    }

    func recordCompaction() {
        counters.tabCompactions += 1
        log(cat: "compact", code: "tier1")
    }

    func recordCompactedWake(prewarmed: Bool, durationMs: Double) {
        let ms = max(0, Int(durationMs.rounded()))
        if prewarmed {
            counters.compactWakesPrewarmed += 1
            counters.compactWakePrewarmedMsTotal += ms
        } else {
            counters.compactWakesCold += 1
            counters.compactWakeColdMsTotal += ms
        }
        log(cat: "wake", code: prewarmed ? "prewarmed" : "cold", ms: ms)
    }

    func recordPreloaderDrop(reason: String, statusCode: Int? = nil) {
        if statusCode != nil { counters.preloaderDropsHTTP += 1 }
        else { counters.preloaderDropsOther += 1 }
        log(cat: "preloadDrop", code: reason, n: statusCode)
    }

    func recordDownloadFailure(errorCode: Int) {
        counters.downloadFailures += 1
        log(cat: "downloadErr", code: "os_\(errorCode)", n: errorCode)
    }

    func log(cat: String, code: String, ms: Int? = nil, n: Int? = nil) {
        let event = DiagnosticEvent(t: Int64(Date().timeIntervalSince1970), cat: cat, code: code, ms: ms, n: n)
        events.append(event)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
        scheduleSave()
    }

    // MARK: Upload payload & reset

    func summaryDictionary() -> [String: Any] {
        // A Kite in front since its last activation has its minutes only here so far.
        flushActiveTime(stillActive: true)
        let avgPrewarm = counters.compactWakesPrewarmed > 0
            ? counters.compactWakePrewarmedMsTotal / counters.compactWakesPrewarmed : 0
        let avgCold = counters.compactWakesCold > 0
            ? counters.compactWakeColdMsTotal / counters.compactWakesCold : 0
        return [
            "freezes100ms": counters.freezes100ms,
            "freezes250ms": counters.freezes250ms,
            "freezes1000ms": counters.freezes1000ms,
            "maxFreezeMs": counters.maxFreezeMs,
            "frameHitches": counters.frameHitches,
            "maxFrameMs": counters.maxFrameMs,
            "webContentCrashes": counters.webContentCrashes,
            "memoryWarnings": counters.memoryWarnings,
            "memoryCriticals": counters.memoryCriticals,
            "tabCompactions": counters.tabCompactions,
            "compactWakesPrewarmed": counters.compactWakesPrewarmed,
            "compactWakesCold": counters.compactWakesCold,
            "avgPrewarmWakeMs": avgPrewarm,
            "avgColdWakeMs": avgCold,
            "preloaderDropsHTTP": counters.preloaderDropsHTTP,
            "preloaderDropsOther": counters.preloaderDropsOther,
            "downloadFailures": counters.downloadFailures,
            "unexpectedQuits": counters.unexpectedQuits,
            "activeMinutes": counters.activeMinutes,
            "loggedEvents": events.count,
        ]
    }

    /// Returns a zlib-compressed JSON array of diagnostic events ready for `/v1/samples/logs`
    /// (nil if empty). Strictly contains no URLs, paths, or user data.
    func exportCompressedLogs() -> (data: Data, count: Int)? {
        guard !events.isEmpty, let raw = try? JSONEncoder().encode(events) else { return nil }
        let compressed = (try? (raw as NSData).compressed(using: .zlib) as Data) ?? raw
        return (compressed, events.count)
    }

    /// Resets daily counters and flushed events after a successful upload (or Delete shared data).
    func resetAfterUpload() {
        counters = Counters()
        events.removeAll()
        saveNow()
    }

    // MARK: Persistence

    nonisolated private static func read() -> Stored? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    private func scheduleSave() {
        guard saveWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.saveWork = nil
                self?.saveNow()
            }
        }
        saveWork = work
        // The whole file is written each time (~110 KB when full): a minute of events together.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    private func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        let snapshot = Stored(counters: counters, events: events)
        let url = Self.fileURL
        ioQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
