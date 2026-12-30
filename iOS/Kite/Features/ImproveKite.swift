import CryptoKit
import UIKit

/// "Help improve Kite" on iPhone and iPad (docs/telemetry.md), the Mac's client
/// (Sources/Kite/Features/ImproveKite/ImproveKite.swift) with this device's values. Opt-in:
/// nothing is sent until "Share Anonymous Telemetry" in Settings ▸ About Kite is on.
///
/// Once a day, as on the Mac and in its formats:
/// * `POST /v1/usage`: the report (versions, layout and mode, tab counts, preloading counters,
///   each net's header, `health`: HealthMonitor's counters). No URLs, sites, searches, typed
///   text or page content.
/// * `POST /v1/models/<name>`: each `.net` in `PredictFeature.directory` that changed (Net A,
///   `search.net`, is the Mac's file format, so phone and Mac nets can be averaged). Weights
///   only; never samples, journals, vocabularies, priors, stats or the salt.
/// * `POST /v1/samples/logs`: HealthMonitor's diagnostic events (zlib JSON). The Mac's mouse
///   samples have no iOS counterpart.
///
/// Consent is read again before every request. Every request names a random install id made
/// here and the platform (`X-Kite-Platform`: iOS or iPadOS), nothing else about the device or
/// its owner. "Delete Shared Data" erases everything received under the id and starts a new one.
@MainActor
final class ImproveKite {
    static let shared = ImproveKite(defaults: .standard, folder: PredictFeature.directory, endpoint: defaultEndpoint,
                                    health: .shared) { await send($0) }

    /// The Mac's single switch.
    nonisolated static let telemetryKey = "shareTelemetry"
    /// The Privacy Notice revision the switch was turned on under. The Mac's notice
    /// (`Onboarding.termsVersion`, Resources/Pages/terms.html): a newer notice that changes what is
    /// sent needs a new revision here, and sharing then waits until the user turns it on again.
    nonisolated static let noticeVersion = "2026-12-08"
    private nonisolated static let consentKey = "improve.noticeVersion"
    /// The two switches of earlier builds. They covered less than the switch does now, so they
    /// don't turn it on; they are only removed.
    nonisolated static let legacyKeys = ["shareUsageStats", "shareModels"]
    private nonisolated static let installKey = "improve.installID"
    private nonisolated static let lastUsageKey = "improve.lastUsageReport"
    private nonisolated static let sentModelsKey = "improve.sentModels"       // name → sha256
    private nonisolated static let sentModelTimesKey = "improve.sentModelTimes" // name → seconds since 1970

    /// The server's limits (server/telemetry MAX_MODEL_BYTES, MAX_SAMPLE_BYTES): a bigger file
    /// would be refused and, never marked sent, offered again every hour.
    nonisolated static let maxModelUploadBytes = 512 * 1024
    nonisolated static let maxSampleUploadBytes = 1_980_000  // Leave room for metadata in a D1 row.
    /// "Once a day", with slack so a report doesn't slip a day for being a few minutes early.
    nonisolated static let interval: TimeInterval = 23 * 3600

    /// The Mac's `KiteImproveURL` (Kite's telemetry Worker).
    nonisolated static let defaultEndpoint = URL(string: "https://kite-telemetry.clamnotes.workers.dev")!

    /// Sends one request; true when the server answered 200.
    typealias Transport = @Sendable (URLRequest) async -> Bool

    private let defaults: UserDefaults
    private let folder: URL
    private let endpoint: URL
    private let transport: Transport
    let health: HealthMonitor
    var now: () -> Date = Date.init
    private var started = false
    private var timer: Timer?
    private(set) var sending = false
    /// A "Delete Shared Data" request is on its way: nothing is sent under the old id meanwhile.
    private var deleting = false

    init(defaults: UserDefaults, folder: URL, endpoint: URL, health: HealthMonitor, transport: @escaping Transport) {
        self.defaults = defaults
        self.folder = folder
        self.endpoint = endpoint
        self.health = health
        self.transport = transport
        for key in Self.legacyKeys where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
    }

