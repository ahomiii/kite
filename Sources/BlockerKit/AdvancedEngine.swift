import CryptoKit
import Foundation
import PublicSuffixList

/// What the advanced rules (AdGuard scriptlets, extended CSS, CSS injection, JS
/// rules) say about one document.
struct AdvancedLookup: Sendable, Hashable {
    struct Scriptlet: Sendable, Equatable, Hashable {
        let name: String
        let args: [String]
    }
    var css: [String] = []
    var extendedCss: [String] = []
    var js: [String] = []
    var scriptlets: [Scriptlet] = []

    var isEmpty: Bool { css.isEmpty && extendedCss.isEmpty && js.isEmpty && scriptlets.isEmpty }

    /// SHA-256 of everything in it: equal lookups build equal scripts. Stands in for the lookup
    /// itself in the caches (YouTube's is ~25 KB of strings, anew for every URL).
    var fingerprint: SHA256.Digest {
        var hash = SHA256()
        func add(_ count: Int) { withUnsafeBytes(of: count) { hash.update(bufferPointer: $0) } }
        func add(_ text: String) {
            var text = text
            text.withUTF8 { add($0.count); hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        for list in [css, extendedCss, js] { add(list.count); list.forEach(add) }
        add(scriptlets.count)
        for scriptlet in scriptlets { add(scriptlet.name); add(scriptlet.args.count); scriptlet.args.forEach(add) }
        return hash.finalize()
    }
}

/// Thread-safe front of the advanced rules: one `AdvancedIndex` per component, opened
/// (memory-mapped) from its file, which is built once per rule set (first launch, an update)
/// from `kite-filter-tool`'s export and keyed by the rules' SHA-256. Lookups are in-memory work.
///
/// Lookups are synchronous so that `prepareMainFrame` can install scripts before
/// WebKit creates the document; results are cached per URL in a small LRU.
final class AdvancedEngine: @unchecked Sendable {
    private let lock = NSLock()
    /// One engine per component (`ads`, `cookies`); lookups merge the enabled ones.
    private var engines: [String: AdvancedIndex] = [:]
    private var enabled: Set<String>
    /// URL (+ top host), hashed → its lookup's fingerprint: 64 bytes an entry, many of them. (The
    /// lookups themselves stayed here once: 10 MB after a few hundred YouTube pages.)
    private var lookups = LRUCache<SHA256.Digest, SHA256.Digest>(capacity: 512)
    /// Lookup's fingerprint → built scripts: pages of one site share one plan. Large ones (YouTube:
    /// 220 KB) are few: at most `planBytes` of script text stay, building one again takes under 1 ms.
    private var plans = LRUCache<SHA256.Digest, InjectionPlan>(capacity: 64, maximumCost: planBytes)
    static let planBytes = 512 << 10
    private static let emptyLookup = AdvancedLookup().fingerprint
    private var planCounter = 0
    /// Counts rule changes (`install`, `setEnabled`): what is built from the rules is rebuilt when it moves.
    private var changes = 0
    /// Main frames asked for before the engines were there (the page a launch opens), for `warm`.
    private var early: [URL] = []
    private let library: ScriptLibrary

    init(library: ScriptLibrary, enabled: Set<String>) {
        self.library = library
        self.enabled = enabled
    }

    var isReady: Bool { lock.withLock { !engines.isEmpty } }
    var generation: Int { lock.withLock { changes } }

    func install(_ newEngines: [String: AdvancedIndex]) {
        lock.withLock {
            engines = newEngines
            lookups.removeAll()
            plans.removeAll()
            changes += 1
        }
    }

    /// Which components' rules apply (clears the caches when it changes).
    func setEnabled(_ components: Set<String>) {
        lock.withLock {
            guard components != enabled else { return }
            enabled = components
            lookups.removeAll()
            plans.removeAll()
            changes += 1
        }
    }

    /// The enabled engines, `ads` first. Call with the lock held.
    private var activeEngines: [AdvancedIndex] {
        engines.filter { enabled.contains($0.key) }.sorted { $0.key < $1.key }.map(\.value)
    }

    /// The injection plan for a document, or `nil` while the engine is not ready.
    /// `topURL` is the main frame's URL for subframes, `nil` for the main frame.
    /// `ancestors`: for a subframe, the hosts of the documents above it (nearest first; default:
    /// the top document's), whose `site>>` rules it gets (`UblockSyntax.ancestorSplit`).
    func plan(for url: URL, topURL: URL?, ancestors: [String]? = nil, documentGuard: String? = nil) -> InjectionPlan? {
        let ancestors = topURL == nil ? [] : (ancestors ?? [topURL?.host].compactMap { $0 })
        let key = Self.cacheKey(url: url, topURL: topURL, ancestors: ancestors)
        lock.lock()
        defer { lock.unlock() }
        guard !engines.isEmpty else {
            if topURL == nil, early.count < 8, !early.contains(url) { early.append(url) }
            return nil
        }
        let known = lookups[key]
        let plan: InjectionPlan
        if known == Self.emptyLookup {
            plan = .empty
        } else if let known, let cached = plans[known] {
            plan = cached
        } else {
            let lookup = Self.lookup(engines: activeEngines, url: url, topURL: topURL, ancestors: ancestors)
            let fingerprint = lookup.fingerprint
            lookups[key] = fingerprint
            if lookup.isEmpty {
                plan = .empty
            } else if let cached = plans[fingerprint] {
                plan = cached
            } else {
                planCounter += 1
                plan = InjectionBuilder.plan(for: lookup, library: library, key: "p\(planCounter)")
                plans.insert(plan, for: fingerprint, cost: plan.byteCount)
            }
        }
        return documentGuard.map { plan.guarded(documentURL: $0) } ?? plan
    }

    /// The main frames asked for before the engines were installed (once).
    func takeEarly() -> [URL] {
        lock.withLock {
            defer { early = [] }
            return early
        }
    }

    /// Makes the plans of documents the app is about to ask for, off the main thread: a plan with
    /// many scriptlets takes ~20 ms (YouTube's, which every run needs for `EmbeddedPlayers`). The
    /// work is done outside the lock, so a `plan` call meanwhile never waits for it.
    func warm(_ url: URL, topURL: URL?) {
        let ancestors = topURL == nil ? [] : [topURL?.host].compactMap { $0 }
        let key = Self.cacheKey(url: url, topURL: topURL, ancestors: ancestors)
        let (active, generation) = lock.withLock { (lookups[key] == nil ? activeEngines : [], changes) }
        guard !active.isEmpty else { return }
        let lookup = Self.lookup(engines: active, url: url, topURL: topURL, ancestors: ancestors)
        let fingerprint = lookup.fingerprint
        let number: Int? = lock.withLock {
            guard !lookup.isEmpty, plans[fingerprint] == nil else { return nil }
            planCounter += 1
            return planCounter
        }
        let plan = number.map { InjectionBuilder.plan(for: lookup, library: library, key: "p\($0)") }
        lock.withLock {
            guard changes == generation else { return }   // the rules changed meanwhile
            if lookups[key] == nil { lookups[key] = fingerprint }
            if let plan, plans[fingerprint] == nil { plans.insert(plan, for: fingerprint, cost: plan.byteCount) }
        }
    }

    #if DEBUG
    /// What differs between warmed plans and plans made on demand, on copies of this engine
    /// (BlockerSelfTest): the early pages, documents warmed in parallel, rules changed meanwhile.
    func warmingProblems(pages: [URL], documents: [(url: URL, topURL: URL)]) -> [String] {
        let (current, components) = lock.withLock { (engines, enabled) }
        let warmed = AdvancedEngine(library: library, enabled: components), plain = AdvancedEngine(library: library, enabled: components)
        var problems: [String] = []
        if pages.contains(where: { warmed.plan(for: $0, topURL: nil) != nil }) { problems.append("a plan before the rules") }
        warmed.install(current)
        plain.install(current)
        if warmed.takeEarly() != pages || !warmed.takeEarly().isEmpty { problems.append("early pages") }
        let all = pages.map { (url: $0, topURL: URL?.none) } + documents.map { (url: $0.url, topURL: URL?.some($0.topURL)) }
        func compare(_ when: String) {
            for document in all {
                guard var a = plain.plan(for: document.url, topURL: document.topURL), var b = warmed.plan(for: document.url, topURL: document.topURL)
                else { problems.append("\(when): no plan for \(document.url)"); continue }
                (a.key, b.key) = ("", "")   // a counter: not the same in two engines
                if a != b { problems.append("\(when): \(document.url)") }
            }
        }
        DispatchQueue.concurrentPerform(iterations: all.count) { warmed.warm(all[$0].url, topURL: all[$0].topURL) }
        if warmed.lock.withLock({ warmed.lookups.count }) < Set(all.map { Self.cacheKey(url: $0.url, topURL: $0.topURL, ancestors: []) }).count { problems.append("nothing warmed") }
        compare("warmed")
        for round in 0..<20 {   // a switch while documents are being warmed leaves nothing stale
            let off: Set<String> = round % 2 == 0 ? ["cookies"] : components
            DispatchQueue.concurrentPerform(iterations: all.count + 1) { index in
                if index == all.count { warmed.setEnabled(off) } else { warmed.warm(all[index].url, topURL: all[index].topURL) }
            }
            plain.setEnabled(off)
            compare("switch \(round)")
        }
        return problems
    }
    #endif

    private static func lookup(engines: [AdvancedIndex], url: URL, topURL: URL?, ancestors: [String]) -> AdvancedLookup {
        var found = lookup(engines: engines, url: url, topURL: topURL)
        if !ancestors.isEmpty { addAncestorRules(engines: engines, frameHost: url.host ?? "", ancestors: ancestors, to: &found) }
        return found
    }

    /// Raw lookup without the plan cache (used by `plan` and by benchmarks).
    func lookup(url: URL, topURL: URL?) -> AdvancedLookup? {
        lock.lock()
        defer { lock.unlock() }
        guard !engines.isEmpty else { return nil }
        var result = Self.lookup(engines: activeEngines, url: url, topURL: topURL)
        if let top = topURL?.host { Self.addAncestorRules(engines: activeEngines, frameHost: url.host ?? "", ancestors: [top], to: &result) }
        return result
    }

    static func lookup(engines: [AdvancedIndex], url: URL, topURL: URL?) -> AdvancedLookup {
        var result = AdvancedLookup()
        for engine in engines {
            let part = lookup(engine: engine, url: url, topURL: topURL)
            result.css += part.css
            result.extendedCss += part.extendedCss
            result.js += part.js
            result.scriptlets += part.scriptlets
        }
        return result
    }

    /// uBO's `site>>` rules for a subframe: those stored under an ancestor's names
    /// (`UblockSyntax.ancestorCandidates`), one exact-site lookup per name.
    static func addAncestorRules(engines: [AdvancedIndex], frameHost: String, ancestors: [String], to result: inout AdvancedLookup) {
        var frameSites: Set<String>?
        var names: [String] = []
        for host in ancestors { for name in UblockSyntax.ancestorCandidates(host: host) where !names.contains(name) { names.append(name) } }
        var seen = Set(result.scriptlets.map { $0.name + "\u{1}" + $0.args.joined(separator: "\u{1}") })
        for engine in engines {
            for name in names {
                for (call, restricted) in engine.scriptlets(forSite: name)
                // `~site` names the frame the rule would run in.
                where restricted.isEmpty || !restricted.contains(where: {
                    if frameSites == nil { frameSites = Set(UblockSyntax.siteCandidates(host: frameHost)) }
                    return frameSites!.contains($0)
                }) {
                    guard seen.insert(call.name + "\u{1}" + call.args.joined(separator: "\u{1}")).inserted else { continue }
                    result.scriptlets.append(call)
                }
            }
        }
    }

    /// One component's rules for a document (a subframe: `topURL` is the page's URL).
    static func lookup(engine: AdvancedIndex, url: URL, topURL: URL?) -> AdvancedLookup {
        let pageHost = url.host ?? ""
        let topHost = topURL?.host ?? ""
        let subdocument = !pageHost.isEmpty && !topHost.isEmpty
        var thirdParty = false
        if subdocument {
            thirdParty = SiteKey.registrableDomain(pageHost) != SiteKey.registrableDomain(topHost)
        }
        return engine.lookup(url: url, subdocument: subdocument, thirdParty: thirdParty)
    }

    /// Hashed: an ad frame's URL can be kilobytes long.
    private static func cacheKey(url: URL, topURL: URL?, ancestors: [String]) -> SHA256.Digest {
        var text = url.absoluteString
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        if let topHost = topURL?.host { text += "\u{1}" + topHost }
        if !ancestors.isEmpty { text += "\u{2}" + ancestors.joined(separator: ",") }
        return SHA256.hash(data: Data(text.utf8))
    }

    // MARK: - Opening / building the index

    /// The index file for `source` (+ the user's rules), keyed by their SHA-256.
    static func cacheFile(source: RuleSource, extraRules: String?, paths: BlockerPaths) -> URL {
        var key = source.sha256
        if let extraRules, !extraRules.isEmpty {
            key = DataCodec.sha256(Data((source.sha256 + "\n" + extraRules).utf8))
        }
        return paths.engines.appendingPathComponent(fileName(key: key))
    }

    private static func fileName(key: String) -> String { "\(key.prefix(24))-k1.bin" }

    /// Exists once the index for `source` is complete (it is written atomically).
    static func cacheMarker(source: RuleSource, extraRules: String?, paths: BlockerPaths) -> URL {
        cacheFile(source: source, extraRules: extraRules, paths: paths)
    }

    /// Opens the index for `source`, building it first if needed: the rules go through
    /// `kite-filter-tool export-advanced` (in the worker on a first launch); opening an
    /// existing index maps the file. Throws if the tool is missing or fails: the caller
    /// keeps the rules it has.
    static func open(source: RuleSource, extraRules: String?, paths: BlockerPaths) throws -> (AdvancedIndex, built: Bool) {
        let file = cacheFile(source: source, extraRules: extraRules, paths: paths)
        if let data = try? Data(contentsOf: file, options: .alwaysMapped) {
            do { return (try AdvancedIndex(mapped: data), false) } catch {
                blockerLog.error("Advanced index unreadable, rebuilding: \(error.localizedDescription, privacy: .public)")
            }
        }
        var text = try DataCodec.readString(paths.url(for: source))
        if let extraRules, !extraRules.isEmpty { text += "\n" + extraRules }
        let export = try FilterTool.exportAdvanced(text)
        text = ""
        let encoded = try AdvancedIndex.encode(export: export)
        if encoded.leftOut > 0 { blockerLog.info("Advanced index: \(encoded.leftOut) rules left out (unreadable scriptlet calls)") }
        try FileManager.default.createDirectory(at: paths.engines, withIntermediateDirectories: true)
        try encoded.data.write(to: file, options: .atomic)
        return (try AdvancedIndex(mapped: Data(contentsOf: file, options: .alwaysMapped)), true)
    }

    /// Removes indexes other than `keep`'s (and the caches of earlier engine versions).
    static func pruneCaches(keeping keep: Set<String>, paths: BlockerPaths) {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(atPath: paths.engines.path) else { return }
        let kept = Set(keep.map(fileName(key:)))
        for entry in entries where !kept.contains(entry) {
            try? files.removeItem(at: paths.engines.appendingPathComponent(entry))
        }
    }
}

/// Site identity for the per-site toggle and for third-party checks: the
/// registrable domain (eTLD+1), or the host itself for IPs, `localhost` and
/// hosts the Public Suffix List does not know.
public enum SiteIdentity {
    /// The registrable domain (eTLD+1) of a host, for the app's own same-site checks.
    public static func registrableDomain(_ host: String) -> String { SiteKey.registrableDomain(host) }
}

enum SiteKey {
    static func registrableDomain(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host.isEmpty || host.contains(":") || isIPv4(host) || !host.contains(".") { return host }
        guard pslAvailable else { return host }
        return PublicSuffixList.effectiveTLDPlusOne(host) ?? host
    }

    /// swift-psl `fatalError`s when its tries are missing; check once that they exist.
    /// (`ContentBlocker.start` sets `PublicSuffixList.resourceDirectory` first.)
    nonisolated(unsafe) private static var pslChecked: Bool?
    private static let pslLock = NSLock()
    private static var pslAvailable: Bool {
        pslLock.withLock {
            if let pslChecked { return pslChecked }
            let folder = PublicSuffixList.resourceDirectory
                ?? Bundle.main.resourceURL?.appendingPathComponent("Blocker/psl", isDirectory: true)
            let available = ["common", "negated", "asterisk"].allSatisfy { name in
                guard let folder else { return false }
                return FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + ".bin").path)
            }
            if PublicSuffixList.resourceDirectory != nil || available { pslChecked = available }
            return available
        }
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }
    }
}

