#if DEBUG
import AppKit
@testable import BlockerKit
import WebKit

// The ad blocker's memory and time: lists compiled in the helper process, mapped tables, indexed rules.
extension PerformanceRegression {
    private static var root: URL { BlockerBridge.directory.appendingPathComponent("BlockerKit", isDirectory: true) }
    private static var resources: URL { AppPaths.bundledResource("Blocker") ?? Bundle.main.resourceURL!.appendingPathComponent("Blocker") }

    /// One small list, in a folder of the case's own.
    private static func smallList(_ t: RegressionTest) -> (rules: ActiveRules, paths: BlockerPaths) {
        let paths = BlockerPaths(resources: resources, root: t.folder())
        let json = #"[{"trigger":{"url-filter":"kite-regression-ad"},"action":{"type":"block"}}]"#
        try? Data(json.utf8).write(to: paths.root.appendingPathComponent("list.json"))
        let source = RuleSource(location: .support, path: "list.json", sha256: String(UUID().uuidString.lowercased().filter { $0 != "-" }))
        return (ActiveRules(native: [.init(group: 1, source: source, rules: 1)], advanced: source, origin: "test", updated: nil), paths)
    }

    /// The compiles this process asks WebKit for: identifier, JSON, on the main thread or not.
    private final class Compiles: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(id: String, json: String, main: Bool)] = []
        func add(_ id: String, _ json: String) { let main = Thread.isMainThread; lock.withLock { list.append((id, json, main)) } }
        func of(_ part: String) -> [(id: String, json: String, main: Bool)] { lock.withLock { list.filter { $0.id.contains(part) } } }
    }

    private static func watchCompiles(_ t: RegressionTest) -> Compiles {
        let seen = Compiles(), name = "compileContentRuleListForIdentifier:encodedContentRuleList:completionHandler:"
        t.replace(WKContentRuleListStore.self, name) { old in
            typealias Compile = @convention(c) (AnyObject, Selector, NSString, NSString, AnyObject) -> Void
            let call = unsafeBitCast(old, to: Compile.self)
            return { store, id, json, done in
                seen.add(id as String, json as String)
                call(store, NSSelectorFromString(name), id, json, done)
            } as @convention(block) (AnyObject, NSString, NSString, AnyObject) -> Void
        }
        return seen
    }

    static let blocker: [RegressionCase] = [
        RegressionCase("01afc397 lists-compiled-elsewhere", "Compiling the filter lists left 120 to 240 MB in the app's memory", engine: .webkit, timeout: 60) { t in
            let (rules, paths) = smallList(t), seen = watchCompiles(t)
            let lists = NativeRuleLists(storeURL: paths.ruleListStore)
            let loaded = try? await lists.load(rules, paths: paths, worker: WorkerClient(executable: Bundle.main.executableURL!)) { _, _ in }
            t.equal(loaded?.0.count, 1, "the list is compiled and loaded")
            t.equal(seen.of(rules.nativeIdentifier(rules.native[0])).count, 0, "compiles in the app's own process")
        },

        RegressionCase("bb507e97 list-parsed-off-main", "Kite froze for 250 ms per filter list at the first launch and at updates", engine: .webkit, timeout: 60) { t in
            let (rules, paths) = smallList(t), seen = watchCompiles(t)
            let loaded = try? await NativeRuleLists(storeURL: paths.ruleListStore).load(rules, paths: paths) { _, _ in }
            let own = seen.of(rules.nativeIdentifier(rules.native[0]))
            t.check(loaded?.0.count == 1 && own.count == 1, "without the helper the app compiles the list", "\(own.count)")
            t.check(own.allSatisfy { !$0.main }, "WebKit reads its JSON (in the call) on another thread")
        },

        RegressionCase("cf2fab75 hiding-rules-indexed", "Pages with many changes were slowed by thousands of other sites' hiding rules", engine: .webkit, timeout: 60) { t in
            let (rules, paths) = smallList(t), seen = watchCompiles(t), id = rules.nativeIdentifier(rules.native[0])
            let json = "[" + (0..<500).map { #"{"trigger":{"resource-type":["document"],"url-filter":".*","if-domain":["*s\#($0).kite-regression.example"]},"action":{"type":"css-display-none","selector":".ad\#($0)"}}"# }.joined(separator: ",") + "]"
            let made = try? await NativeRuleLists(storeURL: paths.ruleListStore).compileDroppingInvalidRules(id, json: Data(json.utf8))
            let own = seen.of(id)
            guard t.check(made?.dropped == 0 && own.count == 1, "WebKit takes the list", "\(own.count)") else { return }
            // A frame's rule needs no index: it is tried only in frames.
            let every = own[0].json.components(separatedBy: #"{"trigger""#).filter { $0.contains(#""url-filter":".*""#) && !$0.contains("child-frame") }.count
            t.check(own[0].json.contains(".ad499") && every <= 5, "a site's rules are found by its address, not tried on every page", "\(every) of 500 tried everywhere")
        },

        RegressionCase("116a2ed4 generic-rules-apart", "Every page read all generic hiding rules, 44 ms a load", engine: .webkit, timeout: 60) { t in
            let text = (0..<50).map { "##.kite-generic-\($0)" }.joined(separator: "\n") + "\nsite.kite-regression.example##.kite-own\n||ads.kite-regression.example^\n"
            guard let lists = try? BlockerData.buildLists(text) else { t.check(false, "the lists are made"); return }
            let all = lists.map { String(decoding: $0, as: UTF8.self) }.joined()
            t.check(all.contains("kite-own"), "a site's own hiding rule is in WebKit's list")
            t.check(!all.contains("kite-generic"), "the rules for every site are not: a page asks for those it can use")
        },

        RegressionCase("6e7f6ead cname-list-optional", "The list of cloaked trackers cost about 50 MB in every page process", engine: .webkit, timeout: 200) { t in
            guard t.check(!Preferences.shared.blockCloakedTrackers, "off unless the user turns it on") else { return }
            await ContentBlocker.shared.whenSettled()
            let files = (try? FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("ContentRuleLists").path)) ?? []
            t.check(files.contains { $0.contains("blockerkit.g1") }, "the ads lists are compiled", "\(files)")
            t.check(!files.contains { $0.contains("cname") }, "the cloaked trackers' is not", "\(files.filter { $0.contains("cname") })")
        },

        RegressionCase("15dd125e exceptions-shared", "The ad blocker watched pages that a list excepts, slowing them", engine: .webkit) { t in
            let excepted = PopupRule(block: true, filter: #"^[^:]+://+([^:/]+\.)?excepted\.example[/:]"#)
            guard let ads = try? CompactGenericIndex(mapped: GenericIndexFile.encode(lines: ".ad-box\t.ad-box\n"), exceptions: PopupRuleTable(data: PopupRuleTable.encode([excepted]))),
                  let cookies = try? CompactGenericIndex(mapped: GenericIndexFile.encode(lines: ".cookie-bar\t.cookie-bar\n"), exceptions: PopupRuleTable(data: PopupRuleTable.encode([])))
            else { t.check(false, "the indexes"); return }
            let generic = GenericCosmetics()
            generic.install(["ads": ads, "cookies": cookies])
            @MainActor func hidden(_ url: String) -> [String] { generic.selectors(tokens: [".cookie-bar"], url: URL(string: url)!, components: ["ads", "cookies"]) ?? [] }
            t.equal(hidden("https://other.example/"), [".cookie-bar"], "elsewhere the cookie list's rule applies")
            t.equal(hidden("https://excepted.example/"), [], "a site the ads list excepts has no generic rules at all")
        },

        RegressionCase("25a3cf00 orphan-helper-exits", "Quitting during a busy launch left the ad blocker's helper process running for good", engine: .webkit, timeout: 60) { t in
            await ContentBlocker.shared.whenSettled()
            guard let rules = try? ContentBlocker.loadActiveRules(paths: BlockerPaths(resources: resources, root: t.folder())) else { t.check(false, "the rules"); return }
            /// A helper with every list to compile; its shell exits before it begins, or waits for it.
            @MainActor func start(orphan: Bool) -> pid_t {
                let request = WorkerRequest(job: .lists, resources: resources.path, root: t.folder().path, rules: rules, identifiers: rules.native.map(rules.nativeIdentifier))
                guard let payload = try? JSONEncoder.blocker.encode(request) else { return 0 }
                let shell = Process(), output = Pipe()
                shell.executableURL = URL(fileURLWithPath: "/bin/sh")
                shell.arguments = ["-c", "(sleep 0.3; exec \"$0\" --blockerkit-worker \"$1\") >/dev/null 2>&1 & echo $!; " + (orphan ? "" : "wait"),
                                   Bundle.main.executablePath!, payload.base64EncodedString()]
                shell.standardOutput = output
                guard (try? shell.run()) != nil else { return 0 }
                let pid = pid_t(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                if pid > 0 { t.afterwards { kill(pid, SIGKILL) } }
                return pid
            }
            let orphan = start(orphan: true), child = start(orphan: false)
            guard t.check(orphan > 0 && child > 0, "two helpers") else { return }
            await t.sleep(2)
            t.check(kill(child, 0) == 0, "one whose app lives is still at work")
            t.check(await t.until(1) { kill(orphan, 0) != 0 }, "one whose app is gone has ended")
        },

        RegressionCase("287e3ca3 tables-mapped", "The ad blocker kept 22 MB of decoded tables in the app, and more in each page process", engine: .webkit, timeout: 200) { t in
            await ContentBlocker.shared.whenSettled()
            let paths = BlockerPaths(resources: resources, root: t.folder())
            guard let rules = try? ContentBlocker.loadActiveRules(paths: paths) else { t.check(false, "the rules"); return }
            let popups = rules.native.compactMap(\.popup)
            @MainActor func open() -> [Any] { Array(ContentBlocker.loadGeneric(rules, paths: paths).values) as [Any] + popups.compactMap { try? PopupRuleTable.open($0, paths: paths) } }
            _ = open()   // writes them
            let size = ((try? FileManager.default.contentsOfDirectory(at: paths.mapped, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            guard t.check(size > 1 << 20, "the tables are on the disk", "\(size) bytes") else { return }
            let before = PerfClock.footprint()
            var held: [[Any]] = []
            for _ in 0..<20 { held.append(open()) }
            let grown = PerfClock.footprint() - before, whole = Double(size) * 20 / 1_048_576
            t.check(held.allSatisfy { $0.count >= 2 }, "open")
            t.check(grown < whole / 4, "opened twenty times, they take no memory of their own", String(format: "%.1f MB for %.1f MB of tables", grown, whole))
        },

        RegressionCase("287e3ca3 freed-blocks-returned", "About 100 MB stayed in use after the filter lists were compiled") { t in
            let environment = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String]
            t.equal(environment?["MallocLargeCache"], "0", "the app asks macOS not to keep large freed blocks")
        },

        RegressionCase("b82d8e2b popup-rules-by-site", "Each check of a new window against the popup rules took 2.6 ms", engine: .webkit) { t in
            @MainActor func cost(_ count: Int) -> Double {
                let matcher = PopupMatcher(groups: [(0..<count).map { PopupRule(block: true, filter: #"^[^:]+://+([^:/]+\.)?p\#($0)\.example[/:]"#) }])
                let url = URL(string: "https://www.p7.example/x")!, other = URL(string: "https://kind.example/")!
                t.check(matcher.blocks(url: url, opener: other) && !matcher.blocks(url: other, opener: url), "\(count) rules decide")
                return (0..<5).map { _ in PerfClock.mainCPU { for _ in 0..<100 { _ = matcher.blocks(url: other, opener: url) } } }.min()!
            }
            let few = cost(100), many = cost(10_000)
            t.check(many < few * 6, "a hundred times the rules don't take longer", String(format: "%.2f ms, %.2f ms for 100 checks", few, many))
        },

        RegressionCase("f2f4b076 merge-leaves-nothing", "After the first launch's list compile Kite kept 37 MB more", engine: .webkit, timeout: 60) { t in
            await ContentBlocker.shared.whenSettled()
            let block = (0..<60_000).map { #"{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?merge-\#($0)\\.kite-regression\\.example[/:]"},"action":{"type":"block"}}"# }
            let exceptions = (0..<2000).map { #"{"trigger":{"url-filter":".*","if-domain":["*e\#($0).kite-regression.example"]},"action":{"type":"ignore-previous-rules"}}"# }
            let json = Data(("[" + (block + exceptions).joined(separator: ",") + "]").utf8)
            let before = PerfClock.footprint()
            var size = 0
            for _ in 0..<3 { autoreleasepool { size = (try? BlockerData.mergedSiteExceptions(json))?.count ?? 0 } }
            let grown = PerfClock.footprint() - before
            t.check(size > 0 && size < json.count - 50_000, "the site exceptions are merged", "\(json.count) to \(size) bytes")
            t.check(grown < Double(json.count) / 1_048_576 / 2, "the work's memory is given back", String(format: "%.1f MB kept of a %.1f MB list", grown, Double(json.count) / 1_048_576))
        },
    ]
}
#endif
