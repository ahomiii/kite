import Foundation

/// Hourly list updates that compile only what changed, in wildshard's layout.
///
/// AdGuard Base is rebuilt about every hour upstream, and a typical build adds 6–30 network or
/// hiding rules (48 builds, December 2026; 28 of them changed nothing else). Converting all rules again
/// and recompiling every WebKit list for that cost ~20 s and ~770 MB in the worker every hour.
/// Instead an update converts and compiles parts, each laid out as `RuleBuilder.convert` lays
/// out the whole (`RuleBuilder.wildcardShards`: plain host blocks with only the exceptions that
/// can reach them, everything else with all exceptions):
///
/// - **Wild part**: every line that is not a plain host block (wildcard and path rules, hiding,
///   popups, `$denyallow`), with all exception lines: one list, as wildshard's wildcard list.
/// - **Plain parts**: plain host blocks (`||host^` with request-type options, on a host no
///   wildcard exception tied to a literal host can touch), in `plainPartitions` parts by a stable
///   hash of the line, each with all exception lines, laid out by `wildcardShards`: a plain list
///   with the exceptions that can reach its rules (and, should a line convert to anything else,
///   a list of those with all exceptions). One part: pages evaluate every list (with two parts
///   and split cookie lists, 7 lists instead of 4, page loads measured ~4 % slower).
/// - **CNAME part**: the CNAME-cloak hosts' blocks (`FilterCatalog.cname` lists, a setting).
/// - **Overlay**: plain lines added since their part was built, plus the exception lines, laid
///   out as a plain part; rebuilt from scratch each update, so the parts' lists stay compiled.
///
/// Each list keeps every exception that can reach its rules and `ignore-previous-rules` acts only
/// within its own list, so the lists decide every request as one conversion of everything would
/// (wildshard's argument, part by part). A part is converted and compiled again when a line it
/// was built from is gone and produced a WebKit rule, when a line added to the wild or CNAME part
/// produces one, or when a `#@#` / `$badfilter` line acting on one of its rules changed. Lines
/// that only gave scriptlet / extended-CSS rules or generic selectors are added or taken out of
/// the merged outputs without a compile. Everything is rebuilt when a network exception (`@@`),
/// a `$denyallow` group or a `$redirect` stand-in changed (they are in every list), when the
/// overlay passes `overlayLimit` lines, or when the state does not fit.
///
/// Advanced rules (scriptlets, extended CSS) are per line in the converter (`FilterEngine`
/// applies `#@%#` at lookup), so the component's are the exception lines' own plus each part's,
/// de-duplicated.
enum PartitionedRules {
    static let plainPartitions = 1
    /// The cookie lists are small: one list with everything.
    static func hasPlainParts(_ component: String) -> Bool { component == FilterCatalog.ads }
    /// Added lines kept in the overlay at most; beyond that everything is rebuilt.
    static let overlayLimit = 5_000

    /// Benchmarks only (`BlockerData.profileUpdate`): phase timings.
    nonisolated(unsafe) static var trace: ((String) -> Void)?
    private static func mark(_ label: String, _ start: inout ContinuousClock.Instant) {
        trace?("\(label) \(Int(elapsedMilliseconds(since: start))) ms")
        start = .now
    }

    // MARK: - Lines

    /// Lines that act on other lines: they go into every part and the overlay.
    static func isExceptionLine(_ line: String) -> Bool {
        line.hasPrefix("@@") || line.contains("#@") || line.contains("badfilter")
    }

    /// For an exception line that acts on other lines only inside the converter (`#@#` / `#@?#`
    /// on rules with the same selector, `$badfilter` on rules with the same pattern): the key of
    /// the rules it can change. nil for network exceptions (in every list: a change rebuilds
    /// everything) and for exceptions of scriptlet / CSS-injection rules (`#@%#`, `#@$#`:
    /// `FilterEngine` applies them at lookup; nothing to rebuild).
    static func exceptionKey(_ line: String) -> String? {
        if line.hasPrefix("@@") { return nil }
        if let marker = line.range(of: "#@#") ?? line.range(of: "#@?#") { return "c\u{1}" + line[marker.upperBound...] }
        if line.contains("#@") { return nil }
        return "n\u{1}" + pattern(line)
    }

