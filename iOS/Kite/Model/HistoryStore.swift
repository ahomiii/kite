import Foundation
import SQLite3
import os

/// Browsing history in SQLite (the system library: nothing added to the app). Ported
/// from the Mac app (Sources/Kite/Model/HistoryStore.swift), with one change: every
/// visit is a row too, so "Clear History" for the last hour / today removes exactly
/// those visits and keeps a page's older ones.
///
/// All database work runs on one serial queue, never on the main thread at launch: the
/// database opens on that queue when launch starts (`warmTopSites`, for the start page). Pages: `places` (one row per URL, visit count, last visit,
/// for suggestions ranked by frecency), `visits` (time of each visit).
final class HistoryStore: @unchecked Sendable {
    static let shared = HistoryStore(path: BrowserData.isUnitTestRun ? ":memory:"
                                     : BrowserData.directory.appendingPathComponent("History.sqlite").path)

    struct Entry: Sendable, Hashable {
        let url: URL
        let title: String
        let visits: Int
        let lastVisit: Date
    }

    /// Visits older than this are dropped when the database opens (Safari keeps a year).
    static let retention: TimeInterval = 365 * 86400

    private let path: String
    private let queue = DispatchQueue(label: "kite.history", qos: .utility)
    private var db: OpaquePointer?
    private var upsert: OpaquePointer?
    private var placeID: OpaquePointer?
    private var addVisit: OpaquePointer?
    private var search: OpaquePointer?
    private var hostSearch: OpaquePointer?
    private var top: OpaquePointer?
    /// The newest `search` call: older ones still queued are skipped, a running one stops.
    private let newestSearch = OSAllocatedUnfairLock(initialState: 0)
    /// The search the queue is running (read by SQLite's progress handler, on the queue).
    private var runningSearch = 0

    init(path: String) {
        self.path = path
    }

    deinit {
        for statement in [upsert, placeID, addVisit, search, hostSearch, top] { sqlite3_finalize(statement) }
        sqlite3_close(db)
    }

    // MARK: Database

