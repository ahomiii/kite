import Foundation
import PublicSuffixList
import WebKit

/// The browser's built-in ad blocker. See `Sources/BlockerKit/README.md`.
///
/// Usage, all on the main actor:
/// 1. `start(appSupportDirectory:)` once at launch (cheap; work happens in the background).
/// 2. `attach(to:)` for every tab's own `WKUserContentController` before its first load.
/// 3. From the navigation delegate: `prepare(for: navigationAction, in:)` and
///    `prepare(for: navigationResponse, in:)` before calling the decision handlers.
@MainActor
public final class ContentBlocker {
    public static let shared = ContentBlocker()

    public struct Options: Sendable {
        /// Folder with the bundled data (`manifest.json`, `*.lzma`, `psl/`).
        /// Default: `Bundle.main.resourceURL/Blocker`.
        public var resourceDirectory: URL?
        /// Download filter list updates in the background (every `updateInterval`).
        public var automaticUpdates: Bool
        /// Seconds between update checks (default: hourly, as list maintainers ship fixes
        /// for sites like YouTube several times a day).
        public var updateInterval: TimeInterval
        /// Extra AdGuard-syntax advanced rules (`example.com#%#//scriptlet(...)`,
        /// `example.com#?#...`, `example.com#$#...`) added to the bundled/downloaded
        /// ones, e.g. user rules. Network rules here are ignored.
        public var additionalAdvancedRules: String?
        /// Identifier for the background update activity. Default: `<bundle id>.BlockerKit.update`.
        public var updateActivityIdentifier: String?
        /// Hide cookie-consent notices (EasyList Cookie), as Brave does by default.
        /// Change it later with `blocksCookieNotices`.
        public var blocksCookieNotices: Bool
        /// An executable that calls `BlockerWorker.runIfRequested()` first thing (normally the
        /// app's own, `Bundle.main.executableURL`). List compiles, filter updates and cache
        /// builds then run in that short-lived process, so their freed memory (~100 MB that
        /// malloc otherwise keeps) never stays in the app. `nil`: all of it runs in-process.
        public var workerExecutable: URL?
        /// Remove tracking parameters (`fbclid`, `gclid`, `utm_*` …) from cross-site navigations
        /// (`QueryFilter`), as Brave does. Change it later with `stripsTrackingParameters`.
        public var stripsTrackingParameters: Bool
        /// Block AdGuard's list of CNAME-cloaked trackers (first-party subdomains that are aliases of
        /// trackers). Off by default: ~50 MB more per page process and ~4 s more on a first launch for
        /// no measured benefit. Change it later with `blocksCloakedTrackers`.
        public var blocksCloakedTrackers: Bool

        public init(resourceDirectory: URL? = nil, automaticUpdates: Bool = true,
                    updateInterval: TimeInterval = 3600, additionalAdvancedRules: String? = nil,
                    updateActivityIdentifier: String? = nil, blocksCookieNotices: Bool = true,
                    workerExecutable: URL? = nil, stripsTrackingParameters: Bool = true, blocksCloakedTrackers: Bool = false) {
            self.resourceDirectory = resourceDirectory
            self.automaticUpdates = automaticUpdates
            self.updateInterval = updateInterval
            self.additionalAdvancedRules = additionalAdvancedRules
            self.updateActivityIdentifier = updateActivityIdentifier
            self.blocksCookieNotices = blocksCookieNotices
            self.workerExecutable = workerExecutable
            self.stripsTrackingParameters = stripsTrackingParameters
            self.blocksCloakedTrackers = blocksCloakedTrackers
        }
    }

    /// Start-up timings, for diagnostics and the smoke test.
    public struct Metrics: Sendable {
        /// Whether lists had to be compiled (first launch or new lists) rather than looked up.
        public var compiledNativeLists = 0
        public var nativeLookupMilliseconds = 0.0
        public var nativeDecompressMilliseconds = 0.0
        public var nativeCompileMilliseconds = 0.0
        /// From `start` until the native lists were added to attached controllers.
        public var nativeReadyMilliseconds = 0.0
        public var engineBuilt = false
        public var engineOpenMilliseconds = 0.0
        /// From `start` until advanced (scriptlet / CSS) lookups work.
        public var advancedReadyMilliseconds = 0.0
        public var nativeRuleCount = 0
        public var nativeListCount = 0
        public var rulesOrigin = ""
        /// From `start` until the first compiled list was added to attached controllers.
        public var firstListReadyMilliseconds = 0.0
        /// From `start` until the starter list was added (0: not needed, the lists were compiled already).
        public var starterReadyMilliseconds = 0.0
        /// Compiled lists of the previous rule set that kept blocking while this one compiled.
        public var interimListCount = 0
        /// Rules dropped because WebKit refused them (found by bisection; the rest of the list still loads).
        public var droppedInvalidRules = 0
        /// When the active lists were built (bundled data) or downloaded.
        public var rulesUpdated: Date?
    }

    /// The native lists are in place (advanced rules follow within milliseconds on a warm launch).
    public private(set) var isReady = false
    public private(set) var isAdvancedReady = false
    public private(set) var metrics = Metrics()
    /// Called after downloaded rules replaced the active ones (already applied to every attached controller).
    public var onRulesChanged: (@MainActor () -> Void)?
    /// Called when a tab's blocked-request count changes.
    public var onBlockedCountChanged: (@MainActor (WKWebView, Int) -> Void)?
    /// Called after a site's blocking was turned on or off (`setEnabled`, `allowUntilQuit`,
    /// `clearSessionOverrides`), for engines BlockerKit doesn't drive (Kite's Chromium tabs).
    public var onSiteBlockingChanged: (@MainActor () -> Void)?
    /// Requests blocked since `start` in this run, all tabs.
    public private(set) var sessionBlockedCount = 0
    /// Requests blocked ever (persisted in `UserDefaults`, written at most every 10 s).
    public private(set) var lifetimeBlockedCount = UserDefaults.standard.integer(forKey: ContentBlocker.lifetimeKey)
    private static let lifetimeKey = "BlockerKit.lifetimeBlockedCount"
    private var lifetimeSaveScheduled = false

    // MARK: State

