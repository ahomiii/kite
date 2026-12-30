// Builds BlockerKit's bundled data with the same code the online updater uses.
//
//   BlockerKitData fetch <ThirdParty/filters/sources>
//       downloads every catalog list (expanding !#include) and writes SOURCES.json
//   BlockerKitData build <ThirdParty> <Resources/Blocker>
//       converts the pinned sources, verifies each WebKit list compiles (dropping
//       rules WebKit refuses), packs everything (LZMA) and writes manifest.json and
//       ThirdParty/filters/conversion-report.json. Deterministic for the same inputs.
//   BlockerKitData starter <Resources/Blocker>
//       only (re)writes starter-ads.json.lzma, from the packed lists (part of `build`)
//   BlockerKitData adapt <list.txt>
//       prints every rule of a list that UblockSyntax rewrites (diagnostics)
//   BlockerKitData layout <rules.json> <out.json>
//       writes the list as BlockerKit hands it to WebKit; scripts/research/dfa/decide.c
//       compares the decisions of the two compiled lists
//
// Run through scripts/blocker-build-data.sh.
import AppKit
import BlockerKit
import CryptoKit
import Foundation

func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

func header(_ text: String, _ key: String) -> String? {
    for line in text.prefix(4000).split(whereSeparator: \.isNewline) where line.hasPrefix("! \(key):") {
        return line.dropFirst(key.count + 3).trimmingCharacters(in: .whitespaces)
    }
    return nil
}

@MainActor
func fetch(_ directory: URL) async -> Int32 {
    print("Fetching \(BlockerData.catalog.count) lists into \(directory.path)")
    let errors = await BlockerData.fetchSources(into: directory)
    var lists: [[String: Any]] = []
    for list in BlockerData.catalog {
        if let error = errors[list.id] { print("  FAILED \(list.id): \(error)"); continue }
        let data = (try? Data(contentsOf: directory.appendingPathComponent("\(list.id).txt"))) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        var entry: [String: Any] = ["id": list.id, "name": list.name, "url": list.url.absoluteString,
                                    "component": list.component, "sha256": sha256(data), "bytes": data.count]
        if let version = header(text, "Version") { entry["version"] = version }
        if let modified = header(text, "Last modified") ?? header(text, "TimeUpdated") { entry["updated"] = modified }
        lists.append(entry)
        print(String(format: "  %-20@ %9d bytes  %@", list.id as NSString, data.count, (entry["version"] as? String ?? "") as NSString))
    }
    let manifest: [String: Any] = ["fetched": ISO8601DateFormatter().string(from: Date()), "lists": lists]
    let json = try! JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try! json.write(to: directory.appendingPathComponent("SOURCES.json"))
    return errors.isEmpty ? 0 : 1
}

func pack(_ name: String, _ data: Data, in out: URL) throws -> [String: Any] {
    let compressed = try (data as NSData).compressed(using: .lzma) as Data
    try compressed.write(to: out.appendingPathComponent(name), options: .atomic)
    print(String(format: "  %-30@ %9d -> %8d bytes (lzma)", name as NSString, data.count, compressed.count))
    return ["file": name, "sha256": sha256(data), "bytes": data.count]
}

func writeManifest(_ manifest: [String: Any], in out: URL) throws {
    try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        .write(to: out.appendingPathComponent("manifest.json"), options: .atomic)
}

/// The list that blocks while the others compile for the first time, from the packed ones.
@MainActor
func addStarter(_ out: URL) async throws {
    let (json, rules) = try BlockerData.starterRules(resources: out)
    let refused = try await BlockerData.refusedRules(json)
    guard refused.isEmpty else { throw NSError(domain: "starter", code: 1, userInfo: [NSLocalizedDescriptionKey: "WebKit refused \(refused)"]) }
    var entry = try pack("starter-ads.json.lzma", json, in: out)
    entry["rules"] = rules
    var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("manifest.json"))) as! [String: Any]
    manifest["starter"] = entry
    try writeManifest(manifest, in: out)
}

