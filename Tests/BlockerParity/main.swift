// BlockerParity — test only, never shipped (it links AdGuard's GPL FilterEngine, which Kite
// no longer does). Compares, for the bundled advanced rules, what AdGuard's FilterEngine
// (the engine Kite used until December 2026) and BlockerKit's own `AdvancedIndex` (built
// from `kite-filter-tool export-advanced`) inject for each URL: CSS, extended CSS, JS and
// scriptlet calls, in the same order. URLs: every site the rules name (the site, www., a
// subdomain, and as a third-party frame), the hosts of the network exceptions, top sites
// with common paths, and unrelated hosts. Also checks Kite's scriptlet-call reader against
// AdGuard's parser and times both engines.
//
// Known, intended difference (December 2026: 8 of 371,460 lookups, all on play.history.com):
// when several `@@` exceptions of the same priority match a page, FilterEngine applies only the
// last one it happens to find; BlockerKit applies all of them, as AdGuard's syntax documents
// (`@@||play.history.com^$elemhide` from AdGuard Base and `@@||play.history.com^$ghide` from
// uBlock filters: FilterEngine kept only `$ghide`, so site-specific CSS still applied).
//
//   swift build --product BlockerParity && swift build --product kite-filter-tool
//   .build/debug/BlockerParity [--resources Resources/Blocker] [--limit N]

import ContentBlockerConverter
import FilterEngine
import Foundation
import PublicSuffixList
@testable import BlockerKit