    private var paths: BlockerPaths?
    /// `paths` for the module's other files (ExternalEngine).
    var storagePaths: BlockerPaths? { paths }
    private var options = Options()
    private var nativeStore: NativeRuleLists?
    private var library: ScriptLibrary?
    private var engine: AdvancedEngine?
    private var activeRules: ActiveRules?
    /// Compiled lists with their component, in load order.
    private var ruleLists: [(component: String, list: WKContentRuleList)] = []
    /// The previous rule set's compiled lists, in use only while the current set compiles.
    private var interimLists: [WKContentRuleList] = []
    /// The biggest ad and tracker hosts (`StarterList`), in use only while the lists compile for the first time.
    private var starterList: WKContentRuleList?
    /// Components whose lists and advanced rules apply (`ads` always).
    private var enabledComponents: Set<String> = [FilterCatalog.ads, FilterCatalog.cookies]
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []
    private var disabledSites: Set<String> = []
    /// Session-only per-site choices (private windows): site → blocking on. Never
    /// written to disk; they take precedence over `disabledSites` until cleared.
    private var sessionOverrides: [String: Bool] = [:]
    /// Sites the user chose to visit although the lists block them as a whole page ("Visit
    /// anyway" on Kite's blocked-page screen): no blocking there until Kite quits, in every window.
    private var visitAnywaySites: [Bool: Set<String>] = [:]
    private var controllers: [ObjectIdentifier: AttachedController] = [:]
    private var counts: [ObjectIdentifier: BlockedCount] = [:]
    private lazy var frameProxy = FrameMessageProxy(blocker: self)
    private lazy var bootstrapScript = WKUserScript(source: InjectionBuilder.frameBootstrap, injectionTime: .atDocumentStart,
                                                    forMainFrameOnly: false, in: BlockerWorld.own)
    /// Generic element hiding (see `GenericCosmetics`).
    private let generic = GenericCosmetics()
    private lazy var genericHandler = GenericCosmeticsHandler(blocker: self)
    private lazy var genericScript = WKUserScript(source: InjectionBuilder.genericCosmeticsScript, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: BlockerWorld.own)
    private lazy var genericCrossOriginScript = WKUserScript(source: InjectionBuilder.genericCosmeticsCrossOriginScript, injectionTime: .atDocumentStart,
                                                             forMainFrameOnly: false, in: BlockerWorld.own)
    /// Puts the present rules' token filter (`GenericCosmetics.TokenFilter`) into the generic hiding script. After
    /// a rule change (`pushing`) every attached tab gets the script for the frames it makes from now on, and the
    /// documents already there get the filter itself. In this order: a document that begins meanwhile has one of
    /// the two scripts and is reached by the push.
    private func refreshTokenFilter(pushing: Bool = false) {
        guard AttachedController.canRunNow else { return }   // else no page may have a filter: it could get outdated
        let filter = generic.tokenFilter
        guard filter.version != scriptFilterVersion else { return }
        scriptFilterVersion = filter.version
        let source = InjectionBuilder.makeGenericCosmeticsScript(lazyFrameSize: !Self.researchOff.contains("lazyframesize"), tokenFilter: filter)
        genericScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: BlockerWorld.own)
        guard pushing else { return }   // at launch: the documents there so far have no filter, they ask for every name
        let name = InjectionBuilder.filterFunction
        let push = WKUserScript(source: "window.\(name)&&window.\(name)(\(filter.arguments));void 0;",
                                injectionTime: .atDocumentStart, forMainFrameOnly: false, in: BlockerWorld.own)
        for state in controllers.values where state.hasGenericScript {
            state.setGenericScript(genericScript(for: state.currentURL, suppressed: state.suppressed))
            state.runNow(push)
        }
    }
    private var scriptFilterVersion = 0
    #if DEBUG
    private var askedNames: Set<String>?
    #endif

    private var popupMatcher: PopupMatcher?
    /// Brave's debounce rules (`Debouncer`), read on first use (after `start`).
    private var debouncerCache: Debouncer?
    private var debouncer: Debouncer? {
        if debouncerCache == nil, let paths { debouncerCache = Debouncer(resources: paths.resources) }
        return debouncerCache
    }
    /// `QueryFilter`'s compiled list (nil until compiled, or if it did not).
    private var queryList: WKContentRuleList?
    private var stripsParameters = true
    private var scheduler: UpdateScheduler?
    private var updating = false
    /// BlockerKit's worker process (`Options.workerExecutable`), if the app has one.
    private var worker: WorkerClient? { options.workerExecutable.map(WorkerClient.init(executable:)) }

    private init() {}

    // MARK: - Start

    /// Kicks off preparation in the background and returns immediately. Rules are
    /// stored in `<appSupportDirectory>/BlockerKit/`. Calling it again does nothing.
    public func start(appSupportDirectory: URL, options: Options = Options()) {
        guard paths == nil else { return }
        let resources = options.resourceDirectory
            ?? Bundle.main.resourceURL!.appendingPathComponent("Blocker", isDirectory: true)
        PublicSuffixList.resourceDirectory = resources.appendingPathComponent("psl", isDirectory: true)
        let paths = BlockerPaths(resources: resources,
                                 root: appSupportDirectory.appendingPathComponent("BlockerKit", isDirectory: true))
        self.paths = paths
        self.options = options
        if !options.blocksCookieNotices { enabledComponents.remove(FilterCatalog.cookies) }
        if options.blocksCloakedTrackers { enabledComponents.insert(FilterCatalog.cname) }
        stripsParameters = options.stripsTrackingParameters
        disabledSites = Allowlist.load(from: paths.allowlist)
        let library = ScriptLibrary(resources: resources, cache: paths.mapped)
        self.library = library
        engine = AdvancedEngine(library: library, enabled: enabledComponents)
        nativeStore = NativeRuleLists(storeURL: paths.ruleListStore)
        let started = ContinuousClock.now
        Task { await self.prepare(started: started) }
        Task {
            // A few dozen fixed patterns: compiled once (milliseconds), looked up afterwards.
            queryList = await QueryFilter.load(storeURL: paths.ruleListStore)
            for state in controllers.values { state.applyLists(activeLists) }
        }
    }

    /// The plans the first navigation needs, made before it asks (it comes 30-50 ms after the
    /// engines are open): the launch's page and the embedded players' scripts, which otherwise
    /// cost the main thread ~25 ms inside that navigation's policy decision.
    nonisolated private static func warm(_ engine: AdvancedEngine) async {
        for url in engine.takeEarly() { engine.warm(url, topURL: nil) }
        await withTaskGroup(of: Void.self) { group in
            for document in EmbeddedPlayers.documents {
                group.addTask { engine.warm(document.url, topURL: document.topURL) }
            }
        }
    }

    /// Returns once the native lists are ready (immediately if they are).
    public func whenReady() async {
        if isReady { return }
        await withCheckedContinuation { readyWaiters.append($0) }
    }

    /// Start-up work is over: native lists, advanced engines, generic indexes and popup
    /// tables are in place (compiled, built or looked up). An app without a worker
    /// process (iOS) uses it to hand the compile's freed memory back to the system.
    public private(set) var isSettled = false
    private var settledWaiters: [CheckedContinuation<Void, Never>] = []

    /// Returns once start-up work is over (immediately if it is). See `isSettled`.
    public func whenSettled() async {
        if isSettled { return }
        await withCheckedContinuation { settledWaiters.append($0) }
    }

    private func finishSettled() {
        isSettled = true
        let waiters = settledWaiters
        settledWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func prepare(started: ContinuousClock.Instant) async {
        guard let paths, let engine, let library, let nativeStore else { return }
        let extraRules = options.additionalAdvancedRules
        let rules: ActiveRules
        do {
            rules = try await Task.detached(priority: .userInitiated) { try Self.loadActiveRules(paths: paths) }.value
        } catch {
            blockerLog.fault("BlockerKit data missing: \(error.localizedDescription, privacy: .public)")
            finishReady()
            finishSettled()
            return
        }
        activeRules = rules

        // Advanced engines and generic element hiding, in parallel with the native lists.
        let generic = self.generic
        let worker = self.worker
        // First launch / new rule set: the engine build and the table decoding run in the
        // worker, in parallel with the lists; this process then opens what it wrote.
        var advancedPrep: Task<Bool, Never>?
        if let worker, !Self.advancedCachesExist(rules, extraRules: extraRules, paths: paths) {
            advancedPrep = Task { @MainActor in
                await worker.run(WorkerRequest(job: .advanced, resources: paths.resources.path, root: paths.root.path,
                                               rules: rules, extraRules: extraRules), qos: .userInitiated) { _ in }
            }
        }
        // The scriptlet tables (~10 ms to read) don't depend on the rule set: read meanwhile.
        let tables = Task.detached(priority: .userInitiated) { library.preload() }
        let engineTask = Task.detached(priority: .userInitiated) { () -> (Double, Bool)? in
            let workerBuilt = await advancedPrep?.value ?? false
            generic.install(Self.loadGeneric(rules, paths: paths))
            let openStart = ContinuousClock.now
            var result = Self.openEngines(rules, extraRules: extraRules, paths: paths)
            if result == nil, rules.origin != "bundled", let bundled = try? BundledManifest.load(from: paths.resources).activeRules {
                // Downloaded scriptlet / CSS rules that do not open: the bundled ones instead.
                blockerLog.error("Downloaded advanced rules failed; using the bundled ones")
                result = Self.openEngines(bundled, extraRules: extraRules, paths: paths)
            }
            guard let (opened, builtHere) = result else { return nil }
            let built = builtHere || workerBuilt
            engine.install(opened)
            let milliseconds = elapsedMilliseconds(since: openStart)
            // On its own: the popup tables wait for this task.
            Task.detached(priority: .userInitiated) {
                await tables.value
                await Self.warm(engine)
            }
            // Decoding and building left temporaries behind: hand the pages back.
            MemoryRelief.relieve(built ? "engine-build" : "engine-open")
            return (milliseconds, built)
        }

        do {
            // Each list goes into the open tabs as soon as it is ready. On a first launch the starter
            // list comes first: the biggest trackers' blocks are in the last ads list to compile.
            let (lists, timing) = try await loadNativeLists(rules, store: nativeStore, paths: paths, worker: worker, interim: { [weak self] previous, uncovered in
                guard let self else { return }
                if uncovered { self.loadStarter(nativeStore, resources: paths.resources, started: started) }
                // The lists of the previous rule set block until their replacements have compiled.
                guard !previous.isEmpty else { return }
                self.interimLists = previous
                self.metrics.interimListCount = previous.count
                self.metrics.firstListReadyMilliseconds = elapsedMilliseconds(since: started)
                for state in self.controllers.values { state.applyLists(self.activeLists) }
            }, each: { [weak self] component, list in
                guard let self else { return }
                if self.ruleLists.isEmpty, self.interimLists.isEmpty, self.starterList == nil {
                    self.metrics.firstListReadyMilliseconds = elapsedMilliseconds(since: started)
                }
                self.ruleLists.append((component, list))
                for state in self.controllers.values { state.applyLists(self.activeLists) }
            })
            ruleLists = lists
            metrics.compiledNativeLists = timing.compiled
            metrics.nativeLookupMilliseconds = timing.lookupMilliseconds
            metrics.nativeDecompressMilliseconds = timing.decompressMilliseconds
            metrics.nativeCompileMilliseconds = timing.compileMilliseconds
            metrics.droppedInvalidRules = timing.droppedRules
            let loaded = activeRules ?? rules
            metrics.nativeRuleCount = loadable(loaded).native.reduce(0) { $0 + $1.rules }
            metrics.nativeListCount = lists.count
            metrics.rulesOrigin = loaded.origin
            metrics.rulesUpdated = loaded.updated
        } catch {
            blockerLog.error("Native rules unavailable: \(error.localizedDescription, privacy: .public)")
        }
        interimLists = []
        if ruleLists.contains(where: { $0.component == FilterCatalog.ads }) { starterList = nil }
        for state in controllers.values { state.applyLists(activeLists) }
        metrics.nativeReadyMilliseconds = elapsedMilliseconds(since: started)
        finishReady()

        if let (milliseconds, built) = await engineTask.value {
            metrics.engineOpenMilliseconds = milliseconds
            metrics.engineBuilt = built
            isAdvancedReady = true
        }
        refreshTokenFilter()
        metrics.advancedReadyMilliseconds = elapsedMilliseconds(since: started)
        blockerLog.info("Ready: native \(Int(self.metrics.nativeReadyMilliseconds)) ms, advanced \(Int(self.metrics.advancedReadyMilliseconds)) ms")

        await loadPopupRules(activeRules ?? rules).value
        finishSettled()

        // Housekeeping, never on the critical path.
        let kept = activeRules ?? rules
        let keep = Set(kept.native.map(kept.nativeIdentifier))
        Task(priority: .background) {
            await nativeStore.prune(keeping: keep)
            let engineKeys = Self.engineKeys(kept, extraRules: extraRules)
            await Task.detached(priority: .background) {
                AdvancedEngine.pruneCaches(keeping: engineKeys, paths: paths)
                GenericIndexFile.prune(keeping: Array((kept.generic ?? [:]).values) + kept.native.compactMap(\.popup), library: library, paths: paths)
            }.value
        }
        if options.automaticUpdates { startUpdateScheduler() }
    }

    /// Adds the starter list to the open tabs when it has compiled, unless the full lists are in by then.
    private func loadStarter(_ store: NativeRuleLists, resources: URL, started: ContinuousClock.Instant) {
        Task {
            guard let list = await store.starter(resources: resources), !isReady else { return }
            starterList = list
            metrics.starterReadyMilliseconds = elapsedMilliseconds(since: started)
            if ruleLists.isEmpty, interimLists.isEmpty { metrics.firstListReadyMilliseconds = metrics.starterReadyMilliseconds }
            for state in controllers.values { state.applyLists(activeLists) }
        }
    }

    /// The compiled lists that apply now (the cookie list only while that setting is on).
    /// While a new rule set compiles (`interimLists`), the previous set's list stays in
    /// every place (component + shard) whose replacement is not ready yet. Each shard
    /// carries all of its component's exceptions, so old and new shards mix safely.
    private var activeLists: [WKContentRuleList] {
        let query = stripsParameters ? queryList.map { [$0] } ?? [] : []
        let current = ruleLists.filter { enabledComponents.contains($0.component) }.map(\.list) + query + (starterList.map { [$0] } ?? [])
        guard !interimLists.isEmpty else { return current }
        let ready = Set(ruleLists.map { NativeRuleLists.slot($0.list.identifier) })
        return current + interimLists.filter {
            !ready.contains(NativeRuleLists.slot($0.identifier)) && enabledComponents.contains(NativeRuleLists.component($0.identifier))
        }
    }

    /// Falls back to the bundled lists if a downloaded list was deleted or fails to compile.
    private func loadNativeLists(_ rules: ActiveRules, store: NativeRuleLists, paths: BlockerPaths, worker: WorkerClient?,
                                 interim: @escaping @MainActor ([WKContentRuleList], Bool) -> Void,
                                 each: @escaping @MainActor (String, WKContentRuleList) -> Void) async throws
        -> ([(component: String, list: WKContentRuleList)], NativeRuleLists.Timing) {
        do {
            // The bundled lists have no fallback: one WebKit refuses is left out, the others load.
            return try await store.load(loadable(rules), paths: paths, worker: worker, skipsFailures: rules.origin == "bundled",
                                        interim: interim, each: each)
        } catch where rules.origin != "bundled" {
            blockerLog.error("Downloaded lists failed (\(error.localizedDescription, privacy: .public)); using bundled lists")
            ruleLists = []
            for state in controllers.values { state.applyLists(activeLists) }   // the starter or the previous set goes on blocking
            let bundled = try BundledManifest.load(from: paths.resources).activeRules
            activeRules?.native = bundled.native
            activeRules?.origin = "bundled"
            activeRules?.updated = bundled.updated
            return try await store.load(loadable(bundled), paths: paths, worker: worker, skipsFailures: true, each: each)
        }
    }

    /// The rule set without the lists of switchable components that are off and never compiled
    /// until switched on (the CNAME list). The cookie list is compiled either way.
    private func loadable(_ rules: ActiveRules) -> ActiveRules {
        var copy = rules
        copy.native.removeAll { $0.componentName == FilterCatalog.cname && !enabledComponents.contains(FilterCatalog.cname) }
        return copy
    }

    /// Opens (building on first use) one `AdvancedIndex` per component. `nil` if the ads index failed.
    nonisolated static func openEngines(_ rules: ActiveRules, extraRules: String?, paths: BlockerPaths)
        -> ([String: AdvancedIndex], built: Bool)? {
        var engines: [String: AdvancedIndex] = [:]
        var built = false
        for (component, source) in rules.advancedByComponent.sorted(by: { $0.key < $1.key }) {
            do {
                let extra = component == FilterCatalog.ads ? extraRules : nil
                let (opened, wasBuilt) = try AdvancedEngine.open(source: source, extraRules: extra, paths: paths)
                engines[component] = opened
                built = built || wasBuilt
            } catch {
                blockerLog.error("Advanced rules (\(component, privacy: .public)) unavailable: \(error.localizedDescription, privacy: .public)")
                if component == FilterCatalog.ads { return nil }
            }
        }
        return (engines, built)
    }

    /// Opens each component's generic element hiding index (memory-mapped; written
    /// from the list data once per rule set, off the main thread).
    nonisolated static func loadGeneric(_ rules: ActiveRules, paths: BlockerPaths) -> [String: CompactGenericIndex] {
        var indexes: [String: CompactGenericIndex] = [:]
        for (component, source) in rules.generic ?? [:] {
            do {
                indexes[component] = try GenericIndexFile.open(source, paths: paths)
            } catch {
                blockerLog.error("Generic element hiding (\(component, privacy: .public)) unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
        return indexes
    }

    /// Whether the engine caches, generic indexes and popup tables of `rules` are all on
    /// disk (a warm launch), so opening them builds nothing.
    nonisolated static func advancedCachesExist(_ rules: ActiveRules, extraRules: String?, paths: BlockerPaths) -> Bool {
        let files = FileManager.default
        let engines = rules.advancedByComponent.allSatisfy { component, source in
            files.fileExists(atPath: AdvancedEngine.cacheMarker(source: source, extraRules: component == FilterCatalog.ads ? extraRules : nil,
                                                                paths: paths).path)
        }
        let generic = (rules.generic ?? [:]).values.allSatisfy {
            files.fileExists(atPath: GenericIndexFile.url(for: $0, paths: paths).path)
                && files.fileExists(atPath: GenericIndexFile.exceptionsURL(for: $0, paths: paths).path)
        }
        let popups = rules.native.filter { $0.componentName == FilterCatalog.ads }.compactMap(\.popup).allSatisfy {
            files.fileExists(atPath: PopupRuleTable.url(for: $0, paths: paths).path)
        }
        return engines && generic && popups
    }

    nonisolated static func engineKeys(_ rules: ActiveRules, extraRules: String?) -> Set<String> {
        Set(rules.advancedByComponent.map { component, source in
            engineKey(source, extraRules: component == FilterCatalog.ads ? extraRules : nil)
        })
    }

    private func finishReady() {
        isReady = true
        let waiters = readyWaiters
        readyWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// The downloaded rules if they are complete, current-format and newer than the
    /// bundled ones (an app update can bring fresher lists than the last download).
    nonisolated static func loadActiveRules(paths: BlockerPaths) throws -> ActiveRules {
        let bundled = try BundledManifest.load(from: paths.resources).activeRules
        guard let data = try? Data(contentsOf: paths.activeRules),
              let downloaded = try? JSONDecoder.blocker.decode(ActiveRules.self, from: data) else { return bundled }
        let files = FileManager.default
        let allPresent = downloaded.native.allSatisfy { files.fileExists(atPath: paths.url(for: $0.source).path) }
            && downloaded.advancedSources.allSatisfy { files.fileExists(atPath: paths.url(for: $0).path) }
        guard allPresent, (downloaded.format ?? 1) >= (bundled.format ?? 1) else { return bundled }
        if let built = bundled.updated, let fetched = downloaded.updated, built > fetched { return bundled }
        return downloaded
    }

    nonisolated static func engineKey(_ source: RuleSource, extraRules: String?) -> String {
        guard let extraRules, !extraRules.isEmpty else { return source.sha256 }
        return DataCodec.sha256(Data((source.sha256 + "\n" + extraRules).utf8))
    }

    // MARK: - Controllers

    /// Adds the rule lists, the subframe bootstrap and its message handler to a
    /// tab's controller. Each tab (including popups) needs its own controller:
    /// BlockerKit swaps that controller's per-navigation scripts. If the lists are
    /// not ready yet they are added as soon as they are.
    /// `isPrivate`: a private window's tab. Session-only per-site choices
    /// (`setEnabled(_:for:persistent: false)`) apply to these controllers only.
    public func attach(to controller: WKUserContentController, isPrivate: Bool = false) {
        let id = ObjectIdentifier(controller)
        // Prune first: a freed controller's address can be reused by a new one, which
        // would otherwise look attached and never get the lists.
        prunesControllers()
        guard state(for: controller) == nil else { return }
        finishLink(in: controller)
        let state = AttachedController(controller: controller)
        state.isPrivate = isPrivate
        controllers[id] = state
        if !Self.researchOff.contains("bootstrap") { controller.addUserScript(bootstrapScript) }
        if !Self.researchOff.contains("generic") { state.setGenericScript(genericScript) }
        controller.add(frameProxy, contentWorld: BlockerWorld.own, name: FrameMessageProxy.name)
        controller.addScriptMessageHandler(genericHandler, contentWorld: BlockerWorld.own, name: GenericCosmeticsHandler.name)
        state.applyLists(activeLists)
    }

    /// The controller's page closed for good: drops what is known about it (its page's address). The caller removes its
    /// scripts and handlers.
    public func forget(_ controller: WKUserContentController) {
        guard state(for: controller) != nil else { return }
        controllers[ObjectIdentifier(controller)] = nil
    }

    /// Removes everything BlockerKit added to the controller.
    public func detach(from controller: WKUserContentController) {
        guard let state = state(for: controller) else { return }
        controllers[ObjectIdentifier(controller)] = nil
        state.applyLists([])
        state.setNavigationScripts(.empty)
        state.setEmbedScripts([])
        state.setGenericScript(nil)
        let others = controller.userScripts.filter {
            $0 !== bootstrapScript && $0 !== genericScript && $0 !== genericCrossOriginScript
                && $0.source != InjectionBuilder.frameBootstrap
                && $0.source != InjectionBuilder.genericCosmeticsScript
                && $0.source != InjectionBuilder.genericCosmeticsCrossOriginScript
        }
        controller.removeAllUserScripts()
        others.forEach(controller.addUserScript)
        controller.removeScriptMessageHandler(forName: FrameMessageProxy.name, contentWorld: BlockerWorld.own)
        controller.removeScriptMessageHandler(forName: GenericCosmeticsHandler.name, contentWorld: BlockerWorld.own)
    }

    /// The bookkeeping for `controller`, only if it really belongs to that object (the
    /// table is keyed by identity, and the identities of freed objects get reused).
    private func state(for controller: WKUserContentController) -> AttachedController? {
        guard let state = controllers[ObjectIdentifier(controller)], state.controller === controller else { return nil }
        return state
    }

    private func prunesControllers() {
        controllers = controllers.filter { $0.value.controller != nil }
        counts = counts.filter { $0.value.webView != nil }
    }

    // MARK: - Navigation

    /// Installs the main frame's scripts for `url` (and removes or restores the rule
    /// lists for sites with blocking turned off). Call it from
    /// `decidePolicyFor navigationResponse` — the final URL after redirects, before
    /// WebKit creates the document — and from `decidePolicyFor navigationAction`,
    /// before calling the decision handler. Synchronous and fast (cached lookups).
    public func prepareMainFrame(url: URL, in controller: WKUserContentController) {
        guard let state = state(for: controller) else { return }
        let host = url.host ?? ""
        let site = host.isEmpty ? "" : SiteKey.registrableDomain(host)
        state.currentURL = url
        state.currentSite = site
        let disabled = !site.isEmpty && isDisabled(site: site, isPrivate: state.isPrivate)
        state.suppressed = disabled
        state.applyLists(activeLists)
        state.setNavigationScripts(disabled || Self.researchOff.contains("plan") ? .empty : mainFramePlan(for: url))
        state.setEmbedScripts(disabled ? [] : embedScripts())
        state.setGenericScript(genericScript(for: url, suppressed: disabled))
    }

    private func genericScript(for url: URL?, suppressed: Bool) -> WKUserScript? {
        guard !suppressed, !Self.researchOff.contains("generic") else { return nil }
        if let url, generic.isHostExcepted(url: url, components: enabledComponents) {
            return genericCrossOriginScript
        }
        return genericScript
    }

    /// `EmbeddedPlayers`' scripts for the current rules (built once per rule set).
    private var embedCache: (generation: Int, scripts: [WKUserScript])?

    private func embedScripts() -> [WKUserScript] {
        guard let engine, engine.isReady, !Self.researchOff.contains("embed") else { return [] }
        let generation = engine.generation
        if let embedCache, embedCache.generation == generation { return embedCache.scripts }
        let scripts = EmbeddedPlayers.userScripts(engine: engine)
        embedCache = (generation, scripts)
        return scripts
    }

    /// Research A/B only: see `ResearchSwitches`.
    static var researchOff: Set<String> { ResearchSwitches.off }

    /// Convenience for `decidePolicyFor navigationAction`: main-frame navigations only.
    public func prepare(for navigationAction: WKNavigationAction, in webView: WKWebView) {
        guard navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url else { return }
        prepareMainFrame(url: url, in: webView.configuration.userContentController)
    }

    /// Call from `decidePolicyFor navigationAction` (every frame, after `prepare(for:in:)` /
    /// `prepareMainFrame`), before the decision handler: lets WebKit apply the `redirect`
    /// actions of the tab's lists in the document about to load (`$redirect` stand-ins,
    /// `$removeparam`) and, for a navigation that crosses sites, the tracking-parameter list.
    /// Without it (or on a WebKit without the SPIs, `ActiveActions`) those rules stay inert
    /// and the lists block as before. Requires `registerResources(on:)` on the configuration.
    public func prepare(_ preferences: WKWebpagePreferences, for navigationAction: WKNavigationAction, in webView: WKWebView) {
        guard ActiveActions.available, let state = state(for: webView.configuration.userContentController) else { return }
        var identifiers = state.listIdentifiers
        if let query = queryList?.identifier, identifiers.contains(query), !Self.mayStrip(navigationAction) {
            identifiers.removeAll { $0 == query }
        }
        ActiveActions.allow(identifiers, in: preferences)
    }

    /// Tracking parameters go from this navigation: a page (not a frame), GET, from another site.
    private static func mayStrip(_ action: WKNavigationAction) -> Bool {
        guard action.targetFrame?.isMainFrame == true, (action.request.httpMethod ?? "GET").uppercased() == "GET" else { return false }
        return QueryFilter.crossesSites(to: action.request.url, from: (action.value(forKey: "sourceFrame") as? WKFrameInfo)?.request.url)
    }

    /// Controllers the app never attached (its blocker is off) that hold the tracking-parameter list now.
    private let linkControllers = NSHashTable<WKUserContentController>.weakObjects()

    /// `prepare(_:for:in:)` for a tab that is not attached, so with the blocker off: tracking parameters are still
    /// removed from links, and nothing else happens. The tab holds the list only from here to the response
    /// (`finishLink(in:)`), so the page's own requests are not matched against it.
    public func prepareLink(_ preferences: WKWebpagePreferences, for navigationAction: WKNavigationAction, in webView: WKWebView) {
        let controller = webView.configuration.userContentController
        guard stripsParameters, let queryList, ActiveActions.available, state(for: controller) == nil,
              navigationAction.navigationType != .backForward, Self.mayStrip(navigationAction),
              let host = navigationAction.request.url?.host, !host.isEmpty,
              !isDisabled(site: SiteKey.registrableDomain(host.lowercased()), isPrivate: !webView.configuration.websiteDataStore.isPersistent) else { return }
        ActiveActions.add(queryList, to: controller)
        linkControllers.add(controller)
        ActiveActions.allow([queryList.identifier], in: preferences)
    }

    /// The navigation `prepareLink` prepared has its response (or another one starts).
    public func finishLink(in controller: WKUserContentController) {
        guard linkControllers.count > 0, linkControllers.contains(controller) else { return }
        linkControllers.remove(controller)
        if state(for: controller) == nil, let queryList { controller.remove(queryList) }
    }

    /// Registers the URL scheme of the `$redirect` stand-ins (`StandIn`) on a configuration,
    /// before its web view is made. Once per configuration; popups share their opener's.
    public static func registerResources(on configuration: WKWebViewConfiguration) {
        guard configuration.urlSchemeHandler(forURLScheme: StandIn.scheme) == nil else { return }
        configuration.setURLSchemeHandler(standInHandler, forURLScheme: StandIn.scheme)
    }

    private static let standInHandler = StandInSchemeHandler(token: ActiveActions.token) { ContentBlocker.shared.library }

    /// Convenience for `decidePolicyFor navigationResponse`: main-frame responses only.
    /// Also resets the tab's blocked count, since a new document starts.
    public func prepare(for navigationResponse: WKNavigationResponse, in webView: WKWebView) {
        guard navigationResponse.isForMainFrame, let url = navigationResponse.response.url else { return }
        if navigationResponse.canShowMIMEType { resetBlockedCount(for: webView) }
        prepareMainFrame(url: url, in: webView.configuration.userContentController)
    }

    private func mainFramePlan(for url: URL) -> InjectionPlan {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let engine, let library else { return .empty }
        if let plan = engine.plan(for: url, topURL: nil) { return plan }
        // Engine still opening (first launch only): keep YouTube's early player-data rules.
        return EarlyYouTube.plan(for: url, library: library) ?? .empty
    }

    /// The subframe bootstrap's message: look the frame up and inject its rules, if any.
    func handleFrameMessage(_ message: WKScriptMessage, controller: WKUserContentController) {
        let frame = message.frameInfo
        guard !frame.isMainFrame, let webView = message.webView, let engine,
              let state = state(for: controller) else { return }
        if !state.currentSite.isEmpty, isDisabled(site: state.currentSite, isPrivate: state.isPrivate) { return }
        let origin = frame.securityOrigin
        guard origin.protocol == "http" || origin.protocol == "https", !origin.host.isEmpty else { return }
        // `[document.URL, ...location.ancestorOrigins]` (a bare string from an older bootstrap).
        let body = message.body as? [Any]
        let reported = (body?.first as? String) ?? (message.body as? String ?? "")
        let ancestorHosts = (body?.dropFirst() ?? []).compactMap { ($0 as? String).flatMap(URL.init(string:))?.host?.lowercased() }
        var frameURL: URL?
        if let url = URL(string: reported), url.host?.lowercased() == origin.host.lowercased(),
           url.scheme?.lowercased() == origin.protocol {
            frameURL = url
        } else {
            // about:blank / srcdoc frames inherit their creator's origin.
            frameURL = URL(string: "\(origin.protocol)://\(origin.host)\(origin.port > 0 ? ":\(origin.port)" : "")/")
        }
        // An embedded player WebKit already gave its rules at document start (`EmbeddedPlayers`).
        if let frameURL, state.hasEmbedScripts, EmbeddedPlayers.covers(frameURL) { return }
        guard let frameURL,
              let plan = engine.plan(for: frameURL, topURL: webView.url ?? state.currentURL,
                                     ancestors: ancestorHosts.isEmpty ? nil : ancestorHosts, documentGuard: reported),
              !plan.isEmpty else { return }
        if let source = plan.isolatedSource {
            webView.evaluateJavaScript(source, in: frame, in: plan.isolatedWorld, completionHandler: nil)
        }
        if let source = plan.pageSource {
            webView.evaluateJavaScript(source, in: frame, in: .page, completionHandler: nil)
        }
    }

    /// The generic element hiding script's question: the CSS for the tokens it saw,
    /// or `nil` (generic hiding off: per-site switch, `$generichide`, not a web page).
    /// To a question with an outdated token filter, the answer is `[CSS or null, version, bits, fragments]`.
    func genericAnswer(for message: WKScriptMessage, controller: WKUserContentController) -> Any? {
        let css = genericCSS(for: message, controller: controller)
        guard let version = (message.body as? [String: Any])?["v"] as? Int, version != 0 else { return css }
        let filter = generic.tokenFilter
        guard version != filter.version else { return css }
        let fragments = (try? JSONDecoder().decode([String].self, from: Data(filter.fragments.utf8))) ?? []
        return [css ?? NSNull() as Any, filter.version, filter.bits, fragments]
    }

    private func genericCSS(for message: WKScriptMessage, controller: WKUserContentController) -> String? {
        guard let state = state(for: controller), !state.suppressed, let body = message.body as? [String: Any] else { return nil }
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard origin.protocol == "http" || origin.protocol == "https", !origin.host.isEmpty else { return nil }
        if !frame.isMainFrame, !state.currentSite.isEmpty, isDisabled(site: state.currentSite, isPrivate: state.isPrivate) { return nil }
        let reported = body["u"] as? String ?? ""
        let url: URL
        if let parsed = URL(string: reported), parsed.host?.lowercased() == origin.host.lowercased(),
           parsed.scheme?.lowercased() == origin.protocol {
            url = parsed
        } else if let fallback = URL(string: "\(origin.protocol)://\(origin.host)\(origin.port > 0 ? ":\(origin.port)" : "")/") {
            url = fallback   // about:blank / srcdoc frames: their creator's origin
        } else {
            return nil
        }
        let topURL = frame.isMainFrame ? nil : (message.webView?.url ?? state.currentURL)
        #if DEBUG
        if askedNames != nil { askedNames?.formUnion(body["t"] as? [String] ?? []) }
        #endif
        return generic.reply(tokens: body["t"] as? [String] ?? [], first: body["f"] as? Bool ?? false,
                             url: url, topURL: topURL, components: enabledComponents)
    }

    // MARK: - Popups

    /// Whether a new window/tab for `url` opened by the page at `opener` may open.
    /// Call from `WKUIDelegate.webView(_:createWebViewWith:for:windowFeatures:)` and
    /// return `nil` when this is `false`. Evaluates the lists' `$popup` / `$document`
    /// block rules and their exceptions (AdGuard semantics: `$domain` and
    /// `$third-party` refer to the opener). A few microseconds; `true` when the
    /// opener's site has blocking turned off or the rules are still loading.
    public func shouldAllowPopup(url: URL, opener: URL?, isPrivate: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return true }
        if let host = opener?.host, !host.isEmpty, isDisabled(site: SiteKey.registrableDomain(host), isPrivate: isPrivate) { return true }
        guard let popupMatcher else { return true }
        return !popupMatcher.blocks(url: url, opener: opener)
    }

    /// `true` for the navigation error WebKit reports when a content rule list blocked
    /// a frame's document (`WebKitErrorDomain` 104). A popup (or tab) whose first load
    /// fails with it was blocked by the full lists: close it instead of showing it empty.
    public nonisolated static func isContentBlockerError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "WebKitErrorDomain" && error.code == 104
    }

    @discardableResult
    private func loadPopupRules(_ rules: ActiveRules) -> Task<Void, Never> {
        guard let paths else { return Task {} }
        let sources = rules.native.filter { $0.componentName == FilterCatalog.ads }.compactMap(\.popup)
        return Task {
            let matcher = await Task.detached(priority: .utility) { () -> PopupMatcher? in
                // Memory-mapped tables, written from the JSON once per rule set.
                let tables = sources.compactMap { source -> PopupRuleTable? in
                    do { return try PopupRuleTable.open(source, paths: paths) } catch {
                        blockerLog.error("Popup rules unavailable: \(error.localizedDescription, privacy: .public)")
                        return nil
                    }
                }
                return tables.isEmpty ? nil : PopupMatcher(tables: tables)
            }.value
            self.popupMatcher = matcher
        }
    }

    // MARK: - Per-site toggle

    /// Whether blocking is on for the site (registrable domain) of `host`; with
    /// `isPrivate`, as private windows see it (their session-only choices included).
    public func isEnabled(for host: String, isPrivate: Bool = false) -> Bool {
        !isDisabled(site: SiteKey.registrableDomain(host), isPrivate: isPrivate)
    }

    /// The site (registrable domain, e.g. `example.co.uk`) the per-site toggle
    /// applies to for `host`: what a Shields UI should show.
    public nonisolated static func site(for host: String) -> String { SiteKey.registrableDomain(host) }

    /// Session-only choices are made in private windows and count only there.
    private func isDisabled(site: String, isPrivate: Bool) -> Bool {
        if visitAnywaySites[isPrivate]?.contains(site) == true { return true }
        if isPrivate, let enabled = sessionOverrides[site] { return !enabled }
        return disabledSites.contains(site)
    }

    /// Turns blocking on or off for the site (registrable domain, e.g. `example.co.uk`)
    /// of `host`, persistently. Tabs showing that site get their rule lists removed or
    /// restored right away; reload them to apply the change to the current page.
    /// "Visit anyway" for a page the lists block as a whole (`isContentBlockerError` on a
    /// main-frame load): blocking stays off for `host`'s site until Kite quits; nothing is saved.
    public func allowUntilQuit(_ host: String, isPrivate: Bool = false) {
        let site = SiteKey.registrableDomain(host)
        guard !site.isEmpty, visitAnywaySites[isPrivate, default: []].insert(site).inserted else { return }
        siteStateChanged(site, privateOnly: isPrivate)
    }

    public func setEnabled(_ enabled: Bool, for host: String) {
        setEnabled(enabled, for: host, persistent: true)
    }

    /// `persistent: false` (private windows): the choice lasts until
    /// `clearSessionOverrides()` (or quitting) and is never written to disk; the
    /// saved allowlist is left as it is. A persistent change drops any session
    /// choice for the site.
    public func setEnabled(_ enabled: Bool, for host: String, persistent: Bool) {
        let site = SiteKey.registrableDomain(host)
        guard !site.isEmpty else { return }
        visitAnywaySites[!persistent]?.remove(site)
        if persistent {
            sessionOverrides[site] = nil
            // Every profile's Kite (a process each) shares the file: start from what is saved now, so the
            // switches another profile made since this one started are kept, not overwritten with an older copy.
            if let paths, let saved = Allowlist.saved(at: paths.allowlist), saved != disabledSites {
                let changed = saved.symmetricDifference(disabledSites)
                disabledSites = saved
                for other in changed where other != site { siteStateChanged(other) }
            }
            if enabled == disabledSites.contains(site) {
                if enabled { disabledSites.remove(site) } else { disabledSites.insert(site) }
                if let paths { Allowlist.save(disabledSites, to: paths.allowlist) }
            }
        } else {
            sessionOverrides[site] = enabled == !disabledSites.contains(site) ? nil : enabled
        }
        siteStateChanged(site, privateOnly: !persistent)
    }

    /// Forgets every session-only choice (call when the last private window closes).
    public func clearSessionOverrides() {
        let sites = Set(sessionOverrides.keys).union(visitAnywaySites.removeValue(forKey: true) ?? [])
        sessionOverrides.removeAll()
        for site in sites { siteStateChanged(site, privateOnly: true) }
    }

    /// Re-applies lists and scripts to the tabs showing `site` whose state changed
    /// (`privateOnly`: a session-only choice, which normal tabs never see).
    private func siteStateChanged(_ site: String, privateOnly: Bool = false) {
        defer { onSiteBlockingChanged?() }
        for state in controllers.values where state.currentSite == site && (state.isPrivate || !privateOnly) {
            let enabled = !isDisabled(site: site, isPrivate: state.isPrivate)
            guard state.suppressed == enabled else { continue }   // already as it should be
            state.suppressed = !enabled
            state.applyLists(activeLists)
            if let url = state.currentURL {
                state.setNavigationScripts(enabled ? mainFramePlan(for: url) : .empty)
            }
            state.setEmbedScripts(enabled ? embedScripts() : [])
            state.setGenericScript(genericScript(for: state.currentURL, suppressed: !enabled))
        }
    }

    /// Sites (registrable domains) with blocking turned off persistently.
    public var disabledSiteList: [String] { disabledSites.sorted() }

    /// Every site (registrable domain) with blocking off as `isPrivate` windows see it right now: the saved
    /// allowlist and "Visit anyway" sites, and in private windows their session-only choices.
    public func disabledSites(isPrivate: Bool) -> Set<String> {
        var sites = disabledSites.union(visitAnywaySites[isPrivate] ?? [])
        if isPrivate {
            for (site, enabled) in sessionOverrides { if enabled { sites.remove(site) } else { sites.insert(site) } }
        }
        return sites
    }

    // MARK: - Cookie notices

    /// Hide cookie-consent notices (the EasyList Cookie list). Applies to open tabs at
    /// once (their current page keeps what it has until it reloads or navigates).
    public var blocksCookieNotices: Bool {
        get { enabledComponents.contains(FilterCatalog.cookies) }
        set {
            guard newValue != blocksCookieNotices else { return }
            if newValue { enabledComponents.insert(FilterCatalog.cookies) } else { enabledComponents.remove(FilterCatalog.cookies) }
            engine?.setEnabled(enabledComponents)
            for state in controllers.values {
                state.applyLists(activeLists)
                if !state.suppressed, let url = state.currentURL { state.setNavigationScripts(mainFramePlan(for: url)) }
                if !state.suppressed { state.setEmbedScripts(embedScripts()) }
                state.setGenericScript(genericScript(for: state.currentURL, suppressed: state.suppressed))
            }
        }
    }

    // MARK: - CNAME-cloaked trackers

    /// Block AdGuard's CNAME-cloaked trackers (`FilterCatalog.cname`). Switching it on compiles the
    /// list (in the worker, a few seconds) and then adds it to the open tabs.
    public var blocksCloakedTrackers: Bool {
        get { enabledComponents.contains(FilterCatalog.cname) }
        set {
            guard newValue != blocksCloakedTrackers else { return }
            if newValue { enabledComponents.insert(FilterCatalog.cname) } else { enabledComponents.remove(FilterCatalog.cname) }
            for state in controllers.values { state.applyLists(activeLists) }
            guard newValue, let rules = activeRules, let paths, let nativeStore,
                  !ruleLists.contains(where: { $0.component == FilterCatalog.cname }) else { return }
            var cname = rules
            cname.native = rules.native.filter { $0.componentName == FilterCatalog.cname }
            guard !cname.native.isEmpty else { return }
            let worker = self.worker
            Task { @MainActor in
                guard let (lists, _) = try? await nativeStore.load(cname, paths: paths, worker: worker, qos: .utility, each: { _, _ in }),
                      self.activeRules?.native == rules.native else { return }
                self.ruleLists.removeAll { $0.component == FilterCatalog.cname }
                self.ruleLists += lists
                for state in self.controllers.values { state.applyLists(self.activeLists) }
            }
        }
    }

    // MARK: - Tracking parameters and redirectors

    /// Where a main-frame navigation really goes when it is to a known tracking redirector
    /// (`Debouncer`, Brave's debounce rules): load that instead and cancel this one, so the
    /// tracker never sees the visit. nil for anything else, for non-GET navigations, reloads,
    /// back / forward, with the link-tracking setting off (`stripsTrackingParameters`) or on a
    /// redirector whose site has blocking turned off.
    public func debouncedURL(for navigationAction: WKNavigationAction) -> URL? {
        guard stripsParameters, navigationAction.targetFrame?.isMainFrame == true,
              (navigationAction.request.httpMethod ?? "GET").uppercased() == "GET",
              navigationAction.navigationType != .backForward, navigationAction.navigationType != .reload,
              let url = navigationAction.request.url, let host = url.host, !host.isEmpty,
              !isDisabled(site: SiteKey.registrableDomain(host.lowercased()),
                          isPrivate: navigationAction.targetFrame?.webView?.configuration.websiteDataStore.isPersistent == false),
              let debouncer else { return nil }
        return debouncer.destination(for: url)
    }

    /// Remove tracking parameters from cross-site navigations (`QueryFilter`). Applies to
    /// the next navigation of every tab.
    public var stripsTrackingParameters: Bool {
        get { stripsParameters }
        set {
            guard newValue != stripsParameters else { return }
            stripsParameters = newValue
            for state in controllers.values { state.applyLists(activeLists) }
        }
    }

    /// When the online filter lists were last checked (nil: never, bundled lists in use).
    public var lastUpdateCheck: Date? { paths.flatMap { FilterUpdater.lastCheck(paths: $0) } }

    /// The lists BlockerKit uses (name, component), for a settings page.
    public static var filterListNames: [(name: String, component: String)] {
        FilterCatalog.lists.map { ($0.name, $0.component) }
    }

    // MARK: - Blocked counter

    /// Requests blocked in the tab's current page.
    public func blockedCount(for webView: WKWebView) -> Int {
        counts[ObjectIdentifier(webView)].flatMap { $0.webView === webView ? $0.value : nil } ?? 0
    }

    public func resetBlockedCount(for webView: WKWebView) {
        let id = ObjectIdentifier(webView)
        unhidden[id] = nil
        guard let count = counts[id], count.value != 0 else { return }
        counts[id]?.value = 0
        counts[id]?.recent = []
        onBlockedCountChanged?(webView, 0)
    }

    /// Forward WebKit's private navigation-delegate callback here. Implement in the
    /// app's `WKNavigationDelegate` (an `NSObject`):
    ///
    ///     @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    ///     func _webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
    ///                   performedAction action: NSObject, forURL url: URL) {
    ///         ContentBlocker.shared.webView(webView, contentRuleListWithIdentifier: identifier,
    ///                                       performedAction: action, forURL: url)
    ///     }
    ///
    /// Only blocked loads from BlockerKit's lists are counted.
    public func webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                        performedAction action: NSObject?, forURL url: URL?) {
        guard identifier.hasPrefix(NativeRuleLists.identifierPrefix) else { return }
        // A request answered with a stand-in (`$redirect`) counts as blocked, as in uBlock Origin;
        // a removed parameter (`$removeparam`) does not.
        let standIn = url?.scheme == StandIn.scheme
        if let action, action.responds(to: NSSelectorFromString("blockedLoad")),
           (action.value(forKey: "blockedLoad") as? Bool) == false, !standIn {
            return
        }
        let id = ObjectIdentifier(webView)
        var count = counts[id].flatMap { $0.webView === webView ? $0 : nil } ?? BlockedCount(webView: webView)
        // WebKit reports a request once per list that acted on it (every shard starts with the same
        // stand-in redirects), and a preloaded resource again when the page requests it: one count per
        // URL within 250 ms. (A stand-in's URL is the stand-in's, so two requests answered with the same
        // stand-in that close together count once.)
        let key = url?.absoluteString ?? ""
        let now = ContinuousClock.now
        if count.recent.contains(where: { $0.url == key && now - $0.time < .milliseconds(250) }) { return }
        count.recent.append((key, now))
        if count.recent.count > 8 { count.recent.removeFirst() }
        count.value += 1
        counts[id] = count
        if let url, !standIn {
            collapseBlockedElements(url, in: webView)
            if let vendor = AntiFlicker.vendor(for: url) { unhide(vendor, in: webView) }
        }
        sessionBlockedCount += 1
        lifetimeBlockedCount += 1
        scheduleLifetimeSave()
        onBlockedCountChanged?(webView, count.value)
    }

    /// Requests another engine blocked in `webView`'s current page (Kite's Chromium tabs, whose
    /// uBlock Origin reports them): counted like WebKit's, into the tab's count and the totals.
    /// `count` is how many were blocked since that engine's previous report.
    public func noteBlockedRequests(_ count: Int, in webView: WKWebView) {
        guard count > 0 else { return }
        let id = ObjectIdentifier(webView)
        var entry = counts[id].flatMap { $0.webView === webView ? $0 : nil } ?? BlockedCount(webView: webView)
        entry.value += count
        counts[id] = entry
        sessionBlockedCount += count
        lifetimeBlockedCount += count
        scheduleLifetimeSave()
        onBlockedCountChanged?(webView, entry.value)
    }

    private func scheduleLifetimeSave() {
        guard !lifetimeSaveScheduled else { return }
        lifetimeSaveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self else { return }
            self.lifetimeSaveScheduled = false
            UserDefaults.standard.set(self.lifetimeBlockedCount, forKey: Self.lifetimeKey)
        }
    }

    // MARK: - Collapsing blocked elements

    /// Blocked URLs per web view, waiting for the next collapse pass.
    private var collapseQueue: [ObjectIdentifier: CollapseBatch] = [:]

    /// Hides the frames, images and media of the main frame whose load was blocked, as
    /// uBlock Origin does: WebKit leaves a blocked `<iframe width=728 height=90>` (or a
    /// broken image) as an empty box. Batched: one pass per ~50 ms of blocked requests,
    /// in BlockerKit's content world (one `querySelectorAll`, a `Set` lookup per element).
    private func collapseBlockedElements(_ url: URL, in webView: WKWebView) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return }
        let id = ObjectIdentifier(webView)
        if let batch = collapseQueue[id], batch.webView === webView {
            if batch.urls.count < 256 { batch.urls.insert(url.absoluteString) }
            return
        }
        let batch = CollapseBatch(webView: webView)
        batch.urls.insert(url.absoluteString)
        collapseQueue[id] = batch
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, let batch = self.collapseQueue[id], batch.webView === webView else { return }
            self.collapseQueue[id] = nil
            guard let data = try? JSONSerialization.data(withJSONObject: Array(batch.urls)),
                  let list = String(data: data, encoding: .utf8) else { return }
            webView.evaluateJavaScript(Self.collapseScript + "(" + list + ")", in: nil, in: BlockerWorld.own, completionHandler: nil)
        }
    }

    private static let collapseScript = "(u=>{const s=new Set(u);for(const e of document.querySelectorAll('iframe,frame,img,embed,object,video'))"
        + "{const v=e.src||e.data;if(v&&s.has(v))e.style.setProperty('display','none','important')}})"

    // MARK: - Anti-flicker

    /// The last unhide per web view: (vendor, page, time), so a burst of blocked requests of one
    /// vendor on one page runs the script once.
    private var unhidden: [ObjectIdentifier: UnhideRecord] = [:]

    private struct UnhideRecord {
        weak var webView: WKWebView?
        var vendor: String
        var page: URL?
        var time: ContinuousClock.Instant
    }

    /// Unhide scripts run since launch (for tests: pages without a blocked A/B vendor get none).
    public private(set) var antiFlickerRuns = 0

    /// Kite blocked a request of an A/B-testing vendor (`AntiFlicker`): remove that vendor's page hiding
    /// now instead of after the snippet's 1–4 s timeout. At once (no batching: every frame counts) in
    /// BlockerKit's content world, main frame.
    private func unhide(_ vendor: AntiFlicker.Vendor, in webView: WKWebView) {
        let id = ObjectIdentifier(webView)
        let now = ContinuousClock.now
        if let last = unhidden[id], last.webView === webView, last.vendor == vendor.name, last.page == webView.url,
           now - last.time < .seconds(1) { return }
        if unhidden.count > 64 { unhidden = unhidden.filter { $0.value.webView != nil } }
        unhidden[id] = UnhideRecord(webView: webView, vendor: vendor.name, page: webView.url, time: now)
        antiFlickerRuns += 1
        webView.evaluateJavaScript(InjectionBuilder.unhideScript(styles: vendor.styles, rootClasses: vendor.rootClasses),
                                   in: nil, in: BlockerWorld.own, completionHandler: nil)
    }

    // MARK: - Updates

    /// Checks the online filter lists now (normally done automatically about once
    /// a day in the background) and applies changed lists to every attached tab.
    public enum UpdateOutcome: Sendable, Equatable {
        /// New lists are compiled and active in every attached tab (`onRulesChanged` fired).
        case updated
        /// The servers reported no change (conditional GET) or the converted rules are identical.
        case unchanged
        /// Checked less than ~20 h ago (only when `force` is false).
        case notDue
        /// Another check is running (in this or another process).
        case busy
        case failed(String)
    }

    @discardableResult
    public func checkForUpdates(force: Bool = true) async -> UpdateOutcome {
        guard let paths else { return .failed("not started") }
        guard !updating else { return .busy }
        updating = true
        defer { updating = false }
        let resources = paths.resources
        var outcome: FilterUpdater.Outcome?
        let cloaked = enabledComponents.contains(FilterCatalog.cname)
        if let worker {
            // Download, conversion, compile and cache builds in the worker (~380 MB peak that
            // would otherwise partly stay in this process); applying is then a lookup.
            var reported: FilterUpdater.Outcome?
            var rules: ActiveRules?
            var request = WorkerRequest(job: .update, resources: resources.path, root: paths.root.path,
                                        extraRules: options.additionalAdvancedRules, force: force)
            if !cloaked { request.skipComponents = [FilterCatalog.cname] }
            let finished = await worker.run(request, qos: force ? .userInitiated : .background) { line in
                if line.hasPrefix("rules "), let data = Data(base64Encoded: String(line.dropFirst(6))) {
                    rules = try? JSONDecoder.blocker.decode(ActiveRules.self, from: data)
                    return
                }
                guard line.hasPrefix("outcome ") else { return }
                let parts = line.dropFirst(8).split(separator: " ", maxSplits: 1)
                switch parts.first {
                case "notDue": reported = .notDue
                case "busy": reported = .busy
                case "unchanged": reported = .unchanged
                case "failed": reported = .failed(parts.count > 1 ? String(parts[1]) : "")
                default: break
                }
            }
            if let rules { outcome = .changed(rules) } else if finished { outcome = reported }
            // A worker that failed is not redone here: the rules in use stay until the next check.
            if outcome == nil { outcome = .failed("worker failed") }
        }
        if outcome == nil {
            // No worker (tests, tools): the same update in this process; the conversion still
            // runs in kite-filter-tool (`FilterTool`).
            outcome = await Task.detached(priority: .background) {
                let outcome = await FilterUpdater(paths: paths, localRules: resources.appendingPathComponent("local-rules.txt"),
                                                  cloakedTrackers: cloaked)
                    .update(force: force)
                // The conversion frees hundreds of MB of temporaries: hand the pages back now.
                MemoryRelief.relieve("update-conversion")
                return outcome
            }.value
        }
        guard let outcome else { return .failed("no outcome") }
        switch outcome {
        case .notDue: return .notDue
        case .busy: return .busy
        case .failed(let message): return .failed(message)
        case .unchanged: return .unchanged
        case .changed(let rules):
            do {
                try await apply(rules)
                MemoryRelief.relieve("update-applied")
                return .updated
            } catch {
                blockerLog.error("Could not apply updated lists: \(error.localizedDescription, privacy: .public)")
                return .failed(error.localizedDescription)
            }
        }
    }

    /// Compiles and opens the new rules off the critical path, then swaps them in.
    private func apply(_ rules: ActiveRules) async throws {
        guard let paths, let nativeStore, let engine, let library else { return }
        let extraRules = options.additionalAdvancedRules
        let (lists, timing) = try await nativeStore.load(loadable(rules), paths: paths, worker: worker, qos: .background) { _, _ in }
        let generic = self.generic
        await Task.detached(priority: .background) { generic.install(Self.loadGeneric(rules, paths: paths)) }.value
        refreshTokenFilter(pushing: true)
        let opened: Bool = await Task.detached(priority: .background) {
            guard let (engines, _) = Self.openEngines(rules, extraRules: extraRules, paths: paths) else { return false }
            engine.install(engines)
            library.preload()
            await Self.warm(engine)   // not in the next page's policy decision
            return true
        }.value
        let previous = activeRules
        ruleLists = lists
        activeRules = rules
        if opened { isAdvancedReady = true }
        let data = try JSONEncoder.blocker.encode(rules)
        try data.write(to: paths.activeRules, options: .atomic)
        for state in controllers.values { state.applyLists(activeLists) }
        loadPopupRules(rules)
        metrics.nativeRuleCount = loadable(rules).native.reduce(0) { $0 + $1.rules }
        metrics.nativeListCount = lists.count
        metrics.rulesOrigin = rules.origin
        metrics.rulesUpdated = rules.updated
        metrics.droppedInvalidRules = timing.droppedRules
        onRulesChanged?()

        let keep = Set(rules.native.map(rules.nativeIdentifier))
        await nativeStore.prune(keeping: keep)
        let engineKeys = Self.engineKeys(rules, extraRules: extraRules)
        await Task.detached(priority: .background) {
            AdvancedEngine.pruneCaches(keeping: engineKeys, paths: paths)
            GenericIndexFile.prune(keeping: Array((rules.generic ?? [:]).values) + rules.native.compactMap(\.popup), library: library, paths: paths)
            FilterUpdater.pruneOutputs(keeping: rules, previous: previous, paths: paths)
        }.value
    }

    private func startUpdateScheduler() {
        guard scheduler == nil, let paths else { return }
        let identifier = options.updateActivityIdentifier
            ?? "\(Bundle.main.bundleIdentifier ?? "BlockerKit").BlockerKit.update"
        let lastCheck = FilterUpdater.lastCheck(paths: paths)
        let scheduler = UpdateScheduler(identifier: identifier, interval: options.updateInterval)
        self.scheduler = scheduler
        scheduler.start(lastCheck: lastCheck) { [weak self] in
            guard let self else { return }
            _ = await self.checkForUpdates(force: false)
        }
    }

    // MARK: - Diagnostics

    /// Advanced-rule lookup for a URL (bypassing the plan cache); for tests and benchmarks.
    /// Keys: `css`, `extendedCss`, `js`, `scriptlets` (scriptlet names). `nil` until the engine is ready.
    public func debugLookup(url: URL, topURL: URL? = nil) -> [String: [String]]? {
        guard let lookup = engine?.lookup(url: url, topURL: topURL) else { return nil }
        return ["css": lookup.css, "extendedCss": lookup.extendedCss, "js": lookup.js,
                "scriptlets": lookup.scriptlets.map(\.name)]
    }

    #if DEBUG
    /// Whether a tab that is not attached holds the tracking-parameter list now (`prepareLink`).
    public func debugHoldsLinkList(_ controller: WKUserContentController) -> Bool { linkControllers.contains(controller) }

    /// Whether the plans made ahead at launch are the ones made on demand (empty: they are).
    public func debugWarmingProblems(pages: [URL]) async -> [String]? {
        guard let engine, engine.isReady else { return nil }
        return await Task.detached { engine.warmingProblems(pages: pages, documents: EmbeddedPlayers.documents) }.value
    }

    /// The names (`#id`, `.class`, …) pages asked about since it was set to an empty set.
    public var debugAskedNames: Set<String>? {
        get { askedNames }
        set { askedNames = newValue }
    }

    /// Version of the token filter the rules have now, and of the one new documents get.
    public var debugTokenFilterVersions: (rules: Int, script: Int) { (generic.tokenFilter.version, scriptFilterVersion) }

    /// Every id and class the rules look for by its whole name.
    public var debugRuleNames: [String] { generic.ruleNames }

    /// Installs the present rules again, with hand-written generic hiding `selectors` among the ads ones, as an
    /// update does (`apply`). Without `announcing` it stops before the pages are told.
    public func debugReplaceGenericRules(adding selectors: [String], announcing: Bool) async -> Bool {
        guard let activeRules, let paths, let ads = activeRules.generic?[FilterCatalog.ads] else { return false }
        let generic = self.generic
        let done = await Task.detached { () -> Bool in
            var indexes = Self.loadGeneric(activeRules, paths: paths)
            guard let present = indexes[FilterCatalog.ads],
                  let file = try? JSONDecoder().decode(GenericCosmeticIndex.File.self, from: DataCodec.read(paths.url(for: ads))) else { return false }
            let added = selectors.map { (GenericCosmeticIndex.key(for: $0) ?? "") + "\t" + $0 + "\n" }.joined()
            guard let merged = try? CompactGenericIndex(mapped: GenericIndexFile.encode(lines: file.lines + added), exceptions: present.exceptions) else { return false }
            indexes[FilterCatalog.ads] = merged
            generic.install(indexes)
            return true
        }.value
        if done, announcing { refreshTokenFilter(pushing: true) }
        return done
    }

    /// The second half of `debugReplaceGenericRules`.
    public func debugAnnounceGenericRules() { refreshTokenFilter(pushing: true) }

    /// Opens the advanced rules with the user's own (`Options.additionalAdvancedRules`) beside them.
    public func debugSetAdditionalRules(_ text: String?) async -> Bool {
        guard let activeRules, let paths, let engine else { return false }
        let opened = await Task.detached { () -> Bool in
            guard let (engines, _) = Self.openEngines(activeRules, extraRules: text, paths: paths) else { return false }
            engine.install(engines)
            return true
        }.value
        return opened
    }
    #endif

    /// Generic element hiding selectors for a page using `tokens` (`#id` / `.class`), the
    /// unkeyed ones included; `nil` where generic hiding is off. For tests.
    public func debugGenericSelectors(url: URL, tokens: [String]) -> [String]? {
        generic.selectors(tokens: tokens, url: url, components: enabledComponents)
    }

    /// Byte sizes of the scripts the main frame of `url` would get (isolated world, page world).
    public func debugPlanSizes(url: URL) -> (isolated: Int, page: Int, extendedCss: Bool) {
        let plan = mainFramePlan(for: url)
        return (plan.isolatedSource?.utf8.count ?? 0, plan.pageSource?.utf8.count ?? 0, plan.usesExtendedCss)
    }
}

