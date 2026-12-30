import Foundation

/// Converts filter lists (AdGuard / uBlock / ABP syntax) into what BlockerKit loads:
/// WebKit content rule lists (sharded at WebKit's 150k-rule limit), the advanced
/// rules for `AdvancedIndex`, and the popup rules. The conversion itself runs in
/// `kite-filter-tool` (`FilterTool`), a separate program. The online updater and the
/// bundled-data tool (`scripts/blocker-build-data.sh`) both use it, so bundled and
/// downloaded rules are built the same way.
///
/// All lists of a component are converted together, so an exception in one list
/// (uBlock's unbreak list, `@@` rules in EasyPrivacy) cancels a block rule from
/// another, as in uBlock Origin and Brave. A WebKit list's `ignore-previous-rules`
/// only reaches rules in the same list, so when the output exceeds one list every
/// shard gets its share of the other rules plus *all* the exceptions, in the
/// original order: each shard then decides exactly as the whole list would.
enum RuleBuilder {
    /// WebKit accepts at most 150,000 rules per list; leave room for nothing else.
    static let shardLimit = 150_000

    struct Input: Sendable {
        var id: String
        var text: String
        /// Lists that may use trusted scriptlets (AdGuard's and uBlock Origin's).
        var trusted: Bool
        /// Keep only the rules that refuse cookie consent (`CookieRejectFilter`).
        var rejectOnly = false
        /// Plain host blocks: leave out what a parent host in it or another input already blocks (`minimizedHosts`).
        var minimizeHosts = false
        /// A download that may bring trusted scriptlet calls the app did not ship
        /// (`FilterList.updatesTrustedScriptlets`; `RulePins.acceptsDownloadedScriptlet`).
        var updatesScriptlets = false
    }

    struct Shard: Sendable {
        var json: Data
        var rules: Int
        /// `PopupRuleExtraction.encode` output, nil when the shard has none.
        var popup: Data?
        /// The component its list belongs to when not the converted one: AdGuard's CNAME-cloaked
        /// trackers (`FilterCatalog.cname`, a setting, off by default).
        var component: String? = nil
    }

    struct Output: Sendable {
        var shards: [Shard]
        /// `GenericCosmeticIndex` JSON: generic element hiding, applied by `GenericCosmetics`.
        var generic: Data
        var genericSelectors: Int
        var advanced: String
        var advancedRules: Int
        var sourceRules: Int
        var safariRules: Int
        var exceptionRules: Int
        var duplicatesRemoved: Int
        var errors: Int
        /// The raw-JS and trusted-scriptlet rules that went in (`RulePrivilege`): what a
        /// build of the bundled data pins.
        var privilegedRules: [String]
        /// Privileged rules left out because the app did not ship their code (updates only).
        var unpinnedRules: Int
        /// `$redirect` stand-in rules at the top of every shard (`RedirectRules`).
        var redirectRules: Int = 0
        /// `$removeparam` rules and their exceptions: the last shard, a list of its own (`RedirectRules`).
        var parameterRules: Int = 0
        /// Trusted scriptlet calls taken from a download as the list wrote them (updates only).
        var downloadedScriptlets = 0
        /// The YouTube scripts this conversion used (`YouTubeScripts.effective`).
        var youtubeScripts: YouTubeScripts = .layered
    }

    /// Which page scripts run on YouTube. AdGuard and uBlock Origin each ship a complete,
    /// separately maintained set, and both take charge of the same things: they rewrite the
    /// player's API requests so YouTube answers without ads, rewrite the page's bootstrap
    /// script and reload a refused playback. Two of those at once work against each other.
    ///
    /// - `layered` (what Kite ships): AdGuard's scripts are in charge of the requests, as in
    ///   AdGuard for Safari, where they are written and tested for WebKit. uBlock Origin
    ///   contributes everything that only edits what comes back or guards the page: the
    ///   pruning of player, playlist, prefetch and Shorts responses, the initial-data
    ///   constants, the iframe guard. Its request machinery is left out (`rewritesRequests`).
    ///   Measured (December 2026, signed out, 28 videos each): no ad with either; with uBO's
    ///   own request rules a video reached by a click in the page was asked for twice (uBO
    ///   waits for the stalled playback, then reloads it with an edited request) and started
    ///   about a second later than with AdGuard's, which edits the first request.
    /// - `ublock`: uBlock Origin's set alone, the set Brave runs. `adguard`: AdGuard's alone.
    ///   `both`: everything (the two request rewriters together; for experiments).
    ///
    /// Element hiding and network rules of every list apply in every mode.
    enum YouTubeScripts: String, Sendable {
        case layered, ublock, adguard, both

        /// For experiments with the data tool only: `BLOCKERKIT_YOUTUBE_SCRIPTS=ublock|adguard|both`.
        static var fromEnvironment: YouTubeScripts {
            ProcessInfo.processInfo.environment["BLOCKERKIT_YOUTUBE_SCRIPTS"].flatMap(YouTubeScripts.init(rawValue:)) ?? .layered
        }

        /// What an update converts with. `layered` keeps AdGuard's request scripts, which are raw
        /// JS: a download can only run them as the app shipped them (`RulePins`). Once AdGuard's
        /// list carries YouTube JS the app did not ship, AdGuard has changed them for a reason
        /// (YouTube changed), the shipped copy is stale, and uBlock Origin's set, which is made of
        /// scriptlets and so arrives with every update, is the current one: `ublock` until a
        /// release ships AdGuard's new code. The bundled data (no pins) keeps what was asked for.
        static func effective(_ requested: YouTubeScripts, inputs: [Input], pins: RulePins?) -> YouTubeScripts {
            RuleBuilder.prepare(inputs, pins: pins, youtubeScripts: requested).youtubeScripts
        }