    /// The key an ordinary line answers to (`exceptionKey`): its selector, or its network pattern.
    static func ruleKey(_ line: String) -> String? {
        if let marker = line.range(of: "##") ?? line.range(of: "#?#") { return "c\u{1}" + line[marker.upperBound...] }
        if line.contains("#%#") || line.contains("#$#") || line.contains("#$?#") { return nil }
        return "n\u{1}" + pattern(line)
    }

    /// A network rule's pattern: without `@@` and its `$options`.
    private static func pattern(_ line: String) -> String {
        var text = Substring(line)
        if text.hasPrefix("@@") { text = text.dropFirst(2) }
        if let dollar = text.lastIndex(of: "$"), !text[dollar...].contains("/") { text = text[..<dollar] }
        return String(text)
    }

    /// Options a plain host block may have (`wildcardShards` checks the converted rule again).
    private static let plainOptions: Set<String> = [
        "third-party", "3p", "~third-party", "~3p", "first-party", "1p", "~first-party", "~1p", "script", "~script", "image",
        "~image", "stylesheet", "~stylesheet", "css", "xmlhttprequest", "~xmlhttprequest", "xhr", "~xhr", "subdocument",
        "~subdocument", "frame", "media", "~media", "font", "~font", "ping", "~ping", "other", "~other", "websocket", "object",
        "important",
    ]

    /// The host of a plain host block (`||host^`, `||host/fixed/path.js`, `||host^$third-party,script,domain=a.com`),
    /// nil otherwise.
    static func plainLineHost(_ line: String) -> Substring? {
        guard line.hasPrefix("||") else { return nil }
        var body: Substring
        if let dollar = line.firstIndex(of: "$") {
            body = line[..<dollar]
            for option in line[line.index(after: dollar)...].split(separator: ",") {
                // `domain=name.*` becomes a frame-URL trigger, which a plain list cannot carry.
                // So does a regex site (`domain=/…/`).
                if option.hasPrefix("domain=") { if option.contains("*") || option.contains("/") { return nil }; continue }
                guard plainOptions.contains(String(option)) else { return nil }
            }
        } else {
            body = Substring(line)
        }
        // A fixed path after the host (no wildcard, no separator inside it).
        if let slash = body.firstIndex(of: "/") {
            var path = body[slash...]
            if path.hasSuffix("^") { path = path.dropLast() }
            guard path.allSatisfy({ $0.isLetter || $0.isNumber || "/._-~%=".contains($0) }) else { return nil }
            body = body[..<slash] + "^"
        }
        return RuleBuilder.plainHost(body)
    }

    /// Hosts wildcard exceptions tied to a literal host can touch (`wildcardShards`' `touched`):
    /// blocks on them belong with those exceptions, in the wild part.
    struct Touch {
        var exceptionHosts = Set<String>()
        var suffixes = Set<String>()

        init(exceptions json: Data) {
            for range in (try? RuleBuilder.splitEntries(json)) ?? [] where RuleBuilder.isException(json, range) {
                if let shape = RuleBuilder.urlFilter(json, range).map(RuleBuilder.shape(of:)), shape.wildcard, shape.anchored,
                   let host = shape.host { exceptionHosts.insert(host) }
            }
            for host in exceptionHosts {
                var labels = host.split(separator: ".")[...]
                while !labels.isEmpty { suffixes.insert(labels.joined(separator: ".")); labels = labels.dropFirst() }
            }
        }

        func touches(_ host: String) -> Bool {
            if suffixes.contains(host) { return true }
            var labels = host.split(separator: ".")[...]
            while !labels.isEmpty {
                if exceptionHosts.contains(labels.joined(separator: ".")) { return true }
                labels = labels.dropFirst()
            }
            return false
        }
    }

    /// FNV-1a of the line's UTF-8 bytes (stable across runs and builds).
    static func hash(_ line: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in line.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return hash
    }

