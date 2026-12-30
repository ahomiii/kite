import Foundation

/// Local aggregates included in the existing optional daily report. No addresses, page content, tab IDs or event timestamps.
@MainActor
enum PreloadMetrics {
    private static let key = "predict.outcomes"
    private(set) static var counts = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
    private static var pending: DispatchWorkItem?

    private static func add(_ name: String, _ amount: Int = 1) {
        guard Predict.collects else { return }
        counts[name, default: 0] += amount
        guard pending == nil else { return }
        let work = DispatchWorkItem { MainActor.assumeIsolated { flush() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    static func flush() {
        guard let pending else { return }
        pending.cancel()
        self.pending = nil
        UserDefaults.standard.set(counts, forKey: key)
    }

    static func forget() {
        pending?.cancel()
        pending = nil
        counts.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func feedback(_ source: String, _ outcome: String) {
        add("feedback.\(source).\(outcome)")
    }

    static func skip(_ kind: SlotKind, _ reason: String) {
        add("skip.\(kind.name).\(reason)")
    }

    /// Count a committed web navigation once, including a preload taken before commit.
    static func navigation(_ how: NavHow, adopted: Bool) {
        guard adopted || [.typed, .bookmark, .newTab, .link].contains(how) else { return }
        add("navigations")
        if adopted { add("covered") }
    }

    static func used(_ kind: SlotKind, tab: Tab, since start: TimeInterval) -> TimeInterval {
        let now = Tab.awakeNow()
        let laidOut = tab.layoutAt.map { $0 >= start && $0 <= now } ?? false
        let state = laidOut ? "laidOut" : (tab.committedURL == nil ? "provisional" : "committed")
        add("usedState.\(kind.name).\(state)")
        feedback(kind.name, "used")
        add("taken")
        if laidOut { add("ready") }
        // An upper bound on the wait avoided, capped at the first non-empty layout or load end.
        let seconds = duration(from: start, until: now, milestone: tab.layoutAt ?? tab.loadEndedAt)
        add("headStartMS", Int((seconds * 1000).rounded()))
        return seconds
    }

    static func dropped(_ kind: SlotKind, reason: String, tab: Tab?, since start: TimeInterval) {
        let seconds = duration(from: start, until: Tab.awakeNow(), milestone: tab?.loadEndedAt)
        let ms = Int((seconds * 1000).rounded())
        add("drop.\(kind.name).\(reason)")
        feedback(kind.name, ["unused", "replaced", "offScreen"].contains(reason) ? "unused" : "excluded")
        add("wastedMS", ms)
        add("wastedMS.\(kind.name)", ms)
    }

    static func duration(from start: TimeInterval, until now: TimeInterval, milestone: TimeInterval?) -> TimeInterval {
        let end = milestone.flatMap { $0 >= start ? min(now, $0) : nil } ?? now
        return max(0, end - start)
    }
}