    private func open() -> Bool {
        if db != nil { return true }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            return false
        }
        exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY; PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON;")
        exec("""
        CREATE TABLE IF NOT EXISTS places(id INTEGER PRIMARY KEY, url TEXT NOT NULL UNIQUE, host TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '', count INTEGER NOT NULL DEFAULT 0, last REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS places_last ON places(last);
        CREATE INDEX IF NOT EXISTS places_host ON places(host);
        CREATE TABLE IF NOT EXISTS visits(place INTEGER NOT NULL REFERENCES places(id) ON DELETE CASCADE, time REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS visits_time ON visits(time);
        CREATE INDEX IF NOT EXISTS visits_place ON visits(place);
        """)
        sqlite3_prepare_v2(db, """
            INSERT INTO places(url, host, title, count, last) VALUES(?1, ?2, ?3, 1, ?4)
            ON CONFLICT(url) DO UPDATE SET count = count + 1, last = MAX(last, ?4),
            title = CASE WHEN ?3 = '' THEN title ELSE ?3 END
            """, -1, &upsert, nil)
        sqlite3_prepare_v2(db, "SELECT id FROM places WHERE url = ?1", -1, &placeID, nil)
        sqlite3_prepare_v2(db, "INSERT INTO visits(place, time) VALUES(?1, ?2)", -1, &addVisit, nil)
        // Frecency: visit count weighted by recency. Host prefix matches rank first
        // (hosts are stored lowercased; ?1…?4 bound the two prefix ranges "term" and
        // "www.term", which the host index answers). When that fills the limit it is the
        // whole answer; otherwise `search` scans for the text anywhere in URL or title.
        sqlite3_prepare_v2(db, """
            SELECT url, title, count, last FROM places
            WHERE (host >= ?1 AND host < ?2) OR (host >= ?3 AND host < ?4)
            ORDER BY count * 1.0 / (1 + (?5 - last) / 86400.0) DESC
            LIMIT ?6
            """, -1, &hostSearch, nil)
        sqlite3_prepare_v2(db, """
            SELECT url, title, count, last FROM places
            WHERE url LIKE ?3 ESCAPE '\\' OR title LIKE ?3 ESCAPE '\\'
            ORDER BY (host LIKE ?1 ESCAPE '\\' OR host LIKE ?2 ESCAPE '\\') DESC,
                     count * 1.0 / (1 + (?4 - last) / 86400.0) DESC
            LIMIT ?5
            """, -1, &search, nil)
        // A search superseded by a newer one stops at SQLite's next check (~every 2,000 steps).
        sqlite3_progress_handler(db, 2000, { context in
            guard let context else { return 0 }
            let store = Unmanaged<HistoryStore>.fromOpaque(context).takeUnretainedValue()
            return store.runningSearch != 0 && store.runningSearch != store.newestSearch.withLock { $0 } ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
        sqlite3_prepare_v2(db, """
            SELECT url, title, count, last FROM places
            ORDER BY count * 1.0 / (1 + (?1 - last) / 86400.0) DESC LIMIT ?2
            """, -1, &top, nil)
        prune(before: Date().timeIntervalSince1970 - Self.retention)
        return true
    }

    private func exec(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static func clamped(_ value: Int) -> Int32 { Int32(clamping: max(0, value)) }

    /// Runs one statement with bound doubles/texts (maintenance; not hot paths).
    private func run(_ sql: String, _ values: [Any] = []) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
        for (index, value) in values.enumerated() {
            if let double = value as? Double { sqlite3_bind_double(statement, Int32(index + 1), double) }
            else if let text = value as? String { sqlite3_bind_text(statement, Int32(index + 1), text, -1, Self.transient) }
        }
        sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    /// Removes visits before `time` and pages left without visits.
    private func prune(before time: Double) {
        exec("BEGIN")
        run("DELETE FROM visits WHERE time < ?1", [time])
        run("DELETE FROM places WHERE last < ?1", [time])
        exec("COMMIT")
    }

    // MARK: Recording

    /// One row per page: the #fragment is dropped; only http(s) pages are recorded.
    static func key(for url: URL) -> String? {
        guard url.scheme == "http" || url.scheme == "https" else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? url.absoluteString
    }

    func recordVisit(url: URL, title: String, date: Date = Date()) {
        guard let text = Self.key(for: url) else { return }
        let host = url.host?.lowercased() ?? ""
        let time = date.timeIntervalSince1970
        queue.async {
            guard self.open(), let upsert = self.upsert, let placeID = self.placeID, let addVisit = self.addVisit else { return }
            self.exec("BEGIN")
            sqlite3_bind_text(upsert, 1, text, -1, Self.transient)
            sqlite3_bind_text(upsert, 2, host, -1, Self.transient)
            sqlite3_bind_text(upsert, 3, title, -1, Self.transient)
            sqlite3_bind_double(upsert, 4, time)
            sqlite3_step(upsert)
            sqlite3_reset(upsert)
            sqlite3_bind_text(placeID, 1, text, -1, Self.transient)
            if sqlite3_step(placeID) == SQLITE_ROW {
                sqlite3_bind_int64(addVisit, 1, sqlite3_column_int64(placeID, 0))
                sqlite3_bind_double(addVisit, 2, time)
                sqlite3_step(addVisit)
                sqlite3_reset(addVisit)
            }
            sqlite3_reset(placeID)
            self.exec("COMMIT")
            self.topSitesChanged()
        }
    }

    // MARK: Queries

    /// Address-bar suggestions for `text`. A newer call supersedes older ones: their
    /// queries are skipped or stopped and their completions never run.
    func search(_ text: String, limit: Int = 8, completion: @escaping @Sendable ([Entry]) -> Void) {
        let lower = text.lowercased()
        let term = Self.likeEscaped(lower)
        let id = newestSearch.withLock { value -> Int in value += 1; return value }
        // The user is waiting for these rows: not at the queue's utility priority.
        queue.async(qos: .userInitiated) {
            guard self.newestSearch.withLock({ $0 }) == id, self.open(),
                  let search = self.search, let hostSearch = self.hostSearch else { return }
            self.runningSearch = id
            defer { self.runningSearch = 0 }
            let now = Date().timeIntervalSince1970
            // Every string starting with `lower` sorts in [lower, lower + U+10FFFF).
            sqlite3_bind_text(hostSearch, 1, lower, -1, Self.transient)
            sqlite3_bind_text(hostSearch, 2, lower + "\u{10FFFF}", -1, Self.transient)
            sqlite3_bind_text(hostSearch, 3, "www." + lower, -1, Self.transient)
            sqlite3_bind_text(hostSearch, 4, "www." + lower + "\u{10FFFF}", -1, Self.transient)
            sqlite3_bind_double(hostSearch, 5, now)
            sqlite3_bind_int(hostSearch, 6, Self.clamped(limit))
            var (rows, finished) = self.rows(hostSearch)
            if finished, rows.count < limit {
                sqlite3_bind_text(search, 1, term + "%", -1, Self.transient)
                sqlite3_bind_text(search, 2, "www." + term + "%", -1, Self.transient)
                sqlite3_bind_text(search, 3, "%" + term + "%", -1, Self.transient)
                sqlite3_bind_double(search, 4, now)
                sqlite3_bind_int(search, 5, Self.clamped(limit))
                (rows, finished) = self.rows(search)
            }
            guard finished else { return }   // stopped for a newer search
            completion(rows)
        }
    }

    /// Most visited sites by frecency, one per host.
    func topSites(limit: Int = 12, completion: @escaping @Sendable ([Entry]) -> Void) {
        queue.async { completion(self.topSitesNow(limit: limit)) }
    }

    private func topSitesNow(limit: Int) -> [Entry] {
        guard open(), let top else { return [] }
        sqlite3_bind_double(top, 1, Date().timeIntervalSince1970)
        sqlite3_bind_int(top, 2, Self.clamped(limit.multipliedReportingOverflow(by: 4).overflow ? Int.max : limit * 4))
        var seen = Set<String>()
        let rows = self.rows(top).rows.filter { seen.insert(URLText.host($0.url)).inserted }
        return Array(rows.prefix(limit))
    }

    /// Newest first, optionally filtered (the History list).
    func list(query: String = "", limit: Int, offset: Int = 0, completion: @escaping @Sendable ([Entry]) -> Void) {
        let term = "%" + Self.likeEscaped(query.lowercased()) + "%"
        queue.async {
            guard self.open() else { completion([]); return }
            var statement: OpaquePointer?
            sqlite3_prepare_v2(self.db, """
                SELECT url, title, count, last FROM places
                WHERE ?1 = '%%' OR url LIKE ?1 ESCAPE '\\' OR title LIKE ?1 ESCAPE '\\'
                ORDER BY last DESC LIMIT ?2 OFFSET ?3
                """, -1, &statement, nil)
            guard let statement else { completion([]); return }
            sqlite3_bind_text(statement, 1, term, -1, Self.transient)
            sqlite3_bind_int(statement, 2, Self.clamped(limit))
            sqlite3_bind_int(statement, 3, Self.clamped(offset))
            let rows = self.rows(statement).rows
            sqlite3_finalize(statement)
            completion(rows)
        }
    }

    // MARK: Deleting

    /// Deletes a page and all its visits.
    func delete(url: URL, completion: (@Sendable () -> Void)? = nil) {
        let text = Self.key(for: url) ?? url.absoluteString
        queue.async {
            if self.open() { self.run("DELETE FROM places WHERE url = ?1", [text]); self.exec("PRAGMA wal_checkpoint(TRUNCATE)") }
            self.topSitesChanged()
            completion?()
        }
    }

    /// Deletes the visits made since `date` (Clear History: last hour, today…); pages
    /// visited before too keep their older visits.
    func delete(since date: Date, completion: (@Sendable () -> Void)? = nil) {
        let time = date.timeIntervalSince1970
        queue.async {
            if self.open() {
                self.exec("BEGIN")
                self.run("DELETE FROM visits WHERE time >= ?1", [time])
                self.run("DELETE FROM places WHERE last >= ?1 AND NOT EXISTS (SELECT 1 FROM visits WHERE place = places.id)", [time])
                self.run("""
                    UPDATE places SET count = (SELECT COUNT(*) FROM visits WHERE place = places.id),
                        last = (SELECT MAX(time) FROM visits WHERE place = places.id) WHERE last >= ?1
                    """, [time])
                self.exec("COMMIT; PRAGMA wal_checkpoint(TRUNCATE);")
            }
            self.topSitesChanged()
            completion?()
        }
    }

    /// Deletes everything (and rewrites the file, so deleted rows are gone from disk).
    func clear(completion: (@Sendable () -> Void)? = nil) {
        queue.async {
            if self.open() { self.exec("DELETE FROM visits; DELETE FROM places; VACUUM; PRAGMA wal_checkpoint(TRUNCATE);") }
            self.topSitesChanged()
            completion?()
        }
    }

    /// Waits for everything queued (tests).
    func flush() { queue.sync {} }

    // MARK: Frequently Visited cache

    /// The start page asks synchronously (`DataSources.frequentlyVisited`): it gets this
    /// cache, refreshed off the main thread after visits; `DataSources.didChange` follows.
    @MainActor private var topSitesCache: [Entry]?
    private var topSitesRefreshPending = false   // queue only

    /// Rows read by `warmTopSites` (queue → main, without waiting for a main-thread turn).
    private let warmedTopSites = OSAllocatedUnfairLock<[Entry]?>(initialState: nil)

    /// At launch (BrowserData.install): opens the database and reads the top sites on the
    /// queue, so the start page's first ask, ~100 ms later, finds them instead of opening
    /// SQLite on the main thread before the first frame.
    func warmTopSites() {
        queue.async {
            let rows = self.topSitesNow(limit: 12)
            self.warmedTopSites.withLock { $0 = rows }
        }
    }

    /// Top sites now; the first call takes the launch read (waiting for it if it is still
    /// running), or reads them once if nothing warmed the cache.
    @MainActor
    func cachedTopSites() -> [Entry] {
        if let topSitesCache { return topSitesCache }
        let rows = warmedTopSites.withLock { $0 } ?? queue.sync { warmedTopSites.withLock { $0 } ?? topSitesNow(limit: 12) }
        topSitesCache = rows
        return rows
    }

    func refreshTopSites() {
        queue.async { self.topSitesChanged(delay: 0) }
    }

    /// On the queue: recompute the cache a moment after the last change.
    private func topSitesChanged(delay: TimeInterval = 1) {
        guard !topSitesRefreshPending else { return }
        topSitesRefreshPending = true
        queue.asyncAfter(deadline: .now() + delay) {
            self.topSitesRefreshPending = false
            let rows = self.topSitesNow(limit: 12)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.topSitesCache != rows else { return }
                    self.topSitesCache = rows
                    BrowserData.changed()
                }
            }
        }
    }

    // MARK: Rows

    private static func likeEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// `finished` is false when the statement was stopped (a superseded search) or failed.
    private func rows(_ statement: OpaquePointer) -> (rows: [Entry], finished: Bool) {
        var result: [Entry] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 0), let url = URL(string: String(cString: raw)) {
                let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
                result.append(Entry(url: url, title: title, visits: Int(sqlite3_column_int(statement, 2)),
                                    lastVisit: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))))
            }
            status = sqlite3_step(statement)
        }
        sqlite3_reset(statement)
        return (result, status == SQLITE_DONE)
    }
}
