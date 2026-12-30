import Foundation

/// What the user opens from a new tab page, by time of day (docs/predictive-preload.md, "New
/// tab page"): when a new tab page shows, the page they usually open from one around this hour
/// loads hidden (`Preloader.newTabShown`).
///
/// Kept in `Predict.directory/newtab`: the last 400 openings as (salted 64-bit hash of the
/// URL, time), never the URL (rule 10). The URL of the best guess is found again among the
/// URLs opened in this run, or in history. Performance only: nothing is recorded or read in
/// Efficiency. `Predict.forget()` removes the file and what is in memory.
///
/// Score of a URL: each opening counts exp(−h² / 4.5) by the hours h between its time of day
/// and now (±1.5 h counts about half), halved every 21 days. The best URL loads when it scores
/// at least 1.2 and at least 30 % of all openings' score around this hour.
@MainActor
final class NewTabPredictor {
    static let shared = NewTabPredictor()

    struct Opening: Codable {
        let k: UInt64
        let t: TimeInterval
    }

    static let capacity = 400
    static let minScore = 1.2
    static let minShare = 0.3

    private var openings: [Opening]?
    private var salt: UInt64?
    /// Hash → URL of what was opened in this run.
    private var known: [UInt64: URL] = [:]
    private let queue = DispatchQueue(label: "kite.predict.newtab", qos: .utility)
    private var fileURL: URL { Predict.directory.appendingPathComponent("newtab") }
    private var generation = 0

    private init() {
        Predict.onForget { [weak self] in
            guard let self else { return }
            self.queue.sync {}   // a write on its way lands before Predict.forget removes the files
            self.openings = []
            self.known = [:]
            self.salt = nil
            self.generation += 1
        }
    }

    /// Tab.load: a new tab page opened `url` (a normal window, not an agent's).
    func record(_ url: URL) {
        guard Predict.mode.learns, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return }
        let url = url.withoutSignIn   // as history keeps it
        load { [weak self] in
            guard let self, var openings = self.openings, let salt = self.salt else { return }
            let key = Self.key(url, salt: salt)
            self.known[key] = url
            openings.append(Opening(k: key, t: Date().timeIntervalSince1970))
            if openings.count > Self.capacity { openings.removeFirst(openings.count - Self.capacity) }
            self.openings = openings
            self.save(openings)
        }
    }

    /// The URL to load for a new tab page shown now, or nil.
    func predict(_ completion: @escaping @MainActor (URL?, Float) -> Void) {
        guard Predict.mode.preloads else { completion(nil, 0); return }
        // Net D (next site) first, once it has earned it; else the time-of-day scorer below.
        guard !NavJournal.enabled else {
            NextSiteNet.shared.newTabGuess { [weak self] url, probability in
                if let url { completion(url, probability) } else { self?.predictByTime(completion) }
            }
            return
        }
        predictByTime(completion)
    }

    /// The time-of-day scorer: what was opened from a new tab page around this hour.
    private func predictByTime(_ completion: @escaping @MainActor (URL?, Float) -> Void) {
        load { [weak self] in
            guard let self, let openings = self.openings, let salt = self.salt,
                  let (key, p) = Self.best(openings, now: Date()) else { completion(nil, 0); return }
            if let url = self.known[key] { completion(url, p); return }
            let generation = self.generation
            HistoryStore.shared.list(query: "", limit: 2000, offset: 0) { rows in
                let url = rows.first { Self.key($0.url, salt: salt) == key }?.url
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.generation == generation else { completion(nil, 0); return }
                        if let url { self.known[key] = url }
                        completion(url, p)
                    }
                }
            }
        }
    }

    /// The key whose openings score best around the time of day of `now`, if it is clear enough.
    static func best(_ openings: [Opening], now: Date) -> (UInt64, Float)? {
        let calendar = Calendar.current
        func hour(_ date: Date) -> Double {
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            return Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60
        }
        let nowHour = hour(now)
        var scores: [UInt64: Double] = [:]
        var total = 0.0
        for opening in openings {
            let date = Date(timeIntervalSince1970: opening.t)
            var distance = abs(hour(date) - nowHour)
            distance = min(distance, 24 - distance)
            let days = max(0, now.timeIntervalSince(date) / 86_400)
            let score = exp(-distance * distance / 4.5) * pow(0.5, days / 21)
            scores[opening.k, default: 0] += score
            total += score
        }
        guard let (key, score) = scores.max(by: { $0.value < $1.value }), score >= minScore, score >= minShare * total else { return nil }
        return (key, Float(score / total))
    }

    // MARK: Files

    private func load(_ then: @escaping @MainActor () -> Void) {
        if openings != nil, salt != nil { then(); return }
        let file = fileURL
        let saltFile = Predict.directory.appendingPathComponent("salt")
        let generation = generation
        queue.async {
            let salt = Self.readSalt(saltFile)
            let openings = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Opening].self, from: $0) } ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.generation == generation else { return }
                    if self.openings == nil { self.openings = openings }
                    if self.salt == nil { self.salt = salt }
                    then()
                }
            }
        }
    }

    private func save(_ openings: [Opening]) {
        guard let data = try? JSONEncoder().encode(openings) else { return }
        let file = fileURL
        queue.async { try? data.write(to: file, options: .atomic) }
    }

    /// The salt shared with the search predictor's files, created if there is none.
    nonisolated private static func readSalt(_ url: URL) -> UInt64 {
        func read() -> UInt64? {
            guard let data = try? Data(contentsOf: url), data.count == 8 else { return nil }
            return UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        }
        if let existing = read() { return existing }
        let value = UInt64.random(in: .min ... .max)
        let data = withUnsafeBytes(of: value.littleEndian) { Data($0) }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? data.write(to: url, options: .withoutOverwriting)) == nil, let existing = read() { return existing }
        return value
    }

    /// FNV-1a 64 over the salt and the URL, with a SplitMix finaliser.
    nonisolated static func key(_ url: URL, salt: UInt64) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        @inline(__always) func mix(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        withUnsafeBytes(of: salt.littleEndian) { for byte in $0 { mix(byte) } }
        mix(0x4E)   // "N": this file's keys
        for byte in url.absoluteString.utf8 { mix(byte) }
        hash ^= hash >> 30
        hash &*= 0xBF58_476D_1CE4_E5B9
        hash ^= hash >> 27
        hash &*= 0x94D0_49BB_1331_11EB
        return hash ^ (hash >> 31)
    }

    #if DEBUG
    /// Self-tests: openings as if recorded at `dates`.
    func setOpeningsForTesting(_ urls: [(URL, Date)]) {
        load { [weak self] in
            guard let self, let salt = self.salt else { return }
            self.openings = urls.map { url, date in
                self.known[Self.key(url, salt: salt)] = url
                return Opening(k: Self.key(url, salt: salt), t: date.timeIntervalSince1970)
            }
        }
    }
    #endif
}
