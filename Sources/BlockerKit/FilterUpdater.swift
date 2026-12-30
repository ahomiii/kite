import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// One online filter list and the component it belongs to.
struct FilterList: Sendable {
    let id: String
    let name: String
    let url: URL
    /// `ads` (always on) or `cookies` (cookie-consent notices, a setting). All lists
    /// of a component are converted together, so their exceptions reach each other.
    var component = FilterCatalog.ads
    /// AdGuard and uBlock Origin lists may use trusted scriptlets; others may not.
    var trusted = true
    /// Only the rules that refuse cookie consent (`CookieRejectFilter`): uBlock Origin's cookie list.
    var rejectOnly = false
    /// A list of plain host blocks: subdomains of hosts it or another list blocks are left out
    /// (`RuleBuilder.minimizedHosts`): AdGuard's CNAME-cloaked trackers.
    var minimizeHosts = false

    /// Whether a download of this list may bring trusted scriptlet calls the app did not ship
    /// (`RulePins.acceptsDownloadedScriptlet`): a trusted list from its project's own https
    /// host (`FilterCatalog.scriptletHosts`). Raw JS is never taken from a download.
    var updatesTrustedScriptlets: Bool {
        trusted && url.scheme == "https" && FilterCatalog.scriptletHosts.contains(url.host?.lowercased() ?? "")
    }
}

/// What Brave Shields uses by default: EasyList (inside AdGuard Base), EasyPrivacy,
/// uBlock Origin's filters (ads, privacy, badware, quick fixes, unbreak), Peter
/// Lowe's list, Brave's first-party list, the regional Hungarian list, and EasyList
/// Cookie for cookie notices.
/// AdGuard's Safari builds (`filters.adtidy.org/extension/safari`) are used where
/// they exist: they are preprocessed for WebKit.
enum FilterCatalog {
    static let ads = "ads"
    static let cookies = "cookies"
    /// AdGuard's CNAME-cloaked trackers: converted with the ads lists (their exceptions apply), compiled
    /// and attached only while the setting is on (`ContentBlocker.blocksCloakedTrackers`, off by default:
    /// ~50 MB per page process and ~4 s more on a first launch, no measured benefit).
    static let cname = "cname"
    static let components = [ads, cookies]

    static let lists: [FilterList] = [
        FilterList(id: "adguard-base", name: "AdGuard Base (EasyList + AdGuard English)",
                   url: URL(string: "https://filters.adtidy.org/extension/safari/filters/2.txt")!),
        FilterList(id: "easyprivacy", name: "EasyPrivacy",
                   url: URL(string: "https://filters.adtidy.org/extension/safari/filters/118.txt")!, trusted: false),
        FilterList(id: "ublock-filters", name: "uBlock filters – Ads",
                   url: URL(string: "https://ublockorigin.github.io/uAssets/filters/filters.txt")!),
        FilterList(id: "ublock-privacy", name: "uBlock filters – Privacy",
                   url: URL(string: "https://ublockorigin.github.io/uAssets/filters/privacy.txt")!),
        FilterList(id: "ublock-badware", name: "uBlock filters – Badware risks",
                   url: URL(string: "https://ublockorigin.github.io/uAssets/filters/badware.txt")!),
        FilterList(id: "ublock-quick-fixes", name: "uBlock filters – Quick fixes",
                   url: URL(string: "https://ublockorigin.github.io/uAssets/filters/quick-fixes.txt")!),
        FilterList(id: "ublock-unbreak", name: "uBlock filters – Unbreak",
                   url: URL(string: "https://ublockorigin.github.io/uAssets/filters/unbreak.txt")!),
        FilterList(id: "peter-lowe", name: "Peter Lowe’s Ad and tracking server list",
                   url: URL(string: "https://filters.adtidy.org/extension/safari/filters/204.txt")!, trusted: false),
        // Brave's own first-party ad rules (MPL-2.0; part of Brave Shields' defaults): sites'
        // own ad slots and paths, which the third-party lists leave alone.
        FilterList(id: "brave-firstparty", name: "Brave First Party Adblock Filters",
                   url: URL(string: "https://raw.githubusercontent.com/brave/adblock-lists/master/brave-lists/brave-firstparty.txt")!,
                   trusted: false),
        FilterList(id: "hufilter", name: "Hufilter",
                   url: URL(string: "https://raw.githubusercontent.com/hufilter/hufilter/gh-pages/hufilter-adguard.txt")!,
                   trusted: false),
        // First-party subdomains that are aliases (CNAME) of trackers (`metrics.example.com` → Adobe, Eulerian, …):
        // what Brave's CNAME uncloaking catches with a DNS lookup per request, as a static list (MIT).
        FilterList(id: "adguard-cname", name: "AdGuard CNAME-cloaked trackers",
                   url: URL(string: "https://raw.githubusercontent.com/AdguardTeam/cname-trackers/master/data/combined_disguised_trackers.txt")!,
                   trusted: false, minimizeHosts: true),
        FilterList(id: "easylist-cookie", name: "EasyList Cookie List",
                   url: URL(string: "https://filters.adtidy.org/extension/safari/filters/241.txt")!,
                   component: cookies, trusted: false),
        // uBlock Origin's cookie list (Brave's default next to EasyList Cookie), only its rules that refuse consent:
        // reject / necessary-only clicks and stored refusals (`CookieRejectFilter`). Never an "accept".
        FilterList(id: "ublock-cookies", name: "uBlock filters – Cookie Notices (refusals only)",
                   url: URL(string: "https://ublockorigin.github.io/uAssets/filters/annoyances-cookies.txt")!,
                   component: cookies, rejectOnly: true),
    ]