    // MARK: Consent

    /// The switch: on only when turned on under the current Privacy Notice.
    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.telemetryKey) && defaults.string(forKey: Self.consentKey) == Self.noticeVersion }
        set {
            defaults.set(newValue, forKey: Self.telemetryKey)
            if newValue { defaults.set(Self.noticeVersion, forKey: Self.consentKey) } else { defaults.removeObject(forKey: Self.consentKey) }
            consentChanged()
        }
    }

    /// Development builds report as the beta channel, App Store and TestFlight builds as stable.
    var channel: String {
        #if DEBUG
        "beta"
        #else
        "stable"
        #endif
    }

    /// "iOS" or "iPadOS": the report's `platform` and the `X-Kite-Platform` header.
    static var platform: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS" }

    // MARK: Schedule

    /// FeatureList. Interactive runs only: never unit tests, UI-test runs or benchmarks.
    /// Nothing happens before 90 s after launch.
    static func install() {
        guard !BrowserData.isUnitTestRun, !BrowserData.isUITestRun, !Bench.enabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { MainActor.assumeIsolated { shared.start() } }
        AppLifecycle.shared.onWillEnterForeground { shared.tick() }
    }

    private func start() {
        started = true
        if isEnabled { health.start() }
        tick()
        updateTimer()
    }

    /// An hourly check while sharing is on (iOS pauses it while Kite is in the background).
    private func updateTimer() {
        let wanted = started && isEnabled
        guard wanted != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard wanted else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            MainActor.assumeIsolated { ImproveKite.shared.tick() }
        }
        timer?.tolerance = 600
    }

    /// The switch changed: health counting starts or stops (and forgets), and an "on" sends
    /// soon instead of waiting for the hourly check.
    private func consentChanged() {
        NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
        updateTimer()
        guard started else { return }
        if isEnabled { health.start() } else { health.stop() }
        guard isEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.tick() }
    }

    func tick() {
        guard started, !sending, !deleting, isEnabled else { return }
        Task { await run() }
    }

    /// Sends what is due: the daily report and its logs, then each changed net. Consent is read
    /// again before every request, so a switch turned off meanwhile stops the rest.
    func run() async {
        guard !sending, !deleting, isEnabled else { return }
        sending = true
        defer { sending = false }
        let now = self.now().timeIntervalSince1970
        let folder = folder
        let nets = await Task.detached(priority: .utility) { Self.readNets(in: folder) }.value

        // 1. The daily report, 2. the diagnostic logs counted with it.
        if now - defaults.double(forKey: Self.lastUsageKey) > Self.interval,
           let body = try? JSONSerialization.data(withJSONObject: usageReport(nets: nets), options: [.sortedKeys]) {
            let logs = health.exportCompressedLogs()
            var request = makeRequest("v1/usage", method: "POST")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            if isEnabled, !deleting, await transport(request) {
                defaults.set(now, forKey: Self.lastUsageKey)
                var logsSent = logs == nil
                if let logs, logs.data.count <= Self.maxSampleUploadBytes, isEnabled, !deleting {
                    var request = makeRequest("v1/samples/logs", method: "POST")
                    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    request.setValue("zlib", forHTTPHeaderField: "X-Kite-Encoding")
                    request.setValue("{\"events\":\(logs.count),\"platform\":\"\(Self.platform)\"}", forHTTPHeaderField: "X-Kite-Meta")
                    request.httpBody = logs.data
                    logsSent = await transport(request)
                }
                if logsSent { health.reset() }
            }
        }

        // 3. Trained nets.
        let sent = defaults.dictionary(forKey: Self.sentModelsKey) as? [String: String] ?? [:]
        let times = defaults.dictionary(forKey: Self.sentModelTimesKey) as? [String: Double] ?? [:]
        for (net, sha) in Self.modelsDue(nets, sent: sent, times: times, now: now) {
            guard isEnabled, !deleting else { break }
            var request = makeRequest("v1/models/" + net.name, method: "POST")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(String(net.header.schema), forHTTPHeaderField: "X-Kite-Schema")
            var meta = net.header.meta
            meta["platform"] = Self.platform   // also in the stored meta, for servers from before X-Kite-Platform
            let metaJSON = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            request.setValue(metaJSON, forHTTPHeaderField: "X-Kite-Meta")
            request.httpBody = net.data
            guard await transport(request) else { continue }
            var shas = defaults.dictionary(forKey: Self.sentModelsKey) as? [String: String] ?? [:]
            var stamps = defaults.dictionary(forKey: Self.sentModelTimesKey) as? [String: Double] ?? [:]
            shas[net.name] = sha
            stamps[net.name] = now
            defaults.set(shas, forKey: Self.sentModelsKey)
            defaults.set(stamps, forKey: Self.sentModelTimesKey)
        }
    }

    /// The nets to upload now: within the server's size limit, not sent in the last day,
    /// and changed since they were last sent.
    nonisolated static func modelsDue(_ nets: [Net], sent: [String: String], times: [String: Double], now: Double) -> [(Net, String)] {
        nets.compactMap { net in
            guard net.data.count <= maxModelUploadBytes, now - (times[net.name] ?? 0) > interval else { return nil }
            let sha = SHA256.hash(data: net.data).map { String(format: "%02x", $0) }.joined()
            return sent[net.name] == sha ? nil : (net, sha)
        }
    }

    // MARK: Erasing

    var hasSharedData: Bool { defaults.string(forKey: Self.installKey) != nil }

    /// Settings ▸ About Kite ▸ Delete Shared Data: the server erases everything it got from this
    /// install; then a new id is made, so whatever is shared later isn't linked to it.
    func deleteSharedData(_ done: @escaping @MainActor (String?) -> Void) {
        guard let id = defaults.string(forKey: Self.installKey) else { done(nil); return }
        // An upload still on its way would store data under this id after the erase, where
        // nothing could delete it any more (the id is forgotten below).
        guard !sending, !deleting else { done("Kite is sending its daily report right now. Try again in a minute."); return }
        deleting = true
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/installs/" + id))
        request.httpMethod = "DELETE"
        request.setValue(id, forHTTPHeaderField: "X-Kite-Install")
        let transport = transport
        Task {
            let ok = await transport(request)
            deleting = false
            guard ok else { done("Kite couldn’t reach its server. Try again later."); return }
            for key in [Self.installKey, Self.lastUsageKey, Self.sentModelsKey, Self.sentModelTimesKey] {
                defaults.removeObject(forKey: key)
            }
            health.reset()
            done(nil)
        }
    }

    // MARK: Contents

    private var installID: String {
        if let id = defaults.string(forKey: Self.installKey) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.installKey)
        return id
    }

    /// The app version as the server's `X-Kite-Version` (`[0-9A-Za-z.+-]`). "+ios" keeps
    /// iPhone and iPad reports apart from the Mac's in the `app` column too (servers from before
    /// `X-Kite-Platform`).
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0") + "+ios"
    }

    private func makeRequest(_ path: String, method: String) -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue(installID, forHTTPHeaderField: "X-Kite-Install")
        request.setValue(Self.version, forHTTPHeaderField: "X-Kite-Version")
        request.setValue(channel, forHTTPHeaderField: "X-Kite-Channel")
        request.setValue(Self.platform, forHTTPHeaderField: "X-Kite-Platform")
        return request
    }

    /// The daily report, in the Mac's format (`v` 1, the same keys) with this device's values:
    /// `platform` and `iOS` (major.minor) where the Mac has `macOS`. Counters and settings
    /// only, never what was browsed.
    func usageReport(nets: [Net]) -> [String: Any] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        var tabs = 0, liveTabs = 0
        let stores = TabLifecycle.shared.allStores
        for store in stores {
            for tab in store.allTabs where !tab.isPrivate {
                tabs += 1
                if tab.hasWebView { liveTabs += 1 }
            }
        }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return [
            "v": 1,
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "platform": Self.platform,
            "iOS": "\(os.majorVersion).\(os.minorVersion)",
            "arch": arch,
            "ramGB": Int(ProcessInfo.processInfo.physicalMemory >> 30),
            "interface": pad ? "ipad" : Preferences.shared.addressBarAtBottom ? "iphone-bottom" : "iphone-top",
            "performanceMode": Preferences.shared.performanceMode.rawValue,
            "adBlocking": Preferences.shared.adBlocking,
            "windows": stores.count,
            "tabs": tabs,
            "liveTabs": liveTabs,
            // iOS has no Tier 1 compaction: a tab is live or asleep.
            "compactedTabs": 0,
            "predict": PredictFeature.stats,
            "nets": Dictionary(nets.map { ($0.name, $0.header.meta) }, uniquingKeysWith: { first, _ in first }),
            "health": health.summaryDictionary(),
        ]
    }

    // MARK: Nets on disk

    /// A TinyNet file's header (Sources/Kite/Predict/TinyNet.swift): format version, schema,
    /// layer sizes, sample count and extras (metrics).
    struct NetHeader: Sendable {
        static let magic: UInt32 = 0x4E4E_544B   // "KTNN" read as little-endian bytes
        static let formatVersion: UInt32 = 1
        static let maxExtras: UInt32 = 64

        let schema: UInt32
        let sizes: [Int]
        let samples: Int
        let extras: [String: Double]
        let bytes: Int

        var meta: [String: Any] { ["schema": Int(schema), "sizes": sizes, "samples": samples, "extras": extras, "bytes": bytes] }

        init?(_ bytes: Data) {
            let data = Data(bytes)   // indices from 0, also for a slice
            var offset = 0
            func u32() -> UInt32? {
                guard offset + 4 <= data.count else { return nil }
                defer { offset += 4 }
                return data.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
            }
            func u64() -> UInt64? {
                guard offset + 8 <= data.count else { return nil }
                defer { offset += 8 }
                return data.subdata(in: offset..<offset + 8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
            }
            guard u32() == Self.magic, u32() == Self.formatVersion, let schema = u32(),
                  let layers = u32(), layers > 0, layers <= 16 else { return nil }
            var sizes: [Int] = []
            for _ in 0..<layers { guard let size = u32() else { return nil }; sizes.append(Int(size)) }
            guard let samples = u64(), let count = u32(), count <= Self.maxExtras else { return nil }
            var extras: [String: Double] = [:]
            for _ in 0..<count {
                guard offset + 2 <= data.count else { return nil }
                let length = Int(data[offset]) | Int(data[offset + 1]) << 8
                offset += 2
                guard offset + length <= data.count,
                      let key = String(data: data.subdata(in: offset..<offset + length), encoding: .utf8) else { return nil }
                offset += length
                guard let bits = u32() else { return nil }
                let value = Float(bitPattern: bits)
                if value.isFinite { extras[key] = Double(value) }
            }
            self.schema = schema
            self.sizes = sizes
            self.samples = Int(clamping: samples)
            self.extras = extras
            self.bytes = data.count
        }
    }

    struct Net: Sendable {
        let name: String
        let data: Data
        let header: NetHeader
    }

    /// The prediction nets on disk: `*.net` only (never samples, journals, vocabularies, the salt
    /// or priors), without self-test files and files that aren't nets.
    nonisolated static func readNets(in folder: URL) -> [Net] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "net" && !$0.lastPathComponent.contains("selftest") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file), let header = NetHeader(data) else { return nil }
                return Net(name: file.deletingPathExtension().lastPathComponent, data: data, header: header)
            }
    }

    // MARK: Network

    private nonisolated static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    nonisolated static func send(_ request: URLRequest) async -> Bool {
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}