@MainActor
func build(thirdParty tp: URL, output out: URL) async throws {
    let filters = tp.appendingPathComponent("filters", isDirectory: true)
    let sources = filters.appendingPathComponent("sources", isDirectory: true)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    // Remove rule files from earlier layouts; everything is rewritten below.
    for name in (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
    where name.hasSuffix(".lzma") { try FileManager.default.removeItem(at: out.appendingPathComponent(name)) }

    func pack(_ name: String, _ data: Data) throws -> [String: Any] { try BlockerKitData.pack(name, data, in: out) }

    let sourceInfo = try JSONSerialization.jsonObject(with: Data(contentsOf: sources.appendingPathComponent("SOURCES.json"))) as! [String: Any]
    let started = ContinuousClock.now
    let (rules, reports) = try await BlockerData.buildRules(sources: sources, localRules: filters.appendingPathComponent("local-rules.txt"),
                                                            publicSuffixList: tp.appendingPathComponent("swift-psl/data", isDirectory: true),
                                                            output: out, write: pack)
    let elapsed = ContinuousClock.now - started
    for report in reports {
        print("  \(report.component): \(report.sourceRules) source rules (\(report.duplicatesRemoved) duplicates removed) -> \(report.safariRules) WebKit rules in \(report.shards.count) list(s) \(report.shards), \(report.exceptionRules) exceptions per list, \(report.advancedRules) advanced, \(report.genericSelectors) generic selectors, \(report.unsupportedRules) unsupported, \(report.droppedByWebKit.count) refused by WebKit")
    }
    print("  converted and verified in \(elapsed)")

    // Scriptlets: compact table { version, functions: [code], names: { alias: index } }.
    let corelibs = try JSONSerialization.jsonObject(with: Data(contentsOf: tp.appendingPathComponent("AdGuardScriptlets/scriptlets.corelibs.json"))) as! [String: Any]
    var functions: [String] = []
    var names: [String: Int] = [:]
    for entry in corelibs["scriptlets"] as! [[String: Any]] {
        let code = entry["scriptlet"] as! String
        precondition(code.hasPrefix("function "), "unexpected corelibs scriptlet format")
        for name in entry["names"] as! [String] { names[name] = functions.count }
        functions.append(code)
    }
    let scriptletPackage = try JSONSerialization.data(withJSONObject: [
        "version": corelibs["version"] as! String, "functions": functions, "names": names,
    ], options: [.sortedKeys])
    var scriptlets = try pack("scriptlets.json.lzma", scriptletPackage)
    scriptlets["version"] = corelibs["version"] as! String
    scriptlets["count"] = functions.count

    // uBlock Origin's own scriptlets (scripts/blocker-ubo-scriptlets.mjs): name, function, code, dependencies, world.
    let uboSource = try JSONSerialization.jsonObject(with: Data(contentsOf: tp.appendingPathComponent("uBlockScriptlets/scriptlets.ubo.json"))) as! [String: Any]
    let uboList = (uboSource["scriptlets"] as! [[String: Any]]).map { entry in
        entry.filter { ["name", "fn", "code", "dependencies", "world"].contains($0.key) }
    }
    precondition(uboSource["version"] as? String == BlockerData.uboScriptletsVersion,
                 "scriptlets.ubo.json and UboScriptletTable.swift are from different uBO versions: rerun scripts/blocker-ubo-scriptlets.mjs")
    var uboScriptlets = try pack("scriptlets-ubo.json.lzma", JSONSerialization.data(withJSONObject: [
        "version": uboSource["version"] as! String, "scriptlets": uboList,
    ], options: [.sortedKeys]))
    uboScriptlets["version"] = uboSource["version"] as! String
    uboScriptlets["count"] = uboList.count

    let extendedData = try Data(contentsOf: tp.appendingPathComponent("AdGuardExtendedCss/extended-css.min.js"))
    var extendedCss = try pack("extended-css.js.lzma", extendedData)
    let extPackage = try JSONSerialization.jsonObject(with: Data(contentsOf: tp.appendingPathComponent("AdGuardExtendedCss/package.json"))) as! [String: Any]
    extendedCss["version"] = extPackage["version"] as! String

    let lists = (sourceInfo["lists"] as? [[String: Any]] ?? []).map { entry in
entry.filter { ["id", "name", "component", "version", "sha256", "bytes"].contains($0.key) }
    }
    var manifest = rules
    manifest["format"] = 6   // ActiveRules.currentFormat
    manifest["generated"] = sourceInfo["fetched"] as? String ?? ""
    manifest["lists"] = lists
    manifest["scriptlets"] = scriptlets
    manifest["uboScriptlets"] = uboScriptlets
    manifest["extendedCss"] = extendedCss
    try writeManifest(manifest, in: out)
    try await addStarter(out)
    print("  manifest.json written")

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let report: [String: Any] = [
        "generated": sourceInfo["fetched"] as? String ?? "",
        "sources": lists,
        "components": try JSONSerialization.jsonObject(with: encoder.encode(reports.map { report -> BlockerData.ComponentReport in
            var copy = report
            copy.compileMilliseconds = 0   // keep the report deterministic
            return copy
        })),
    ]
    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        .write(to: filters.appendingPathComponent("conversion-report.json"))
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let arguments = CommandLine.arguments
Task { @MainActor in
    switch arguments.count > 1 ? arguments[1] : "" {
    case "fetch" where arguments.count == 3:
        exit(await fetch(URL(fileURLWithPath: arguments[2], isDirectory: true)))
    case "build" where arguments.count == 4:
        do {
            try await build(thirdParty: URL(fileURLWithPath: arguments[2], isDirectory: true),
                            output: URL(fileURLWithPath: arguments[3], isDirectory: true))
            exit(0)
        } catch {
            print("error: \(error)")
            exit(1)
        }
    case "starter" where arguments.count == 3:
        do { try await addStarter(URL(fileURLWithPath: arguments[2], isDirectory: true)); exit(0) } catch { print("error: \(error)"); exit(1) }
    case "profile-update" where arguments.count == 5:
        // Benchmark: profile-update <Resources/Blocker> <support dir> <mirror dir with <id>.txt>
        let report = await BlockerData.profileUpdate(resources: URL(fileURLWithPath: arguments[2], isDirectory: true),
                                                     support: URL(fileURLWithPath: arguments[3], isDirectory: true),
                                                     mirror: URL(fileURLWithPath: arguments[4], isDirectory: true))
        for key in report.keys.sorted() { print("\(key): \(report[key]!)") }
        exit(0)
    case "joint" where arguments.count == 5:
        // Verification: joint <Resources/Blocker> <mirror dir> <output dir>: the single-conversion lists of an update.
        do {
            try BlockerData.jointConversion(resources: URL(fileURLWithPath: arguments[2], isDirectory: true),
                                            mirror: URL(fileURLWithPath: arguments[3], isDirectory: true),
                                            output: URL(fileURLWithPath: arguments[4], isDirectory: true))
            exit(0)
        } catch { print("error: \(error)"); exit(1) }
    case "adapt" where arguments.count == 3:
        // Diagnostics: every rule of a list that `UblockSyntax` rewrites, as "rule → result".
        let text = (try? String(contentsOfFile: arguments[2], encoding: .utf8)) ?? ""
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("!") {
            let rule = line.trimmingCharacters(in: .whitespaces)
            let adapted = BlockerData.adaptUblockRule(rule)
            if adapted != [rule] { print("\(rule)\n    → \(adapted.isEmpty ? "(dropped)" : adapted.joined(separator: "\n    → "))") }
        }
        exit(0)
    case "layout" where arguments.count == 4:
        do {
            let json = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
            let start = Date(), merged = try MethodTriggers.rewrite(BlockerData.mergedSiteExceptions(json)).json, middle = Date()
            let result = try HidingIndex.rewrite(merged), indexed = Date()
            let unions = try HostUnions.rewrite(result.json), end = Date()
            try unions.json.write(to: URL(fileURLWithPath: arguments[3]))
            print("\(result.indexed) hiding rules indexed, \(result.rules) rules; \(unions.joined) host rules joined into \(unions.unions), \(unions.covered) covered by others; "
                  + "\(json.count) → \(unions.json.count) bytes in "
                  + [(start, middle), (middle, indexed), (indexed, end)].map { "\(Int($1.timeIntervalSince($0) * 1000))" }.joined(separator: " + ") + " ms")
            exit(0)
        } catch { print("error: \(error)"); exit(1) }
    default:
        print("usage: BlockerKitData fetch <sources dir> | build <ThirdParty> <Resources/Blocker> | starter <Resources/Blocker> | adapt <list.txt> | layout <rules.json> <out.json>")
        exit(2)
    }
}
RunLoop.main.run()
