import Foundation

/// Which rendering engine a page opens in (docs/chromium-engine.md).
///
/// - `webkit`: the default. Kite as it always was; Chromium is never loaded, even when installed.
/// - `automatic`: Chromium for every page, except sites that need Apple's FairPlay (protected streaming,
///   `EngineMode.streamingSites`) and sites the user put on WebKit.
/// - `chromium`: Chromium everywhere, except sites the user put on WebKit.
///
/// A mode other than WebKit needs the engine installed (Settings ▸ Browser engine downloads it) and takes
/// effect at the next launch: Chromium owns the app's run loop, so it starts before anything else.
enum EngineMode: String, CaseIterable, Sendable {
    case webkit, automatic, chromium

    static let defaultsKey = "engineMode"
    static let siteRulesKey = "engineSiteRules"

    /// The mode the user chose (may differ from `EngineMode.running` until a relaunch).
    static var chosen: EngineMode {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(EngineMode.init(rawValue:)) ?? .webkit }
        set {
            guard newValue != chosen else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// The mode this process runs in, fixed at launch: `.webkit` whenever Chromium didn't start
    /// (not installed, refused, crashed at its last two starts, or a test run that didn't ask for it).
    nonisolated(unsafe) static var running: EngineMode = .webkit

    static let didChange = Notification.Name("KiteEngineModeDidChange")

    enum Engine: String, Sendable { case webkit, chromium }

    /// Sites (registrable domains) that play DRM-protected video or music; Chromium here has no Widevine,
    /// WebKit plays them with FairPlay exactly like Safari (docs/streaming.md).
    static let streamingSites: Set<String> = [
        "netflix.com", "disneyplus.com", "max.com", "hbomax.com", "primevideo.com",
        "hulu.com", "peacocktv.com", "paramountplus.com", "crunchyroll.com", "hotstar.com",
        "jiohotstar.com", "tv.apple.com", "music.apple.com", "spotify.com", "tidal.com",
        "deezer.com", "music.amazon.com", "skyshowtime.com", "canalplus.com", "dazn.com", "mubi.com",
        "starplus.com", "videoland.com", "viaplay.com", "nowtv.com", "britbox.com", "curiositystream.com",
        "audible.com", "hbogo.eu", "hbomax.hu", "rtlplay.hu", "mdc.hu", "tv2play.hu", "cinemax.com",
    ]

    /// Per-site choices from Settings or a tab's menu: registrable domain → engine.
    static var siteRules: [String: Engine] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: siteRulesKey) as? [String: String] ?? [:]
            return raw.compactMapValues(Engine.init(rawValue:))
        }
        set {
            UserDefaults.standard.set(newValue.mapValues(\.rawValue), forKey: siteRulesKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// The engine `url` opens in under the running mode. Internal pages (kite:, file:, data:, about:)
    /// always stay on WebKit: they talk to Kite through WebKit's message handlers.
    static func engine(for url: URL?, isPrivate: Bool = false) -> Engine {
        guard running != .webkit else { return .webkit }
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return url == nil || url?.absoluteString == "about:blank" ? .chromium : .webkit
        }
        if let rule = rule(for: host) { return rule }
        if running == .automatic, isStreaming(host) { return .webkit }
        return .chromium
    }

    static func rule(for host: String) -> Engine? {
        let rules = siteRules
        guard !rules.isEmpty else { return nil }
        return suffixes(of: host).lazy.compactMap { rules[$0] }.first
    }

    static func isStreaming(_ host: String) -> Bool {
        suffixes(of: host).contains { streamingSites.contains($0) }
    }

    /// "a.b.example.com" → ["a.b.example.com", "b.example.com", "example.com", "com"]
    static func suffixes(of host: String) -> [String] {
        var parts = host.split(separator: ".").map(String.init)
        var out: [String] = []
        while !parts.isEmpty { out.append(parts.joined(separator: ".")); parts.removeFirst() }
        return out
    }
}