    /// The hosts whose lists may bring new trusted scriptlet calls with an update, as uBlock
    /// Origin trusts its own lists (`trustedListPrefixes: ublock-`) and AdGuard its own filters:
    /// AdGuard's filter server and uBlock Origin's GitHub Pages. Compiled in; a redirect or
    /// `!#include` cannot leave the list's https host (`SecureRedirects`, `expandIncludes`).
    static let scriptletHosts: Set<String> = ["filters.adtidy.org", "ublockorigin.github.io"]

    static func lists(in component: String) -> [FilterList] { lists.filter { $0.component == component } }
}

/// Port of ClamBlock's `FilterUpdater`: conditional downloads (ETag /
/// Last-Modified), `!#include` expansion and `!#if` preprocessing, conversion
/// with AdGuard's `ContentBlockerConverter` (`RuleBuilder`). Outputs are
/// LZFSE-compressed under `BlockerKit/Lists/` and described by the returned
/// `ActiveRules`; the caller compiles and swaps them in. Never runs on the launch path.
struct FilterUpdater: Sendable {
    /// Hourly checks (`ContentBlocker.Options.updateInterval`): a scheduled check skips
    /// only when the last one finished less than 40 minutes ago, or one was started
    /// less than 10 minutes ago. Unchanged lists cost a conditional GET each (304);
    /// only a component whose lists changed is converted and compiled again.
    static let minimumInterval: TimeInterval = 40 * 60
    static let retryInterval: TimeInterval = 10 * 60
    /// Bump when the conversion changes, so existing downloads are converted again.
    /// 2: components (ads + cookies), one conversion per component, sharded lists.
    /// 3: generic element hiding outside WebKit's lists (`GenericCosmetics`).
    /// 4: uBlock Origin syntax adapted before conversion (`UblockSyntax`).
    /// 5: `$denyallow` groups converted on their own, at the top of the list (`RuleBuilder.denyallowPrefix`).
    /// 6: `$redirect` stand-ins and `$removeparam` as WebKit `redirect` rules (`RedirectRules`).
    /// 7: uBlock Origin's own scriptlets for its rules (`ubo:<name>`), one request rewriter on YouTube.
    /// 8: trusted scriptlet calls from AdGuard's and uBO's own lists as written.
    /// 9: partitioned lists (`PartitionedRules`), the CNAME list in a component of its own.
    /// 10: Kite's own stand-ins where the lists block a library anyway (`RedirectRules.kiteRules`), uBO's `optimizely.js`.
    static let format = 10

    enum Outcome: Sendable {
        case notDue, busy, unchanged
        case changed(ActiveRules)
        case failed(String)
    }

    struct Validators: Codable, Sendable {
        var etag: String?
        var lastModified: String?
        /// The host that served the saved copy (after redirects).
        var host: String?
    }

    struct ListState: Codable, Sendable {
        var etag: String?
        var lastModified: String?
        var parts: [String: Validators]?
        var fetched: Date?
        var sha256: String?
        var error: String?
        /// The host that served the saved copy of the list itself.
        var host: String?
        /// The list (or a file it includes) was last served from a host outside
        /// `FilterCatalog.scriptletHosts` (a redirect): its new trusted scriptlets are not taken.
        var offHost: Bool?
    }

    struct ShardState: Codable, Sendable {
        var file: String
        var sha256: String
        var rules: Int
        var popupFile: String?
        var popupSHA256: String?
        /// The component of its list when not the converted one (`FilterCatalog.cname`).
        var component: String?
        /// Its group number when the conversion fixes it (`PartitionedRules`), else its position.
        var group: Int?
    }

    struct ComponentState: Codable, Sendable {
        var sources: String
        var shards: [ShardState]
        var advancedFile: String
        var advancedSHA256: String
        var advancedRules: Int
        var errors: Int
        var genericFile: String?
        var genericSHA256: String?
        /// The partitions and overlay the lists were built from (`PartitionedRules`).
        var partitioned: PartitionedRules.State?
    }

    struct State: Codable, Sendable {
        var format = FilterUpdater.format
        var lastCheck: Date?
        var lastAttempt: Date?
        var error: String?
        var lists: [String: ListState] = [:]
        var components: [String: ComponentState] = [:]
    }