    // MARK: - State

    enum Kind: String, Codable, Sendable { case wild, plain, cname, overlay }

    /// One converted part: the lines it was built from, its WebKit lists (none when it has no rule
    /// of its own), its advanced rules (without the exception lines') and generic selectors.
    struct Part: Codable, Sendable {
        var kind: Kind
        var linesFile: String
        var shards: [FilterUpdater.ShardState]
        var advancedFile: String
        var genericFile: String
    }

    struct State: Codable, Sendable {
        var plainPartitions: Int
        /// The network exception lines (`@@`): in every list, so a change rebuilds everything.
        var exceptionDigest: String
        /// The other exception lines (`exceptionKey`): a change rebuilds the parts with rules they act on.
        var keyedExceptionsFile: String
        var denyallowDigest: String
        /// The `$redirect` stand-in rules put first in every list.
        var redirectsDigest: String
        /// Wild part, plain parts, CNAME part.
        var parts: [Part]
        var overlay: Part?
        /// The `$removeparam` list (`RedirectRules`), nil if none.
        var parameters: FilterUpdater.ShardState?
        /// What the last update did (log, benchmark).
        var lastAction: String?
    }

    /// What `update` hands back to the updater: the component's lists, its merged advanced rules
    /// and generic index, and the new state.
    struct Result: Sendable {
        var state: State
        var shards: [FilterUpdater.ShardState]
        var advanced: Data
        var advancedRules: Int
        var generic: Data
        var genericSelectors: Int
        var safariRules: Int
        var errors: Int
    }

    // MARK: - Conversion of one part

    private struct Piece {
        var shards: [RuleBuilder.Shard]
        var advanced: [String]
        var generic: [String]
        var exceptionsJSON: String?
        /// The converted list (with its exceptions), before layout.
        var json: Data
        var errors: Int
    }

    private struct Context {
        var exceptions: [String]
        var denyallow: [UblockSyntax.DenyallowGroup]
        var deferredHosts: Set<String>
        var redirects: RedirectRules.Output
        var shardLimit: Int
    }

    /// Converts `lines` with every exception line and lays the result out for `kind`. No list when
    /// nothing but exceptions came out.
    private static func convert(_ lines: [String], kind: Kind, context: Context) throws -> Piece {
        let result = try FilterTool.convert(lines + context.exceptions, advanced: true, genericCosmetics: true)
        var json = result.safariRules > 0 ? result.safariJSON : Data("[]".utf8)
        if !context.denyallow.isEmpty {
            // `$denyallow` groups at the top, as `RuleBuilder.convert` puts them: their blocks once (the wild
            // part), their exceptions in every part, where (right after the stand-in redirects) they also
            // lift a stand-in for an allowed host on those sites, as in the one-conversion layout.
            let prefix = try RuleBuilder.denyallowPrefix(context.denyallow).entries
            if kind == .wild {
                json = try RuleBuilder.prepend(prefix, to: json)
            } else {
                let wrapped = Data("[".utf8) + prefix + Data("]".utf8)
                let exceptions = try RuleBuilder.splitEntries(wrapped).filter { RuleBuilder.isException(wrapped, $0) }
                var entries = Data()
                for range in exceptions {
                    if !entries.isEmpty { entries.append(UInt8(ascii: ",")) }
                    entries.append(wrapped[range])
                }
                json = try RuleBuilder.prepend(entries, to: json)
            }
        }
        let advanced = result.advancedText.split(whereSeparator: \.isNewline).map(String.init)
        var shards: [RuleBuilder.Shard] = []
        if RuleBuilder.nonExceptionCount(json) > 0 {
            json = try RuleBuilder.mergedSiteExceptions(RuleBuilder.documentScopedCosmetics(json))
            let limit = context.shardLimit - context.redirects.redirectCount
            var lists: [(data: Data, component: String?)] = []
            if kind == .wild {
                lists = try RuleBuilder.shard(json, limit: limit).shards.map { ($0, nil) }
            } else if let layout = try RuleBuilder.wildcardShards(json, limit: limit,
                                                                  deferredHosts: kind == .cname ? context.deferredHosts : []) {
                // Plain list(s), then the rest with all exceptions (kept only if it has a rule of its own).
                for data in layout.shards where RuleBuilder.nonExceptionCount(data) > 0 { lists.append((data, nil)) }
                lists += layout.deferred.map { ($0, FilterCatalog.cname) }
            } else {
                lists = try RuleBuilder.shard(json, limit: limit).shards.map { ($0, kind == .cname ? FilterCatalog.cname : nil) }
            }
            let popup = (try? PopupRuleExtraction.extract(fromRuleListJSON: json)).flatMap { $0.isEmpty ? nil : try? PopupRuleExtraction.encode($0) }
            for (index, list) in lists.enumerated() {
                // Stand-in redirects first in every list, as `RuleBuilder.convert` does.
                let data = try RuleBuilder.prepend(context.redirects.redirects, to: list.data)
                shards.append(RuleBuilder.Shard(json: data, rules: RuleBuilder.entryCount(data), popup: index == 0 ? popup : nil,
                                                component: list.component))
            }
        }
        return Piece(shards: shards, advanced: advanced, generic: result.genericSelectors, exceptionsJSON: result.genericExceptionsJSON,
                     json: json, errors: result.errors)
    }