/// BlockerKit's bookkeeping for one attached `WKUserContentController`.
@MainActor
final class AttachedController {
    weak var controller: WKUserContentController?
    private var addedLists: [WKContentRuleList] = []
    private var navigationScripts: [WKUserScript] = []
    private var navigationKey = ""
    var suppressed = false
    /// A private window's tab: session-only per-site choices apply here (and only here).
    var isPrivate = false
    var currentURL: URL?
    var currentSite = ""

    private static let removeUserScript = NSSelectorFromString("_removeUserScript:")

    init(controller: WKUserContentController) {
        self.controller = controller
    }

    /// Makes the controller hold exactly `lists` (none while the site is allowlisted).
    func applyLists(_ lists: [WKContentRuleList]) {
        guard let controller else { return }
        var wanted = suppressed || ContentBlocker.researchOff.contains("lists") ? [] : lists
        if ContentBlocker.researchOff.contains("cookielist") { wanted = wanted.filter { !$0.identifier.contains(".cookies.") } }
        if ContentBlocker.researchOff.contains(where: { $0.hasPrefix("list:") }) {   // `list:blockerkit.g1`: without that one
            wanted = wanted.filter { !ContentBlocker.researchOff.contains("list:" + NativeRuleLists.slot($0.identifier)) }
        }
        let wantedIDs = Set(wanted.map(\.identifier))
        let haveIDs = Set(addedLists.map(\.identifier))
        if wantedIDs == haveIDs { return }
        for list in addedLists where !wantedIDs.contains(list.identifier) { controller.remove(list) }
        // With the stand-ins' base URL, so `$redirect` rules' `extension-path` resolves to them.
        for list in wanted where !haveIDs.contains(list.identifier) { ActiveActions.add(list, to: controller) }
        addedLists = wanted
    }