    let paths: BlockerPaths
    var lists = FilterCatalog.lists
    var localRules: URL?
    /// List id → size of the list the app was built with (`manifest.json`), the
    /// reference for a first download's plausibility check.
    var bundledSizes: [String: Int] = [:]
    /// Benchmarks and tests only (`BlockerData.profileUpdate`): lists are read from
    /// `<mirror>/<id>.txt` (already expanded) instead of the network, and an unchanged
    /// file answers like a 304. Never set by the app.
    var mirror: URL?

    /// `cloakedTrackers`: also the CNAME list (`FilterCatalog.cname`). While that setting is off an update
    /// neither downloads nor converts it; the bundled copy stays in the rule set for switching it on.
    init(paths: BlockerPaths, localRules: URL?, cloakedTrackers: Bool = true) {
        if !cloakedTrackers { lists.removeAll(where: \.minimizeHosts) }
        self.paths = paths
        self.localRules = localRules
        bundledSizes = (try? BundledManifest.load(from: paths.resources))?.listSizes ?? [:]
    }

    static func loadState(paths: BlockerPaths) -> State {
        guard let data = try? Data(contentsOf: paths.updateState),
              let state = try? JSONDecoder.blocker.decode(State.self, from: data),
              state.format == format else { return State() }
        return state
    }

    static func lastCheck(paths: BlockerPaths) -> Date? { loadState(paths: paths).lastCheck }

