import Foundation
import CryptoKit
import AppKit

/// "Help improve Kite" (docs/telemetry.md): one single switch. Setup's last page shows it on and
/// stores it when the user finishes there; until then, and without setup, it is off. Settings ▸
/// About turns it off at any time; included on the beta channel.
///
/// Uploads once every 24 hours whenever Kite is active (regardless of power or performance mode):
/// * `POST /v1/usage`: anonymous usage & health report (versions, layout/mode, tab counts,
///   preload stats, freeze/hitch/crash/compaction counters, model metrics). Never URLs, sites,
///   searches, typed text, or personal data.
/// * `POST /v1/models/<name>`: changed `.net` prediction models in `Predict.directory`.
/// * `POST /v1/samples/<name>`: the anonymized kinematic training rows (`pointer`, `links`)
///   stored since the last upload, compressed, and non-personal diagnostic logs (`logs`). Pure numbers / fixed tags only.
///
/// Every request names a random install id made here, nothing else about the Mac or its
/// owner. "Delete shared data" erases everything received under it and starts a new id.
@MainActor
final class ImproveKite {
    static let shared = ImproveKite()

    /// Unified single preference key.
    nonisolated static let telemetryKey = "shareTelemetry"
    /// Legacy keys migrated once into `telemetryKey`.
    nonisolated static let legacyUsageKey = "shareUsageStats"
    nonisolated static let legacyModelsKey = "shareModels"

    private nonisolated static let installKey = "improve.installID"
    private nonisolated static let lastUsageKey = "improve.lastUsageReport"
    private nonisolated static let sentModelsKey = "improve.sentModels"       // name → sha256
    private nonisolated static let sentModelTimesKey = "improve.sentModelTimes" // name → seconds since 1970
    private nonisolated static let sentSamplesKey = "improve.sentSamples"     // name → sha256, until Dec 30 (whole files)
    private nonisolated static let sentSampleRowsKey = "improve.sentSampleRows" // name → rows ever stored that were sent
    private nonisolated static let sentSampleTimesKey = "improve.sentSampleTimes" // name → seconds since 1970

    /// The server's limits (server/telemetry/src/index.js).
    nonisolated static let maxModelUploadBytes = 512 * 1024
    nonisolated static let maxSampleUploadBytes = 1_980_000  // Leave room for metadata in a D1 row.

    static let endpoint: URL? = (Bundle.main.object(forInfoDictionaryKey: "KiteImproveURL") as? String)
        .flatMap { URL(string: $0) }.flatMap { $0.scheme == "https" ? $0 : nil }

