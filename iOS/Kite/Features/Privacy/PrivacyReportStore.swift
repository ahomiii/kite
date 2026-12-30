import BlockerKit
import Foundation

/// The privacy report's data (Safari's Privacy Report): requests the ad blocker stopped,
/// per day and per tracker (registrable domain of the blocked request), and the sites
/// they were stopped on, for the last 30 days. Normal tabs only: private tabs leave no
/// record.
///
/// Cost on the hot path: a blocked request appends two strings to an array on the main
/// thread. Every few seconds the batch goes to a background queue, which reduces hosts to
/// domains (public suffix list), folds the batch into the model and writes one small JSON
/// file (atomic). Reads (`report()`) use the last folded copy.
@MainActor
final class PrivacyReportStore {
    static let shared = PrivacyReportStore(file: BlockerBridge.directory.appendingPathComponent("privacy-report.json"))

    struct Day: Codable, Equatable {
        /// Tracker domain → requests blocked.
        var trackers: [String: Int] = [:]
        /// Site (registrable domain of the page) → requests blocked on it.
        var sites: [String: Int] = [:]
        var total = 0
    }

    struct Model: Codable, Equatable {
        /// Day number (days since 1970 in the user's time zone) → that day.
        var days: [Int: Day] = [:]
    }

    /// Days kept (Safari's report covers 30).
    static let retentionDays = 30
    /// Distinct trackers / sites kept per day (beyond: counted in `total` only).
    static let perDayLimit = 2_000
    /// Seconds a batch waits before it is folded and written.
    var flushDelay: TimeInterval = 5

    private let file: URL
    private let queue = DispatchQueue(label: "kite.privacy-report", qos: .utility)
    private(set) var model = Model()
    private var pending: [(tracker: String, site: String, day: Int)] = []
    private var flushScheduled = false
    private var loaded = false
    /// Folds waiting on the queue (tests wait for 0).
    private var inFlight = 0

    init(file: URL) {
        self.file = file
    }

    /// Reads the file (off the main thread) once; records made meanwhile are kept.
    func load() {
        guard !loaded else { return }
        loaded = true
        let file = self.file
        inFlight += 1
        queue.async {
            let stored = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Model.self, from: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.inFlight -= 1
                    guard let stored else { return }
                    self.model = Self.merge(stored, into: self.model)
                }
            }
        }
    }

    nonisolated static func day(for date: Date) -> Int {
        Int(floor((date.timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT(for: date))) / 86_400))
    }

    /// A request blocked on a page. Cheap: the hosts are reduced to domains later.
    func record(blockedHost: String, pageHost: String?, date: Date = Date()) {
        pending.append((blockedHost, pageHost ?? "", Self.day(for: date)))
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + flushDelay) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    /// Folds the pending records into the model and writes it (off the main thread).
    func flush(completion: (@MainActor () -> Void)? = nil) {
        flushScheduled = false
        let batch = pending
        pending = []
        guard !batch.isEmpty else { completion?(); return }
        let file = self.file
        inFlight += 1
        queue.async {
            var increments: [Int: Day] = [:]
            var domains: [String: String] = [:]
            func domain(_ host: String) -> String {
                if let known = domains[host] { return known }
                let value = host.isEmpty ? "" : ContentBlocker.site(for: host.lowercased())
                domains[host] = value
                return value
            }
            for record in batch {
                var day = increments[record.day] ?? Day()
                day.trackers[domain(record.tracker), default: 0] += 1
                let site = domain(record.site)
                if !site.isEmpty { day.sites[site, default: 0] += 1 }
                day.total += 1
                increments[record.day] = day
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.inFlight -= 1
                    self.model = Self.merge(Model(days: increments), into: self.model)
                    self.prune(today: Self.day(for: Date()))
                    let snapshot = self.model
                    self.queue.async {
                        guard let data = try? JSONEncoder().encode(snapshot) else { return }
                        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: file, options: .atomic)
                    }
                    completion?()
                }
            }
        }
    }

    /// Writes what is pending now (the app goes to the background).
    func flushNow() { if !pending.isEmpty { flush() } }

    /// Waits until every pending record is folded in (tests).
    func settle() async {
        flushNow()
        while inFlight > 0 || !pending.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    nonisolated static func merge(_ increments: Model, into model: Model) -> Model {
        var result = model
        for (number, add) in increments.days {
            var day = result.days[number] ?? Day()
            for (tracker, count) in add.trackers where day.trackers[tracker] != nil || day.trackers.count < perDayLimit {
                day.trackers[tracker, default: 0] += count
            }
            for (site, count) in add.sites where day.sites[site] != nil || day.sites.count < perDayLimit {
                day.sites[site, default: 0] += count
            }
            day.total += add.total
            result.days[number] = day
        }
        return result
    }

    private func prune(today: Int) {
        model.days = model.days.filter { $0.key > today - Self.retentionDays }
    }

    /// Clears the report (Settings ▸ Clear History and Website Data).
    func clear() {
        pending = []
        model = Model()
        let file = self.file
        queue.async { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Report

    struct Summary: Equatable {
        var last7Days = 0
        var last30Days = 0
        var sites = 0
        var trackers = 0
        var topTrackers: [Entry] = []
        var topSites: [Entry] = []

        struct Entry: Equatable {
            var name: String
            var count: Int
        }
    }

    func summary(today: Int = PrivacyReportStore.day(for: Date()), limit: Int = 10) -> Summary {
        var trackers: [String: Int] = [:]
        var sites: [String: Int] = [:]
        var summary = Summary()
        for (number, day) in model.days where number > today - Self.retentionDays && number <= today {
            summary.last30Days += day.total
            if number > today - 7 { summary.last7Days += day.total }
            for (name, count) in day.trackers { trackers[name, default: 0] += count }
            for (name, count) in day.sites { sites[name, default: 0] += count }
        }
        summary.sites = sites.count
        summary.trackers = trackers.count
        let order: ((key: String, value: Int), (key: String, value: Int)) -> Bool = {
            $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
        }
        summary.topTrackers = trackers.sorted(by: order).prefix(limit).map { .init(name: $0.key, count: $0.value) }
        summary.topSites = sites.sorted(by: order).prefix(limit).map { .init(name: $0.key, count: $0.value) }
        return summary
    }

    /// The start page's figures (`DataSources.privacyReport`).
    func report(lifetimeTotal: Int) -> PrivacyReport {
        let summary = summary(limit: 5)
        return PrivacyReport(blockedTotal: max(lifetimeTotal, summary.last30Days), blockedLast7Days: summary.last7Days,
                             sitesProtected: summary.sites,
                             topBlocked: summary.topTrackers.map { (name: $0.name, count: $0.count) })
    }
}