    /// `metered`: also over a personal hotspot or in Low Data Mode. The hourly background
    /// check never does; an update the user asked for (Settings ▸ Update now) and the
    /// data tool do, instead of failing with "the Internet connection appears to be offline".
    private func session(metered: Bool) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.allowsExpensiveNetworkAccess = metered
        configuration.allowsConstrainedNetworkAccess = metered
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["User-Agent": "BlockerKit/1"]
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: SecureRedirects(), delegateQueue: nil)
    }

    // MARK: - What a download must look like

    /// A list (or a file it includes) larger than this is refused. AdGuard Base, the
    /// largest, is 7 MB.
    static let maximumListBytes = 32 << 20

    /// Lists come over https only (the app allows plain-http loads for web pages, so
    /// this is checked here: for the list, its `!#include`s and every redirect).
    static func isAllowedListURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host ?? "").isEmpty && url.user == nil && url.password == nil
    }

    /// A list that suddenly lost most of its rules is a broken or tampered download:
    /// the previous copy stays. `reference` is the size of the last accepted copy, or
    /// of the list the app was built with.
    static func isPlausibleSize(_ bytes: Int, reference: Int?) -> Bool {
        guard bytes <= maximumListBytes * 2 else { return false }
        guard let reference, reference > 0 else { return true }
        return bytes * 5 >= reference * 2      // at least 40 % of the reference
    }

    /// Follows a redirect only to another https URL.
    private final class SecureRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map(FilterUpdater.isAllowedListURL) == true ? request : nil)
        }
    }

    func update(force: Bool) async -> Outcome {
        let files = FileManager.default
        let downloads = paths.lists.appendingPathComponent("downloads", isDirectory: true)
        do { try files.createDirectory(at: downloads, withIntermediateDirectories: true) }
        catch { return .failed("Could not create \(paths.lists.path): \(error.localizedDescription)") }
        let lock = open(paths.updateLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard lock >= 0 else { return .failed("Could not open the update lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return .busy }

        var state = Self.loadState(paths: paths)
        let now = Date()
        if !force, let last = state.lastCheck, now.timeIntervalSince(last) < Self.minimumInterval { return .notDue }
        if !force, let attempt = state.lastAttempt, now.timeIntervalSince(attempt) < Self.retryInterval { return .notDue }
        state.lastAttempt = now
        let session = self.session(metered: force)
        defer { session.finishTasksAndInvalidate() }

        // A list that fails to download keeps its previous copy (if any); the others still update.
        let downloadsStart = ContinuousClock.now
        var failures: [String] = []
        for list in lists {
            var record = state.lists[list.id] ?? ListState()
            do {
                try await download(list, into: &record, session: session)
                record.error = nil
            } catch {
                record.error = error.localizedDescription
                failures.append("\(list.name): \(error.localizedDescription)")
                blockerLog.warning("Could not update \(list.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            state.lists[list.id] = record
        }
        if failures.count == lists.count {
            state.error = failures.joined(separator: " ")
            save(state)
            return .failed(state.error ?? "")
        }

        var changed = false
        /// Components that keep the bundled rules (a list of theirs never downloaded).
        var keptBundled = 0
        var native: [ActiveRules.NativeGroup] = []
        var advanced: [String: RuleSource] = [:]
        var generic: [String: RuleSource] = [:]
        let localText = localRules.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        PartitionedRules.trace?("downloads \(Int(elapsedMilliseconds(since: downloadsStart))) ms")
        let pins = RulePins(resources: paths.resources)
        for component in FilterCatalog.components {
            let members = lists.filter { $0.component == component }
            guard !members.isEmpty else { continue }
            // A list that has never downloaded (its server refused the first check) has no copy to fall
            // back on: converting without it would drop its rules (e.g. EasyPrivacy). The component keeps
            // the bundled rules instead, and converts once every list of it has a copy.
            let missing = members.filter { !files.fileExists(atPath: paths.lists.appendingPathComponent("\($0.id).txt").path) }
            if !missing.isEmpty {
                guard let bundled = try? BundledManifest.load(from: paths.resources).activeRules else {
                    return .failed("No copy of \(missing.map(\.name).joined(separator: ", ")) and no bundled rules.")
                }
                // The CNAME list is converted with the ads lists while its setting is on (off: added below).
                let withCNAME = members.contains(where: \.minimizeHosts)
                native += bundled.native.filter { $0.componentName == component || (withCNAME && $0.componentName == FilterCatalog.cname) }
                advanced[component] = bundled.advancedByComponent[component]
                generic[component] = bundled.generic?[component]
                keptBundled += 1
                blockerLog.warning("\(component, privacy: .public): keeping the bundled rules (never downloaded: \(missing.map(\.id).joined(separator: ", "), privacy: .public))")
                continue
            }
            let local = component == FilterCatalog.ads ? localText : nil
            let sources = members.map { "\($0.id)=\(state.lists[$0.id]?.sha256 ?? "-")" }.joined(separator: ",")
                + ",local=\(local.map { DataCodec.sha256(Data($0.utf8)) } ?? "-"),format=\(Self.format)"
            if let previous = state.components[component], previous.sources == sources,
               previous.shards.allSatisfy({ files.fileExists(atPath: paths.root.appendingPathComponent($0.file).path) }),
               files.fileExists(atPath: paths.root.appendingPathComponent(previous.advancedFile).path),
               let genericFile = previous.genericFile, let genericSHA = previous.genericSHA256,
               files.fileExists(atPath: paths.root.appendingPathComponent(genericFile).path) {
                native += Self.groups(component, previous)
                advanced[component] = RuleSource(location: .support, path: previous.advancedFile, sha256: previous.advancedSHA256)
                generic[component] = RuleSource(location: .support, path: genericFile, sha256: genericSHA)
                continue
            }

            var inputs: [RuleBuilder.Input] = []
            for list in members {
                let file = paths.lists.appendingPathComponent("\(list.id).txt")
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                // New trusted scriptlet calls only from the project's own host, also after redirects.
                let onHost = state.lists[list.id]?.offHost != true
                inputs.append(.init(id: list.id, text: text, trusted: list.trusted, rejectOnly: list.rejectOnly, minimizeHosts: list.minimizeHosts,
                                    updatesScriptlets: list.updatesTrustedScriptlets && onHost))
            }
            if let local { inputs.append(.init(id: "local", text: local, trusted: true)) }
            guard !inputs.isEmpty else { continue }

            let started = ContinuousClock.now
            // Raw JS and trusted scriptlets of a download run only as `RuleBuilder.prepare` allows (`RulePins`).
            let prepared = RuleBuilder.prepare(inputs, pins: pins)
            inputs = []
            PartitionedRules.trace?("\(component): prepared \(prepared.lines.count) lines in \(Int(elapsedMilliseconds(since: started))) ms; trusted scriptlets newer than the app \(prepared.downloadedScriptlets), left out \(prepared.unpinned), YouTube \(prepared.youtubeScripts.rawValue)")
            if prepared.unpinned > 0 || prepared.downloadedScriptlets > 0 {
                blockerLog.info("\(component, privacy: .public): \(prepared.downloadedScriptlets) trusted scriptlet calls newer than the app taken; left out \(prepared.unpinned) raw-JS / unknown-scriptlet rules the app did not ship; YouTube: \(prepared.youtubeScripts.rawValue, privacy: .public)")
            }
            do {
                // Only the partitions whose WebKit rules changed are converted and compiled again.
                let result = try PartitionedRules.update(component: component, prepared: prepared,
                                                         previous: state.components[component]?.partitioned, paths: paths)
                let componentState = try Self.write(result, component: component, sources: sources, paths: paths)
                state.components[component] = componentState
                native += Self.groups(component, componentState)
                advanced[component] = RuleSource(location: .support, path: componentState.advancedFile,
                                                 sha256: componentState.advancedSHA256)
                if let file = componentState.genericFile, let sha = componentState.genericSHA256 {
                    generic[component] = RuleSource(location: .support, path: file, sha256: sha)
                }
                changed = true
                blockerLog.info("Converted \(component, privacy: .public) in \(Int(elapsedMilliseconds(since: started))) ms (\(result.state.lastAction ?? "", privacy: .public)): \(result.safariRules) WebKit rules in \(result.shards.count) list(s), \(result.advancedRules) advanced, \(result.errors) unsupported")
            } catch {
                return .failed("Could not convert the \(component) lists: \(error.localizedDescription)")
            }
        }
        guard let adsAdvanced = advanced[FilterCatalog.ads] else { return .failed("No ad-blocking list could be converted.") }
        if keptBundled == FilterCatalog.components.count {
            // Nothing new to apply; the next check tries again.
            state.error = failures.joined(separator: " ")
            save(state)
            return .failed(state.error ?? "")
        }

        state.lastCheck = Date()
        state.error = failures.isEmpty ? nil : failures.joined(separator: " ")
        save(state)

        var extra = advanced
        extra[FilterCatalog.ads] = nil
        if !lists.contains(where: \.minimizeHosts), let bundled = try? BundledManifest.load(from: paths.resources).activeRules {
            native += bundled.native.filter { $0.componentName == FilterCatalog.cname }
        }
        native = NativeRuleLists.compileOrder(native, group: { ($0.componentName == FilterCatalog.cname ? 1000 : 0) + $0.group })
        let rules = ActiveRules(native: native, advanced: adsAdvanced, componentAdvanced: extra.isEmpty ? nil : extra,
                                generic: generic.isEmpty ? nil : generic,
                                origin: "downloaded", updated: Date(), format: ActiveRules.currentFormat)
        // Also adopt the downloads when they were converted earlier but never activated.
        let active = (try? Data(contentsOf: paths.activeRules)).flatMap { try? JSONDecoder.blocker.decode(ActiveRules.self, from: $0) }
        if !changed, active?.native == rules.native, active?.advanced == rules.advanced,
           active?.componentAdvanced == rules.componentAdvanced, active?.generic == rules.generic { return .unchanged }
        return .changed(rules)
    }

    /// Writes a partitioned conversion's merged outputs (its lists are already written) and returns the component's state.
    static func write(_ result: PartitionedRules.Result, component: String, sources: String, paths: BlockerPaths) throws -> ComponentState {
        let advancedSHA = DataCodec.sha256(result.advanced)
        let advancedFile = "Lists/advanced-\(component)-\(advancedSHA.prefix(16)).txt.lzfse"
        try DataCodec.writeCompressed(result.advanced.isEmpty ? Data("\n".utf8) : result.advanced, to: paths.root.appendingPathComponent(advancedFile))
        let genericSHA = DataCodec.sha256(result.generic)
        let genericFile = "Lists/generic-\(component)-\(genericSHA.prefix(16)).json.lzfse"
        try DataCodec.writeCompressed(result.generic, to: paths.root.appendingPathComponent(genericFile))
        return ComponentState(sources: sources, shards: result.shards, advancedFile: advancedFile, advancedSHA256: advancedSHA,
                              advancedRules: result.advancedRules, errors: result.errors,
                              genericFile: genericFile, genericSHA256: genericSHA, partitioned: result.state)
    }

    /// Writes one component's converted rules (LZFSE) and returns its state.
    static func write(_ output: RuleBuilder.Output, component: String, sources: String, paths: BlockerPaths) throws -> ComponentState {
        try FileManager.default.createDirectory(at: paths.lists, withIntermediateDirectories: true)
        var shards: [ShardState] = []
        for (index, shard) in output.shards.enumerated() {
            let sha = DataCodec.sha256(shard.json)
            let file = "Lists/native-\(component)-\(index + 1)-\(sha.prefix(16)).json.lzfse"
            try DataCodec.writeCompressed(shard.json, to: paths.root.appendingPathComponent(file))
            var state = ShardState(file: file, sha256: sha, rules: shard.rules, component: shard.component)
            if let popup = shard.popup {
                let popupSHA = DataCodec.sha256(popup)
                let popupFile = "Lists/popup-\(component)-\(index + 1)-\(popupSHA.prefix(16)).json.lzfse"
                try DataCodec.writeCompressed(popup, to: paths.root.appendingPathComponent(popupFile))
                state.popupFile = popupFile
                state.popupSHA256 = popupSHA
            }
            shards.append(state)
        }
        let advancedData = Data(output.advanced.utf8)
        let advancedSHA = DataCodec.sha256(advancedData)
        let advancedFile = "Lists/advanced-\(component)-\(advancedSHA.prefix(16)).txt.lzfse"
        try DataCodec.writeCompressed(advancedData, to: paths.root.appendingPathComponent(advancedFile))
        let genericSHA = DataCodec.sha256(output.generic)
        let genericFile = "Lists/generic-\(component)-\(genericSHA.prefix(16)).json.lzfse"
        try DataCodec.writeCompressed(output.generic, to: paths.root.appendingPathComponent(genericFile))
        return ComponentState(sources: sources, shards: shards, advancedFile: advancedFile, advancedSHA256: advancedSHA,
                              advancedRules: output.advancedRules, errors: output.errors,
                              genericFile: genericFile, genericSHA256: genericSHA)
    }

    private static func groups(_ component: String, _ state: ComponentState) -> [ActiveRules.NativeGroup] {
        // Numbered within each list's own component (`blockerkit.g1`, `blockerkit.cname.g1`, …).
        var numbers: [String: Int] = [:]
        return state.shards.map { shard in
            let owner = shard.component ?? component
            numbers[owner, default: 0] += 1
            return ActiveRules.NativeGroup(group: shard.group ?? numbers[owner]!, source: RuleSource(location: .support, path: shard.file, sha256: shard.sha256),
                                           rules: shard.rules, popup: popupSource(shard.popupFile, shard.popupSHA256),
                                           component: owner)
        }
    }

    private static func popupSource(_ file: String?, _ sha: String?) -> RuleSource? {
        guard let file, let sha else { return nil }
        return RuleSource(location: .support, path: file, sha256: sha)
    }

    private func save(_ state: State) {
        if let data = try? JSONEncoder.blocker.encode(state) { try? data.write(to: paths.updateState, options: .atomic) }
    }

    /// Deletes converted outputs no longer referenced by the active rules or the update state.
    static func pruneOutputs(keeping rules: ActiveRules, previous: ActiveRules?, paths: BlockerPaths) {
        let state = loadState(paths: paths)
        var keep = Set(rules.native.map(\.source.path) + rules.native.compactMap(\.popup?.path) + rules.advancedSources.map(\.path))
        for component in state.components.values {
            keep.formUnion(component.shards.map(\.file) + component.shards.compactMap(\.popupFile) + [component.advancedFile]
                + [component.genericFile].compactMap { $0 } + (component.partitioned.map(PartitionedRules.files) ?? []))
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: paths.lists.path) else { return }
        for entry in entries where entry.hasSuffix(".lzfse") && !keep.contains("Lists/" + entry) {
            try? FileManager.default.removeItem(at: paths.lists.appendingPathComponent(entry))
        }
    }

    // MARK: - Downloading

    /// Downloads every list (with `!#include`s) into `Lists/<id>.txt` without
    /// converting; for `BlockerData.fetchSources`. Returns list id → error, if any.
    func downloadAll() async -> [String: String] {
        try? FileManager.default.createDirectory(at: paths.lists.appendingPathComponent("downloads", isDirectory: true),
                                                 withIntermediateDirectories: true)
        let session = self.session(metered: true)
        defer { session.finishTasksAndInvalidate() }
        var errors: [String: String] = [:]
        for list in lists {
            var record = ListState()
            do { try await download(list, into: &record, session: session) }
            catch { errors[list.id] = error.localizedDescription }
        }
        return errors
    }

    private func download(_ list: FilterList, into record: inout ListState, session: URLSession) async throws {
        var main = Validators(etag: record.etag, lastModified: record.lastModified, host: record.host)
        let text = try await fetch(list.url, validators: &main, requireList: true, session: session)
        var parts = record.parts ?? [:]
        let expanded = try await expandIncludes(text, base: list.url, parts: &parts, depth: 0, session: session)
        let hosts = [main.host] + parts.values.map(\.host)
        let offHost = hosts.contains { host in host.map { !FilterCatalog.scriptletHosts.contains($0) } ?? false }
        let data = Data(expanded.utf8)
        let file = paths.lists.appendingPathComponent("\(list.id).txt")
        let previous = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil
        let reference = previous ?? bundledSizes[list.id]
        guard Self.isPlausibleSize(data.count, reference: reference) else {
            throw BlockerError("\(list.name) changed from \(reference ?? 0) to \(data.count) bytes; keeping the previous copy.")
        }
        let sha = DataCodec.sha256(data)
        if sha != record.sha256 || !FileManager.default.fileExists(atPath: file.path) {
            try data.write(to: file, options: .atomic)
        }
        record.etag = main.etag
        record.lastModified = main.lastModified
        record.host = main.host
        record.parts = parts
        record.offHost = offHost
        record.sha256 = sha
        record.fetched = Date()
    }

    /// Puts each `!#include`d file in place of its line, as uBlock Origin does: only
    /// files beside the list, two levels deep.
    private func expandIncludes(_ text: String, base: URL, parts: inout [String: Validators],
                                depth: Int, session: URLSession) async throws -> String {
        guard depth < 2, text.contains("!#include") else { return text }
        var output: [String] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("!#include") else { output.append(String(line)); continue }
            let name = trimmed.dropFirst("!#include".count).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(":"), !name.hasPrefix("/"), !name.contains(".."), !name.contains("\\"),
                  let url = URL(string: name, relativeTo: base)?.absoluteURL,
                  Self.isAllowedListURL(url), url.host == base.host else { continue }
            var validators = parts[url.absoluteString] ?? Validators()
            let included = try await fetch(url, validators: &validators, requireList: false, session: session)
            parts[url.absoluteString] = validators
            output.append(try await expandIncludes(included, base: url, parts: &parts, depth: depth + 1, session: session))
        }
        return output.joined(separator: "\n")
    }

    /// One file, fetched only when the server says it changed since the saved copy.
    private func fetch(_ url: URL, validators: inout Validators, requireList: Bool, session: URLSession) async throws -> String {
        if let mirror, let list = lists.first(where: { $0.url == url }) {
            let data = try Data(contentsOf: mirror.appendingPathComponent("\(list.id).txt"))
            let tag = DataCodec.sha256(data)
            validators = Validators(etag: tag, lastModified: nil, host: list.url.host)
            return String(decoding: data, as: UTF8.self)
        }
        let saved = paths.lists.appendingPathComponent("downloads", isDirectory: true)
            .appendingPathComponent(DataCodec.sha256(Data(url.absoluteString.utf8)).prefix(32) + ".txt")
        let haveSaved = FileManager.default.fileExists(atPath: saved.path)
        guard Self.isAllowedListURL(url) else { throw BlockerError("\(url.absoluteString) is not an https address.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if haveSaved, let etag = validators.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if haveSaved, let modified = validators.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, let final = http.url, Self.isAllowedListURL(final) else {
            throw BlockerError("\(url.lastPathComponent): no https response.")
        }
        if http.statusCode == 304, haveSaved, let text = try? String(contentsOf: saved, encoding: .utf8) {
            // The saved copy keeps the host that served it (a state from before hosts were recorded: this one).
            if validators.host == nil { validators.host = final.host?.lowercased() }
            return text
        }
        guard http.statusCode == 200 else { throw BlockerError("\(url.lastPathComponent): the server answered \(http.statusCode).") }
        guard http.expectedContentLength <= Int64(Self.maximumListBytes) else {
            throw BlockerError("\(url.lastPathComponent) is larger than \(Self.maximumListBytes >> 20) MB.")
        }
        // Read with a cap: a server cannot make the app buffer more than the limit.
        var data = Data()
        data.reserveCapacity(max(0, Int(http.expectedContentLength)))
        var chunk = [UInt8]()
        chunk.reserveCapacity(1 << 16)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count == 1 << 16 {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                guard data.count <= Self.maximumListBytes else {
                    throw BlockerError("\(url.lastPathComponent) is larger than \(Self.maximumListBytes >> 20) MB.")
                }
            }
        }
        data.append(contentsOf: chunk)
        guard let text = String(data: data, encoding: .utf8),
              requireList ? Self.looksLikeFilterList(text) : !Self.looksLikeWebPage(text) else {
            throw BlockerError("\(url.lastPathComponent) is not a filter list.")
        }
        try data.write(to: saved, options: .atomic)
        validators = Validators(etag: http.value(forHTTPHeaderField: "ETag"),
                                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                                host: final.host?.lowercased())
        return text
    }

    static func looksLikeWebPage(_ text: String) -> Bool {
        text.prefix(4096).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
    }

    static func looksLikeFilterList(_ text: String) -> Bool {
        let head = text.prefix(4096).trimmingCharacters(in: .whitespacesAndNewlines)
        return !head.isEmpty && !looksLikeWebPage(text) && text.split(whereSeparator: \.isNewline).count > 10
    }

    // MARK: - Rule text processing

    /// WebKit rejects an empty rule list; this rule can never match.
    static let placeholderRules = #"[{"trigger":{"url-filter":"^blockerkit-placeholder:"},"action":{"type":"block"}}]"#

    /// Applies `!#if` blocks as uBlock Origin and AdGuard define them for Safari and
    /// drops `!#include`. Unknown conditions count as false.
    static func preprocess(_ text: String) -> [String] {
        var output: [String] = []
        var stack: [(active: Bool, parentActive: Bool)] = []
        var active: Bool { stack.last?.active ?? true }
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("!#if") {
                let condition = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
                stack.append((active && evaluate(condition), active))
            } else if line.hasPrefix("!#else") {
                if let top = stack.popLast() { stack.append((top.parentActive && !top.active, top.parentActive)) }
            } else if line.hasPrefix("!#endif") {
                _ = stack.popLast()
            } else if active, !line.isEmpty, !line.hasPrefix("!"), !line.hasPrefix("[Adblock") {
                output.append(line)
            }
        }
        return output
    }

    static let trueConditions: Set<String> = ["env_safari", "ext_ublock", "adguard", "adguard_ext_safari", "cap_user_stylesheet"]

    /// Evaluates `!`, `&&`, `||` and parentheses over the tokens above.
    static func evaluate(_ condition: String) -> Bool {
        var tokens: [String] = []
        var index = condition.startIndex
        while index < condition.endIndex {
            let character = condition[index]
            if character.isWhitespace { index = condition.index(after: index); continue }
            if "()!".contains(character) { tokens.append(String(character)); index = condition.index(after: index); continue }
            if condition[index...].hasPrefix("&&") || condition[index...].hasPrefix("||") {
                tokens.append(String(condition[index...].prefix(2))); index = condition.index(index, offsetBy: 2); continue
            }
            var end = index
            while end < condition.endIndex, condition[end].isLetter || condition[end].isNumber || condition[end] == "_" {
                end = condition.index(after: end)
            }
            if end == index { return false }
            tokens.append(String(condition[index..<end])); index = end
        }
        var position = 0
        func primary() -> Bool {
            guard position < tokens.count else { return false }
            let token = tokens[position]; position += 1
            if token == "!" { return !primary() }
            if token == "(" {
                let value = or()
                if position < tokens.count, tokens[position] == ")" { position += 1 }
                return value
            }
            return trueConditions.contains(token)
        }
        func and() -> Bool {
            var value = primary()
            while position < tokens.count, tokens[position] == "&&" { position += 1; value = primary() && value }
            return value
        }
        func or() -> Bool {
            var value = and()
            while position < tokens.count, tokens[position] == "||" { position += 1; value = and() || value }
            return value
        }
        return or()
    }
}

#if os(macOS)
/// `NSBackgroundActivityScheduler` at utility QoS, repeating every `interval` (Kite:
/// hourly) with a sixth of it as tolerance, so macOS can line the check up with other
/// wake-ups. If the last check is overdue (or there never was one) a one-off check runs
/// ~1–3 minutes after launch, so a Mac that slept or a short session still gets the
/// latest lists, then the repeating one.
@MainActor
final class UpdateScheduler {
    private let identifier: String
    private let interval: TimeInterval
    private var activities: [NSBackgroundActivityScheduler] = []

    init(identifier: String, interval: TimeInterval) {
        self.identifier = identifier
        self.interval = interval
    }

    func start(lastCheck: Date?, run: @escaping @MainActor @Sendable () async -> Void) {
        let overdue = lastCheck.map { Date().timeIntervalSince($0) > interval } ?? true
        if overdue {
            let soon = NSBackgroundActivityScheduler(identifier: identifier + ".soon")
            soon.repeats = false
            soon.interval = 3 * 60
            soon.tolerance = 2 * 60
            soon.qualityOfService = .utility
            schedule(soon, run: run)
        }
        let repeating = NSBackgroundActivityScheduler(identifier: identifier)
        repeating.repeats = true
        repeating.interval = interval
        repeating.tolerance = interval / 6
        repeating.qualityOfService = .utility
        schedule(repeating, run: run)
    }

    private func schedule(_ activity: NSBackgroundActivityScheduler, run: @escaping @MainActor @Sendable () async -> Void) {
        activities.append(activity)
        activity.schedule { completion in
            Task { @MainActor in
                await run()
                completion(.finished)
            }
        }
    }

    func invalidate() {
        activities.forEach { $0.invalidate() }
        activities = []
    }
}
#else
/// iOS: no `NSBackgroundActivityScheduler`. Checks run only while the app is in the
/// foreground, at background QoS: a one-off check a few minutes after launch (or after
/// returning to the app) when the last one is overdue, then every `interval` while the app
/// stays open. The timers are cancelled when the app goes to the background (also when
/// it keeps running there, e.g. playing audio) and re-armed when it comes back, so the
/// scheduler never wakes a backgrounded app; the app schedules a `BGAppRefreshTask` for
/// that, which calls `ContentBlocker.checkForUpdates(force: false)`.
@MainActor
final class UpdateScheduler {
    private let interval: TimeInterval
    private var timers: [Timer] = []
    private var run: (@MainActor @Sendable () async -> Void)?
    /// The last check this scheduler knows of (from the update state, then its own runs).
    private var lastCheck: Date?
    private var observers: [NSObjectProtocol] = []
    /// Delay of the catch-up check after launch / returning to the app.
    static let catchUpDelay: TimeInterval = 3 * 60

    init(identifier: String, interval: TimeInterval) {
        self.interval = interval
    }

    func start(lastCheck: Date?, run: @escaping @MainActor @Sendable () async -> Void) {
        self.run = run
        self.lastCheck = lastCheck
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.arm() }
            },
        ]
        // Launched in the background (a background refresh): nothing until the app is opened.
        if UIApplication.shared.applicationState != .background { arm() }
    }

    /// Whether timers are armed (tests, diagnostics).
    var isArmed: Bool { !timers.isEmpty }

    private func arm() {
        guard run != nil else { return }
        pause()
        let overdue = lastCheck.map { Date().timeIntervalSince($0) > interval } ?? true
        if overdue { add(after: Self.catchUpDelay, repeats: false) }
        add(after: interval, repeats: true)
    }

    private func pause() {
        timers.forEach { $0.invalidate() }
        timers = []
    }

    private func add(after seconds: TimeInterval, repeats: Bool) {
        let timer = Timer(timeInterval: seconds, repeats: repeats) { _ in
            Task { @MainActor [weak self] in
                guard let self, let run = self.run else { return }
                self.lastCheck = Date()
                await run()
            }
        }
        timer.tolerance = seconds / 4
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    func invalidate() {
        pause()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        run = nil
    }
}
#endif