        /// A YouTube raw-JS rule from AdGuard's (trusted, not uBO's) list that the app did not ship.
        static func isNewerAdGuardScript(_ rule: String, from input: Input, pins: RulePins) -> Bool {
            input.trusted && input.id != "local" && !input.id.hasPrefix("ublock-") && RulePrivilege.isPrivileged(rule)
                && !ScriptletCall.isCall(RulePrivilege.body(rule)) && pins.resolve(rule).isEmpty
        }

        /// Whether a YouTube script rule (`isYouTubeScriptRule`) of the list `id` is taken.
        func takes(_ rule: String, from id: String) -> Bool {
            let fromUblock = id.hasPrefix("ublock-")
            switch self {
            case .both: return true
            case .ublock: return fromUblock
            case .adguard: return !fromUblock
            case .layered: return !(fromUblock && RuleBuilder.rewritesRequests(rule))
            }
        }
    }

    /// uBlock Origin's scriptlets that rewrite a page's own script text or what it sends:
    /// on YouTube, the bootstrap rewrite and the edits of the player's requests.
    private static let requestRewriters: Set<String> = [
        "trusted-replace-node-text", "trusted-edit-inbound-object", "trusted-edit-outbound-object", "trusted-replace-outbound-text",
        "trusted-replace-argument", "json-edit-fetch-request", "trusted-json-edit-fetch-request", "json-edit-xhr-request",
        "trusted-json-edit-xhr-request",
    ]

    static func rewritesRequests(_ rule: String) -> Bool {
        let prefix = "#%#//scriptlet('" + UblockSyntax.uboPrefix
        guard let range = rule.range(of: prefix) ?? rule.range(of: "#@%#//scriptlet('" + UblockSyntax.uboPrefix) else { return false }
        return requestRewriters.contains(String(rule[range.upperBound...].prefix { $0 != "'" }))
    }

    private static let youtubeSites = ["youtube.com", "youtubekids.com", "youtube-nocookie.com"]

