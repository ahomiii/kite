import Foundation

/// One top-level visit read from another browser's history, for seeding the journal
/// (`NavJournal.seed`). Lives in memory only for the moment of the import: the journal hashes
/// it before anything is written.
struct NavImportedVisit: Sendable {
    /// Seconds since 2001-01-01 UTC.
    var time: TimeInterval
    /// This Mac's UTC offset at that time (the other browser kept UTC only).
    var utcOffset: Int
    var bareHost: String
    var urlText: String
    var how: NavHow
}

/// Seeding the journal from an import (docs/predict-nets/netd.md, "Import"). Kite's import
/// (`BrowserImport.streamHistory`) reads per-URL totals only (visit count, last visit), which
/// carry no timeline. Every supported engine keeps a per-visit table, read here:
/// - Chromium `visits` (visit_time µs since 1601, `transition`: core type in the low byte,
///   0 link, 1 typed, 2 bookmark, 3/4 subframe, 5/9/10 omnibox/keyword, 6 start page,
///   7 form, 8 reload; qualifier 0x01000000 Back/Forward; 0x20000000 the end of a redirect
///   chain): one row per navigation (chain ends), subframes left out;
/// - Firefox `moz_historyvisits` (visit_date µs since 1970, visit_type 1 link, 2 typed,
///   3 bookmark, 4 embed, 5/6 reached by a redirect, 7 download, 8 framed link, 9 reload): 4–8 left
///   out (a redirect's first visit stands for the navigation);
/// - Safari `history_visits` (visit_time s since 2001, no transition: `.other`), redirect
///   sources (`redirect_destination` not null) and failed loads left out.
///
/// The newest `limit` visits, oldest first. Runs on the caller's queue (the import's
/// background queue), never the main thread. Wiring (main session): after the history
/// import of a source, `let visits = try NavJournal.importVisits(from: source)` there, then
/// `NavJournal.shared.seed(visits)` on the main actor.
extension NavJournal {
    nonisolated static func importVisits(from source: BrowserImport.Source, limit: Int = 8_000) throws -> [NavImportedVisit] {
        let file: URL, sql: String
        switch source.engine {
        case .chromium:
            file = source.directory.appendingPathComponent("History")
            sql = """
                SELECT u.url, v.visit_time / 1000000.0 - 11644473600, v.transition FROM visits v
                JOIN urls u ON u.id = v.url
                WHERE (v.transition & 255) NOT IN (3, 4) AND (v.transition & 536870912) != 0
                ORDER BY v.visit_time DESC LIMIT \(max(1, limit))
                """
        case .firefox:
            file = source.directory.appendingPathComponent("places.sqlite")
            sql = """
                SELECT p.url, v.visit_date / 1000000.0, v.visit_type FROM moz_historyvisits v
                JOIN moz_places p ON p.id = v.place_id
                WHERE v.visit_type NOT IN (4, 5, 6, 7, 8)
                ORDER BY v.visit_date DESC LIMIT \(max(1, limit))
                """
        case .safari:
            file = source.directory.appendingPathComponent("History.db")
            sql = """
                SELECT i.url, v.visit_time + 978307200, -1 FROM history_visits v
                JOIN history_items i ON i.id = v.history_item
                WHERE v.redirect_destination IS NULL AND IFNULL(v.load_successful, 1) != 0
                ORDER BY v.visit_time DESC LIMIT \(max(1, limit))
                """
        case .orion, .duckduckgo:
            // Orion's visit times are stored in more than one format; DuckDuckGo's history is encrypted.
            return []
        }
        let db = try ImportDB(copyOf: file)
        return try visits(in: db, sql: sql, engine: source.engine)
    }

    /// The rows of an opened history copy (also what the self-test feeds a fixture through).
    nonisolated static func visits(in db: ImportDB, sql: String, engine: BrowserImport.Engine) throws -> [NavImportedVisit] {
        var visits: [NavImportedVisit] = []
        // A damaged database's times: nothing later than tomorrow (the journal stores
        // seconds in 32 bits, and converting a huge value to an integer would trap).
        let latest = Date().timeIntervalSince1970 + 86_400
        try db.each(sql) { row in
            guard let url = URL(string: row.text(0)), NavJournal.isWeb(url) else { return true }
            let unix = row.double(1)
            guard unix.isFinite, unix > 978_307_200, unix <= latest else { return true }
            let time = unix - 978_307_200
            let host = PredictHash.bareHost(url)
            let how = how(engine: engine, transition: row.int(2))
            let date = Date(timeIntervalSinceReferenceDate: time)
            visits.append(NavImportedVisit(time: time, utcOffset: TimeZone.current.secondsFromGMT(for: date),
                                           bareHost: host, urlText: PredictHash.urlText(url), how: how))
            return true
        }
        return visits.reversed()
    }

    nonisolated static func how(engine: BrowserImport.Engine, transition: Int64) -> NavHow {
        switch engine {
        case .chromium:
            if transition & 0x0100_0000 != 0 { return .backForward }
            switch transition & 0xFF {
            case 0: return .link
            case 1, 5, 9, 10: return .typed
            case 2: return .bookmark
            case 6: return .newTab
            case 7: return .link
            case 8: return .reload
            default: return .other
            }
        case .firefox:
            switch transition {
            case 1: return .link
            case 2: return .typed
            case 3: return .bookmark
            case 9: return .reload
            default: return .other
            }
        case .safari, .orion, .duckduckgo:
            return .other
        }
    }
}