    /// The identifiers of the lists the controller holds now.
    var listIdentifiers: [String] { addedLists.map(\.identifier) }

    /// Replaces the previous navigation's scripts. Uses WebKit's `_removeUserScript:`
    /// when available so other scripts are untouched; otherwise removes all and
    /// re-adds every script that is not BlockerKit's per-navigation script.
    func setNavigationScripts(_ plan: InjectionPlan) {
        guard let controller, plan.key != navigationKey else { return }
        navigationKey = plan.key
        if !navigationScripts.isEmpty {
            if controller.responds(to: Self.removeUserScript) {
                for script in navigationScripts { controller.perform(Self.removeUserScript, with: script) }
            } else {
                let keep = controller.userScripts.filter { !$0.source.hasPrefix(InjectionBuilder.navigationMarker) }
                controller.removeAllUserScripts()
                keep.forEach(controller.addUserScript)
            }
            navigationScripts = []
        }
        if let source = plan.isolatedSource {
            navigationScripts.append(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: true, in: plan.isolatedWorld))
        }
        if let source = plan.pageSource {
            navigationScripts.append(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: true, in: .page))
        }
        navigationScripts.forEach(controller.addUserScript)
    }

    private var embedScripts: [WKUserScript] = []
    var hasEmbedScripts: Bool { !embedScripts.isEmpty }
    private var genericUserScript: WKUserScript?
    var hasGenericScript: Bool { genericUserScript != nil }

    private static let addUserScriptImmediately = NSSelectorFromString("_addUserScriptImmediately:")

    /// Whether `runNow` reaches a page's frames.
    static let canRunNow = WKUserContentController.instancesRespond(to: addUserScriptImmediately)
        && WKUserContentController.instancesRespond(to: removeUserScript)

    /// Runs `script` in every frame the controller's pages have now, and in none they get later.
    func runNow(_ script: WKUserScript) {
        guard let controller, Self.canRunNow else { return }
        controller.perform(Self.addUserScriptImmediately, with: script)
        controller.perform(Self.removeUserScript, with: script)
    }

    /// Swaps the active generic-hiding user script (all frames, cross-origin frames only, or none).
    func setGenericScript(_ script: WKUserScript?) {
        guard let controller, script !== genericUserScript else { return }
        // The new one first: a document that begins in between has one of them (or both, and the second does nothing).
        if let script { controller.addUserScript(script) }
        if let old = genericUserScript {
            if controller.responds(to: Self.removeUserScript) {
                controller.perform(Self.removeUserScript, with: old)
            } else {
                let keep = controller.userScripts.filter { $0 !== old }
                controller.removeAllUserScripts()
                keep.forEach(controller.addUserScript)
            }
        }
        genericUserScript = script
    }

    /// Makes the controller hold exactly these embedded-player scripts (`EmbeddedPlayers`).
    func setEmbedScripts(_ scripts: [WKUserScript]) {
        guard let controller else { return }
        if scripts.count == embedScripts.count, zip(scripts, embedScripts).allSatisfy({ $0 === $1 }) { return }
        if !embedScripts.isEmpty {
            if controller.responds(to: Self.removeUserScript) {
                for script in embedScripts { controller.perform(Self.removeUserScript, with: script) }
            } else {
                let keep = controller.userScripts.filter { !$0.source.hasPrefix(EmbeddedPlayers.marker) }
                controller.removeAllUserScripts()
                keep.forEach(controller.addUserScript)
            }
        }
        embedScripts = scripts
        scripts.forEach(controller.addUserScript)
    }
}

