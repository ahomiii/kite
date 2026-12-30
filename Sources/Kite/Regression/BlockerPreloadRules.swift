#if DEBUG
import AppKit
@testable import BlockerKit
import WebKit

/// BlockerPreloadRegression's cases for the filter rules: conversion, trust, the lists WebKit gets, the per-page scripts.
@MainActor
enum BlockerPreloadRules {
    private nonisolated static let resources = Bundle.main.resourceURL!.appendingPathComponent("Blocker")

    /// A list as an update or the data build converts it.
    private nonisolated static func build(_ rules: [String], id: String = "test", trusted: Bool = true) throws -> RuleBuilder.Output {
        try RuleBuilder.build([.init(id: id, text: rules.joined(separator: "\n"), trusted: trusted)])
    }

    /// Off the main thread: the converter is a program of its own.
    private static func away<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async -> T? {
        try? await Task.detached { try await work() }.value
    }

    /// The rules of a WebKit list: (action, trigger).
    private static func rules(_ json: Data) -> [(action: String, trigger: [String: Any])] {
        ((try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] ?? []).map {
            (($0["action"] as? [String: Any])?["type"] as? String ?? "", $0["trigger"] as? [String: Any] ?? [:])
        }
    }

    /// `json` compiled the way Kite compiles its lists.
    static func compiled(_ t: RegressionTest, _ json: String, _ identifier: String) async -> WKContentRuleList? {
        let store = NativeRuleLists(storeURL: t.folder())
        let list = try? await store.compileDroppingInvalidRules(identifier, json: Data(json.utf8)).0
        t.check(list != nil, "the list compiles")
        return list
    }

