import Foundation
import PublicSuffixList
import WebKit

/// Builds the data BlockerKit bundles (`Resources/Blocker`) with exactly the code
/// the online updater uses. Driven by `scripts/blocker-build-data.sh` through the
/// `BlockerKitData` tool; not used by the app at run time.
public enum BlockerData {
    /// Lists in the catalog: id, name, URL, component (`ads` / `cookies`).
    public static var catalog: [(id: String, name: String, url: URL, component: String)] {
        FilterCatalog.lists.map { ($0.id, $0.name, $0.url, $0.component) }
    }

    /// Downloads every catalog list (expanding `!#include`) into `directory/<id>.txt`.
    /// Returns list id → error message for the lists that failed.
    public static func fetchSources(into directory: URL) async -> [String: String] {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("blockerkit-fetch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let paths = BlockerPaths(resources: directory, root: work)
        let errors = await FilterUpdater(paths: paths, localRules: nil).downloadAll()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for list in FilterCatalog.lists where errors[list.id] == nil {
            let source = paths.lists.appendingPathComponent("\(list.id).txt")
            let target = directory.appendingPathComponent("\(list.id).txt")
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: source, to: target)
        }
        return errors
    }

    public struct ComponentReport: Codable, Sendable {
        public var component: String
        public var lists: [String]
        public var sourceRules: Int
        public var duplicatesRemoved: Int
        public var safariRules: Int
        public var shards: [Int]
        public var exceptionRules: Int
        public var advancedRules: Int
        public var genericSelectors: Int
        public var unsupportedRules: Int
        public var droppedByWebKit: [String]
        public var compileMilliseconds: Double
        /// `$redirect` stand-in rules at the top of each shard; `$removeparam` rules (the last shard).
        public var redirectRules: Int?
        public var parameterRules: Int?
    }