    private let defaults: UserDefaults
    private var started = false
    private var timer: Timer?
    private var sending = false
    /// A "Delete shared data" request is on its way: nothing is sent under the old id meanwhile.
    private var deleting = false
    private var promptShownThisLaunch = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        migrateLegacyKeys()
    }

    /// Migrates pre-unification `shareUsageStats` / `shareModels` into the single `shareTelemetry` switch.
    private func migrateLegacyKeys() {
        guard defaults.object(forKey: Self.telemetryKey) == nil else { return }
        if defaults.object(forKey: Self.legacyUsageKey) != nil || defaults.object(forKey: Self.legacyModelsKey) != nil {
            let wasOn = defaults.bool(forKey: Self.legacyUsageKey) || defaults.bool(forKey: Self.legacyModelsKey)
            defaults.set(wasOn, forKey: Self.telemetryKey)
        }
    }

    // MARK: Consent

    /// The user's own toggle choice (Settings ▸ About and Onboarding).
    var telemetryChoice: Bool {
        get { defaults.bool(forKey: Self.telemetryKey) }
        set {
            defaults.set(newValue, forKey: Self.telemetryKey)
            // Keep legacy keys in sync for any older tooling reading UserDefaults.
            defaults.set(newValue, forKey: Self.legacyUsageKey)
            defaults.set(newValue, forKey: Self.legacyModelsKey)
            // Changing the unified switch after reviewing satisfies the updated notice.
            if defaults.string(forKey: "acceptedTermsVersion") != nil {
                defaults.set(Onboarding.termsVersion, forKey: "acceptedTermsVersion")
            }
            consentChanged()
        }
    }

    /// Effective telemetry state: on when the user enabled it or joined the beta channel.
    var isEnabled: Bool { telemetryChoice || defaults.bool(forKey: UpdaterController.betaUpdatesKey) }

    /// Backward-compatible aliases pointing to the unified switch.
    var sharesUsage: Bool {
        get { isEnabled }
        set { telemetryChoice = newValue }
    }
    var modelsChoice: Bool {
        get { telemetryChoice }
        set { telemetryChoice = newValue }
    }
    var sharesModels: Bool { isEnabled }

    var channel: String { defaults.bool(forKey: UpdaterController.betaUpdatesKey) ? "beta" : "stable" }

    /// True for an existing user who accepted an earlier terms/privacy revision AND already
    /// sends telemetry/models — we pause the expanded upload and show the update popup first.
    var needsPrivacyUpdateConsent: Bool {
        guard isEnabled else { return false }
        guard let accepted = defaults.string(forKey: "acceptedTermsVersion"), !accepted.isEmpty else { return false }
        return accepted != Onboarding.termsVersion
    }

    /// Records acceptance of the current Privacy Notice from the update popup or review sheet.
    func acceptUpdatedPrivacyNotice(keepTelemetryOn: Bool) {
        defaults.set(Onboarding.termsVersion, forKey: "acceptedTermsVersion")
        if !keepTelemetryOn {
            defaults.set(false, forKey: Self.telemetryKey)
            defaults.set(false, forKey: Self.legacyUsageKey)
            defaults.set(false, forKey: Self.legacyModelsKey)
        } else {
            defaults.set(true, forKey: Self.telemetryKey)
            defaults.set(true, forKey: Self.legacyUsageKey)
            defaults.set(true, forKey: Self.legacyModelsKey)
            consentChanged()
        }
    }

    /// A switch went on: send soon instead of waiting for the hourly check.
    func consentChanged() {
        NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        guard started, isEnabled, !needsPrivacyUpdateConsent else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.tick() }
    }

    // MARK: Privacy Update Popup (existing telemetry users)

    /// Shown once on launch when an existing user who already opted in to telemetry/models
    /// updates to a release with a newer Privacy Notice (`Onboarding.termsVersion`).
    /// Right button (blue default): Agree (accepts and starts sending everything).
    /// Left button (grey): Review (opens Settings with the Privacy Notice in front and the single switch).
    func presentPrivacyUpdateIfNeeded() {
        guard !promptShownThisLaunch, !AppDelegate.isBackground, !Bench.enabled, !AppPaths.isOverridden,
              needsPrivacyUpdateConsent else { return }
        promptShownThisLaunch = true
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "We’ve updated Kite’s Privacy Notice"
        alert.informativeText = "Kite now combines optional anonymous telemetry into one setting: app usage counters, performance and diagnostic logs (freezes, frame drops, crashes), trained prediction models, and anonymized in-app mouse movement data. It never includes your browsing history, URLs, searches, or personal data."
        // First button = right, blue default; second button = left, grey.
        let agree = alert.addButton(withTitle: "Agree")
        agree.keyEquivalent = "\r"
        let review = alert.addButton(withTitle: "Review")
        review.keyEquivalent = ""
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn {
                self.acceptUpdatedPrivacyNotice(keepTelemetryOn: true)
            } else {
                // Opens Settings ▸ About with the Privacy Notice right in front + single toggle.
                let front = (NSApp.delegate as? AppDelegate)?.windows.first { !$0.model.isPrivate }
                Settings.openPrivacyReview(from: front)
            }
        }
        if let window = (NSApp.delegate as? AppDelegate)?.windows.first(where: { !$0.model.isPrivate })?.window {
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { handle(response) }
            }
        } else {
            handle(alert.runModal())
        }
    }

    // MARK: Schedule

    /// Interactive launches only (never self-tests, headless agent runs or benchmarks).
    func start() {
        #if DEBUG
        // Load tests of a background test launch: the freeze watchdog alone, nothing is ever sent.
        if AppDelegate.isBackground, LaunchArguments.bool("KiteFreezeWatch") { HealthMonitor.shared.start() }
        #endif
        guard !started, !AppDelegate.isBackground, !Bench.enabled else { return }
        started = true
        HealthMonitor.shared.start()
        // Show privacy-update popup after the first browser window settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.presentPrivacyUpdateIfNeeded()
        }
        guard Self.endpoint != nil else { return }
        // Upload once a day whenever Kite is active, regardless of power/performance mode.
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in self?.tick() }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = 600
    }

    func tick() {
        guard !sending, !deleting, let endpoint = Self.endpoint, isEnabled, !needsPrivacyUpdateConsent else { return }
        let now = Date().timeIntervalSince1970
        let usageDue = now - defaults.double(forKey: Self.lastUsageKey) > 23 * 3600
        let report = usageDue ? usageReport() : nil
        let logsBatch = usageDue ? HealthMonitor.shared.exportCompressedLogs() : nil
        let sentModels = defaults.dictionary(forKey: Self.sentModelsKey) as? [String: String] ?? [:]
        let modelTimes = defaults.dictionary(forKey: Self.sentModelTimesKey) as? [String: Double] ?? [:]
        let sentRows = defaults.dictionary(forKey: Self.sentSampleRowsKey) as? [String: Int] ?? [:]
        let sentWhole = defaults.dictionary(forKey: Self.sentSamplesKey) as? [String: String] ?? [:]
        let sampleTimes = defaults.dictionary(forKey: Self.sentSampleTimesKey) as? [String: Double] ?? [:]
        let headers = ["X-Kite-Install": installID, "X-Kite-Version": Self.version, "X-Kite-Channel": channel]
        let folder = Predict.directory
        sending = true
        Task.detached(priority: .utility) {
            var usageSent = false
            var logsSent = false
            var newModels: [String: (sha: String, time: Double)] = [:]
            var newSamples: [String: (rows: Int, done: Bool)] = [:]

            // 1. Daily usage & health report.
            if let report, let body = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
               await MainActor.run(body: { ImproveKite.shared.isEnabled && !ImproveKite.shared.needsPrivacyUpdateConsent }) {
                usageSent = await Self.post(endpoint.appendingPathComponent("v1/usage"), body: body,
                                            headers: headers.merging(["Content-Type": "application/json"]) { $1 })
            }

            // 2. Trained prediction models (*.net).
            for file in Self.modelFiles(in: folder) {
                let name = file.deletingPathExtension().lastPathComponent
                guard now - (modelTimes[name] ?? 0) > 23 * 3600,
                      let data = try? Data(contentsOf: file), data.count <= Self.maxModelUploadBytes,
                      let header = Self.header(of: data) else { continue }
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard sentModels[name] != sha else { continue }
                let meta = (try? JSONSerialization.data(withJSONObject: header.meta, options: [.sortedKeys]))
                    .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                var extra = headers
                extra["Content-Type"] = "application/octet-stream"
                extra["X-Kite-Schema"] = String(header.schema)
                extra["X-Kite-Meta"] = meta
                guard await MainActor.run(body: { ImproveKite.shared.isEnabled }) else { break }
                if await Self.post(endpoint.appendingPathComponent("v1/models/" + name), body: data, headers: extra) {
                    newModels[name] = (sha, now)
                }
            }

            // 3. Anonymized in-app mouse & link kinematic samples: the rows new since the last upload (compressed, daily).
            for file in Self.sampleFiles(in: folder) {
                let name = file.deletingPathExtension().lastPathComponent
                guard now - (sampleTimes[name] ?? 0) > 23 * 3600,
                      let raw = try? Data(contentsOf: file),
                      let (batches, total) = Self.sampleBatches(raw, sent: sentRows[name], sentWhole: sentWhole[name] != nil) else { continue }
                newSamples[name] = (sentRows[name] ?? 0, false)
                var complete = true
                for batch in batches {
                    var extra = headers
                    extra["Content-Type"] = "application/octet-stream"
                    extra["X-Kite-Encoding"] = batch.encoding
                    extra["X-Kite-Meta"] = batch.meta
                    guard batch.body.count <= Self.maxSampleUploadBytes, await MainActor.run(body: { ImproveKite.shared.isEnabled }),
                          await Self.post(endpoint.appendingPathComponent("v1/samples/" + name), body: batch.body, headers: extra) else {
                        complete = false   // the rest goes with the next check
                        break
                    }
                    newSamples[name] = (batch.upTo, false)
                }
                if complete { newSamples[name] = (total, true) }
            }

            // 4. Non-personal diagnostic logs (freezes, frame hitches, crashes, compaction).
            if let logsBatch, logsBatch.data.count <= Self.maxSampleUploadBytes,
               await MainActor.run(body: { ImproveKite.shared.isEnabled }) {
                var extra = headers
                extra["Content-Type"] = "application/octet-stream"
                extra["X-Kite-Encoding"] = "zlib"
                extra["X-Kite-Meta"] = "{\"events\":\(logsBatch.count)}"
                logsSent = await Self.post(endpoint.appendingPathComponent("v1/samples/logs"), body: logsBatch.data, headers: extra)
            }

            let usageDone = usageSent, logsDone = logsSent, modelsNow = newModels, samplesNow = newSamples
            await MainActor.run {
                let me = ImproveKite.shared
                me.sending = false
                if usageDone {
                    me.defaults.set(now, forKey: Self.lastUsageKey)
                    if logsDone || logsBatch == nil { HealthMonitor.shared.resetAfterUpload() }
                }
                if !modelsNow.isEmpty {
                    var shas = me.defaults.dictionary(forKey: Self.sentModelsKey) as? [String: String] ?? [:]
                    var stamps = me.defaults.dictionary(forKey: Self.sentModelTimesKey) as? [String: Double] ?? [:]
                    for (name, entry) in modelsNow { shas[name] = entry.sha; stamps[name] = entry.time }
                    me.defaults.set(shas, forKey: Self.sentModelsKey)
                    me.defaults.set(stamps, forKey: Self.sentModelTimesKey)
                }
                if !samplesNow.isEmpty {
                    var rows = me.defaults.dictionary(forKey: Self.sentSampleRowsKey) as? [String: Int] ?? [:]
                    var stamps = me.defaults.dictionary(forKey: Self.sentSampleTimesKey) as? [String: Double] ?? [:]
                    for (name, entry) in samplesNow {
                        if entry.done || entry.rows > 0 { rows[name] = entry.rows }
                        if entry.done { stamps[name] = now }
                    }
                    me.defaults.set(rows, forKey: Self.sentSampleRowsKey)
                    me.defaults.set(stamps, forKey: Self.sentSampleTimesKey)
                }
            }
        }
    }

    // MARK: Erasing

    /// Settings ▸ About ▸ Delete shared data: the server erases everything it got from this
    /// install; then a new id is made, so whatever is shared later isn't linked to it.
    func deleteSharedData(_ done: @escaping @MainActor (String?) -> Void) {
        guard let endpoint = Self.endpoint else { done("Kite has no server for this."); return }
        guard let id = defaults.string(forKey: Self.installKey) else { done(nil); return }
        // An upload still on its way would store data under this id after the erase, where
        // nothing could delete it any more (the id is forgotten below).
        guard !sending, !deleting else { done("Kite is sending its daily report right now. Try again in a minute."); return }
        deleting = true
        let url = endpoint.appendingPathComponent("v1/installs/" + id)
        Task.detached(priority: .userInitiated) {
            let ok = await Self.send(url, method: "DELETE", body: nil, headers: ["X-Kite-Install": id])
            await MainActor.run {
                let me = ImproveKite.shared
                me.deleting = false
                guard ok else { done("Kite couldn’t reach its server. Try again later."); return }
                for key in [Self.installKey, Self.lastUsageKey, Self.sentModelsKey, Self.sentModelTimesKey,
                            Self.sentSamplesKey, Self.sentSampleRowsKey, Self.sentSampleTimesKey] {
                    me.defaults.removeObject(forKey: key)
                }
                HealthMonitor.shared.resetAfterUpload()
                done(nil)
            }
        }
    }

    var hasSharedData: Bool { defaults.string(forKey: Self.installKey) != nil }

    // MARK: Contents

    private var installID: String {
        if let id = defaults.string(forKey: Self.installKey) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.installKey)
        return id
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// The daily report. Counters, health metrics, and settings only — never what was browsed.
    func usageReport() -> [String: Any] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var tabs = 0, liveTabs = 0, compactedTabs = 0, windows = 0
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            windows += 1
            for tab in controller.model.allTabs {
                tabs += 1
                if tab.isLive { liveTabs += 1 }
                if tab.isCompacted { compactedTabs += 1 }
            }
        }
        var nets: [String: Any] = [:]
        for file in Self.modelFiles(in: Predict.directory) {
            guard let data = try? Data(contentsOf: file), let header = Self.header(of: data) else { continue }
            nets[file.deletingPathExtension().lastPathComponent] = header.meta
        }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return [
            "v": 1,
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "macOS": "\(os.majorVersion).\(os.minorVersion)",
            "arch": arch,
            "ramGB": Int(ProcessInfo.processInfo.physicalMemory >> 30),
            "interface": Preferences.shared.interface.rawValue,
            "performanceMode": Preferences.shared.performanceMode.rawValue,
            "adBlocking": Preferences.shared.adBlocking,
            "windows": windows,
            "tabs": tabs,
            "liveTabs": liveTabs,
            "compactedTabs": compactedTabs,
            "predict": Predict.stats,
            "nets": nets,
            "health": HealthMonitor.shared.summaryDictionary(),
        ]
    }

    /// The prediction nets on disk (`*.net`; never journals, vocabularies, salts or priors).
    nonisolated static func modelFiles(in folder: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "net" && !$0.lastPathComponent.contains("selftest") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The sample files were deleted (`Predict.forget`): their rows count from 0 again.
    static func samplesForgotten() {
        for key in [sentSamplesKey, sentSampleRowsKey] { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Rows per upload: about 1 MB compressed.
    nonisolated static let rowsPerUpload = 8_000

    struct SampleBatch {
        /// Float32 rows, little-endian, oldest first, zlib-compressed when that is smaller.
        let body: Data
        let encoding: String
        let meta: String
        /// Rows ever stored once this batch has arrived.
        let upTo: Int
    }

    /// The rows of a sample file (`raw`) the server doesn't have, cut into uploads, and the
    /// file's total. `sent`: rows ever stored that were sent; nil with `sentWhole`: an earlier
    /// version sent the whole file, so only what comes from now on is new. Nil: not a sample file.
    nonisolated static func sampleBatches(_ raw: Data, sent: Int?, sentWhole: Bool) -> (batches: [SampleBatch], total: Int)? {
        guard let stored = SampleStore.rows(in: raw, after: sent ?? 0) else { return nil }
        if sent == nil, sentWhole { return ([], stored.total) }
        let starts = stride(from: 0, to: stored.rows.count, by: rowsPerUpload)
        return (starts.map { start in
            let end = min(start + rowsPerUpload, stored.rows.count)
            let rows = stored.rows[start..<end].reduce(into: Data()) { $0.append($1) }
            let packed = (try? (rows as NSData).compressed(using: .zlib) as Data) ?? rows
            let zipped = packed.count < rows.count
            return SampleBatch(body: zipped ? packed : rows, encoding: zipped ? "zlib" : "raw",
                               meta: "{\"format\":\"rows\",\"rawBytes\":\(rows.count),\"rows\":\(end - start),\"width\":\(stored.width),\"from\":\(stored.first + start)}",
                               upTo: end == stored.rows.count ? stored.total : stored.first + end)
        }, stored.total)
    }

    /// Strictly anonymized kinematic sample files (`pointer.samples`, `links.samples` — pure float
    /// geometry/velocity vectors + binary click labels; never URLs, text, journals, or salts).
    nonisolated static func sampleFiles(in folder: URL) -> [URL] {
        let allowed: Set<String> = ["pointer.samples", "links.samples"]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { allowed.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Schema version, layer sizes, sample count and extras (metrics) from a TinyNet file header.
    nonisolated static func header(of data: Data) -> (schema: UInt32, meta: [String: Any])? {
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
        guard u32() == TinyNet.magic, u32() == TinyNet.formatVersion, let schema = u32(),
              let layers = u32(), layers > 0, layers <= 16 else { return nil }
        var sizes: [Int] = []
        for _ in 0..<layers { guard let size = u32() else { return nil }; sizes.append(Int(size)) }
        guard let samples = u64(), let count = u32(), count <= UInt32(TinyNet.maxExtras) else { return nil }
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
        return (schema, ["schema": Int(schema), "sizes": sizes, "samples": Int(clamping: samples), "extras": extras, "bytes": data.count])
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

    private nonisolated static func post(_ url: URL, body: Data, headers: [String: String]) async -> Bool {
        await send(url, method: "POST", body: body, headers: headers)
    }

    private nonisolated static func send(_ url: URL, method: String, body: Data?, headers: [String: String]) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}
