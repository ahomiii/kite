import Foundation
import SQLite3
import os

/// The tables of History.sqlite, for both of its writers (HistoryStore, the import's HistoryWriter).
///
/// - `visits`: one row per page, all that suggestions and the History page read.
/// - `visit_log`: one small row per visit of the last weeks, so that clearing the last hour takes only
///   that hour away. `time` is in microseconds since 1970, `page` a rowid of `visits`.
/// - `visits.older`: the time of the page's newest visit that is *not* in the log (recorded before the
///   log existed, imported, or too old for it). `count` minus the page's log rows is how many of those
///   there are. 0: none. Null: the page has no log rows at all, `last` is that time.
enum HistorySchema {
    /// The log reaches a week beyond the longest range the clear dialog offers (4 weeks) and
    /// never holds more than `maxLog` visits; what drops out is kept as part of `older`.
    static let logSeconds: Double = 35 * 86_400
    static let maxLog = 100_000
    /// PRAGMA user_version: 1 = log added, 2 = sign-ins removed from the stored addresses.
    static let logVersion: Int32 = 1, cleanVersion: Int32 = 2

    /// Creates or updates the tables. Returns SQLite's status.
    static func prepare(_ db: OpaquePointer?) -> Int32 {
        let status = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS visits(url TEXT PRIMARY KEY, host TEXT, title TEXT,
                count INTEGER NOT NULL DEFAULT 1, last REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS visits_last ON visits(last);
            CREATE INDEX IF NOT EXISTS visits_host ON visits(host);
            """, nil, nil, nil)
        guard status == SQLITE_OK else { return status }
        if version(db) < logVersion {
            let begun = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
            guard begun == SQLITE_OK else { return begun }
            // Asked again: the other connection may have done it meanwhile.
            let changed = version(db) >= logVersion ? SQLITE_OK : sqlite3_exec(db, """
                ALTER TABLE visits ADD COLUMN older REAL;
                CREATE TABLE visit_log(time INTEGER PRIMARY KEY, page INTEGER NOT NULL);
                CREATE INDEX IF NOT EXISTS visit_log_page ON visit_log(page);
                PRAGMA user_version = \(logVersion);
                """, nil, nil, nil)
            let ended = sqlite3_exec(db, changed == SQLITE_OK ? "COMMIT" : "ROLLBACK", nil, nil, nil)
            return changed == SQLITE_OK ? ended : changed
        }
        return sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS visit_log_page ON visit_log(page);", nil, nil, nil)
    }

    static func version(_ db: OpaquePointer?) -> Int32 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(statement, 0)
    }

    /// Only these mean that the file itself is unusable. Anything else (locked, no permission, disk
    /// full, an I/O error) can pass, and the file stays where it is.
    static func isDamage(_ status: Int32) -> Bool { [SQLITE_NOTADB, SQLITE_CORRUPT].contains(status & 0xFF) }

    /// The address history keeps for a page: no #fragment (one row per page), no sign-in.
    static func address(_ components: URLComponents) -> String? {
        var components = components
        components.fragment = nil
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
        }
        return components.string
    }
}

/// Browsing history in SQLite (the system library, so it adds nothing to the app).
/// All database work runs on one serial utility queue; the database opens
/// lazily, after launch.
final class HistoryStore: @unchecked Sendable {
    static let shared = HistoryStore()

    struct Entry: Sendable {
        let url: URL
        let title: String
        let visits: Int
        let lastVisit: Date
    }

    private let queue = DispatchQueue(label: "kite.history", qos: .utility)
    private var db: OpaquePointer?
    private var begin: OpaquePointer?
    private var commit: OpaquePointer?
    private var insert: OpaquePointer?
    private var log: OpaquePointer?
    /// Visits not in `visit_log` yet. Written together, so a visit costs one small write as it did before
    /// the log. Lost in a crash, a page's count may stay too high by them after a partial clear (never its time).
    private var unlogged: [(time: Int64, url: String)] = []
    private static let logBatch = 32
    private var logWrites = 0
    /// SQLite reported that the file is damaged: the next `open` moves it aside and starts a new one.
    private var damaged = false
    private let file: URL
    private var search: OpaquePointer?
    private var hostSearch: OpaquePointer?
    private var narrowed: OpaquePointer?
    private var dataVersion: OpaquePointer?
    private struct Matches {
        let term: String
        let ids: [Int64]
        let changes: Int64
        let version: Int64
    }
    private var matches: Matches?
    private var top: OpaquePointer?
    /// The newest `search` call: older ones still queued are skipped, a running one stops.
    private let newestSearch = OSAllocatedUnfairLock(initialState: 0)
    /// The search the queue is running (read by SQLite's progress handler, on the queue).
    private var runningSearch = 0

    init(file: URL = AppPaths.support.appendingPathComponent("History.sqlite")) { self.file = file }

    private func open() -> Bool {
        if db != nil, !damaged { return true }
        if !damaged, connect() { return true }
        guard damaged else { return false }
        close()
        // Kept for the user, as a damaged session or bookmarks file is; history goes on in a new one.
        guard AppPaths.setAsideUnreadable(file, companions: ["-wal", "-shm"]) else { return false }
        return connect()
    }

    /// Remembers a status that means a damaged file. Returns it.
    @discardableResult
    private func noting(_ status: Int32) -> Int32 {
        if HistorySchema.isDamage(status) { damaged = true }
        return status
    }

    deinit { writeLog(); close() }

    private func close() {
        for statement in [begin, commit, insert, log, search, hostSearch, narrowed, dataVersion, top] { sqlite3_finalize(statement) }
        (begin, commit, insert, log, search, hostSearch, narrowed, dataVersion, top) = (nil, nil, nil, nil, nil, nil, nil, nil, nil)
        sqlite3_close(db)
        db = nil
        matches = nil
        unlogged = []
        damaged = false
    }

    /// False (with nothing left open) when the database can't be used now: the next call tries again.
    private func connect() -> Bool {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil; return false
        }
        // The import (HistoryWriter) writes through a second connection:
        // wait for its batches instead of failing with SQLITE_BUSY.
        sqlite3_busy_timeout(db, 2000)
        // Cap dirty malloc page cache at 1 MB and prefer clean file-backed mmap reads (up to 16 MB).
        exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY; PRAGMA secure_delete=ON; PRAGMA cache_size=-1000; PRAGMA mmap_size=16777216;")
        noting(HistorySchema.prepare(db))
        sqlite3_prepare_v2(db, "BEGIN IMMEDIATE", -1, &begin, nil)
        sqlite3_prepare_v2(db, "COMMIT", -1, &commit, nil)
        sqlite3_prepare_v2(db, """
            INSERT INTO visits(url, host, title, count, last, older) VALUES(?1, ?2, ?3, 1, ?4, 0)
            ON CONFLICT(url) DO UPDATE SET count = count + 1, last = ?4, older = coalesce(older, last),
            title = CASE WHEN ?3 = '' THEN title ELSE ?3 END
            """, -1, &insert, nil)
        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO visit_log(time, page) SELECT ?1, rowid FROM visits WHERE url = ?2", -1, &log, nil)
        guard !damaged, begin != nil, commit != nil, insert != nil, log != nil else {
            let found = damaged
            close()
            damaged = found
            return false
        }
        // Frecency: visit count weighted by recency. Host prefix matches rank first.
        // `hostSearch` finds those alone through the host index (hosts are stored
        // lowercased; ?1…?4 bound the two prefix ranges, "term" and "www.term"). When it
        // fills the limit, that is the whole answer; otherwise `search` scans every row
        // for the text anywhere in the URL or title (a host match is a URL match too).
        sqlite3_prepare_v2(db, """
            SELECT url, title, count, last FROM visits
            WHERE (host >= ?1 AND host < ?2) OR (host >= ?3 AND host < ?4)
            ORDER BY count * 1.0 / (1 + (?5 - last) / 86400.0) DESC
            LIMIT ?6
            """, -1, &hostSearch, nil)
        let textSearch = """
            SELECT url, title, count, last, rowid FROM visits
            WHERE (url LIKE ?3 ESCAPE '\\' OR title LIKE ?3 ESCAPE '\\')
            """
        let order = """
            ORDER BY (host LIKE ?1 ESCAPE '\\' OR host LIKE ?2 ESCAPE '\\') DESC,
                     count * 1.0 / (1 + (?4 - last) / 86400.0) DESC
            LIMIT ?5
            """
        sqlite3_prepare_v2(db, textSearch + " " + order, -1, &search, nil)
        let restrictIDs = " AND rowid IN (SELECT value FROM json_each(?6)) "
        sqlite3_prepare_v2(db, textSearch + restrictIDs + order, -1, &narrowed, nil)
        sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &dataVersion, nil)
        // A search superseded by a newer one stops at SQLite's next check (every ~2,000 steps).
        sqlite3_progress_handler(db, 2000, { context in
            guard let context else { return 0 }
            let store = Unmanaged<HistoryStore>.fromOpaque(context).takeUnretainedValue()
            return store.runningSearch != 0 && store.runningSearch != store.newestSearch.withLock { $0 } ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
        sqlite3_prepare_v2(db, """
            SELECT url, title, count, last FROM visits
            ORDER BY count * 1.0 / (1 + (?1 - last) / 86400.0) DESC LIMIT ?2
            """, -1, &top, nil)
        if HistorySchema.version(db) < HistorySchema.cleanVersion { queue.async { self.removeStoredSignIns() } }
        return true
    }

    private func exec(_ sql: String) { noting(sqlite3_exec(db, sql, nil, nil, nil)) }

    /// Once per database: pages recorded with their sign-in (`https://user:password@host/`) by an
    /// earlier Kite lose it, and join the page's own row if there is one.
    private func removeStoredSignIns() {
        guard open(), HistorySchema.version(db) < HistorySchema.cleanVersion,
              sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
        var found: [(id: Int64, url: String)] = []
        var statement: OpaquePointer?
        var status = noting(sqlite3_prepare_v2(db, "SELECT rowid, url FROM visits WHERE url LIKE '%://%@%'", -1, &statement, nil))
        if status == SQLITE_OK {
            status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if let raw = sqlite3_column_text(statement, 1), let components = URLComponents(string: String(cString: raw)),
                   components.user != nil || components.password != nil, let url = HistorySchema.address(components) {
                    found.append((sqlite3_column_int64(statement, 0), url))
                }
                status = sqlite3_step(statement)
            }
            noting(status)
        }
        sqlite3_finalize(statement)
        var done = status == SQLITE_DONE
        for (id, url) in found where done {
            done = run("UPDATE OR IGNORE visits SET url = ?2 WHERE rowid = ?1", id, url)
            guard done, sqlite3_changes(db) == 0 else { continue }
            done = run("""
                UPDATE visits SET count = visits.count + more.count, last = max(visits.last, more.last),
                    older = max(coalesce(visits.older, visits.last), coalesce(more.older, more.last))
                FROM (SELECT count, last, older FROM visits WHERE rowid = ?1) AS more WHERE visits.url = ?2
                """, id, url)
                && run("UPDATE visit_log SET page = (SELECT rowid FROM visits WHERE url = ?2) WHERE page = ?1", id, url)
                && run("DELETE FROM visits WHERE rowid = ?1", id)
        }
        if done { exec("PRAGMA user_version = \(HistorySchema.cleanVersion)") }
        guard done, noting(sqlite3_exec(db, "COMMIT", nil, nil, nil)) == SQLITE_OK else { exec("ROLLBACK"); return }
        matches = nil
        if !found.isEmpty { exec("PRAGMA wal_checkpoint(TRUNCATE)") }
    }

    /// Runs one statement with up to two values.
    private func run(_ sql: String, _ number: Int64, _ text: String? = nil) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard noting(sqlite3_prepare_v2(db, sql, -1, &statement, nil)) == SQLITE_OK,
              sqlite3_bind_int64(statement, 1, number) == SQLITE_OK,
              text == nil || sqlite3_bind_text(statement, 2, text, -1, Self.transient) == SQLITE_OK else { return false }
        return noting(sqlite3_step(statement)) == SQLITE_DONE
    }

    /// Visits too old for the log, or beyond its size, become part of their page's `older`.
    private func pruneLog(now: Double) {
        var oldest: Int64 = 0, cutoff = Int64((now - HistorySchema.logSeconds) * 1e6)
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, """
            SELECT (SELECT min(time) FROM visit_log), (SELECT time FROM visit_log ORDER BY time DESC LIMIT 1 OFFSET \(HistorySchema.maxLog))
            """, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW {
            oldest = sqlite3_column_type(statement, 0) == SQLITE_NULL ? .max : sqlite3_column_int64(statement, 0)
            cutoff = max(cutoff, sqlite3_column_int64(statement, 1) + 1)
        } else { oldest = .max }
        sqlite3_finalize(statement)
        guard oldest < cutoff, sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
        let done = run("""
            UPDATE visits SET older = max(coalesce(visits.older, 0), gone.newest)
            FROM (SELECT page, max(time) / 1e6 AS newest FROM visit_log WHERE time < ?1 GROUP BY page) AS gone
            WHERE visits.rowid = gone.page
            """, cutoff) && run("DELETE FROM visit_log WHERE time < ?1", cutoff)
        exec(done ? "COMMIT" : "ROLLBACK")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// LIMIT/OFFSET values as SQLite ints (callers pass whatever pages ask for).
    private static func clamped(_ value: Int) -> Int32 { Int32(clamping: max(0, value)) }

    func recordVisit(url: URL, title: String) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        guard let text = URLComponents(url: url, resolvingAgainstBaseURL: false).map(HistorySchema.address) ?? nil else { return }
        let host = url.host?.lowercased() ?? ""
        queue.async {
            let now = Date().timeIntervalSince1970
            // Once more after a damaged file was found (and is replaced): this visit starts the new one.
            if !self.record(text, host: host, title: title, at: now), self.damaged { _ = self.record(text, host: host, title: title, at: now) }
            if self.unlogged.count >= Self.logBatch { self.writeLog() }
        }
    }

    private func record(_ url: String, host: String, title: String, at now: Double) -> Bool {
        guard open(), let insert else { return false }
        sqlite3_bind_text(insert, 1, url, -1, Self.transient)
        sqlite3_bind_text(insert, 2, host, -1, Self.transient)
        sqlite3_bind_text(insert, 3, title, -1, Self.transient)
        sqlite3_bind_double(insert, 4, now)
        let status = noting(sqlite3_step(insert))
        sqlite3_reset(insert)
        guard status == SQLITE_DONE else { return false }
        unlogged.append((Int64(now * 1e6), url))
        return true
    }

    /// Before anything reads or clears the log, and at quit.
    private func writeLog() {
        guard db != nil, !damaged, !unlogged.isEmpty else { return }
        func step(_ statement: OpaquePointer?) -> Bool {
            defer { sqlite3_reset(statement) }
            return noting(sqlite3_step(statement)) == SQLITE_DONE
        }
        guard step(begin) else { return }
        for visit in unlogged {
            sqlite3_bind_int64(log, 1, visit.time)
            sqlite3_bind_text(log, 2, visit.url, -1, Self.transient)
            guard step(log) else { exec("ROLLBACK"); return }
        }
        guard step(commit) else { exec("ROLLBACK"); return }
        unlogged.removeAll(keepingCapacity: true)
        if logWrites % 32 == 0 { pruneLog(now: Date().timeIntervalSince1970) }   // the run's first, then every 1,000 visits or so
        logWrites += 1
    }

    /// Address-bar suggestions for `text`. A newer call supersedes older ones: their
    /// queries are skipped or stopped and their completions never run (a keystroke's
    /// results are useless once the next key is down, and a slow scan of a large
    /// history must not queue up behind fast typing).
    func search(_ text: String, limit: Int = 6, completion: @escaping @Sendable ([Entry]) -> Void) {
        let lower = text.lowercased()
        let term = lower
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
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
                // Extending a literal substring can only remove matches. Narrow only from
                // a complete result, and still let SQLite do the matching and ranking.
                // data_version detects imports on a second connection, total_changes our writes.
                let version = self.version()
                let changes = sqlite3_total_changes64(self.db)
                var ids: [Int64] = []
                func run(_ statement: OpaquePointer) -> ([Entry], Bool) {
                    ids.removeAll(keepingCapacity: true)
                    sqlite3_bind_text(statement, 1, term + "%", -1, Self.transient)
                    sqlite3_bind_text(statement, 2, "www." + term + "%", -1, Self.transient)
                    sqlite3_bind_text(statement, 3, "%" + term + "%", -1, Self.transient)
                    sqlite3_bind_double(statement, 4, now)
                    sqlite3_bind_int(statement, 5, Self.clamped(limit))
                    return self.rows(statement) { ids.append($0) }
                }
                if let last = self.matches, last.changes == changes, last.version == version,
                   term.utf8.starts(with: last.term.utf8), let narrowed = self.narrowed {
                    let json = "[" + last.ids.map(String.init).joined(separator: ",") + "]"
                    let bound = sqlite3_bind_text(narrowed, 6, json, -1, Self.transient) == SQLITE_OK
                    (rows, finished) = run(bound ? narrowed : search)
                    // An import could commit between the version check and the query.
                    if finished, self.version() != version { (rows, finished) = run(search) }
                } else {
                    (rows, finished) = run(search)
                }
                self.matches = nil
                if finished, let version, ids.count < Int(Self.clamped(limit)), ids.count <= 32 {
                    self.matches = Matches(term: term, ids: ids, changes: changes, version: version)
                }
            }
            guard finished else { return }   // stopped for a newer search
            completion(rows)
        }
    }

    func topSites(limit: Int = 8, completion: @escaping @Sendable ([Entry]) -> Void) {
        queue.async {
            guard self.open(), let top = self.top else { completion([]); return }
            sqlite3_bind_double(top, 1, Date().timeIntervalSince1970)
            sqlite3_bind_int(top, 2, Self.clamped(limit.multipliedReportingOverflow(by: 4).overflow ? Int.max : limit * 4))
            var seen = Set<String>()
            let rows = self.rows(top).rows.filter { seen.insert($0.url.host ?? "").inserted }
            completion(Array(rows.prefix(limit)))
        }
    }

    /// Newest first, optionally filtered, for the History page.
    func list(query: String, limit: Int, offset: Int, completion: @escaping @Sendable ([Entry]) -> Void) {
        let term = "%" + query.lowercased()
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "%"
        queue.async {
            guard self.open() else { completion([]); return }
            var statement: OpaquePointer?
            sqlite3_prepare_v2(self.db, """
                SELECT url, title, count, last FROM visits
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

    func delete(url: String) { delete(urls: [url]) { _ in } }

    /// One transaction for a selection. Report success only after commit, including
    /// when a concurrent history import holds the write lock.
    func delete(urls: [String], completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { ChromiumData.forgetHistory(of: urls) } }
        remove(completion) {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(self.db, "DELETE FROM visits WHERE url = ?1", -1, &statement, nil) == SQLITE_OK,
                  let statement else { return false }
            defer { sqlite3_finalize(statement) }
            for url in urls {
                guard sqlite3_reset(statement) == SQLITE_OK,
                      sqlite3_bind_text(statement, 1, url, -1, Self.transient) == SQLITE_OK,
                      self.noting(sqlite3_step(statement)) == SQLITE_DONE else { return false }
            }
            return self.noting(sqlite3_exec(self.db, "DELETE FROM visit_log WHERE page NOT IN (SELECT rowid FROM visits)", nil, nil, nil)) == SQLITE_OK
        }
    }

    /// Takes the visits since then away. A page also visited before stays, with the time of its last
    /// visit before and the visits left; when Kite only knows that it was visited since (no older
    /// visit's time is known), it goes.
    func delete(since: Date, completion: @escaping (Bool) -> Void) {
        let start = Int64(min(max((since.timeIntervalSince1970 * 1e6).rounded(.down), 0), 9e18))
        remove(alsoInChromium(since: since, completion)) {
            // In the log's microseconds throughout, so a page's row and its log agree on which side a visit is.
            self.run("""
                UPDATE visits SET
                    count = known.kept + CASE WHEN visits.older * 1e6 < ?1 THEN max(visits.count - known.total, 0) ELSE 0 END,
                    last = max(known.newest, CASE WHEN visits.older * 1e6 < ?1 THEN visits.older ELSE 0 END),
                    older = CASE WHEN visits.older * 1e6 < ?1 THEN visits.older ELSE 0 END
                FROM (SELECT page.rowid AS id, coalesce(log.total, 0) AS total, coalesce(log.kept, 0) AS kept, coalesce(log.newest, 0) AS newest
                      FROM visits AS page LEFT JOIN
                          (SELECT page, count(*) AS total, sum(time < ?1) AS kept, max(CASE WHEN time < ?1 THEN time END) / 1e6 AS newest
                           FROM visit_log GROUP BY page) AS log ON log.page = page.rowid
                      WHERE page.last * 1e6 >= ?1) AS known
                WHERE visits.rowid = known.id
                    AND (known.kept > 0 OR (visits.older > 0 AND visits.older * 1e6 < ?1 AND visits.count > known.total))
                """, start)
                && self.run("DELETE FROM visits WHERE last * 1e6 >= ?1", start)
                && self.run("DELETE FROM visit_log WHERE time >= ?1", start)
        }
    }

    /// Chromium tabs leave a history of their own in the engine: it goes with Kite's. `completion` hears of both.
    private func alsoInChromium(since: Date?, _ completion: @escaping (Bool) -> Void) -> (Bool) -> Void {
        { cleared in   // on the main queue (`remove`)
            MainActor.assumeIsolated { ChromiumData.clear([.history], since: since) { completion(cleared && $0) } }
        }
    }

    private func remove(_ completion: @escaping (Bool) -> Void, changes: @escaping () -> Bool) {
        func commit() -> Bool {
            guard open() else { return false }
            writeLog()
            guard unlogged.isEmpty, noting(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)) == SQLITE_OK else { return false }
            let committed = changes() && noting(sqlite3_exec(db, "COMMIT", nil, nil, nil)) == SQLITE_OK
            if committed {
                matches = nil
                exec("PRAGMA wal_checkpoint(TRUNCATE)")
            } else {
                exec("ROLLBACK")
            }
            return committed
        }
        queue.async {
            // Again when the file turned out to be damaged: there is a new one then.
            let committed = commit() || self.damaged && commit()
            DispatchQueue.main.async { completion(committed) }
        }
    }

