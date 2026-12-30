import Foundation
@testable import BlockerKit

/// The script library's mapped table against the library files it was made from, and the caches
/// that keep what pages were given (they once held 25 KB for every YouTube URL). Returns the failures.
func checkLibraryAndCaches(resources: URL, index: AdvancedIndex, work: URL) throws -> Int {
    var failures = 0
    func check(_ ok: Bool, _ label: String) {
        print("\(ok ? "PASS" : "FAIL") \(label)")
        if !ok { failures += 1 }
    }
    func object(_ name: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: DataCodec.read(resources.appendingPathComponent(name))) as? [String: Any] ?? [:]
    }

    // The library: written, then mapped, both the same as the files.
    let folder = work.appendingPathComponent("Mapped", isDirectory: true)
    let scriptlets = try object("scriptlets.json.lzma"), functions = scriptlets["functions"] as? [String] ?? []
    let names = scriptlets["names"] as? [String: Int] ?? [:]
    let ubo = try object("scriptlets-ubo.json.lzma")["scriptlets"] as? [[String: Any]] ?? []
    for run in ["first", "mapped"] {
        let library = ScriptLibrary(resources: resources, cache: folder)
        check(!names.isEmpty && names.allSatisfy { library.scriptletFunction(named: $0.key) == functions[$0.value] },
              "library (\(run)): \(names.count) scriptlet names give their function")
        check(!ubo.isEmpty && ubo.allSatisfy { entry in
            guard let name = entry["name"] as? String, let found = library.uboScriptlet(named: name) else { return false }
            return found.code == entry["code"] as? String && found.function == entry["fn"] as? String
                && found.dependencies == entry["dependencies"] as? [String] ?? []
                && found.isolated == (entry["world"] as? String == "isolated") && library.uboScriptletIsIsolated(name) == found.isolated
        }, "library (\(run)): \(ubo.count) uBO scriptlets")
        let css = library.extendedCssSource() ?? ""
        check(css.contains("ExtendedCss") && css.utf16.allSatisfy { $0 <= 0xFF }, "library (\(run)): ExtendedCss, one byte per character")
        check(library.scriptletFunction(named: "no-such-scriptlet") == nil && library.uboScriptlet(named: "none") == nil, "library (\(run)): unknown names")
    }
    let table = folder.appendingPathComponent(ScriptLibrary(resources: resources).tableName)
    let written = try Data(contentsOf: table)
    try Data(written.prefix(written.count / 2)).write(to: table)
    let repaired = ScriptLibrary(resources: resources, cache: folder).scriptletFunction(named: names.first!.key)
    let again = try Data(contentsOf: table)
    // (The header's JSON isn't in a fixed order: the size, not the bytes.)
    check(repaired == functions[names.first!.value] && again.count == written.count, "library: a damaged table is written again")

    // Text inside JavaScript literals.
    check(InjectionBuilder.literal("é — 😀 реклама") == "\"é \\u2014 \\ud83d\\ude00 \\u0440\\u0435\\u043a\\u043b\\u0430\\u043c\\u0430\"", "literals: characters beyond Latin-1 are escaped")

    // The caches.
    var cache = LRUCache<Int, String>(capacity: 8, maximumCost: 100)
    for n in 0..<5 { cache.insert("\(n)", for: n, cost: 30) }
    check(cache.count == 3 && cache[1] == nil && cache[2] == "2" && cache[4] == "4", "LRU: the oldest go when the cost is over the limit")
    cache.insert("big", for: 9, cost: 500)
    check(cache.count == 1 && cache[9] == "big", "LRU: one entry over the limit stays alone")
    for n in 10..<40 { cache[n] = "\(n)" }
    check(cache.count <= 8 && cache[39] == "39", "LRU: bounded by its capacity")

    var a = AdvancedLookup(), b = AdvancedLookup()
    (a.css, b.css) = (["ab"], ["a", "b"])
    check(a.fingerprint != b.fingerprint && a.fingerprint == a.fingerprint, "lookups: the fingerprint tells lists apart")
    (a, b) = (AdvancedLookup(css: ["x"]), AdvancedLookup(extendedCss: ["x"]))
    check(a.fingerprint != b.fingerprint, "lookups: …and the kinds of rules")

    let engine = AdvancedEngine(library: ScriptLibrary(resources: resources, cache: folder), enabled: ["ads"])
    engine.install(["ads": index])
    func watch(_ n: Int) -> InjectionPlan? { engine.plan(for: URL(string: "https://www.youtube.com/watch?v=\(n)")!, topURL: nil) }
    let first = watch(0)
    check(first?.isEmpty == false && watch(1)?.key == first?.key, "plans: pages of a site share one")
    let before = mstats().bytes_used
    for n in 2..<402 { autoreleasepool { _ = watch(n) } }
    let grown = (Int(mstats().bytes_used) - Int(before)) / 1024
    check(grown < 512, "plans: 400 more YouTube pages add \(grown) KB")
    let key = first?.key
    for n in 0..<200 { autoreleasepool { _ = engine.plan(for: URL(string: "https://www.site\(n).com/")!, topURL: nil) } }
    check(watch(0)?.pageSource == first?.pageSource && key != nil, "plans: built again, the same")
    return failures
}