    /// A script or scriptlet rule (or its exception) whose sites are all YouTube's.
    static func isYouTubeScriptRule(_ rule: String) -> Bool {
        guard let marker = rule.range(of: "#%#") ?? rule.range(of: "#@%#") else { return false }
        var sites = rule[..<marker.lowerBound]
        // AdGuard's rule modifiers: `[$path=/tv]youtube.com#%#…`.
        if sites.hasPrefix("[$"), let close = sites.firstIndex(of: "]") { sites = sites[sites.index(after: close)...] }
        if sites.isEmpty { return false }
        return sites.split(separator: ",").allSatisfy { site in
            let host = site.trimmingCharacters(in: .whitespaces).lowercased()
            return youtubeSites.contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }

    /// Preprocesses (`!#if`), adapts uBO syntax, de-duplicates and converts.
    ///
    /// `pins`: nil when building the bundled data from the pinned sources (every
    /// privileged rule of a trusted list is taken and reported in `privilegedRules`);
    /// the app's pins when converting downloaded lists (`RulePins`): a privileged rule
    /// comes out only as the app shipped it.
    static func build(_ inputs: [Input], pins: RulePins? = nil, shardLimit: Int = shardLimit,
                      youtubeScripts requested: YouTubeScripts = .layered,
                      standIns: [RedirectRules.StandInSite] = RedirectRules.kiteStandIns) throws -> Output {
        try convert(prepare(inputs, pins: pins, youtubeScripts: requested, standIns: standIns), shardLimit: shardLimit)
    }

    /// The converter's input: every list preprocessed (`!#if`), uBO syntax adapted, trust and
    /// pins and the YouTube set applied, de-duplicated (first occurrence kept), in list order;
    /// `$denyallow` groups apart. What `convert` turns into rules, and what the partitioned
    /// update (`PartitionedRules`) diffs from hour to hour.
    struct Prepared: Sendable {
        var lines: [String]
        var denyallow: [UblockSyntax.DenyallowGroup]
        /// `$redirect` stand-ins and `$removeparam` rules (`RedirectRules`).
        var redirectRules: [RedirectRules.Rule]
        /// Hosts of the minimized host lists (CNAME cloaks): their blocks go in a list of their own, compiled last.
        var deferredHosts: Set<String>
        var duplicates: Int
        var privileged: [String]
        var unpinned: Int
        var downloadedScriptlets: Int
        var youtubeScripts: YouTubeScripts
    }

    /// `standIns`: Kite's own stand-ins (`RedirectRules.kiteRules`), added where these lists block their URLs.
    static func prepare(_ inputs: [Input], pins: RulePins? = nil, youtubeScripts requested: YouTubeScripts = .layered,
                        standIns: [RedirectRules.StandInSite] = RedirectRules.kiteStandIns) -> Prepared {
        var seen = Set<String>()
        var downloadedScriptlets = 0
        var lines: [String] = []
        var duplicates = 0
        var privileged: [String] = []
        var unpinned = 0
        var denyallow: [UblockSyntax.DenyallowGroup] = []
        var denyallowKeys = Set<String>()
        var denyallowCancelled = Set<String>()
        var redirectRules: [RedirectRules.Rule] = []
        // Each list preprocessed once (the CNAME list's minimization reads the others' host blocks too).
        let preprocessed = inputs.map { FilterUpdater.preprocess($0.text) }
        var blockedHosts = Set<Substring>()
        if inputs.contains(where: \.minimizeHosts) {
            for (position, input) in inputs.enumerated() where !input.minimizeHosts {
                for line in preprocessed[position] { if let host = plainHost(Substring(line)) { blockedHosts.insert(String(host)[...]) } }
            }
        }
        var deferredHosts = Set<String>()
        func take(_ adapted: String, from input: Input) {
            let isPrivileged = RulePrivilege.isPrivileged(adapted)
            var rules = [adapted]
            if isPrivileged {
                // Page-world code: trusted lists only, and from a download only as the app shipped it.
                guard input.trusted else { return }
                if let pins, input.updatesScriptlets, pins.acceptsDownloadedScriptlet(adapted) {
                    // A call of a vendored scriptlet from the project's own list: as written
                    // (as uBlock Origin and Brave take trusted scriptlets from uBO's lists).
                    if !pins.contains(adapted) { downloadedScriptlets += 1 }
                } else if let pins {
                    rules = pins.resolve(adapted)
                    if rules.isEmpty {
                        // New code: not taken; the shipped rules of that kind for its sites stay.
                        unpinned += 1
                        rules = pins.replacements(for: adapted)
                    }
                }
            }
            for rule in rules {
                if seen.insert(rule).inserted {
                    lines.append(rule)
                    if isPrivileged { privileged.append(rule) }
                } else { duplicates += 1 }
            }
        }
        // YouTube's script rules wait until every list was read: which project's set runs
        // (`YouTubeScripts.effective`) depends on whether AdGuard's is the shipped one.
        var youtube: [(rule: String, input: Int)] = []
        var stale = false
        for (position, input) in inputs.enumerated() {
            let sourceLines = input.minimizeHosts ? minimizedHosts(preprocessed[position], alreadyBlocked: blockedHosts)
                : preprocessed[position]
            if input.minimizeHosts {
                for line in sourceLines { if let host = plainHost(Substring(line)) { deferredHosts.insert(String(host)) } }
            }
            for original in sourceLines {
                // uBlock Origin's cookie list: refusals only.
                guard let line = input.rejectOnly ? CookieRejectFilter.keep(original) : original else { continue }
                // `$redirect=` stand-ins and `$removeparam`: WebKit `redirect` rules (`RedirectRules`). A
                // `$redirect` rule also keeps its usual conversion below: what decides where redirect actions
                // do not apply.
                if let redirect = RedirectRules.parse(line) {
                    redirectRules.append(redirect)
                    if case .removeParameter = redirect.kind { continue }
                }
                // `$denyallow`: converted on its own below, so its exceptions lift only it.
                if let group = UblockSyntax.denyallowGroup(line) {
                    if group.isBadfilter { denyallowCancelled.insert(group.key) }
                    else if denyallowKeys.insert(group.key).inserted { denyallow.append(group) }
                    else { duplicates += 1 }
                    continue
                }
                // uBO-only syntax becomes AdGuard syntax first (`UblockSyntax`); a list
                // without trusted status loses its trusted scriptlets afterwards.
                for adapted in UblockSyntax.adapt(line) {
                    if input.id != "local", isYouTubeScriptRule(adapted) {
                        if !stale, requested == .layered, let pins, YouTubeScripts.isNewerAdGuardScript(adapted, from: input, pins: pins) {
                            stale = true
                            blockerLog.info("YouTube: \(input.id, privacy: .public) has script rules newer than this app; using uBlock Origin's set")
                        }
                        youtube.append((adapted, position))
                        continue
                    }
                    take(adapted, from: input)
                }
            }
        }
        // Only one project's rules rewrite YouTube's requests (`YouTubeScripts`).
        let youtubeScripts: YouTubeScripts = stale ? .ublock : requested
        for (rule, position) in youtube where youtubeScripts.takes(rule, from: inputs[position].id) {
            take(rule, from: inputs[position])
        }
        // Firefox-style stand-ins for library URLs these lists block anyway (`RedirectRules.kiteRules`).
        redirectRules += RedirectRules.kiteRules(for: lines, sites: standIns)
        return Prepared(lines: lines, denyallow: denyallow.filter { !denyallowCancelled.contains($0.key) },
                        redirectRules: redirectRules, deferredHosts: deferredHosts, duplicates: duplicates,
                        privileged: privileged, unpinned: unpinned, downloadedScriptlets: downloadedScriptlets, youtubeScripts: youtubeScripts)
    }

    static func convert(_ prepared: Prepared, shardLimit: Int = shardLimit) throws -> Output {
        var lines = prepared.lines
        let duplicates = prepared.duplicates
        let result = try FilterTool.convert(lines, advanced: true, genericCosmetics: true)
        let genericIndex = GenericCosmeticIndex.build(selectors: result.genericSelectors, exceptionsJSON: result.genericExceptionsJSON)
        let generic = try genericIndex.encoded()
        let lineCount = lines.count
        lines = []
        var converted = result.safariRules > 0 ? result.safariJSON : Data(FilterUpdater.placeholderRules.utf8)
        let groups = prepared.denyallow
        let sourceRules = lineCount + groups.reduce(0) { $0 + $1.rules.count }
        var denyallowRules = 0
        if !groups.isEmpty {
            let prefix = try denyallowPrefix(groups)
            denyallowRules = prefix.rules
            converted = try prepend(prefix.entries, to: converted)
        }
        let json = try mergedSiteExceptions(documentScopedCosmetics(converted))
        let redirects = try RedirectRules.convert(prepared.redirectRules)
        let limit = shardLimit - redirects.redirectCount
        // Over one list: the wildcard layout (same decisions, less matching work); the even split when the
        // wildcard list would not fit, or for A/B runs of the data tool (BLOCKERKIT_SHARDING=classic).
        let classic = ProcessInfo.processInfo.environment["BLOCKERKIT_SHARDING"] == "classic"
        let wildcard = entryCount(json) > limit && !classic ? try wildcardShards(json, limit: limit, deferredHosts: prepared.deferredHosts) : nil
        let split = try wildcard.map { (shards: $0.shards, exceptions: $0.exceptions) } ?? shard(json, limit: limit)
        // Popup rules are matched natively (no 150k limit): extracted once from the whole
        // list and kept with the first shard, so exceptions are neither duplicated nor
        // evaluated twice per window.open.
        let popup = (try? PopupRuleExtraction.extract(fromRuleListJSON: json)).flatMap { $0.isEmpty ? nil : try? PopupRuleExtraction.encode($0) }
        var shards = try split.shards.enumerated().map { index, data in
            // Stand-in redirects first in every shard: the first matching action of a list decides.
            let list = try prepend(redirects.redirects, to: data)
            return Shard(json: list, rules: entryCount(list), popup: index == 0 ? popup : nil)
        }
        if let parameters = redirects.parameters {
            shards.append(Shard(json: parameters, rules: redirects.parameterCount, popup: nil))
        }
        // The CNAME-cloak hosts' list last: on a first launch it compiles after everything else (~10 s).
        for data in wildcard?.deferred ?? [] {
            let list = try prepend(redirects.redirects, to: data)
            shards.append(Shard(json: list, rules: entryCount(list), popup: nil, component: FilterCatalog.cname))
        }
        return Output(shards: shards, generic: generic, genericSelectors: genericIndex.selectorCount,
                      advanced: result.advancedText,
                      advancedRules: result.advancedRules, sourceRules: sourceRules,
                      safariRules: max(result.safariRules + denyallowRules, 1), exceptionRules: split.exceptions,
                      duplicatesRemoved: duplicates, errors: result.errors,
                      privilegedRules: prepared.privileged, unpinnedRules: prepared.unpinned,
                      redirectRules: redirects.redirectCount, parameterRules: redirects.parameterCount,
                      downloadedScriptlets: prepared.downloadedScriptlets, youtubeScripts: prepared.youtubeScripts)
    }

    // MARK: - Host lists

    /// `host` of a `||host^` line, nil for anything else.
    static func plainHost(_ line: Substring) -> Substring? {
        let trimmed = line.hasSuffix("\r") ? line.dropLast() : line
        guard trimmed.hasPrefix("||"), trimmed.hasSuffix("^") else { return nil }
        let host = trimmed.dropFirst(2).dropLast()
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) else { return nil }
        return host
    }