/// Minimal LRU: a dictionary plus a recency counter. Eviction scans (capacity is small).
struct LRUCache<Key: Hashable, Value> {
    private var storage: [Key: (value: Value, stamp: UInt64, cost: Int)] = [:]
    private var clock: UInt64 = 0
    private var cost = 0
    let capacity: Int
    /// The most the entries' costs may add up to (the newest entry always stays).
    let maximumCost: Int

    init(capacity: Int, maximumCost: Int = .max) {
        self.capacity = capacity
        self.maximumCost = maximumCost
    }

    subscript(key: Key) -> Value? {
        mutating get {
            guard let index = storage.index(forKey: key) else { return nil }
            clock += 1
            storage.values[index].stamp = clock
            return storage.values[index].value
        }
        set {
            guard let newValue else {
                if let old = storage.removeValue(forKey: key) { cost -= old.cost }
                return
            }
            insert(newValue, for: key, cost: 0)
        }
    }

    mutating func insert(_ value: Value, for key: Key, cost added: Int) {
        clock += 1
        if let old = storage[key] {
            cost -= old.cost
        } else if storage.count >= capacity {
            // Evict the oldest quarter at once: amortized O(log n) per insert.
            let cutoff = storage.values.map(\.stamp).sorted()[capacity / 4]
            storage = storage.filter { $0.value.stamp > cutoff }
            cost = storage.values.reduce(0) { $0 + $1.cost }
        }
        storage[key] = (value, clock, added)
        cost += added
        while cost > maximumCost, storage.count > 1, let oldest = storage.min(by: { $0.value.stamp < $1.value.stamp }) {
            storage[oldest.key] = nil
            cost -= oldest.value.cost
        }
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        cost = 0
    }
    var count: Int { storage.count }
}