    /// `completion`: on the main queue, after the queued work up to here ran.
    func whenIdle(_ completion: @escaping () -> Void) {
        queue.async { DispatchQueue.main.async(execute: completion) }
    }

    func clear(completion: @escaping (Bool) -> Void = { _ in }) {
        remove(alsoInChromium(since: nil, completion)) {
            // All of history: also the damaged files set aside earlier.
            let folder = self.file.deletingLastPathComponent()
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            where name.hasPrefix(self.file.deletingPathExtension().lastPathComponent + " (unreadable ") {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            return self.noting(sqlite3_exec(self.db, "DELETE FROM visits; DELETE FROM visit_log", nil, nil, nil)) == SQLITE_OK
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { FaviconStore.shared.clear() } }
    }

    /// Quit: waits for the queued work (the last visits, and above all a Clear Browsing History
    /// chosen just before ⌘Q, which the process exit would otherwise drop: history left on disk).
    /// A search queued meanwhile is superseded so it can't hold up the quit.
    func flushSync() {
        newestSearch.withLock { $0 += 1 }
        queue.sync { writeLog() }
    }

    private func version() -> Int64? {
        guard let dataVersion else { return nil }
        defer { sqlite3_reset(dataVersion) }
        return sqlite3_step(dataVersion) == SQLITE_ROW ? sqlite3_column_int64(dataVersion, 0) : nil
    }

    /// `finished` is false when the statement was stopped (a superseded search) or failed.
    private func rows(_ statement: OpaquePointer, recordID: ((Int64) -> Void)? = nil) -> (rows: [Entry], finished: Bool) {
        var result: [Entry] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            recordID?(sqlite3_column_int64(statement, 4))   // Count even a row with an invalid URL.
            if let raw = sqlite3_column_text(statement, 0), let url = URL(string: String(cString: raw)) {
                let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
                result.append(Entry(url: url, title: title, visits: Int(sqlite3_column_int(statement, 2)),
                                    lastVisit: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))))
            }
            status = sqlite3_step(statement)
        }
        sqlite3_reset(statement)
        noting(status)
        return (result, status == SQLITE_DONE)
    }
}