    /// The list's lines without the `||host^` rules that block nothing new: a subdomain of a host the
    /// same list blocks, or a host (or subdomain of one) another list blocks with a plain `||host^`.
    /// Exceptions in any list come after all blocks in the converted list, so leaving out a covered
    /// block changes no decision. AdGuard's CNAME list: 294k entries → ~100k.
    static func minimizedHosts(_ lines: [String], alreadyBlocked: Set<Substring>) -> [String] {
        let own = Set(lines.lazy.compactMap { plainHost(Substring($0)) })
        return lines.filter { line in
            guard let host = plainHost(Substring(line)) else { return true }
            var suffix = host[...]
            var first = true
            while true {
                if !first, own.contains(suffix) { return false }
                if alreadyBlocked.contains(suffix) { return false }
                guard let dot = suffix.firstIndex(of: ".") else { return true }
                suffix = suffix[suffix.index(after: dot)...]
                first = false
            }
        }
    }

    // MARK: - $denyallow

    /// Each `$denyallow` group (block rule + its allowed hosts' exceptions) converted on
    /// its own, the groups one after another. Placed before every other rule of the list,
    /// a group's `ignore-previous-rules` reaches only its own block rule (and earlier
    /// groups' on the same sites, which only makes those slightly weaker), never the
    /// list's other blocks: `||scorecardresearch.com^` still blocks on fandom.com.
    static func denyallowPrefix(_ groups: [UblockSyntax.DenyallowGroup]) throws -> (entries: Data, rules: Int) {
        var output = Data()
        var rules = 0
        // All groups in one run of the converter, each converted on its own.
        for result in try FilterTool.convert(groups.map { FilterTool.ConvertJob(rules: $0.rules) }) {
            guard result.safariRules > 0 else { continue }
            let json = result.safariJSON
            let entries = try splitEntries(json)
            // A group whose block rule did not convert would leave bare exceptions: skip it.
            guard entries.contains(where: { !isException(json, $0) }) else { continue }
            for range in entries {
                if !output.isEmpty { output.append(UInt8(ascii: ",")) }
                output.append(json[range])
                rules += 1
            }
        }
        return (output, rules)
    }

    /// `entries` (comma-separated rule objects) placed before the rules of the JSON array `json`.
    static func prepend(_ entries: Data, to json: Data) throws -> Data {
        guard !entries.isEmpty else { return json }
        let ranges = try splitEntries(json)
        var data = Data("[".utf8)
        data.reserveCapacity(json.count + entries.count + 2)
        data.append(entries)
        for range in ranges {
            data.append(UInt8(ascii: ","))
            data.append(json[range])
        }
        data.append(UInt8(ascii: "]"))
        return data
    }

