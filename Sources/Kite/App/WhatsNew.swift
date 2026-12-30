import Foundation

/// Settings ▸ What's new: the release notes bundled with the app (Resources/whats-new.json,
/// newest first, one entry per version), so they show offline. The first launch of a new
/// version marks its notes as unseen once (a dot on What's new in the settings navigation) until
/// the user opens them. `scripts/publish-release.sh` refuses a version without an entry.
@MainActor
enum WhatsNew {
    struct Release: Equatable {
        let version: String
        let date: String
        /// The biggest changes, each with a title and a line of its own, shown above the notes.
        var highlights: [[String: String]] = []
        let notes: [String]
    }

    /// The version whose notes the user has seen (or, on a new install, the one it started with).
    static let seenKey = "whatsNewSeenVersion"

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// The bundled notes; a test can point it at another file.
    static var fileURL: URL? = Bundle.main.url(forResource: "whats-new", withExtension: "json")

    private static var cache: (url: URL, releases: [Release])?

    static var releases: [Release] {
        guard let url = fileURL else { return [] }
        if let cache, cache.url == url { return cache.releases }
        let parsed = (try? Data(contentsOf: url)).map(parse) ?? []
        cache = (url, parsed)
        return parsed
    }

    /// `{"releases": [{"version": "1.1.0", "date": "2026-12-21", "highlights": [{"title": "…", "text": "…"}],
    /// "notes": ["…"]}]}`, the most important first; entries without a version or notes are skipped.
    static func parse(_ data: Data) -> [Release] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["releases"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let version = item["version"] as? String, !version.isEmpty,
                  let notes = item["notes"] as? [String], !notes.isEmpty else { return nil }
            return Release(version: version, date: item["date"] as? String ?? "",
                           highlights: item["highlights"] as? [[String: String]] ?? [], notes: notes)
        }
    }

    /// At launch, before setup runs: a new install has nothing to catch up on, so it starts as
    /// seen. Someone who used Kite before this version (setup done or terms accepted) keeps the
    /// key unset or older, which marks this version's notes.
    static func noteLaunch(_ defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: seenKey) == nil else { return }
        let usedBefore = defaults.string(forKey: "acceptedTermsVersion") != nil
            || defaults.integer(forKey: Onboarding.completedKey) > 0 || defaults.integer(forKey: Onboarding.dismissedKey) > 0
        if !usedBefore { defaults.set(currentVersion, forKey: seenKey) }
    }

    /// The version whose notes wait to be seen, or nil.
    static func unseen(_ defaults: UserDefaults = .standard) -> String? {
        let current = currentVersion
        guard !current.isEmpty, defaults.string(forKey: seenKey) != current,
              releases.contains(where: { $0.version == current }) else { return nil }
        return current
    }

    /// The user opened What's new.
    static func markSeen(_ defaults: UserDefaults = .standard) {
        defaults.set(currentVersion, forKey: seenKey)
    }

    /// For `settings.get`.
    static func json() -> [String: Any] {
        ["releases": releases.map { ["version": $0.version, "date": $0.date, "highlights": $0.highlights, "notes": $0.notes] as [String: Any] },
         "unseen": unseen() ?? "", "current": currentVersion]
    }
}