    /// `lines` minus one occurrence of each of `removed` (advanced rules may repeat).
    private static func subtracting(_ lines: [String], _ removed: [String]) -> [String] {
        guard !removed.isEmpty else { return lines }
        var counts: [String: Int] = [:]
        for line in removed { counts[line, default: 0] += 1 }
        return lines.filter { line in
            guard let count = counts[line], count > 0 else { return true }
            counts[line] = count - 1
            return false
        }
    }

    // MARK: - Update

    /// Brings a component's rules up to `prepared`, rebuilding as little as possible from
    /// `previous` (see the type comment). Writes its files under `paths.lists`.
    static func update(component: String, prepared: RuleBuilder.Prepared, previous: State?, paths: BlockerPaths,
                       shardLimit: Int = RuleBuilder.shardLimit) throws -> Result {
        var clock = ContinuousClock.now
        let plainCount = plainPartitions
        var exceptions: [String] = []
        var ordinary: [String] = []
        for line in prepared.lines {
            if isExceptionLine(line) { exceptions.append(line) } else { ordinary.append(line) }
        }
        let redirects = try RedirectRules.convert(prepared.redirectRules)
        let context = Context(exceptions: exceptions, denyallow: prepared.denyallow, deferredHosts: prepared.deferredHosts,
                              redirects: redirects, shardLimit: shardLimit)
        let exceptionDigest = DataCodec.sha256(Data(exceptions.filter { $0.hasPrefix("@@") }.sorted().joined(separator: "\n").utf8))
        let keyed = exceptions.filter { !$0.hasPrefix("@@") }
        let denyallowDigest = DataCodec.sha256(Data(prepared.denyallow.map { $0.rules.joined(separator: "\u{1}") }
            .sorted().joined(separator: "\n").utf8))
        let redirectsDigest = DataCodec.sha256(redirects.redirects)
        // The exception lines' own advanced rules, the generic hiding exceptions and the hosts wildcard
        // exceptions touch (the same in every part).
        let exceptionPiece = try convert([], kind: .overlay, context: context)
        let exceptionAdvanced = exceptionPiece.advanced
        let touch = Touch(exceptions: exceptionPiece.json)
        mark("\(component): exceptions converted (\(exceptions.count))", &clock)

        // Which part each ordinary line belongs to: 0 wild, 1…plainCount plain, plainCount + 1 CNAME.
        let cnameIndex = plainCount + 1
        var assigned: [[String]] = Array(repeating: [], count: plainCount + 2)
        for line in ordinary {
            if hasPlainParts(component), let host = plainLineHost(line), !touch.touches(String(host)) {
                if prepared.deferredHosts.contains(String(host)) { assigned[cnameIndex].append(line) }
                else { assigned[1 + Int(hash(line) % UInt64(plainCount))].append(line) }
            } else {
                assigned[0].append(line)
            }
        }
        func kind(_ index: Int) -> Kind { index == 0 ? .wild : index == cnameIndex ? .cname : .plain }
        var errorCount = exceptionPiece.errors
        func build(_ index: Int) throws -> Part {
            let piece = try convert(assigned[index], kind: kind(index), context: context)
            errorCount += piece.errors
            return try write(piece, kind: kind(index), lines: assigned[index], exceptionAdvanced: exceptionAdvanced,
                             component: component, name: "p\(index)", paths: paths)
        }

        var parts: [Part] = []
        var rebuilt: [Int] = []
        var overlayLines: [String] = []
        var changedKeys = Set<String>()
        var reusable = false
        if let previous, previous.plainPartitions == plainCount, previous.parts.count == plainCount + 2,
           previous.exceptionDigest == exceptionDigest, previous.denyallowDigest == denyallowDigest,
           previous.redirectsDigest == redirectsDigest, previous.parts.allSatisfy({ exists($0, paths: paths) }),
           let storedKeyed = try? readLines(previous.keyedExceptionsFile, paths: paths) {
            reusable = true
            changedKeys = Set(Set(keyed).symmetricDifference(Set(storedKeyed)).compactMap(exceptionKey))
            for index in 0..<(plainCount + 2) {
                var part = previous.parts[index]
                guard let stored = try? readLines(part.linesFile, paths: paths) else { reusable = false; break }
                let current = Set(assigned[index]), storedSet = Set(stored)
                let removed = stored.filter { !current.contains($0) }
                let added = assigned[index].filter { !storedSet.contains($0) }
                var rebuild = !changedKeys.isEmpty
                    && (stored.contains { ruleKey($0).map(changedKeys.contains) ?? false }
                        || added.contains { ruleKey($0).map(changedKeys.contains) ?? false })
                var keptAdded: [String] = []
                if !rebuild, !added.isEmpty {
                    if kind(index) == .plain {
                        overlayLines += added
                    } else {
                        // Wild and CNAME lines are not overlaid: those with WebKit rules rebuild the part.
                        let piece = try convert(added, kind: kind(index), context: context)
                        if piece.shards.isEmpty { keptAdded = added } else { rebuild = true }
                    }
                }
                if !rebuild, !removed.isEmpty {
                    let piece = try convert(removed, kind: kind(index), context: context)
                    if !piece.shards.isEmpty { rebuild = true }
                }
                if rebuild {
                    part = try build(index)
                    rebuilt.append(index)
                } else if !removed.isEmpty || !keptAdded.isEmpty {
                    // Only scriptlet / extended-CSS rules or generic selectors came or went: no list changes.
                    var advanced = try readLines(part.advancedFile, paths: paths)
                    var generic = try readJSONLines(part.genericFile, paths: paths)
                    if !removed.isEmpty {
                        let piece = try convert(removed, kind: kind(index), context: context)
                        advanced = subtracting(advanced, subtracting(piece.advanced, exceptionAdvanced))
                        generic = subtracting(generic, piece.generic)
                    }
                    if !keptAdded.isEmpty {
                        let piece = try convert(keptAdded, kind: kind(index), context: context)
                        advanced += subtracting(piece.advanced, exceptionAdvanced)
                        generic += piece.generic
                    }
                    part = try write(lines: subtracting(stored, removed) + keptAdded, kind: kind(index), shards: part.shards,
                                     advanced: advanced, generic: generic, component: component, name: "p\(index)", paths: paths)
                }
                parts.append(part)
                mark("\(component): part \(index) (\(kind(index).rawValue)) removed \(removed.count), added \(added.count)\(rebuild ? ", rebuilt" : "")", &clock)
            }
            if overlayLines.count > overlayLimit { reusable = false }
        }
        var overlay: Part?
        var action: String
        if reusable {
            if let previousOverlay = previous?.overlay, changedKeys.isEmpty,
               let stored = try? readLines(previousOverlay.linesFile, paths: paths), Set(stored) == Set(overlayLines) {
                // The same added lines and exceptions as last time: the same list (the converter's
                // output order varies between processes, so converting again could recompile it).
                overlay = previousOverlay
            } else if !overlayLines.isEmpty {
                let piece = try convert(overlayLines, kind: .overlay, context: context)
                errorCount += piece.errors
                overlay = try write(piece, kind: .overlay, lines: overlayLines, exceptionAdvanced: exceptionAdvanced,
                                    component: component, name: "overlay", paths: paths)
                mark("\(component): overlay converted", &clock)
            }
            action = (rebuilt.isEmpty ? "parts kept" : "rebuilt \(rebuilt.map { kind($0).rawValue + "\($0)" }.joined(separator: ","))")
                + ", overlay \(overlayLines.count) lines"
        } else {
            parts = []
            errorCount = exceptionPiece.errors
            for index in 0..<(plainCount + 2) { parts.append(try build(index)) }
            action = "full"
            mark("\(component): full conversion", &clock)
        }

        // The `$removeparam` list: recomputed every time (small); compiled only when its content changes.
        var parameters: FilterUpdater.ShardState?
        if let data = redirects.parameters {
            let sha = DataCodec.sha256(data)
            let file = "Lists/native-\(component)-parameters-\(sha.prefix(16)).json.lzfse"
            let url = paths.root.appendingPathComponent(file)
            if !FileManager.default.fileExists(atPath: url.path) { try DataCodec.writeCompressed(data, to: url) }
            parameters = FilterUpdater.ShardState(file: file, sha256: sha, rules: redirects.parameterCount)
        }

        // The component's outputs: plain lists first (network blocking), the overlay, the wild part, the
        // parameters, the CNAME lists; advanced rules and generic selectors merged. Each part has group
        // numbers of its own (`10 × slot + n`): a list's identifier includes its group, so a part that
        // appears or grows must not renumber the others (WebKit would compile them again).
        let ordered = parts[1...plainCount] + [overlay].compactMap { $0 } + [parts[0], parts[cnameIndex]]
        func numbered(_ part: Part?, slot: Int) -> [FilterUpdater.ShardState] {
            (part?.shards ?? []).enumerated().map { index, shard in
                var shard = shard
                shard.group = slot * 10 + index + 1
                return shard
            }
        }
        var shards: [FilterUpdater.ShardState] = []
        for index in 1...plainCount { shards += numbered(parts[index], slot: index - 1) }
        shards += numbered(overlay, slot: plainCount)
        shards += numbered(parts[0], slot: plainCount + 1)
        if var parameters {
            parameters.group = (plainCount + 2) * 10 + 1
            shards.append(parameters)
        }
        shards += numbered(parts[cnameIndex], slot: 0)
        var advanced: [String] = []
        var seenAdvanced = Set<String>()
        var selectors: [String] = []
        for line in exceptionAdvanced where seenAdvanced.insert(line).inserted { advanced.append(line) }
        for part in ordered {
            for line in try readLines(part.advancedFile, paths: paths) where seenAdvanced.insert(line).inserted { advanced.append(line) }
            selectors += try readJSONLines(part.genericFile, paths: paths)
        }
        let index = GenericCosmeticIndex.build(selectors: selectors, exceptionsJSON: exceptionPiece.exceptionsJSON)
        mark("\(component): merged", &clock)
        let keyedData = Data(keyed.joined(separator: "\n").utf8)
        let keyedFile = "Lists/exceptions-\(component)-\(DataCodec.sha256(keyedData).prefix(16)).txt.lzfse"
        try DataCodec.writeCompressed(keyedData.isEmpty ? Data("\n".utf8) : keyedData, to: paths.root.appendingPathComponent(keyedFile))
        let state = State(plainPartitions: plainCount, exceptionDigest: exceptionDigest, keyedExceptionsFile: keyedFile,
                          denyallowDigest: denyallowDigest, redirectsDigest: redirectsDigest, parts: parts, overlay: overlay,
                          parameters: parameters, lastAction: action)
        return Result(state: state, shards: shards, advanced: Data(advanced.joined(separator: "\n").utf8), advancedRules: advanced.count,
                      generic: try index.encoded(), genericSelectors: index.selectorCount,
                      safariRules: shards.reduce(0) { $0 + $1.rules }, errors: errorCount)
    }