private final class CollapseBatch {
    weak var webView: WKWebView?
    var urls: Set<String> = []
    init(webView: WKWebView) { self.webView = webView }
}

private struct BlockedCount {
    weak var webView: WKWebView?
    var value = 0
    /// The last few counted requests, to count each once (see `webView(_:contentRuleListWithIdentifier:…)`).
    var recent: [(url: String, time: ContinuousClock.Instant)] = []
}

/// Sites with blocking turned off, persisted as a sorted JSON array.
enum Allowlist {
    static func load(from url: URL) -> Set<String> { saved(at: url) ?? [] }

    /// The saved list, nil when there is none or it cannot be read.
    static func saved(at url: URL) -> Set<String>? {
        guard let data = try? Data(contentsOf: url),
              let sites = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        return Set(sites)
    }

    /// Synchronous (a few hundred bytes, only on a user toggle) so a quit right after
    /// toggling cannot lose it.
    static func save(_ sites: Set<String>, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(sites.sorted()).write(to: url, options: .atomic)
        } catch {
            blockerLog.error("Could not save the allowlist: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// ClamBlock's `early-youtube.js` existed because the Safari extension applied
/// scriptlets asynchronously, after YouTube's inline `ytInitialPlayerResponse`.
/// Here every youtube.com scriptlet is installed at document start of every
/// youtube.com document (so SPA navigations to /watch keep them too); this plan
/// only covers the short window on first launch before the engine has opened.
enum EarlyYouTube {
    static let properties = [
        "ytInitialPlayerResponse.adPlacements",
        "ytInitialPlayerResponse.adSlots",
        "ytInitialPlayerResponse.playerAds",
        "playerResponse.adPlacements",
    ]

    static func plan(for url: URL, library: ScriptLibrary) -> InjectionPlan? {
        guard let host = url.host?.lowercased(),
              host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtubekids.com"
                || host.hasSuffix(".youtubekids.com") || host == "youtube-nocookie.com"
                || host.hasSuffix(".youtube-nocookie.com") else { return nil }
        let lookup = AdvancedLookup(scriptlets: properties.map { .init(name: "set-constant", args: [$0, "undefined"]) })
        return InjectionBuilder.plan(for: lookup, library: library, key: "early-youtube")
    }
}
