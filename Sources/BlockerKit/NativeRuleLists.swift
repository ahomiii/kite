import Foundation
import WebKit

/// WebKit content rule lists in BlockerKit's own `WKContentRuleListStore`.
///
/// Identifiers embed the SHA-256 of the list's JSON, so a later launch only has
/// to `lookUpContentRuleList` (WebKit memory-maps the compiled bytecode; nothing
/// is decompressed, parsed or hashed). Compilation happens once per list version.
@MainActor
final class NativeRuleLists {
    private let store: WKContentRuleListStore
    static let identifierPrefix = "blockerkit."

    init(storeURL: URL) {
        try? FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        store = WKContentRuleListStore(url: storeURL)
    }

    struct Timing: Sendable {
        var lookupMilliseconds = 0.0
        var decompressMilliseconds = 0.0
        var compileMilliseconds = 0.0
        var compiled = 0
        /// Rules WebKit refused, dropped so the rest of their list still loads.
        var droppedRules = 0
    }

    /// Looks up each list's compiled form and compiles the missing ones (the JSON is
    /// decompressed and parsed off the main thread; WebKit compiles on its own queue), one at a
    /// time to keep the compiler's peak memory to one list. `each` gets every list
    /// as soon as it is ready.
    ///
    /// With a `worker`, the missing lists compile in BlockerKit's worker process
    /// (`BlockerWorker`), so the compiler's freed memory leaves with it; this process only
    /// looks each one up when the worker reports it. Lists the worker did not deliver are
    /// compiled here, as without a worker.
    ///
    /// `interim` is called once, before the first compile, with the lists an earlier rule
    /// set left in the store (an app update with new bundled lists, a conversion change):
    /// they keep blocking during the seconds the new ones take to compile. Its second argument
    /// is whether an ads list has nothing of the kind in its place (a first launch).
    ///
    /// `skipsFailures` (the bundled lists, the last resort): a list WebKit still refuses is
    /// left out and the others load, instead of the whole set failing (an older WebKit that
    /// refuses a kind of rule in one shard would otherwise leave no blocking at all).
    func load(_ rules: ActiveRules, paths: BlockerPaths, worker: WorkerClient? = nil, qos: QualityOfService = .userInitiated,
              skipsFailures: Bool = false,
              interim: (([WKContentRuleList], Bool) -> Void)? = nil,
              each: (String, WKContentRuleList) -> Void) async throws -> ([(component: String, list: WKContentRuleList)], Timing) {
        var timing = Timing()
        var found: [String: WKContentRuleList] = [:]
        var missing: [ActiveRules.NativeGroup] = []
        for group in rules.native {
            let identifier = rules.nativeIdentifier(group)
            let lookupStart = ContinuousClock.now
            let list = await lookUp(identifier)
            timing.lookupMilliseconds += elapsedMilliseconds(since: lookupStart)
            if let list {
                found[identifier] = list
                each(group.componentName, list)
            } else {
                missing.append(group)
            }
        }
        if !missing.isEmpty, let interim {
            let previous = await previousLists(excluding: Set(rules.native.map(rules.nativeIdentifier)))
            let covered = Set(previous.map { Self.slot($0.identifier) })
            interim(previous, missing.contains { $0.componentName == FilterCatalog.ads && !covered.contains(Self.slot(rules.nativeIdentifier($0))) })
        }

        if !missing.isEmpty, let worker {
            let compileStart = ContinuousClock.now
            let wanted = Dictionary(uniqueKeysWithValues: missing.map { (rules.nativeIdentifier($0), $0) })
            let request = WorkerRequest(job: .lists, resources: paths.resources.path, root: paths.root.path,
                                        rules: rules, identifiers: missing.map(rules.nativeIdentifier))
            _ = await worker.run(request, qos: qos) { line in
                let parts = line.split(separator: " ")
                guard parts.count == 3, parts[0] == "list", let group = wanted[String(parts[1])],
                      found[String(parts[1])] == nil, let list = await self.lookUp(String(parts[1])) else { return }
                found[list.identifier] = list
                timing.compiled += 1
                timing.droppedRules += Int(parts[2]) ?? 0
                blockerLog.info("Worker compiled \(list.identifier, privacy: .public) (\(group.rules) rules) at \(Int(elapsedMilliseconds(since: compileStart))) ms")
                each(group.componentName, list)
            }
            timing.compileMilliseconds += elapsedMilliseconds(since: compileStart)
            missing.removeAll { found[rules.nativeIdentifier($0)] != nil }
        }

        for group in missing {
            let identifier = rules.nativeIdentifier(group)
            let compileStart = ContinuousClock.now
            let compiled: (WKContentRuleList, dropped: Int, decompressMilliseconds: Double)
            do {
                compiled = try await compile(group, identifier: identifier, paths: paths)
            } catch where skipsFailures {
                blockerLog.fault("Left out \(identifier, privacy: .public), which WebKit refused: \(error.localizedDescription, privacy: .public)")
                continue
            }
            let (list, dropped, decompress) = compiled
            timing.decompressMilliseconds += decompress
            timing.compileMilliseconds += elapsedMilliseconds(since: compileStart) - decompress
            timing.compiled += 1
            timing.droppedRules += dropped
            // WebKit's compiler frees hundreds of MB of temporaries; hand the pages back now.
            MemoryRelief.relieve("compiled \(identifier.split(separator: ".").prefix(3).joined(separator: "."))")
            blockerLog.info("Compiled \(identifier, privacy: .public) (\(group.rules) rules) in \(Int(elapsedMilliseconds(since: compileStart))) ms")
            found[identifier] = list
            each(group.componentName, list)
        }
        let lists = rules.native.compactMap { group in
            found[rules.nativeIdentifier(group)].map { (component: group.componentName, list: $0) }
        }
        return (lists, timing)
    }