    /// Every file the state refers to (for pruning).
    static func files(_ state: State) -> [String] {
        (state.parts + [state.overlay].compactMap { $0 }).flatMap { part in
            [part.linesFile, part.advancedFile, part.genericFile] + part.shards.map(\.file) + part.shards.compactMap(\.popupFile)
        } + [state.keyedExceptionsFile] + [state.parameters?.file].compactMap { $0 }
    }

    // MARK: - Files

    private static func exists(_ part: Part, paths: BlockerPaths) -> Bool {
        ([part.linesFile, part.advancedFile, part.genericFile] + part.shards.map(\.file)).allSatisfy {
            FileManager.default.fileExists(atPath: paths.root.appendingPathComponent($0).path)
        }
    }

    private static func write(_ piece: Piece, kind: Kind, lines: [String], exceptionAdvanced: [String], component: String, name: String,
                              paths: BlockerPaths) throws -> Part {
        var shards: [FilterUpdater.ShardState] = []
        for (index, shard) in piece.shards.enumerated() {
            let sha = DataCodec.sha256(shard.json)
            let file = "Lists/native-\(component)-\(name)-\(index + 1)-\(sha.prefix(16)).json.lzfse"
            try DataCodec.writeCompressed(shard.json, to: paths.root.appendingPathComponent(file))
            var state = FilterUpdater.ShardState(file: file, sha256: sha, rules: shard.rules, component: shard.component)
            if let popup = shard.popup {
                let popupSHA = DataCodec.sha256(popup)
                let popupFile = "Lists/popup-\(component)-\(name)-\(index + 1)-\(popupSHA.prefix(16)).json.lzfse"
                try DataCodec.writeCompressed(popup, to: paths.root.appendingPathComponent(popupFile))
                state.popupFile = popupFile
                state.popupSHA256 = popupSHA
            }
            shards.append(state)
        }
        return try write(lines: lines, kind: kind, shards: shards, advanced: subtracting(piece.advanced, exceptionAdvanced),
                         generic: piece.generic, component: component, name: name, paths: paths)
    }