    /// A bare web view with only `lists`, showing `address`.
    private static func view(_ t: RegressionTest, lists: [WKContentRuleList], _ address: String) async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        lists.forEach(configuration.userContentController.add)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        view.load(URLRequest(url: URL(string: address)!))
        t.check(await t.until(10) { view.url != nil && !view.isLoading }, "\(address) loads")
        return view
    }

    private static func ask(_ view: WKWebView, _ script: String) async -> String {
        (try? await view.callAsyncJavaScript(script, contentWorld: .page)) as? String ?? "?"
    }

    nonisolated static func html(_ text: String) -> SelfTestHTTPServer.Response {
        var response = SelfTestHTTPServer.Response(); response.body = Data(text.utf8); return response
    }

    /// Answers the hiding script with the same rules once, then with nothing new.
    private final class Rules: NSObject, WKScriptMessageHandlerWithReply {
        let css: String
        var asked = 0
        init(css: String) { self.css = css }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            asked += 1
            replyHandler(asked == 1 ? css : "", nil)
        }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(String, Bool)] = []
        func add(_ name: String, _ value: Bool) { lock.withLock { calls.append((name, value)) } }
        func clear() { lock.withLock { calls = [] } }
        func has(_ name: String, _ value: Bool) -> Bool { all.contains { $0 == (name, value) } }
        var all: [(String, Bool)] { lock.withLock { calls } }
    }

    /// Kite's own tab with one more list (`json`) in it before `address` loads.
    private static func tab(_ t: RegressionTest, blocking json: String, identifier: String = "blockerkit.regression", _ address: String) async -> (Tab, WKContentRuleList)? {
        guard let list = await compiled(t, json, identifier) else { return nil }
        let window = t.window()
        guard let tab = await t.tab("about:blank", in: window), let view = tab.webView else { return nil }
        view.configuration.userContentController.add(list)
        tab.load(URL(string: address)!)
        return (tab, list)
    }

    static let cases: [RegressionCase] = [
        RegressionCase("07e76904 youtube-one-request-rewriter", "With uBO's scripts beside AdGuard's a clicked YouTube video was requested twice") { t in
            let text = ["www.youtube.com##+js(trusted-rpnt, script, a, b)",
                        "www.youtube.com##+js(trusted-json-edit-fetch-request, .a=1, propsToMatch, /player)",
                        "www.youtube.com##+js(json-prune-fetch-response, adPlacements, , propsToMatch, /player)",
                        "example.com##+js(trusted-rpnt, script, a, b)"]
            let rules = await away { try build(text, id: "ublock-quick-fixes").advanced } ?? ""
            t.check(rules.contains("ubo:json-prune-fetch-response"), "the response pruning is kept", rules)
            let youtube = rules.split(separator: "\n").filter { $0.contains("youtube") }
            t.check(!youtube.contains { $0.contains("trusted-replace-node-text") || $0.contains("trusted-json-edit-fetch-request") },
                    "no second request rewriter on YouTube", youtube.joined(separator: " | "))
            t.check(rules.contains("example.com#%#//scriptlet('ubo:trusted-replace-node-text'"), "other sites keep theirs", rules)
        },
        RegressionCase("0a3ee072 update-now-metered", "Update filter lists now failed on a hotspot or in Low Data Mode") { t in
            // What an update sets on its session, seen at the setters (its lists are in an empty folder: nothing is asked for).
            let kind: AnyClass = object_getClass(URLSessionConfiguration.ephemeral)!
            let recorder = Recorder()
            for name in ["setAllowsExpensiveNetworkAccess:", "setAllowsConstrainedNetworkAccess:"] {
                let selector = NSSelectorFromString(name)
                guard let method = class_getInstanceMethod(kind, selector) else { t.check(false, name); return }
                let original = method_getImplementation(method)
                typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
                let call = unsafeBitCast(original, to: Setter.self)
                let block: @convention(block) (AnyObject, Bool) -> Void = { configuration, value in
                    recorder.add(name, value)
                    call(configuration, selector, value)
                }
                method_setImplementation(method, imp_implementationWithBlock(block))
                t.afterwards { method_setImplementation(method, original) }
            }
            for asked in [true, false] {
                var updater = FilterUpdater(paths: BlockerPaths(resources: resources, root: t.folder()), localRules: nil)
                updater.mirror = t.folder()
                recorder.clear()
                let run = updater
                _ = await run.update(force: asked)
                t.check(recorder.has("setAllowsExpensiveNetworkAccess:", asked), "a hotspot is used: \(asked), as the user asked", "\(recorder.all)")
                t.check(recorder.has("setAllowsConstrainedNetworkAccess:", asked), "Low Data Mode is used: \(asked), as the user asked", "\(recorder.all)")
            }
        },
        RegressionCase("424d2f08 badfilter-exact-options", "Trackers such as chartbeat, cxense and crazyegg were not blocked") { t in
            let hosts = ["chartbeat.com", "cxense.com", "crazyegg.com"]
            let text = hosts.flatMap { ["||\($0)^$third-party", "||\($0)^$badfilter"] } + ["||gone.example^", "||gone.example^$badfilter"]
            let list = await away { try FilterTool.convert(text).safariJSON } ?? Data()
            let blocked = rules(list).filter { $0.action == "block" }.compactMap { $0.trigger["url-filter"] as? String }
            for host in hosts {
                t.check(blocked.contains { $0.contains(host.replacingOccurrences(of: ".", with: "\\.")) }, "\(host) stays blocked", "\(blocked)")
            }
            t.check(!blocked.contains { $0.contains("gone") }, "a rule with the same options is cancelled")
        },
        RegressionCase("c2446b9a malformed-rule-crash", "A malformed filter rule crashed the list converter") { t in
            for rule in ["[$", "[$##x", "[##.ad", "[$]##x", "[$path=/a##x", "example.com#%#//scriptlet(", "example.com#%#//scriptlet()", "example.com#%#//scriptlet('"] {
                let result = await away { try FilterTool.convert([rule, "||ads.example^"], advanced: true) }
                t.check(result.map { rules($0.safariJSON).contains { $0.action == "block" } } ?? false, "\(rule) is dropped, the rest converted")
                // Scripts and styles are read by the converter's other half.
                let scripts = await away { String(decoding: try FilterTool.exportAdvanced(rule + "\nexample.com#$#.ok { color: red }"), as: UTF8.self) }
                t.check(scripts?.contains(".ok") ?? false, "\(rule) is dropped, the rest exported")
            }
        },
        RegressionCase("dbce8db3 ubo-scriptlets-kept", "uBlock's YouTube Quick Fixes rules were downloaded but dropped in conversion") { t in
            let names = UboScriptletTable.canonical.keys.sorted()
            let text = names.enumerated().map { "site\($0.offset).example##+js(\($0.element), a, b)" }
            let lines = Set((await away { try build(text, id: "ublock-filters").advanced } ?? "").split(separator: "\n").map(String.init))
            let library = ScriptLibrary(resources: resources)
            var lost: [String] = []
            for (index, name) in names.enumerated() {
                let canonical = UboScriptletTable.canonical[name]!
                if !lines.contains(where: { $0.hasPrefix("site\(index).example#%#//scriptlet('ubo:\(canonical)'") }) || library.uboScriptlet(named: canonical) == nil { lost.append(name) }
            }
            t.check(!names.isEmpty && lost.isEmpty, "every scriptlet uBO has runs as uBO's own", "\(lost.count) of \(names.count) lost: \(lost.prefix(8))")
        },
        RegressionCase("63761a26 selector-with-css", "A list selector with { } could add the list's own CSS to every page") { t in
            let index = await away {
                String(decoding: try build([#"##html{background:url(//x.example/b)}"#, #"##[data-x='{"a":1}']"#, "##.regression-ad"]).generic, as: UTF8.self)
            } ?? ""
            t.check(!index.contains("x.example"), "a selector carrying a block is dropped", index)
            t.check(index.contains("data-x=") && index.contains(".regression-ad"), "quoted braces and plain selectors stay", index)
        },
        RegressionCase("63761a26 css-that-fetches", "A list's CSS rule could make pages fetch a URL") { t in
            let text = ["example.com#$#.r1 { background: URL(//x.example/a) }",
                        "example.com#$#.r2 { background: image-set(\"//x.example/a\" 1x) }",
                        #"example.com#$#.r3 { background: \75rl(//x.example/a) }"#,
                        "example.com#$#.r5 { color: red } .r6 { color: blue }",
                        "example.com#$#.r7 { background: Image-Set('//x.example/a' 1x) }",
                        "example.com#$#.r8 { color: green }"]
            let source = await away { () -> String in
                let index = try AdvancedIndex(mapped: AdvancedIndex.encode(export: FilterTool.exportAdvanced(text.joined(separator: "\n"))).data)
                let found = index.lookup(url: URL(string: "https://example.com/")!, subdocument: false, thirdParty: false)
                return InjectionBuilder.plan(for: found, library: ScriptLibrary(resources: resources), key: "test").isolatedSource ?? ""
            } ?? ""
            t.check(source.contains(".r8"), "an ordinary rule is applied", source)
            for name in [".r1", ".r2", ".r3", ".r5", ".r7"] { t.check(!source.contains("\(name) "), "\(name) is not applied") }
        },
        RegressionCase("63761a26 trusted-scriptlet-disguised", "An untrusted list could run a trusted scriptlet by writing //scriptlet(,'trusted-…')") { t in
            let text = ["example.com#%#//scriptlet(,'trusted-set-cookie','a','b')", "example.com#%#//scriptlet( , 'trusted-set-cookie','c','d')",
                        "example.com#%#//scriptlet('set-cookie','ok','1')"]
            let rules = await away { try build(text, trusted: false).advanced } ?? ""
            t.check(!rules.contains("trusted-set-cookie"), "the trusted scriptlet is dropped", rules)
            t.check(rules.contains("'set-cookie'"), "an ordinary one stays", rules)
        },
        RegressionCase("63761a26 one-bad-list", "One list an older WebKit refused left the browser without any ad blocking", engine: .webkit) { t in
            let paths = BlockerPaths(resources: resources, root: t.folder())
            func group(_ number: Int, _ json: String) -> ActiveRules.NativeGroup {
                let name = "shard-\(number).json"
                try? Data(json.utf8).write(to: paths.root.appendingPathComponent(name))
                return .init(group: number, source: .init(location: .support, path: name, sha256: DataCodec.sha256(Data(json.utf8))), rules: 1, popup: nil, component: nil)
            }
            let rules = ActiveRules(native: [group(1, "[{\"trigger\":"), group(2, #"[{"trigger":{"url-filter":"/ad\\.js"},"action":{"type":"block"}}]"#)],
                                    advanced: .init(location: .support, path: "none", sha256: "0"), origin: "test", updated: nil)
            let loaded = try? await NativeRuleLists(storeURL: paths.ruleListStore).load(rules, paths: paths, skipsFailures: true) { _, _ in }
            t.equal(loaded?.0.count ?? 0, 1, "lists left when one is refused")
            guard let (server, port) = await t.server({ path, _ in path == "/ad.js" ? html("window.ad = 1") : html("<script src=/ad.js></script><p>x") }) else { return }
            _ = await view(t, lists: loaded?.0.map(\.list) ?? [], "http://127.0.0.1:\(port)/")
            t.equal(server.hits("/ad.js"), 0, "requests of the ad the other list blocks")
        },
        RegressionCase("63761a26 hiding-without-constructed-sheets", "Generic element hiding did nothing before Safari 16.4", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><body><div class=ad>ad</div><div class=banner>ad</div><p>text</p>")
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let controller = configuration.userContentController
            for source in ["window.CSSStyleSheet = function () { throw new TypeError('Illegal constructor'); };", InjectionBuilder.genericCosmeticsScript] {
                controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: BlockerWorld.own))
            }
            let rules = Rules(css: ".ad{display:none!important}\n.x:nope(({display:none!important}\n.banner{display:none!important}")
            controller.addScriptMessageHandler(rules, contentWorld: BlockerWorld.own, name: GenericCosmeticsHandler.name)
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            view.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
            var shown = "?"
            for _ in 0..<100 where shown != "none none block" {
                shown = await ask(view, "return ['.ad', '.banner', 'p'].map(s => getComputedStyle(document.querySelector(s)).display).join(' ')")
                await t.sleep(0.05)
            }
            t.equal(shown, "none none block", "two ads (a rule no browser reads between theirs) and the text")
            t.check(rules.asked > 0, "the page asked for its rules")
        },
        RegressionCase("6fcfc81c first-update-partly-failed", "After a partly failed first update EasyPrivacy, Peter Lowe's and the cookie-notice rules stopped working", timeout: 60) { t in
            guard let bundled = try? BundledManifest.load(from: resources).activeRules else { t.check(false, "bundled rules"); return }
            for (missing, component) in [("easyprivacy", FilterCatalog.ads), ("ublock-cookies", FilterCatalog.cookies)] {
                let mirror = t.folder()
                var updater = FilterUpdater(paths: BlockerPaths(resources: resources, root: t.folder()), localRules: nil)
                t.check(updater.lists.contains { $0.id == missing }, "\(missing) is one of the lists")
                updater.mirror = mirror
                updater.bundledSizes = [:]
                for list in updater.lists where list.id != missing {
                    try? Data("! Title: \(list.id)\n||\(list.id).example^\n##.\(list.id)-ad\nexample.com##.x\n".utf8).write(to: mirror.appendingPathComponent("\(list.id).txt"))
                }
                let run = updater
                guard case .changed(let rules)? = await away({ await run.update(force: true) }) else { t.check(false, "the update without \(missing) works"); continue }
                func sources(_ rules: ActiveRules, _ name: String) -> Set<String> { Set(rules.native.filter { $0.componentName == name }.map(\.source.sha256)) }
                t.check(!sources(bundled, component).isEmpty && sources(rules, component).isSuperset(of: sources(bundled, component)),
                        "without \(missing), \(component) keeps the bundled rules")
                t.equal(rules.advancedByComponent[component], bundled.advancedByComponent[component], "its scripts too")
                let other = component == FilterCatalog.ads ? FilterCatalog.cookies : FilterCatalog.ads
                t.check(sources(rules, other).isDisjoint(with: sources(bundled, other)), "\(other) is the downloaded one")
            }
        },
        RegressionCase("e9393900 reused-controller", "A new tab could load without any ad-block lists", engine: .webkit) { t in
            var seen = Set<ObjectIdentifier>(), reused = 0, bare = 0, freed = 0, made = 0
            let end = Date().addingTimeInterval(4)
            while reused < 5, Date() < end {
                weak var last: WKUserContentController?
                autoreleasepool {
                    // Several at once: the allocator hands their places out again.
                    let controllers = (0..<20).map { _ in WKUserContentController() }
                    for controller in controllers {
                        made += 1
                        if !seen.insert(ObjectIdentifier(controller)).inserted { reused += 1 }
                        ContentBlocker.shared.attach(to: controller)
                        if controller.userScripts.isEmpty { bare += 1 }
                        controller.removeAllScriptMessageHandlers()   // WebKit keeps a controller alive for them
                    }
                    last = controllers.last
                }
                if last == nil { freed += 1 }
                await t.sleep(0.001)
            }
            t.check(reused > 0, "a freed controller's address came back", "\(made) made, \(freed) rounds freed")
            t.equal(bare, 0, "controllers left without the blocker")
        },
        RegressionCase("62adfeb4 wildcard-site-in-frame", "Hiding rules for name.* sites did not work in frames", engine: .webkit) { t in
            let rule = #"[{"trigger":{"resource-type":["document"],"url-filter":".*","if-frame-url":["^[^:]+://+([^:/]+\\.)?127\\.[^/:]+([/:?#].*)?$"]},"action":{"type":"css-display-none","selector":".ad"}}]"#
            guard let list = await compiled(t, rule, "frames") else { return }
            guard let (_, port) = await t.server({ path, headers in
                path == "/frame" ? html("<div class=ad>x</div><script>onload = () => parent.postMessage(getComputedStyle(document.querySelector('.ad')).display, '*')</script>")
                    : html("<script>onmessage = e => window.frameAd = e.data</script><div class=ad>x</div><iframe src='http://127.0.0.1:\(headers["host"]?.split(separator: ":").last ?? "0")/frame'></iframe>")
            }) else { return }
            let view = await view(t, lists: [list], "http://localhost:\(port)/")
            var shown = ""
            for _ in 0..<50 {
                shown = await ask(view, "return (window.frameAd || '-') + ' ' + getComputedStyle(document.querySelector('.ad')).display")
                if !shown.hasPrefix("-") { break }
                await t.sleep(0.05)
            }
            t.equal(shown, "none block", "the ad in the 127.* frame and in the page around it")
        },
        RegressionCase("bc8e8bc9 exception-with-method", "Site exceptions that name a request method stopped applying", engine: .webkit) { t in
            let text = ["/regression-api^", "@@/regression-api^$method=post,domain=localhost"]
            let json = await away { String(decoding: try FilterTool.convert(text).safariJSON, as: UTF8.self) } ?? ""
            t.check(json.contains("request-method"), "the exception names its method", json)
            guard let list = await compiled(t, json, "methods"),
                  let (_, port) = await t.server({ path, _ in html(path.hasPrefix("/regression-api") ? "answer" : "page") }) else { return }
            let post = "try { return await (await fetch('/regression-api', {method: 'POST', body: 'x'})).text() } catch (e) { return 'blocked' }"
            let allowed = await view(t, lists: [list], "http://localhost:\(port)/"), other = await view(t, lists: [list], "http://127.0.0.1:\(port)/")
            t.equal(await ask(allowed, post), "answer", "the POST on the site the exception names")
            t.equal(await ask(other, post), "blocked", "the POST elsewhere")
        },
        RegressionCase("bc8e8bc9 tracking-parameters", "Some tracking parameters stayed in links (hsCtaTracking, _gl)", engine: .webkit, timeout: 60) { t in
            guard let (server, port) = await t.server({ _, _ in html("<p>x") }) else { return }
            let window = t.window()
            // The list of parameters is compiled in a new profile's first seconds: until then nothing is removed.
            var left = "?"
            for round in 1...100 {
                guard let tab = await t.tab("http://localhost:\(port)/?gclid=1&keep=\(round)", in: window) else { return }
                left = tab.webView?.url?.query ?? "none"
                if left == "keep=\(round)" { break }
                await t.sleep(0.3)
            }
            guard t.check(left.hasPrefix("keep="), "parameters are removed at all", left),
                  let tab = await t.tab("http://localhost:\(port)/?_gl=1*a&hsCtaTracking=2&keep=1&_branch_match_id=3", in: window) else { return }
            t.equal(tab.webView?.url?.query, "keep=1", "what is left of the address")
            t.equal(server.hits("/?keep=1"), left == "keep=1" ? 2 : 1, "requests with only that")
        },
        RegressionCase("14fb7669 reload-hidden-again", "Reloading the same address left the page hidden again", engine: .webkit) { t in
            guard let (server, port) = await t.server({ path, _ in
                html(path.hasPrefix("/at.js") ? "" : "<!doctype html><head><style id=at-body-style>body{opacity:0!important}</style><script src=/at.js async></script></head><body><p>x</p>")
            }) else { return }
            guard let (tab, _) = await tab(t, blocking: #"[{"trigger":{"url-filter":"/at\\.js"},"action":{"type":"block"}}]"#, "http://127.0.0.1:\(port)/") else { return }
            func shown() async -> Bool {
                for _ in 0..<50 {
                    if await t.js(tab, "document.querySelector('p') && getComputedStyle(document.body).opacity") as? String == "1" { return true }
                    await t.sleep(0.02)
                }
                return false
            }
            t.check(await shown(), "the page shows")
            tab.reload()
            t.check(await t.until { server.hits("/") >= 2 }, "it reloads")
            t.check(await shown(), "the reloaded page shows")
            t.equal(server.hits("/at.js"), 0, "requests of the blocked library")
        },
    ]
}
#endif