    /// The bundled starter list (`StarterList`), looked up or compiled here: it is small, and starting
    /// the worker would take as long. Removed from the store with the other unused lists (`prune`).
    func starter(resources: URL) async -> WKContentRuleList? {
        do {
            let file = try await Task.detached(priority: .userInitiated) { try BundledManifest.load(from: resources).starter }.value
            guard let file else { return nil }
            let identifier = ActiveRules.compiledIdentifier(Self.identifierPrefix + StarterList.component, sha256: file.sha256)
            if let list = await lookUp(identifier) { return list }
            let url = resources.appendingPathComponent(file.file)
            let json = try await Task.detached(priority: .userInitiated) { try DataCodec.read(url) }.value
            return try await compileDroppingInvalidRules(identifier, json: json).0
        } catch {
            blockerLog.error("No starter list: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Decompresses one list's JSON (off the main thread) and compiles it under `identifier`.
    func compile(_ group: ActiveRules.NativeGroup, identifier: String, paths: BlockerPaths) async throws
        -> (WKContentRuleList, dropped: Int, decompressMilliseconds: Double) {
        let url = paths.url(for: group.source)
        let decompressStart = ContinuousClock.now
        // Lists built before RuleBuilder merged the site exceptions (the bundled data,
        // older downloads) get it here; for newer ones it changes nothing.
        let json = try await Task.detached(priority: .userInitiated) {
            try RuleBuilder.mergedSiteExceptions(DataCodec.read(url))
        }.value
        let decompress = elapsedMilliseconds(since: decompressStart)
        let (list, dropped) = try await compileDroppingInvalidRules(identifier, json: json)
        return (list, dropped, decompress)
    }

    /// The order lists compile in on a first launch (the order of `ActiveRules.native`): each
    /// component's first list, then each component's second, and so on, so the cookie list does not
    /// wait for every ads list and the CNAME-cloak list (the ads component's last) comes last.
    nonisolated static func compileOrder<T>(_ items: [T], group: (T) -> Int) -> [T] {
        items.enumerated().sorted { a, b in
            let (x, y) = (group(a.element), group(b.element))
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }

    /// `blockerkit.g2` / `blockerkit.cookies.g1`: the list's place in its rule set
    /// (component and shard), the identifier without the content hash.
    static func slot(_ identifier: String) -> String {
        let parts = identifier.split(separator: ".")
        guard let index = parts.firstIndex(where: { $0.count >= 2 && $0.first == "g" && $0.dropFirst().allSatisfy(\.isNumber) }) else {
            return identifier
        }
        return parts[...index].joined(separator: ".")
    }

    /// `ads` or `cookies`, from a list identifier.
    static func component(_ identifier: String) -> String {
        let parts = identifier.split(separator: ".")
        return parts.count >= 2 && !(parts[1].first == "g" && parts[1].dropFirst().allSatisfy(\.isNumber)) ? String(parts[1]) : FilterCatalog.ads
    }

    /// Compiled lists of an earlier rule set that are still in the store (they are pruned
    /// once the current set is ready), one per slot.
    func previousLists(excluding current: Set<String>) async -> [WKContentRuleList] {
        let identifiers = (await store.availableIdentifiers() ?? [])
            .filter { $0.hasPrefix(Self.identifierPrefix) && !current.contains($0) && Self.component($0) != StarterList.component }.sorted()
        var slots = Set<String>()
        var lists: [WKContentRuleList] = []
        for identifier in identifiers where slots.insert(Self.slot(identifier)).inserted {
            if let list = await lookUp(identifier) { lists.append(list) } else { slots.remove(Self.slot(identifier)) }
        }
        return lists
    }

    func lookUp(_ identifier: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
    }

    /// The list's JSON for WebKit: an NSString made from the UTF-8 bytes stays 8-bit for
    /// ASCII and reaches WebKit as is (a Swift `String` was first copied to UTF-16 by the
    /// bridge, ~50 ms per list, and the parser then read twice the bytes).
    static func text(_ json: Data) -> String {
        (NSString(data: json, encoding: NSUTF8StringEncoding) as String?) ?? String(decoding: json, as: UTF8.self)
    }

    /// WebKit parses the JSON synchronously in the calling thread before it compiles on its
    /// own queue: 250–300 ms for one of our 95,000-rule lists (measured). Called on the main
    /// thread that froze the UI for ~0.8 s on a first launch and at every filter update, so
    /// the call is made from a background thread (verified on macOS 27: the list compiles,
    /// WebKit calls back on the main thread, the main run loop never stalls over ~8 ms). The
    /// Swift overlay marks the method main-actor only (a blanket annotation), hence the call
    /// through its implementation; without it, the main thread compiles as before.
    func compile(_ identifier: String, json: String) async throws -> WKContentRuleList {
        let selector = NSSelectorFromString("compileContentRuleListForIdentifier:encodedContentRuleList:completionHandler:")
        typealias Completion = @convention(block) (WKContentRuleList?, NSError?) -> Void
        typealias Compile = @convention(c) (AnyObject, Selector, NSString, NSString, @escaping Completion) -> Void
        guard !Self.compilesOnMainThread, let method = class_getInstanceMethod(WKContentRuleListStore.self, selector) else {
            return try await withCheckedThrowingContinuation { continuation in
                store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                    if let list { continuation.resume(returning: list) }
                    else { continuation.resume(throwing: error ?? BlockerError("Could not compile \(identifier)")) }
                }
            }
        }
        let call = unsafeBitCast(method_getImplementation(method), to: Compile.self)
        let store = store
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                call(store, selector, identifier as NSString, json as NSString) { list, error in
                    if let list { continuation.resume(returning: list) }
                    else { continuation.resume(throwing: error ?? BlockerError("Could not compile \(identifier)")) }
                }
            }
        }
    }

    /// The worker process has no UI to keep responsive: it calls WebKit from the main thread.
    nonisolated(unsafe) static var compilesOnMainThread = false

    /// At most this many bad rules are searched for in one list; beyond that the list
    /// is treated as broken (the caller falls back to the bundled lists).
    static let maximumDroppedRules = 32

    /// Compiles `json`; if WebKit refuses it (one rule it cannot parse fails the whole
    /// list), finds the refused rules by bisection, drops them and compiles the rest
    /// under the same identifier, so a bad rule never costs a whole list. The search
    /// compiles halves under temporary identifiers: about twice a normal compile per
    /// bad rule, and only ever after a failure.
    func compileDroppingInvalidRules(_ identifier: String, json: Data) async throws -> (WKContentRuleList, dropped: Int) {
        var json = json
        if LegacyTriggers.needed {
            let source = json
            let legacy = try await Task.detached(priority: .userInitiated) { try LegacyTriggers.rewrite(source) }.value
            json = legacy.json
            if legacy.rewritten + legacy.dropped > 0 {
                blockerLog.info("\(identifier, privacy: .public) for Ventura's WebKit: \(legacy.rewritten) rules rewritten, \(legacy.dropped) left out")
            }
        }
        if !LegacyTriggers.needed {
            let source = json
            let fixed = try await Task.detached(priority: .userInitiated) { try MethodTriggers.rewrite(source) }.value
            json = fixed.json
            if fixed.rewritten > 0 {
                blockerLog.info("\(identifier, privacy: .public): \(fixed.rewritten) exceptions freed of their request method (WebKit ignores them otherwise)")
            }
        }
        if !ResearchSwitches.off.contains("hidingindex") {
            let source = json
            let index = try await Task.detached(priority: .userInitiated) { try HidingIndex.rewrite(source) }.value
            json = index.json
            if index.indexed > 0 {
                blockerLog.info("\(identifier, privacy: .public): \(index.indexed) site hiding rules indexed, \(index.rules) rules to compile")
            }
        }
        if !ResearchSwitches.off.contains("hostunions") {
            let source = json
            let unions = try await Task.detached(priority: .userInitiated) { try HostUnions.rewrite(source) }.value
            if unions.joined + unions.covered > 0 {
                blockerLog.info("\(identifier, privacy: .public): \(unions.joined) host rules joined into \(unions.unions), \(unions.covered) covered by others")
                do {
                    return (try await compile(identifier, json: Self.text(unions.json)), 0)
                } catch {   // a bad rule, or WebKit refuses a joined one: below, rule by rule
                    blockerLog.error("WebKit refused \(identifier, privacy: .public) with joined rules: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        let firstError: Error
        do {
            return (try await compile(identifier, json: Self.text(json)), 0)
        } catch {
            firstError = error
        }
        blockerLog.error("WebKit refused \(identifier, privacy: .public): \(firstError.localizedDescription, privacy: .public); looking for the bad rules")
        let entries = try RuleBuilder.splitEntries(json)
        var bad: [Range<Int>] = []
        var budget = Self.maximumDroppedRules
        try await findInvalid(json, entries[...], into: &bad, budget: &budget)
        guard !bad.isEmpty else { throw firstError }
        let badSet = Set(bad.map(\.lowerBound))
        let kept = entries.filter { !badSet.contains($0.lowerBound) }
        for range in bad.prefix(5) {
            blockerLog.error("Dropped rule WebKit refused: \(String(decoding: json[range].prefix(300), as: UTF8.self), privacy: .public)")
        }
        let cleaned = RuleBuilder.join(json, kept.isEmpty ? [] : kept)
        let list = try await compile(identifier, json: kept.isEmpty ? FilterUpdater.placeholderRules : Self.text(cleaned))
        return (list, bad.count)
    }

    /// Build-time check (`scripts/blocker-build-data.sh`): compiles `json` once and,
    /// if WebKit refuses it, returns it without the refused rules.
    func validate(_ json: Data) async throws -> (json: Data, dropped: [String]) {
        if await compiles(json, try RuleBuilder.splitEntries(json)[...]) { return (json, []) }
        let entries = try RuleBuilder.splitEntries(json)
        var bad: [Range<Int>] = []
        var budget = Self.maximumDroppedRules
        try await findInvalid(json, entries[...], into: &bad, budget: &budget)
        let badSet = Set(bad.map(\.lowerBound))
        return (RuleBuilder.join(json, entries.filter { !badSet.contains($0.lowerBound) }),
                bad.map { String(decoding: json[$0], as: UTF8.self) })
    }

    private func findInvalid(_ json: Data, _ entries: ArraySlice<Range<Int>>, into bad: inout [Range<Int>], budget: inout Int) async throws {
        guard !entries.isEmpty else { return }
        if budget <= 0 { throw BlockerError("more than \(Self.maximumDroppedRules) rules refused") }
        if await compiles(json, entries) { return }
        if entries.count == 1 { bad.append(entries.first!); budget -= 1; return }
        let middle = entries.startIndex + entries.count / 2
        try await findInvalid(json, entries[..<middle], into: &bad, budget: &budget)
        try await findInvalid(json, entries[middle...], into: &bad, budget: &budget)
    }

    private func compiles(_ json: Data, _ entries: ArraySlice<Range<Int>>) async -> Bool {
        let probe = "blockerkit-probe.\(UUID().uuidString)"
        let text = Self.text(RuleBuilder.join(json, Array(entries)))
        let ok = (try? await compile(probe, json: text)) != nil
        if ok { try? await store.removeContentRuleList(forIdentifier: probe) }
        return ok
    }

    /// Removes BlockerKit's compiled lists that are no longer in use.
    func prune(keeping keep: Set<String>) async {
        let identifiers = await store.availableIdentifiers() ?? []
        for identifier in identifiers where (identifier.hasPrefix(Self.identifierPrefix) && !keep.contains(identifier))
            || identifier.hasPrefix("blockerkit-probe.") {
            try? await store.removeContentRuleList(forIdentifier: identifier)
        }
    }
}