func argument(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

if let directory = argument("--dump-injection-templates") {
    try dumpInjectionTemplates(to: URL(fileURLWithPath: directory, isDirectory: true))
    exit(0)
}

let resources = URL(fileURLWithPath: argument("--resources") ?? FileManager.default.currentDirectoryPath + "/Resources/Blocker", isDirectory: true)
PublicSuffixList.resourceDirectory = resources.appendingPathComponent("psl", isDirectory: true)
let work = FileManager.default.temporaryDirectory.appendingPathComponent("blocker-parity-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: work) }

// MARK: - The old engine's lookup (as AdvancedEngine did it with FilterEngine)

func oldLookup(_ engine: FilterEngine, url: URL, topURL: URL?) -> AdvancedLookup {
    let pageHost = url.host ?? ""
    let topHost = topURL?.host ?? ""
    let subdocument = !pageHost.isEmpty && !topHost.isEmpty
    var thirdParty = false
    if subdocument { thirdParty = SiteKey.registrableDomain(pageHost) != SiteKey.registrableDomain(topHost) }
    var result = AdvancedLookup()
    for rule in engine.findAll(for: Request(url: url, subdocument: subdocument, thirdParty: thirdParty)) {
        guard let content = rule.cosmeticContent else { continue }
        if rule.action.contains(.cssDisplayNone) || rule.action.contains(.cssInject) {
            if rule.action.contains(.extendedCSS) { result.extendedCss.append(content) } else { result.css.append(content) }
        } else if rule.action == .scriptInject {
            result.js.append(content)
        } else if rule.action == .scriptlet, let parsed = try? ScriptletParser.parse(cosmeticRuleContent: content) {
            result.scriptlets.append(.init(name: parsed.name, args: parsed.args))
        }
    }
    return result
}

func oldAncestors(_ engine: FilterEngine, name: String) -> [String] {
    engine.rules(forPermittedDomain: name).filter { $0.action == .scriptlet }.compactMap { rule in
        guard let content = rule.cosmeticContent, let parsed = try? ScriptletParser.parse(cosmeticRuleContent: content) else { return nil }
        return ([parsed.name] + parsed.args + ["~"] + rule.restrictedDomains).joined(separator: "\u{1}")
    }
}

// MARK: - Build both

struct Component {
    var name: String
    var text: String
    var old: FilterEngine
    var new: AdvancedIndex
    var export: [AdvancedIndex.Exported]
}

let manifest = try BundledManifest.load(from: resources)
var files = [("ads", manifest.advanced.file)]
for (name, part) in (manifest.componentAdvanced ?? [:]).sorted(by: { $0.key < $1.key }) { files.append((name, part.file)) }
var components: [Component] = []
for (name, file) in files {
    let text = try DataCodec.readString(resources.appendingPathComponent(file))
    var clock = ContinuousClock.now
    let storage = try FilterRuleStorage(from: text.components(separatedBy: "\n"), for: .safari26,
                                        fileURL: work.appendingPathComponent("\(name).storage"))
    let old = try FilterEngine(storage: storage)
    let oldBuild = clock.duration(to: .now)
    clock = ContinuousClock.now
    let export = try FilterTool.exportAdvanced(text)
    let exportTime = clock.duration(to: .now)
    clock = ContinuousClock.now
    let encoded = try AdvancedIndex.encode(export: export)
    let indexURL = work.appendingPathComponent("\(name).kai")
    try encoded.data.write(to: indexURL)
    let new = try AdvancedIndex(mapped: Data(contentsOf: indexURL, options: .alwaysMapped))
    let encodeTime = clock.duration(to: .now)
    let decoder = JSONDecoder()
    let records = export.split(separator: 0x0A).dropFirst().map { try! decoder.decode(AdvancedIndex.Exported.self, from: $0) }
    print("BUILD \(name): \(records.count) exported rules, \(encoded.rules) indexed, \(encoded.leftOut) left out; " +
          "index \(encoded.data.count / 1024) KB; FilterEngine build \(oldBuild), tool export \(exportTime), index encode+open \(encodeTime)")
    components.append(Component(name: name, text: text, old: old, new: new, export: records))
}

// MARK: - Scriptlet-call reader vs AdGuard's parser

var readerChecked = 0, readerMismatch: [String] = []
for component in components {
    for line in component.text.split(separator: "\n") {
        guard let marker = line.range(of: "#%#//scriptlet(") ?? line.range(of: "#@%#//scriptlet(") else { continue }
        let body = String(line[line.index(marker.upperBound, offsetBy: -"//scriptlet(".count)...])
        readerChecked += 1
        let theirs = try? ScriptletParser.parse(cosmeticRuleContent: body)
        let ours = ScriptletCall.parse(body)
        if theirs?.name != ours?.name || theirs?.args != ours?.args {
            readerMismatch.append("\(body.prefix(160)) | adguard=\(theirs.map { "\($0.name) \($0.args)" } ?? "nil") | kite=\(ours.map { "\($0.name) \($0.args)" } ?? "nil")")
        }
    }
}
// Edge cases from the syntax docs and from rules lists have carried.
let edgeCases = [
    "//scriptlet('set-constant', 'a', 'b')", "//scriptlet(\"abort-on-property-read\", \"x\")", "//scriptlet('a\\'b', 'c\\\\d')",
    "//scriptlet('json-prune', '/\\d+/')", "//scriptlet(,'trusted-click-element', 'x')", "//scriptlet( 'a' , 'b' )",
    "//scriptlet('a', 'b',)", "//scriptlet('a''b')", "//scriptlet('a' x, 'b')", "//scriptlet('a', 'b') ", "//scriptlet()",
    "//scriptlet('')", "//scriptlet('a', \"it's\")", "//scriptlet('a',, 'b')", "//scriptlet('a', 'b'",
]
for body in edgeCases {
    readerChecked += 1
    let theirs = try? ScriptletParser.parse(cosmeticRuleContent: body)
    let ours = ScriptletCall.parse(body)
    if theirs?.name != ours?.name || theirs?.args != ours?.args {
        readerMismatch.append("edge \(body) | adguard=\(theirs.map { "\($0.name) \($0.args)" } ?? "nil") | kite=\(ours.map { "\($0.name) \($0.args)" } ?? "nil")")
    }
}
print("READER \(readerChecked) scriptlet calls checked, \(readerMismatch.count) differ from AdGuard's parser")
for line in readerMismatch.prefix(20) { print("  READER-DIFF \(line)") }

// MARK: - URLs

var hosts = Set<String>()
var paths = Set<String>(["/", "/tv", "/search", "/watch?v=x", "/gaming", "/adsmanager", "/marketplace/", "/vp/1", "/strefapilota",
                         "/rinku/land/", "/sd0embed/abc", "/interstice-ad", "/e/123", "/makeOffer/1", "/recaptcha/api2/anchor"])
for component in components {
    for rule in component.export {
        for domain in (rule.permittedDomains ?? []) + (rule.restrictedDomains ?? []) {
            let base = domain.hasSuffix(".*") ? String(domain.dropLast(2)) + ".com" : domain
            guard !base.isEmpty, !base.hasPrefix("/"), !base.contains("/") else { continue }
            hosts.insert(base)
            if domain.hasSuffix(".*") { hosts.insert(String(domain.dropLast(2)) + ".co.uk"); hosts.insert("www." + String(domain.dropLast(2)) + ".de") }
        }
        if let pattern = rule.urlPattern, pattern.hasPrefix("||") {
            let host = pattern.dropFirst(2).prefix { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
            if !host.isEmpty { hosts.insert(host.hasSuffix(".") ? host + "com" : String(host)) }
            let path = pattern.dropFirst(2).drop { $0 != "/" }.prefix { $0 != "^" && $0 != "*" && $0 != "|" && $0 != "$" }
            if !path.isEmpty { paths.insert(String(path)) }
        }
    }
}
let topSites = """
google.com youtube.com facebook.com instagram.com twitter.com x.com wikipedia.org amazon.com reddit.com yahoo.com
bing.com linkedin.com netflix.com twitch.tv tiktok.com ebay.com cnn.com bbc.co.uk bbc.com nytimes.com theguardian.com
espn.com imdb.com pinterest.com microsoft.com apple.com github.com stackoverflow.com duckduckgo.com weather.com
fandom.com telegraph.co.uk dailymail.co.uk forbes.com msn.com outlook.com live.com office.com zoom.us whatsapp.com
spotify.com paypal.com walmart.com aliexpress.com booking.com tripadvisor.com hvg.hu 24.hu index.hu jofogas.hu
origo.hu telex.hu startpage.com wp.pl onet.pl money.pl spiegel.de bild.de lemonde.fr repubblica.it marca.com
yandex.ru mail.ru vk.com ok.ru naver.com baidu.com qq.com yahoo.co.jp rakuten.co.jp globo.com uol.com.br
pornhub.com xvideos.com xhamster.com speedtest.net archive.org medium.com substack.com quora.com etsy.com
fedex.com ups.com usps.com chase.com wellsfargo.com bankofamerica.com cnbc.com bloomberg.com reuters.com
"""
for site in topSites.split(whereSeparator: { $0 == " " || $0 == "\n" }) { hosts.insert(String(site)) }
// Unrelated hosts (no rule names them).
for site in ["example.com", "kite-parity-unrelated.org", "localhost", "127.0.0.1", "a.b.c.d.example.net", "xn--bcher-kva.example"] {
    hosts.insert(site)
}

var urls: [(URL, URL?)] = []
let limit = Int(argument("--limit") ?? "") ?? Int.max
let samplePaths = Array(paths).sorted()
for (position, host) in hosts.sorted().prefix(limit).enumerated() {
    let variants = [host, "www." + host, "sub.media." + host]
    for variant in variants {
        let path = samplePaths[position % samplePaths.count]
        if let url = URL(string: "https://\(variant)/") { urls.append((url, nil)) }
        if let url = URL(string: "https://\(variant)\(path)") { urls.append((url, nil)) }
    }
    if let frame = URL(string: "https://\(host)/embed/1"), let top = URL(string: "https://www.example.com/article") { urls.append((frame, top)) }
    if let frame = URL(string: "https://www.\(host)/frame"), let top = URL(string: "https://\(host)/") { urls.append((frame, top)) }
}
for path in samplePaths {
    for host in ["www.youtube.com", "www.facebook.com", "pilot.wp.pl", "www.startpage.com", "video4k.cc", "americass.net"] {
        if let url = URL(string: "https://\(host)\(path)") { urls.append((url, nil)) }
    }
}
print("URLS \(urls.count) lookups over \(hosts.count) hosts")

// MARK: - Compare

func describe(_ lookup: AdvancedLookup) -> [String] {
    lookup.css.map { "css " + $0 } + lookup.extendedCss.map { "ext " + $0 } + lookup.js.map { "js " + $0 }
        + lookup.scriptlets.map { "scriptlet " + ([$0.name] + $0.args).joined(separator: "\u{1}") }
}

var failures = 0
for component in components {
    var identical = 0, sameSet = 0, different = 0, nonEmpty = 0, items = 0
    var examples: [String] = []
    for (url, top) in urls {
        let old = oldLookup(component.old, url: url, topURL: top)
        let new = AdvancedEngine.lookup(engine: component.new, url: url, topURL: top)
        let a = describe(old), b = describe(new)
        if !a.isEmpty { nonEmpty += 1; items += a.count }
        if a == b { identical += 1; continue }
        let counts = { (list: [String]) in list.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 } }
        if counts(a) == counts(b) { sameSet += 1; continue }
        different += 1
        if examples.count < 15 {
            let onlyOld = Set(a).subtracting(b), onlyNew = Set(b).subtracting(a)
            examples.append("\(url.absoluteString) top=\(top?.absoluteString ?? "-") only-filterengine=\(onlyOld.map { String($0.prefix(120)) }.sorted().prefix(4)) only-kite=\(onlyNew.map { String($0.prefix(120)) }.sorted().prefix(4))")
        }
    }
    print("PARITY \(component.name): \(urls.count) lookups, \(nonEmpty) with rules (\(items) items); identical \(identical), same items in another order \(sameSet), different \(different)")
    for example in examples { print("  DIFF \(example)") }
    failures += different

    // uBO `site>>` rules: exact-site lookups.
    var ancestorNames = Set<String>()
    for rule in component.export where rule.kind == "scriptlet" {
        for domain in rule.permittedDomains ?? [] where domain.hasSuffix(UblockSyntax.ancestorSuffix) { ancestorNames.insert(domain) }
    }
    var ancestorDiffs = 0
    for name in ancestorNames {
        let old = oldAncestors(component.old, name: name).sorted()
        let new = component.new.scriptlets(forSite: name).map { ([$0.call.name] + $0.call.args + ["~"] + $0.restricted).joined(separator: "\u{1}") }.sorted()
        if old != new { ancestorDiffs += 1; print("  ANCESTOR-DIFF \(name)") }
    }
    print("PARITY \(component.name) ancestors: \(ancestorNames.count) site>> names, \(ancestorDiffs) differ")
    failures += ancestorDiffs
}

// MARK: - Timing (warm: each engine has seen every URL once above)

for component in components {
    func time(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) * 1e6 + Double(elapsed.components.attoseconds) / 1e12
    }
    var sink = 0
    let rounds = 3
    let oldMicros = time { for _ in 0..<rounds { for (url, top) in urls { sink &+= oldLookup(component.old, url: url, topURL: top).css.count } } }
    let newMicros = time { for _ in 0..<rounds { for (url, top) in urls { sink &+= AdvancedEngine.lookup(engine: component.new, url: url, topURL: top).css.count } } }
    let n = Double(urls.count * rounds)
    print(String(format: "TIMING %@: FilterEngine %.1f µs/lookup, AdvancedIndex %.1f µs/lookup (%d)", component.name, oldMicros / n, newMicros / n, sink & 1))
}

failures += try checkLibraryAndCaches(resources: resources, index: components[0].new, work: work)

print(failures == 0 && readerMismatch.isEmpty ? "RESULT PASS" : "RESULT DIFFERENCES (\(failures) lookups, \(readerMismatch.count) reader)")
exit(failures == 0 ? 0 : 1)