    /// Converts `sources/<id>.txt` (+ `localRules` into `ads`), checks every shard
    /// compiles in WebKit (dropping refused rules) and writes the rule files and
    /// their part of the manifest into `output`. Returns the manifest entries
    /// (`native`, `advanced`, `componentAdvanced`) and a report per component.
    @MainActor
    public static func buildRules(sources: URL, localRules: URL?, publicSuffixList: URL, output: URL,
                                  write: (String, Data) throws -> [String: Any]) async throws
        -> (manifest: [String: Any], reports: [ComponentReport]) {
        PublicSuffixList.resourceDirectory = publicSuffixList
        let store = NativeRuleLists(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("blockerkit-verify-\(UUID().uuidString)", isDirectory: true))
        var native: [[String: Any]] = []
        var advanced: [String: [String: Any]] = [:]
        var generic: [String: [String: Any]] = [:]
        var reports: [ComponentReport] = []
        var privileged: [String] = []
        for component in FilterCatalog.components {
            var inputs: [RuleBuilder.Input] = []
            var names: [String] = []
            for list in FilterCatalog.lists(in: component) {
                let file = sources.appendingPathComponent("\(list.id).txt")
                guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                    throw BlockerError("missing source \(file.path); run with --fetch")
                }
                inputs.append(.init(id: list.id, text: text, trusted: list.trusted, rejectOnly: list.rejectOnly, minimizeHosts: list.minimizeHosts))
                names.append(list.id)
            }
            if component == FilterCatalog.ads, let localRules, let text = try? String(contentsOf: localRules, encoding: .utf8) {
                inputs.append(.init(id: "local", text: text, trusted: true))
                names.append("local")
            }
            let built = try await Task.detached(priority: .userInitiated) { [inputs] in
                try RuleBuilder.build(inputs, youtubeScripts: .fromEnvironment)
            }.value
            inputs = []
            privileged += built.privilegedRules
            var dropped: [String] = []
            var counts: [Int] = []
            let compileStart = ContinuousClock.now
            var numbers: [String: Int] = [:]
            for shard in built.shards {
                let (json, refused) = try await store.validate(shard.json)
                dropped += refused
                let rules = RuleBuilder.entryCount(json)
                counts.append(rules)
                // Numbered within the list's own component (the CNAME list: `cname`).
                let owner = shard.component ?? component
                numbers[owner, default: 0] += 1
                let index = numbers[owner]! - 1
                let name = "native-\(owner)-\(index + 1).json.lzma"
                var entry = try write(name, json)
                entry["rules"] = rules
                entry["group"] = index + 1
                entry["component"] = owner
                // (A rule WebKit refused stays in the popup rules: they are matched natively.)
                if let popupData = shard.popup {
                    var popup = try write("popup-\(owner)-\(index + 1).json.lzma", popupData)
                    popup.removeValue(forKey: "bytes")
                    entry["popup"] = popup
                }
                native.append(entry)
            }
            let compileMilliseconds = elapsedMilliseconds(since: compileStart)
            let advancedName = component == FilterCatalog.ads ? "advanced.txt.lzma" : "advanced-\(component).txt.lzma"
            var advancedEntry = try write(advancedName, Data(built.advanced.utf8))
            advancedEntry["rules"] = built.advancedRules
            advanced[component] = advancedEntry
            var genericEntry = try write("generic-\(component).json.lzma", built.generic)
            genericEntry["rules"] = built.genericSelectors
            generic[component] = genericEntry
            reports.append(ComponentReport(component: component, lists: names, sourceRules: built.sourceRules,
                                           duplicatesRemoved: built.duplicatesRemoved, safariRules: counts.reduce(0, +),
                                           shards: counts, exceptionRules: built.exceptionRules,
                                           advancedRules: built.advancedRules, genericSelectors: built.genericSelectors,
                                           unsupportedRules: built.errors,
                                           droppedByWebKit: dropped, compileMilliseconds: compileMilliseconds,
                                           redirectRules: built.redirectRules, parameterRules: built.parameterRules))
        }
        await store.prune(keeping: [])
        // Compile order on a first launch: every component's first list, then the rest (the CNAME list last).
        native = NativeRuleLists.compileOrder(native, group: { ($0["component"] as? String == FilterCatalog.cname ? 1000 : 0) + ($0["group"] as? Int ?? 1) })
        var manifest: [String: Any] = ["native": native, "advanced": advanced[FilterCatalog.ads] ?? [:], "generic": generic,
                                       "privilegedRules": Set(privileged).count]
        var others = advanced
        others[FilterCatalog.ads] = nil
        if !others.isEmpty { manifest["componentAdvanced"] = others }
        return (manifest, reports)
    }

    /// The starter list (`StarterList`) of bundled data: made from the ads lists `manifest` names in `resources`.
    public static func starterRules(resources: URL) throws -> (json: Data, rules: Int) {
        let data = try Data(contentsOf: resources.appendingPathComponent("manifest.json"))
        let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let files = (manifest?["native"] as? [[String: Any]] ?? []).filter { $0["component"] as? String == FilterCatalog.ads }
            .sorted { ($0["group"] as? Int ?? 0) < ($1["group"] as? Int ?? 0) }.compactMap { $0["file"] as? String }
        return try StarterList.build(files.map { try DataCodec.read(resources.appendingPathComponent($0)) })
    }

    /// The rules of a list that WebKit refuses (build-time check).
    @MainActor
    public static func refusedRules(_ json: Data) async throws -> [String] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("blockerkit-verify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await NativeRuleLists(storeURL: folder).validate(json).dropped
    }

    /// The starter list of other lists and hosts, for tests.
    public static func starterRules(shards: [Data], hosts: [String]) throws -> Data { try StarterList.build(shards, hosts: hosts).json }

    // MARK: - Update benchmark

    /// One update exactly as the worker runs it (`WorkerJobs.update`): the lists come from
    /// `mirror/<id>.txt` instead of the network (an unchanged file counts as a 304), then
    /// conversion, WebKit compiles of the lists that changed and the engine caches.
    /// `support` is the profile's `BlockerKit` folder and keeps its state between calls, so a
    /// second call with one list changed measures an hourly update. Returns phase times (ms),
    /// what was rebuilt, and the process's CPU time and peak memory.
    @MainActor
    public static func profileUpdate(resources: URL, support: URL, mirror: URL) async -> [String: String] {
        let paths = BlockerPaths(resources: resources, root: support)
        PublicSuffixList.resourceDirectory = resources.appendingPathComponent("psl", isDirectory: true)
        NativeRuleLists.compilesOnMainThread = true
        PartitionedRules.trace = { print("  trace: \($0)") }
        var report: [String: String] = [:]
        let started = ContinuousClock.now
        // As Kite runs it by default: without the CNAME list.
        var updater = FilterUpdater(paths: paths, localRules: resources.appendingPathComponent("local-rules.txt"), cloakedTrackers: false)
        updater.mirror = mirror
        let outcome = await Task.detached(priority: .background) { [updater] in await updater.update(force: true) }.value
        report["convertMilliseconds"] = String(Int(elapsedMilliseconds(since: started)))
        for (component, record) in FilterUpdater.loadState(paths: paths).components {
            report["action.\(component)"] = record.partitioned?.lastAction ?? "-"
        }
        guard case .changed(let rules) = outcome else {
            report["outcome"] = "\(outcome)"
            return report.merging(resourceUsage()) { $1 }
        }
        report["outcome"] = "changed"
        let store = NativeRuleLists(storeURL: paths.ruleListStore)
        var compiled: [String] = []
        let compileStart = ContinuousClock.now
        for group in rules.native where group.componentName != FilterCatalog.cname {
            let identifier = rules.nativeIdentifier(group)
            if await store.lookUp(identifier) != nil { continue }
            _ = try? await store.compile(group, identifier: identifier, paths: paths)
            compiled.append("\(group.componentName)#\(group.group):\(group.rules)")
        }
        report["compileMilliseconds"] = String(Int(elapsedMilliseconds(since: compileStart)))
        report["compiledLists"] = compiled.joined(separator: " ")
        report["lists"] = rules.native.map { "\($0.componentName)#\($0.group):\($0.rules)" }.joined(separator: " ")
        let advancedStart = ContinuousClock.now
        _ = ContentBlocker.loadGeneric(rules, paths: paths)
        for source in rules.native.filter({ $0.componentName == FilterCatalog.ads }).compactMap(\.popup) {
            _ = try? PopupRuleTable.open(source, paths: paths)
        }
        _ = ContentBlocker.openEngines(rules, extraRules: nil, paths: paths)
        report["advancedMilliseconds"] = String(Int(elapsedMilliseconds(since: advancedStart)))
        report["totalMilliseconds"] = String(Int(elapsedMilliseconds(since: started)))
        if let data = try? JSONEncoder.blocker.encode(rules) { try? data.write(to: paths.activeRules, options: .atomic) }
        return report.merging(resourceUsage()) { $1 }
    }

    /// Verification: the lists of `mirror` converted the way updates did before partitions (one
    /// conversion of everything, `RuleBuilder.build`) with the same inputs and pins as an update;
    /// writes `<component>-<n>.json`, `<component>-advanced.txt` and `<component>-generic.json` into `output`.
    public static func jointConversion(resources: URL, mirror: URL, output: URL) throws {
        PublicSuffixList.resourceDirectory = resources.appendingPathComponent("psl", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let pins = RulePins(resources: resources)
        let local = try? String(contentsOf: resources.appendingPathComponent("local-rules.txt"), encoding: .utf8)
        for component in FilterCatalog.components {
            var inputs = try FilterCatalog.lists(in: component).filter { !$0.minimizeHosts }.map { list in
                RuleBuilder.Input(id: list.id, text: try String(contentsOf: mirror.appendingPathComponent("\(list.id).txt"), encoding: .utf8),
                                  trusted: list.trusted, rejectOnly: list.rejectOnly, minimizeHosts: list.minimizeHosts,
                                  updatesScriptlets: list.updatesTrustedScriptlets)
            }
            if component == FilterCatalog.ads, let local { inputs.append(.init(id: "local", text: local, trusted: true)) }
            let built = try RuleBuilder.build(inputs, pins: pins)
            for (index, shard) in built.shards.enumerated() {
                try shard.json.write(to: output.appendingPathComponent("\(component)-\(index + 1).json"))
            }
            try Data(built.advanced.utf8).write(to: output.appendingPathComponent("\(component)-advanced.txt"))
            try built.generic.write(to: output.appendingPathComponent("\(component)-generic.json"))
            let prepared = RuleBuilder.prepare(inputs, pins: pins)
            if !prepared.denyallow.isEmpty {
                let prefix = try RuleBuilder.denyallowPrefix(prepared.denyallow)
                try RuleBuilder.prepend(prefix.entries, to: Data("[]".utf8)).write(to: output.appendingPathComponent("\(component)-denyallow.json"))
            }
        }
    }

    /// Test: a sequence of list edits through the partitioned update (`PartitionedRules`), each
    /// compared with one conversion of the same lines. Returns, per step, what the update did and
    /// whether its rules equal the single conversion's (blocks and hiding selectors, the exceptions
    /// in every list, advanced rules, generic selectors).
    public static func partitionedSelfTest(resources: URL) throws -> [(step: String, action: String, equal: Bool, detail: String)] {
        PublicSuffixList.resourceDirectory = resources.appendingPathComponent("psl", isDirectory: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("blockerkit-partitions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BlockerPaths(resources: resources, root: root)
        try FileManager.default.createDirectory(at: paths.lists, withIntermediateDirectories: true)
        var lines = (1...40).map { "||ads\($0).example^" } + (1...20).map { "site\($0).example##.banner\($0)" }
            + ["##.generic-ad", "##.generic-promo", "@@||ads1.example^$domain=ok.example",
               "example.com#%#//scriptlet('set-constant', 'adsEnabled', 'false')", "other.example#%#//scriptlet('abort-on-property-read', 'x')",
               "||popup.example^$popup", "||tracker.example^$third-party"]
        var results: [(String, String, Bool, String)] = []
        var state: PartitionedRules.State?
        func step(_ name: String) throws {
            let prepared = RuleBuilder.prepare([.init(id: "test", text: lines.joined(separator: "\n"), trusted: true)])
            let result = try PartitionedRules.update(component: FilterCatalog.ads, prepared: prepared, previous: state, paths: paths)
            state = result.state
            let joint = try RuleBuilder.convert(prepared)
            var partitioned = Set<String>(), jointRules = Set<String>()
            var partitionedExceptions: [Set<String>] = [], jointExceptions: [Set<String>] = []
            for shard in result.shards {
                let (rules, exceptions) = try normalizedRules(DataCodec.read(paths.root.appendingPathComponent(shard.file)))
                partitioned.formUnion(rules); partitionedExceptions.append(exceptions)
            }
            for shard in joint.shards {
                let (rules, exceptions) = try normalizedRules(shard.json)
                jointRules.formUnion(rules); jointExceptions.append(exceptions)
            }
            let advanced = Set(String(decoding: result.advanced, as: UTF8.self).split(separator: "\n").map(String.init))
            let jointAdvanced = Set(joint.advanced.split(separator: "\n").map(String.init))
            let exceptionsEqual = (partitionedExceptions + jointExceptions).allSatisfy { $0 == jointExceptions.first }
            let equal = partitioned == jointRules && exceptionsEqual && advanced == jointAdvanced && result.generic == joint.generic
            results.append((name, result.state.lastAction ?? "", equal,
                            "lists \(result.shards.count), rules \(partitioned.count)/\(jointRules.count), advanced \(advanced.count)/\(jointAdvanced.count), exceptions equal \(exceptionsEqual), generic equal \(result.generic == joint.generic)"))
        }
        try step("first conversion")
        lines.append("||ads-new.example^"); try step("a network rule added")
        lines.append("news.example#%#//scriptlet('set-constant', 'y', 'true')"); try step("a scriptlet added")
        lines.removeAll { $0 == "||ads2.example^" }; try step("a network rule removed")
        lines.removeAll { $0.hasPrefix("other.example#%#") }; try step("a scriptlet removed")
        lines.removeAll { $0 == "##.generic-promo" }; try step("a generic selector removed")
        lines.append("site3.example#@#.banner3"); try step("a cosmetic exception added")
        lines.append("@@||ads5.example^$domain=ok.example"); try step("a network exception added")
        try step("nothing changed")
        return results
    }

    /// A WebKit list's rules as comparable strings: each hiding selector on its own, and the exceptions apart.
    private static func normalizedRules(_ json: Data) throws -> (rules: Set<String>, exceptions: Set<String>) {
        guard let entries = try JSONSerialization.jsonObject(with: json) as? [[String: Any]] else { throw BlockerError("not a rule list") }
        var rules = Set<String>(), exceptions = Set<String>()
        for entry in entries {
            guard let trigger = entry["trigger"], let action = entry["action"] as? [String: Any], let type = action["type"] as? String else { continue }
            let key = String(decoding: try JSONSerialization.data(withJSONObject: trigger, options: [.sortedKeys]), as: UTF8.self)
            switch type {
            case "ignore-previous-rules": exceptions.insert(key)
            case "css-display-none":
                for selector in (action["selector"] as? String ?? "").components(separatedBy: ", ") { rules.insert(key + "|" + selector) }
            default: rules.insert(key + "|" + type)
            }
        }
        return (rules, exceptions)
    }

    private static func resourceUsage() -> [String: String] {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
        return ["cpuMilliseconds": String(Int(cpu)), "peakResidentMB": String(usage.ru_maxrss >> 20)]
    }

    /// Merges a rule list's whole-site exceptions the way BlockerKit does before compiling (for tests).
    public static func mergedSiteExceptions(_ json: Data) throws -> Data {
        try RuleBuilder.mergedSiteExceptions(json)
    }

    // MARK: - Trust (for tests)

    /// Lists allowed to carry raw JS and trusted scriptlets (fixed in the app, `FilterCatalog`).
    public static var trustedListIDs: [String] { FilterCatalog.lists.filter(\.trusted).map(\.id) }

    public static func isAllowedListURL(_ url: URL) -> Bool { FilterUpdater.isAllowedListURL(url) }
    public static func isPlausibleListSize(_ bytes: Int, reference: Int?) -> Bool {
        FilterUpdater.isPlausibleSize(bytes, reference: reference)
    }
    public static var maximumListBytes: Int { FilterUpdater.maximumListBytes }

    /// Raw JS or a trusted scriptlet: page-world code written by the list.
    public static func isPrivilegedRule(_ rule: String) -> Bool { RulePrivilege.isPrivileged(rule) }

    /// The scriptlet / JS / CSS rules a list ends up with: `pinned` nil as in the data
    /// build (pinned sources), else as in an update where the app pins exactly `pinned`.
    /// `updatesScriptlets`: the list is one whose downloads may bring new trusted scriptlet calls
    /// (`FilterList.updatesTrustedScriptlets`), with `scriptlets` the vendored names the app knows.
    public static func advancedRules(of text: String, trusted: Bool, pinned: [String]?, updatesScriptlets: Bool = false,
                                     scriptlets: Set<String> = [], id: String = "test") throws -> [String] {
        let output = try RuleBuilder.build([.init(id: id, text: text, trusted: trusted, updatesScriptlets: updatesScriptlets)],
                                           pins: pinned.map { RulePins(rules: $0, scriptlets: scriptlets) })
        return output.advanced.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The scriptlet names the app's libraries define (`RulePins.vendoredScriptletNames`).
    public static func vendoredScriptletNames(resources: URL) -> Set<String> {
        RulePins.vendoredScriptletNames(resources: resources)
    }

    /// Which catalog lists may bring new trusted scriptlet calls with an update, and the hosts allowed to serve them.
    public static var scriptletUpdateListIDs: [String] { FilterCatalog.lists.filter(\.updatesTrustedScriptlets).map(\.id) }
    public static var scriptletHosts: Set<String> { FilterCatalog.scriptletHosts }

    /// The YouTube scripts an update converts with, given the lists' text and the app's pins (`YouTubeScripts.effective`).
    public static func effectiveYouTubeScripts(lists: [(id: String, text: String)], pinned: [String]) -> String {
        RuleBuilder.YouTubeScripts.effective(.layered, inputs: lists.map { .init(id: $0.id, text: $0.text, trusted: true) },
                                             pins: RulePins(rules: pinned)).rawValue
    }

    /// The app's pins (the privileged rules of the bundled data): how many, whether a
    /// rule is one, and what a downloaded privileged rule resolves to.
    public static func bundledPins(resources: URL) -> (count: Int, contains: (String) -> Bool, resolve: (String) -> [String]) {
        let pins = RulePins(resources: resources)
        return (pins.count, { pins.contains($0) }, { pins.resolve($0) })
    }

    /// Decompressed text of a bundled rule file (`advanced.txt.lzma`).
    public static func bundledText(_ name: String, resources: URL) throws -> String {
        String(decoding: try DataCodec.read(resources.appendingPathComponent(name)), as: UTF8.self)
    }

    /// WebKit `redirect` rules (JSON objects) for filter rules: the stand-in redirects put first in every shard
    /// and the `$removeparam` list (for tests).
    public static func redirectRules(_ rules: [String]) throws -> (redirects: [String], parameters: [String]) {
        let output = try RedirectRules.convert(rules.compactMap(RedirectRules.parse))
        let redirects = output.redirects.isEmpty ? [] : try RuleBuilder.splitEntries(Data("[".utf8) + output.redirects + Data("]".utf8))
            .map { String(decoding: (Data("[".utf8) + output.redirects + Data("]".utf8))[$0], as: UTF8.self) }
        let parameters = try output.parameters.map { list in try RuleBuilder.splitEntries(list).map { String(decoding: list[$0], as: UTF8.self) } } ?? []
        return (redirects, parameters)
    }

    /// The WebKit lists one filter list converts to (shards, then the `$removeparam` list), as
    /// BlockerKit builds them (for tests: a small `shardLimit` forces several shards).
    /// `standIns`: Kite's own stand-in sites (host, path prefix, stand-in file) instead of the shipped table.
    public static func buildLists(_ text: String, shardLimit: Int = 150_000,
                                  standIns: [(host: String, path: String, file: String)]? = nil) throws -> [Data] {
        let sites = standIns.map { $0.map { RedirectRules.StandInSite(host: $0.host, path: $0.path, file: $0.file) } } ?? RedirectRules.kiteStandIns
        return try RuleBuilder.build([.init(id: "test", text: text, trusted: true)], shardLimit: shardLimit, standIns: sites).shards.map(\.json)
    }

    /// Kite's own stand-in rules (`$redirect` rules, AdGuard syntax, with their stand-in file) that the
    /// filter rules `lines` allow: only where they block the URLs anyway (for tests).
    public static func kiteStandInRules(_ lines: [String], sites: [(host: String, path: String, file: String)]? = nil) -> [String] {
        let table = sites.map { $0.map { RedirectRules.StandInSite(host: $0.host, path: $0.path, file: $0.file) } } ?? RedirectRules.kiteStandIns
        return RedirectRules.kiteRules(for: lines.flatMap(UblockSyntax.adapt), sites: table).compactMap {
            guard case .standIn(let file) = $0.kind else { return nil }
            return $0.rule + " → " + file
        }
    }

    /// The anti-flicker vendor a blocked request belongs to (`AntiFlicker`), nil for any other request (for tests).
    public static func antiFlickerVendor(for url: URL) -> String? { AntiFlicker.vendor(for: url)?.name }

    /// Adds a list to a controller as BlockerKit does (with the stand-ins' base URL), for tests.
    @MainActor
    public static func addList(_ list: WKContentRuleList, to controller: WKUserContentController) {
        ActiveActions.add(list, to: controller)
    }

    /// Lets WebKit apply `redirect` actions of `identifiers` in the navigation, as BlockerKit does (for tests).
    @MainActor
    public static func allowActiveActions(_ identifiers: [String], in preferences: WKWebpagePreferences) {
        ActiveActions.allow(identifiers, in: preferences)
    }

    /// A rule of uBlock Origin's cookie list as Kite keeps it (refusals only), nil if left out (for tests).
    public static func cookieRefusal(_ rule: String) -> String? { CookieRejectFilter.keep(rule) }

    /// A host list's lines without what a parent host in it or `blocked` already covers (for tests).
    public static func minimizedHosts(_ lines: [String], blocked: [String]) -> [String] {
        RuleBuilder.minimizedHosts(lines, alreadyBlocked: Set(blocked.map { $0[...] }))
    }

    /// The generic-hiding document-start script BlockerKit installs (A/B runs of the smoke tool).
    public static var genericHidingScript: String { InjectionBuilder.genericCosmeticsScript }

    /// The URL scheme `$redirect` stand-ins are served on (`StandIn`).
    public static var standInScheme: String { StandIn.scheme }

    /// Whether this WebKit applies `redirect` / `modify-headers` actions for an app (`ActiveActions`).
    public static var activeActionsAvailable: Bool { ActiveActions.available }
    /// Adds a frame that gets its rules at document start, as embedded YouTube players do
    /// (`EmbeddedPlayers`); returns whether WebKit offers that here. For tests, before `start`.
    @discardableResult
    public static func addEmbeddedPlayer(lookupURL: String, patterns: [String], host: String, pathPrefix: String) -> Bool {
        EmbeddedPlayers.sites.append(.init(url: lookupURL, patterns: patterns, host: host, pathPrefix: pathPrefix))
        return EmbeddedPlayers.isAvailable
    }

    /// The uBlock Origin release the compiled-in scriptlet table (`UboScriptletTable`) is from.
    public static var uboScriptletsVersion: String { UboScriptletTable.version }

    /// A filter rule after uBlock Origin-only syntax was rewritten for the converter (for tests).
    public static func adaptUblockRule(_ rule: String) -> [String] { UblockSyntax.adapt(rule) }

    /// Splits a WebKit rule list the way BlockerKit shards its lists (for tests).
    public static func shardRuleList(_ json: Data, limit: Int) throws -> [Data] {
        try RuleBuilder.shard(json, limit: limit).shards
    }
}
