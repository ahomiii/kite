import MetricKit
import UIKit

/// "Help improve Kite" health counters on iPhone and iPad: the Mac's HealthMonitor
/// (Sources/Kite/Features/ImproveKite/HealthMonitor.swift) with the same report keys and the
/// same diagnostic event format, filled from what iOS reports by itself, so nothing runs
/// while Kite is idle (no watchdog, no timers, no display link):
///
/// * hangs and crashes: MetricKit's diagnostics (`MXHangDiagnostic`, `MXCrashDiagnostic`),
///   which iOS delivers about once a day;
/// * web page process crashes (`TabWebDelegate` → `TabLifecycle`), memory warnings and
///   critical memory pressure (system notifications and a dispatch source), failed downloads;
/// * minutes in the foreground, from the app's own active / inactive transitions.
///
/// The Mac's frame hitch, tab compaction and preloader drop counters have no iOS source and
/// are left out of the report (absent, never a 0 that would look measured).
///
/// Runs only while "Share Anonymous Telemetry" is on (ImproveKite starts and stops it);
/// turning it off forgets what was counted. Privacy as on the Mac: numbers and fixed tags
/// only, never a URL, host, title, path or anything typed.
@MainActor
final class HealthMonitor: NSObject {
    static let shared = HealthMonitor(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("telemetry-health.json"))

    /// The Mac's event format (`HealthMonitor.DiagnosticEvent`), so both platforms' logs read alike.
    struct DiagnosticEvent: Codable, Sendable, Equatable {
        let t: Int64
        let cat: String
        let code: String
        let ms: Int?
        let n: Int?
    }

    struct Counters: Codable, Sendable, Equatable {
        var freezes100ms = 0
        var freezes250ms = 0
        var freezes1000ms = 0
        var maxFreezeMs = 0
        var webContentCrashes = 0
        var memoryWarnings = 0
        var memoryCriticals = 0
        var downloadFailures = 0
        var unexpectedQuits = 0
        var activeMinutes = 0
    }

    private struct Stored: Codable { var counters: Counters; var events: [DiagnosticEvent]; var activeSeconds: Double? }

    private(set) var counters = Counters()
    private(set) var events: [DiagnosticEvent] = []
    private let maxEvents = 2000
    private let file: URL
    private var running = false
    private var loaded = false
    private var activeSince: Date?
    private var activeSeconds: Double = 0
    private var observers: [NSObjectProtocol] = []
    private var pressure: DispatchSourceMemoryPressure?
    private var saveScheduled = false
    var now: () -> Date = Date.init

    init(file: URL) {
        self.file = file
    }

    // MARK: Running