    // MARK: - Cosmetic rules

    /// Restricts element-hiding rules that match any URL (`url-filter` `.*`, scoped by
    /// `if-domain` / `unless-domain`) to document loads. WebKit evaluates a list's rules
    /// for every request and re-adds the selectors of each matching css-display-none
    /// rule to the document: with ~30,000 site-specific rules that cost ~1 ms per
    /// subresource. The selectors take effect from the document's own load either way.
    static func documentScopedCosmetics(_ json: Data) throws -> Data {
        let marker = Data(#""type":"css-display-none""#.utf8)
        let anyURL = Data(#""url-filter":".*""#.utf8)
        let resourceType = Data(#""resource-type""#.utf8)
        let triggerStart = Data(#""trigger":{"#.utf8)
        let scope = Data(#""resource-type":["document"],"#.utf8)
        var output = Data("[".utf8)
        output.reserveCapacity(json.count + json.count / 20)
        for (position, range) in try splitEntries(json).enumerated() {
            if position > 0 { output.append(UInt8(ascii: ",")) }
            let entry = json[range]
            guard entry.range(of: marker) != nil, entry.range(of: anyURL) != nil, entry.range(of: resourceType) == nil,
                  let trigger = entry.range(of: triggerStart) else {
                output.append(entry); continue
            }
            output.append(json[range.lowerBound..<trigger.upperBound])
            output.append(scope)
            output.append(json[trigger.upperBound..<range.upperBound])
        }
        output.append(UInt8(ascii: "]"))
        return output
    }

    // MARK: - Site exceptions

    /// Merges the whole-site exceptions (`@@||site^$document`: `url-filter` `.*` with only
    /// an `if-domain`, one site per rule as the converter writes them) of each unbroken run
    /// of `ignore-previous-rules` into one rule listing all their sites. WebKit weighs every
    /// any-URL rule against every request; ~2,600 of these per list held back BBC's first
    /// paint by ~50 ms (measured, warm cache). Inside such a run the order doesn't matter
    /// (each rule only clears the actions before the run), so decisions stay the same.
    /// Works on the bytes (no JSON objects: a parse of the candidates kept ~20 MB of heap
    /// around); idempotent; a list without such rules comes back unchanged.
    static func mergedSiteExceptions(_ json: Data) throws -> Data {
        let head = Data(#"{"trigger":{"url-filter":".*","if-domain":["#.utf8)
        // Lists made with this step already (the bundled ones) have nothing to merge: between two such
        // rules there is always another kind of rule. Seen from the bytes, without going through every rule.
        guard mayShareRun(json, head) else { return json }
        let entries = try splitEntries(json)
        let tail = Data(#"]},"action":{"type":"ignore-previous-rules"}}"#.utf8)
        /// The raw `"site","site"` list of a whole-site exception, nil for any other rule.
        func sites(_ range: Range<Int>) -> Range<Int>? {
            guard range.count > head.count + tail.count,
                  json[range.lowerBound..<(range.lowerBound + head.count)] == head,
                  json[(range.upperBound - tail.count)..<range.upperBound] == tail else { return nil }
            let list = (range.lowerBound + head.count)..<(range.upperBound - tail.count)
            // Plain quoted names only (no escapes or nested structure), else leave the rule alone.
            guard !json[list].contains(where: { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "]") || $0 == UInt8(ascii: "{") })
            else { return nil }
            return list
        }
        // The output (never longer than the input) goes in its own VM region: freed, it goes
        // back to the system at once, where a malloc'd 15 MB buffer stayed in the process's
        // footprint (~30 MB for the two ads shards on a first launch, measured).
        let capacity = json.count + 2
        guard let base = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              base != MAP_FAILED else { return json }
        var length = 0
        var overflow = false
        func write(_ bytes: Data) {
            guard length + bytes.count <= capacity else { overflow = true; return }
            bytes.copyBytes(to: (base + length).assumingMemoryBound(to: UInt8.self), count: bytes.count)
            length += bytes.count
        }
        write(Data("[".utf8))
        var first = true
        var merged = 0
        func append(_ bytes: Data) {
            if !first { write(Data(",".utf8)) }
            first = false
            write(bytes)
        }
        var run: [Range<Int>] = []
        func flush() {
            var lists: [Range<Int>] = []
            for range in run {
                if let list = sites(range) { lists.append(list) } else { append(json[range]) }
            }
            if lists.count == 1 { append(json[run.first { sites($0) != nil }!]) }
            if lists.count > 1 {
                var rule = head
                var seen = Set<Data>()
                var count = 0
                for list in lists {
                    for name in json[list].split(separator: UInt8(ascii: ",")) where seen.insert(Data(name)).inserted {
                        if count > 0 { rule.append(UInt8(ascii: ",")) }
                        rule.append(contentsOf: name)
                        count += 1
                    }
                }
                rule.append(tail)
                append(rule)
                merged += lists.count - 1
            }
            run.removeAll(keepingCapacity: true)
        }
        for range in entries {
            if isException(json, range) { run.append(range) } else { flush(); append(json[range]) }
        }
        flush()
        write(Data("]".utf8))
        guard merged > 0, !overflow else { munmap(base, capacity); return json }
        return Data(bytesNoCopy: base, count: length, deallocator: .custom { pointer, _ in munmap(pointer, capacity) })
    }

    /// Whether two rules beginning with `head` stand in one unbroken run of `ignore-previous-rules`.
    private static func mayShareRun(_ json: Data, _ head: Data) -> Bool {
        let type = Data(#""type":""#.utf8), exception = Data(#"ignore-previous-rules""#.utf8)
        var previous = json.range(of: head)
        while let one = previous, let next = json.range(of: head, in: one.upperBound..<json.endIndex) {
            // The types of the rules from one to the other: only exceptions?
            var position = one.lowerBound, unbroken = true
            while unbroken, let key = json.range(of: type, in: position..<next.lowerBound) {
                unbroken = json[key.upperBound...].starts(with: exception)
                position = key.upperBound
            }
            if unbroken { return true }
            previous = next
        }
        return false
    }

    // MARK: - Sharding

    /// Splits a WebKit rule list into lists of at most `limit` rules that together
    /// behave exactly like the original (see the type comment). Rules that block
    /// requests fill the first shards, so on a first launch network blocking starts
    /// with the first compiled list. A list within the limit is returned unchanged.
    static func shard(_ json: Data, limit: Int) throws -> (shards: [Data], exceptions: Int) {
        let entries = try splitEntries(json)
        guard entries.count > limit else {
            return ([json], entries.filter { isException(json, $0) }.count)
        }
        var exceptions: [Int] = []
        var network: [Int] = []
        var cosmetic: [Int] = []
        for (index, range) in entries.enumerated() {
            if isException(json, range) { exceptions.append(index) }
            else if contains(json, range, #""type":"css-display-none""#) { cosmetic.append(index) }
            else { network.append(index) }
        }
        let others = network + cosmetic
        let room = limit - exceptions.count
        guard room > limit / 10 else {
            throw BlockerError("\(exceptions.count) exception rules leave no room to shard \(entries.count) rules")
        }
        let count = (others.count + room - 1) / room
        let per = (others.count + count - 1) / count
        var shards: [Data] = []
        for start in stride(from: 0, to: others.count, by: per) {
            let members = (Array(others[start..<min(start + per, others.count)]) + exceptions).sorted()
            shards.append(join(json, members.map { entries[$0] }))
        }
        return (shards, exceptions.count)
    }

    // MARK: - Wildcard sharding

    /// What WebKit compiles a rule's `url-filter` into, as far as its per-request cost goes.
    struct FilterShape: Equatable {
        /// Starts with the converter's host prefix `^[^:]+://+([^:/]+\.)?`.
        var anchored = false
        /// A quantified term after that prefix (`.*`, `x+`, `(…)?`; a trailing `.*` does not count):
        /// WebKit gives every such rule group a state machine of its own and runs all of them over
        /// every request URL (Fable's research: 98.7 % of the matching work, 4.7 % of the rules).
        var wildcard = false
        /// The literal host the filter is anchored to (`ads.example.com`), nil if none.
        var host: String?
    }

    static let hostPrefix = Array(#"^[^:]+://+([^:/]+\.)?"#.utf8)

    /// The shape of a WebKit `url-filter` regex (the converter's subset of it).
    static func shape(of filter: [UInt8]) -> FilterShape {
        var shape = FilterShape()
        if filter == Array(".*".utf8) { return shape }
        shape.anchored = filter.starts(with: hostPrefix)
        let rest = shape.anchored ? Array(filter[hostPrefix.count...]) : filter
        var parts = terms(rest)
        while let last = parts.last, rest[last.range] == Array(".*".utf8)[...] { parts.removeLast() }
        shape.wildcard = parts.contains { $0.quantified }
        guard shape.anchored else { return shape }
        // A literal host: [a-z0-9_-] and escaped dots, followed by a separator class, a slash, a port or the end.
        var index = 0
        var host: [UInt8] = []
        while index < rest.count {
            let byte = rest[index]
            if (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x5F || byte == 0x2D {
                host.append(byte); index += 1
            } else if byte == 0x5C, index + 1 < rest.count, rest[index + 1] == 0x2E {
                host.append(0x2E); index += 2
            } else { break }
        }
        let tail = rest[index...]
        if !host.isEmpty, tail.isEmpty || tail.first == 0x5B || tail.starts(with: Array(#"\/"#.utf8)) || tail.first == 0x24 || tail.first == 0x3A {
            let name = String(decoding: host, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if !name.isEmpty { shape.host = name }
        }
        return shape
    }

    /// WebKit's url-filter regex as terms: an escape, a class, a group or a character, each
    /// possibly quantified (`*`, `+`, `?`).
    static func terms(_ pattern: [UInt8]) -> [(range: Range<Int>, quantified: Bool)] {
        var out: [(range: Range<Int>, quantified: Bool)] = []
        var index = 0
        let count = pattern.count
        while index < count {
            var end: Int
            switch pattern[index] {
            case 0x5C: end = index + 2                                   // \x
            case 0x5B:                                                   // [ … ]
                end = index + 1
                while end < count, pattern[end] != 0x5D { end += pattern[end] == 0x5C ? 2 : 1 }
                end += 1
            case 0x28:                                                   // ( … )
                var depth = 0
                end = index
                while end < count {
                    if pattern[end] == 0x5C { end += 2; continue }
                    if pattern[end] == 0x28 { depth += 1 }
                    else if pattern[end] == 0x29 { depth -= 1; if depth == 0 { end += 1; break } }
                    end += 1
                }
            default: end = index + 1
            }
            end = min(end, count)
            let quantified = end < count && (pattern[end] == 0x2A || pattern[end] == 0x2B || pattern[end] == 0x3F)
            if quantified { end += 1 }
            out.append((index..<end, quantified))
            index = end
        }
        return out
    }

    /// The `url-filter` value of a rule entry (JSON-unescaped bytes), nil if it has none.
    static func urlFilter(_ json: Data, _ range: Range<Int>) -> [UInt8]? {
        let key = Data(#""url-filter":""#.utf8)
        guard let start = json[range].range(of: key) else { return nil }
        var out: [UInt8] = []
        var index = start.upperBound
        while index < range.upperBound {
            let byte = json[index]
            if byte == 0x22 { return out }
            if byte == 0x5C, index + 1 < range.upperBound {
                let next = json[index + 1]
                switch next {
                case 0x6E: out.append(0x0A)
                case 0x74: out.append(0x09)
                case 0x75: return nil   // \uXXXX: not in the converter's output; leave the rule where it is
                default: out.append(next)
                }
                index += 2
                continue
            }
            out.append(byte)
            index += 1
        }
        return nil
    }

    /// Trigger keys a plain host block in the second list may have: nothing that depends on the
    /// frame's or the page's URL beyond `if-domain` / `unless-domain`.
    private static let plainTriggerKeys: Set<String> = ["url-filter", "load-type", "resource-type", "if-domain", "unless-domain",
                                                        "load-context", "url-filter-is-case-sensitive", "request-method"]

    /// Keys of the entry's trigger object.
    static func triggerKeys(_ json: Data, _ range: Range<Int>) -> Set<String>? {
        let start = Data(#"{"trigger":{"#.utf8)
        guard json[range].starts(with: start) else { return nil }
        var keys = Set<String>()
        var index = range.lowerBound + start.count
        var depth = 0
        var inString = false, escaped = false
        var keyStart: Int?
        var expectKey = true
        while index < range.upperBound {
            let byte = json[index]
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 {
                    inString = false
                    if let begin = keyStart { keys.insert(String(decoding: json[begin..<index], as: UTF8.self)); keyStart = nil }
                }
            } else {
                switch byte {
                case 0x22:
                    inString = true
                    if depth == 0, expectKey { keyStart = index + 1; expectKey = false }
                case 0x5B, 0x7B: depth += 1
                case 0x5D: depth -= 1
                case 0x7D:
                    if depth == 0 { return keys }
                    depth -= 1
                case 0x2C: if depth == 0 { expectKey = true }
                default: break
                }
            }
            index += 1
        }
        return nil
    }

    /// "Wildshard": the same decisions as `shard` with WebKit's matching work cut where it is spent.
    ///
    /// - The **plain** list(s): block rules anchored to a literal host with a fixed path and no
    ///   wildcard, on hosts no wildcard exception tied to a literal host can touch, with the
    ///   exceptions that can reach them (every plain one, and the wildcard ones not tied to a
    ///   literal host). These all share one prefix and compile into a few large state machines.
    /// - The **wildcard** list: everything else (wildcard rules, rules not anchored to a host,
    ///   hiding rules) with all exceptions. Its exceptions are compiled once, not once per shard.
    ///
    /// Why the decisions are the same: `ignore-previous-rules` only reaches rules of its own list,
    /// so a list needs every exception that can match a URL one of its rules matches. A block in
    /// a plain list matches only URLs on its host H (or a subdomain); an exception left out is a
    /// wildcard one anchored to another literal host E, so it matches only URLs on E or below.
    /// Both can match one URL only if one host is a suffix of the other, and blocks on such
    /// hosts stay in the wildcard list. Order is kept in every list. nil when the wildcard list
    /// would not fit in one WebKit list (the caller shards as before then).
    ///
    /// `deferredHosts`: plain blocks on exactly these hosts (the CNAME-cloak list) go in plain lists of
    /// their own (`deferred`), which the caller puts last.
    static func wildcardShards(_ json: Data, limit: Int, deferredHosts: Set<String> = [])
        throws -> (shards: [Data], deferred: [Data], exceptions: Int)? {
        let entries = try splitEntries(json)
        var shapes: [FilterShape?] = []
        shapes.reserveCapacity(entries.count)
        var kinds: [UInt8] = []          // 0 block / other, 1 exception, 2 hiding
        kinds.reserveCapacity(entries.count)
        var wildExceptionHosts = Set<String>()
        for range in entries {
            let kind: UInt8 = isException(json, range) ? 1 : contains(json, range, #""type":"css-display-none""#) ? 2 : 0
            kinds.append(kind)
            let shape = urlFilter(json, range).map(shape(of:))
            shapes.append(shape)
            if kind == 1, let shape, shape.wildcard, shape.anchored, let host = shape.host { wildExceptionHosts.insert(host) }
        }
        var suffixes = Set<String>()
        for host in wildExceptionHosts {
            var labels = host.split(separator: ".")[...]
            while !labels.isEmpty { suffixes.insert(labels.joined(separator: ".")); labels = labels.dropFirst() }
        }
        /// A URL on `host` or below can also match a wildcard exception tied to a literal host.
        func touched(_ host: String) -> Bool {
            if suffixes.contains(host) { return true }
            var labels = host.split(separator: ".")[...]
            while !labels.isEmpty {
                if wildExceptionHosts.contains(labels.joined(separator: ".")) { return true }
                labels = labels.dropFirst()
            }
            return false
        }
        var wild: [Int] = [], plain: [Int] = [], deferred: [Int] = [], plainExceptions: [Int] = []
        var exceptions = 0
        for (index, range) in entries.enumerated() {
            let shape = shapes[index]
            switch kinds[index] {
            case 1:
                exceptions += 1
                wild.append(index)
                if shape.map({ !($0.wildcard && $0.anchored && $0.host != nil) }) ?? true {
                    // (No url-filter: never written by the converter; kept everywhere.)
                    plain.append(index)
                    plainExceptions.append(index)
                }
            case 0:
                if let shape, shape.anchored, !shape.wildcard, let host = shape.host, !touched(host),
                   contains(json, range, #""type":"block""#), let keys = triggerKeys(json, range), keys.isSubset(of: plainTriggerKeys) {
                    if deferredHosts.contains(host) { deferred.append(index) } else { plain.append(index) }
                } else {
                    wild.append(index)
                }
            default:
                wild.append(index)
            }
        }
        guard wild.count <= limit else { return nil }
        // The plain list first: on a first launch, host blocking (most of the trackers) starts with it.
        let plainJSON = join(json, plain.map { entries[$0] })
        let plainShards = try shard(plainJSON, limit: limit).shards
        var deferredShards: [Data] = []
        if !deferred.isEmpty {
            // The deferred blocks with every exception a plain list carries, in the original order.
            let members = (deferred + plainExceptions).sorted()
            deferredShards = try shard(join(json, members.map { entries[$0] }), limit: limit).shards
        }
        return (plainShards + [join(json, wild.map { entries[$0] })], deferredShards, exceptions)
    }

    /// Rules of a WebKit rule list that are not `ignore-previous-rules`.
    static func nonExceptionCount(_ json: Data) -> Int {
        ((try? splitEntries(json)) ?? []).filter { !isException(json, $0) }.count
    }

    /// Number of rules in a WebKit rule list (top-level array entries).
    static func entryCount(_ json: Data) -> Int { (try? splitEntries(json).count) ?? 0 }

    /// Byte ranges of the top-level objects of a JSON array, without parsing them.
    static func splitEntries(_ json: Data) throws -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        try json.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            let bytes = buffer.bindMemory(to: UInt8.self)
            var depth = 0
            var start = -1
            var sawArray = false
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                switch byte {
                case 0x22:                                         // " – on to the quote that ends the string
                    let first = index + 1
                    var end = first
                    while true {
                        guard end < bytes.count, let quote = memchr(bytes.baseAddress! + end, 0x22, bytes.count - end) else {
                            throw BlockerError("truncated rule list JSON")
                        }
                        end = UnsafeRawPointer(quote) - UnsafeRawPointer(bytes.baseAddress!)
                        var slash = end
                        while slash > first, bytes[slash - 1] == 0x5C { slash -= 1 }
                        if (end - slash).isMultiple(of: 2) { break }   // an odd number of \ escapes it
                        end += 1
                    }
                    index = end
                case 0x5B, 0x7B:                                   // [ {
                    if depth == 0 { guard byte == 0x5B else { throw BlockerError("rule list is not a JSON array") }; sawArray = true }
                    else if depth == 1 { start = index }
                    depth += 1
                case 0x5D, 0x7D:                                   // ] }
                    depth -= 1
                    if depth == 1, byte == 0x7D, start >= 0 { ranges.append(start..<(index + 1)); start = -1 }
                    if depth < 0 { throw BlockerError("unbalanced rule list JSON") }
                default: break
                }
                index += 1
            }
            if !sawArray || depth != 0 { throw BlockerError("truncated rule list JSON") }
        }
        return ranges
    }

    /// `json` with the rules that contain `key` replaced by what `change` makes of them (nil: the rule stays);
    /// all other bytes are copied as they are, whole stretches at a time.
    static func replacingEntries(_ json: Data, containing key: Data, _ change: (Data) -> Data?) throws -> (json: Data, replaced: Int) {
        guard var found = json.range(of: key) else { return (json, 0) }
        let entries = try splitEntries(json)
        var output = Data()
        var copied = json.startIndex, replaced = 0, low = 0
        while true {
            // The rule `key` was found in.
            var high = entries.count - 1
            while low < high {
                let middle = (low + high) / 2
                if entries[middle].upperBound <= found.lowerBound { low = middle + 1 } else { high = middle }
            }
            let entry = entries[low]
            if entry.contains(found.lowerBound), let changed = change(Data(json[entry])) {
                if replaced == 0 { output.reserveCapacity(json.count + 4096) }
                output.append(json[copied..<entry.lowerBound])
                output.append(changed)
                copied = entry.upperBound
                replaced += 1
            }
            guard let next = json.range(of: key, in: max(entry.upperBound, found.upperBound)..<json.endIndex) else { break }
            found = next
        }
        guard replaced > 0 else { return (json, 0) }
        output.append(json[copied...])
        return (output, replaced)
    }

    static func isException(_ json: Data, _ range: Range<Int>) -> Bool {
        contains(json, range, #""type":"ignore-previous-rules""#)
    }

    private static func contains(_ json: Data, _ range: Range<Int>, _ needle: String) -> Bool {
        json[range].range(of: Data(needle.utf8)) != nil
    }

    /// Joins rule entries (byte slices of `json`) into a new JSON array.
    static func join(_ json: Data, _ ranges: [Range<Int>]) -> Data {
        var data = Data("[".utf8)
        for (position, range) in ranges.enumerated() {
            if position > 0 { data.append(UInt8(ascii: ",")) }
            data.append(json[range])
        }
        data.append(UInt8(ascii: "]"))
        return data
    }
}