    private static func write(lines: [String], kind: Kind, shards: [FilterUpdater.ShardState], advanced: [String], generic: [String],
                              component: String, name: String, paths: BlockerPaths) throws -> Part {
        func store(_ data: Data, _ prefix: String, _ suffix: String) throws -> String {
            let data = data.isEmpty ? Data("\n".utf8) : data   // LZFSE has no empty form
            let file = "Lists/\(prefix)-\(component)-\(name)-\(DataCodec.sha256(data).prefix(16)).\(suffix).lzfse"
            let url = paths.root.appendingPathComponent(file)
            if !FileManager.default.fileExists(atPath: url.path) { try DataCodec.writeCompressed(data, to: url) }
            return file
        }
        return Part(kind: kind, linesFile: try store(Data(lines.joined(separator: "\n").utf8), "lines", "txt"), shards: shards,
                    advancedFile: try store(Data(advanced.joined(separator: "\n").utf8), "part-advanced", "txt"),
                    genericFile: try store(try JSONSerialization.data(withJSONObject: generic), "part-generic", "json"))
    }

    private static func readLines(_ file: String, paths: BlockerPaths) throws -> [String] {
        try DataCodec.readString(paths.root.appendingPathComponent(file)).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private static func readJSONLines(_ file: String, paths: BlockerPaths) throws -> [String] {
        let data = try DataCodec.read(paths.root.appendingPathComponent(file))
        guard let lines = try JSONSerialization.jsonObject(with: data) as? [String] else { throw BlockerError("bad \(file)") }
        return lines
    }
}
