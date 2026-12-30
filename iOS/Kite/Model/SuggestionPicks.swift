import Foundation

/// What the user opened before after the same typed prefix, for ordering the address field's
/// rows: the iOS port of the Mac's `SuggestionRanking` pick lookup (docs/performance.md, "App
/// side"). Read only, from the shared typing predictor's statistics (`SearchPredictorStats`:
/// prefix → pick pairs, first ≤ 8 characters, salted hashes, 30-day half-life), which
/// `AddressBarPrediction` already fills on iOS. Nothing here counts or writes anything.
///
/// The statistics exist in Performance only and never for private windows
/// (`SearchPredictor.pickStats(in:)`); without them nothing changes order.
///
/// Cost: one hash and one dictionary lookup per keystroke when nothing was ever picked after
/// the prefix (the usual case); otherwise one more per candidate (≤ ~35 on the main thread for
/// open tabs and saved items; history's are looked up on the history queue).
struct SuggestionPicks: Sendable {
    /// Fewer decayed picks than this don't move a row (one pick is 1, 0.5 after 30 days).
    static let minPicks: Float = 0.3
    /// From this many decayed picks, the Top Hit is the picked page itself, completed inline to
    /// its full address (below, the site's root as before).
    static let inlinePicks: Float = 1.5

    let stats: SearchPredictorStats
    /// The statistics' prefix: the first ≤ 8 characters of the trimmed, lowercased text
    /// (`SearchFeatures.Typed.prefix`).
    let prefix: String
    /// The statistics' clock (days since the reference date).
    let day: Float

    /// nil when there is nothing to rank by: no statistics, nothing typed, or fewer than
    /// `minPicks` picks after this prefix at all (then no candidate has more).
    init?(typed: String, stats: SearchPredictorStats?, now: Date = Date()) {
        let needle = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let stats, !needle.isEmpty else { return nil }
        let prefix = String(needle.prefix(8))
        let day = Float(now.timeIntervalSinceReferenceDate / 86_400)
        guard stats.values(stats.key(.prefix, prefix), day: day)[0] >= Self.minPicks else { return nil }
        self.stats = stats
        self.prefix = prefix
        self.day = day
    }

    /// Decayed picks of `url` after this prefix (0 below `minPicks`). A "Switch to Tab" pick is
    /// its own key (`SearchFeatures.key(for:)`): it ranks the open tab row, not the page's.
    func picks(_ url: URL, tab: Bool = false) -> Float {
        let key = tab ? "t:" + SearchFeatures.urlKey(url) : SearchFeatures.urlKey(url)
        let value = stats.values(stats.key(.pair, prefix, key), day: day)[0]
        return value >= Self.minPicks ? value : 0
    }

    /// Sets each candidate's `picks`.
    func apply(_ candidates: inout [SuggestionEngine.Candidate]) {
        for index in candidates.indices {
            candidates[index].picks = picks(candidates[index].url, tab: candidates[index].source == .openTab)
        }
    }
}