    /// ImproveKite: telemetry is on (interactive launches only).
    func start() {
        guard !running else { return }
        running = true
        load()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HealthMonitor.shared.recordMemoryPressure(critical: false) }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HealthMonitor.shared.becameActive() }
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HealthMonitor.shared.resignedActive() }
            },
        ]
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { HealthMonitor.shared.recordMemoryPressure(critical: true) } }
        source.resume()
        pressure = source
        if UIApplication.shared.applicationState == .active { becameActive() }
        MXMetricManager.shared.add(self)
    }

    /// Telemetry turned off: stops and forgets everything counted.
    func stop() {
        guard running else { return }
        running = false
        MXMetricManager.shared.remove(self)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        pressure?.cancel()
        pressure = nil
        activeSince = nil
        reset()
    }

    var isRunning: Bool { running }

    private func becameActive() {
        if activeSince == nil { activeSince = now() }
    }

    private func resignedActive() {
        guard let since = activeSince else { return }
        activeSince = nil
        activeSeconds += max(0, now().timeIntervalSince(since))
        let minutes = Int(activeSeconds / 60)
        if minutes > 0 {
            counters.activeMinutes += minutes
            activeSeconds -= Double(minutes) * 60
        }
        saveNow()
    }

    // MARK: Recording (the Mac's methods, same thresholds)

    func recordFreeze(durationMs: Int, phase: String = "main") {
        guard running, durationMs >= 100 else { return }
        if durationMs >= 1000 { counters.freezes1000ms += 1 }
        else if durationMs >= 250 { counters.freezes250ms += 1 }
        else { counters.freezes100ms += 1 }
        counters.maxFreezeMs = max(counters.maxFreezeMs, durationMs)
        log(cat: "freeze", code: phase, ms: durationMs)
    }

    func recordWebContentCrash(wasVisible: Bool) {
        guard running else { return }
        counters.webContentCrashes += 1
        log(cat: "webCrash", code: wasVisible ? "visible" : "background")
    }

    func recordMemoryPressure(critical: Bool) {
        guard running else { return }
        if critical { counters.memoryCriticals += 1 } else { counters.memoryWarnings += 1 }
        log(cat: "memoryPressure", code: critical ? "critical" : "warning")
    }

    func recordDownloadFailure(errorCode: Int) {
        guard running else { return }
        counters.downloadFailures += 1
        log(cat: "downloadErr", code: "os_\(errorCode)", n: errorCode)
    }

    /// A crash iOS reported (MetricKit), the Mac's "unexpected quit".
    func recordCrash(signal: Int?) {
        guard running else { return }
        counters.unexpectedQuits += 1
        log(cat: "lifecycle", code: "unexpectedQuit", n: signal)
    }

    private func log(cat: String, code: String, ms: Int? = nil, n: Int? = nil) {
        events.append(DiagnosticEvent(t: Int64(now().timeIntervalSince1970), cat: cat, code: code, ms: ms, n: n))
        if events.count > maxEvents { events.removeFirst(events.count - maxEvents) }
        scheduleSave()
    }

    // MARK: Report

    /// The report's `health`: the Mac's keys that iOS measures.
    func summaryDictionary() -> [String: Any] {
        [
            "freezes100ms": counters.freezes100ms,
            "freezes250ms": counters.freezes250ms,
            "freezes1000ms": counters.freezes1000ms,
            "maxFreezeMs": counters.maxFreezeMs,
            "webContentCrashes": counters.webContentCrashes,
            "memoryWarnings": counters.memoryWarnings,
            "memoryCriticals": counters.memoryCriticals,
            "downloadFailures": counters.downloadFailures,
            "unexpectedQuits": counters.unexpectedQuits,
            "activeMinutes": counters.activeMinutes,
            "loggedEvents": events.count,
        ]
    }

    /// The events as the Mac sends them to `/v1/samples/logs`: a zlib-compressed JSON array (nil: none).
    func exportCompressedLogs() -> (data: Data, count: Int)? {
        guard !events.isEmpty, let raw = try? JSONEncoder().encode(events) else { return nil }
        let compressed = (try? (raw as NSData).compressed(using: .zlib) as Data) ?? raw
        return (compressed, events.count)
    }

    /// After a successful upload, or Delete Shared Data.
    func reset() {
        counters = Counters()
        events = []
        saveNow()
    }

    // MARK: Disk

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        counters = stored.counters
        events = Array(stored.events.suffix(maxEvents))
        activeSeconds = stored.activeSeconds ?? 0
    }

    /// Written at most every 15 s while events come in, and when Kite leaves the foreground.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.saveScheduled else { return }
            self.saveNow()
        }
    }

    private func saveNow() {
        saveScheduled = false
        let file = self.file
        guard running || counters != Counters() || !events.isEmpty else {
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: file) }
            return
        }
        let stored = Stored(counters: counters, events: events, activeSeconds: activeSeconds)
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(stored) { try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        }
    }
}

extension HealthMonitor: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var hangs: [Int] = []
        var crashes: [Int?] = []
        for payload in payloads {
            for hang in payload.hangDiagnostics ?? [] {
                hangs.append(Int(hang.hangDuration.converted(to: .milliseconds).value))
            }
            for crash in payload.crashDiagnostics ?? [] { crashes.append(crash.signal?.intValue) }
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for ms in hangs { HealthMonitor.shared.recordFreeze(durationMs: ms, phase: "hang") }
                for signal in crashes { HealthMonitor.shared.recordCrash(signal: signal) }
            }
        }
    }

    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {}
}
