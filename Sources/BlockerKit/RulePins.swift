import Foundation

/// Which filter rules run code the list author wrote in the page's own JavaScript
/// world, and which of them a *downloaded* list may use.
///
/// Two kinds of rule are privileged: raw JavaScript (`site#%#<code>`) and trusted
/// scriptlets (`trusted-replace-fetch-response`, `trusted-click-element`, … and uBO's
/// equivalents), which take arbitrary strings to write into the page. Everything
/// else a list can say is a block, a selector, or one of AdGuard's ordinary
/// scriptlets with a fixed vocabulary.
///
/// - A list is trusted or not by its entry in `FilterCatalog`, compiled into the app.
///   Nothing in a list's text or headers changes that, and an `!#include` only reaches
///   files beside the list on the same https host.
/// - A list that is not trusted never contributes a privileged rule.
/// - A trusted list fetched by the updater contributes a privileged rule only as the
///   app shipped it (`RulePins`). So a compromised list server, or anyone who gets
///   past TLS, can remove such rules but cannot bring new JavaScript to the user's
///   pages, nor point shipped code at other sites; new raw JS and trusted scriptlets
///   arrive with an app update.
enum RulePrivilege {
    static func isPrivileged(_ rule: String) -> Bool {
        // `#@%#` (an exception: it can only switch a rule off) does not contain `#%#`.
        guard let marker = rule.range(of: "#%#") else { return rule.contains("+js(trusted-") }
        if !rule[marker.upperBound...].hasPrefix("//scriptlet(") { return true }
        return UblockSyntax.isTrustedScriptlet(rule)
    }

    /// The code of a privileged rule: what follows `#%#` (the site list comes before).
    static func body(_ rule: String) -> Substring {
        rule.range(of: "#%#").map { rule[$0.upperBound...] } ?? Substring(rule)
    }

    /// The sites a privileged rule names (not the excluded `~site` ones, without AdGuard's
    /// `[$path=…]` modifier), and its kind: the scriptlet's name, or `js` for raw JavaScript.
    static func slots(_ rule: String) -> [String] {
        guard let marker = rule.range(of: "#%#") else { return [] }
        var sites = rule[..<marker.lowerBound]
        if sites.hasPrefix("[$"), let close = sites.firstIndex(of: "]") { sites = sites[sites.index(after: close)...] }
        var kind = "js"
        let body = rule[marker.upperBound...]
        if body.hasPrefix("//scriptlet(") {
            let name = body.dropFirst("//scriptlet(".count).drop { $0 == " " }.dropFirst().prefix { $0 != "'" && $0 != "\"" }
            kind = String(name)
        }
        return sites.split(separator: ",").compactMap { site in
            let host = site.trimmingCharacters(in: .whitespaces).lowercased()
            return host.isEmpty || host.hasPrefix("~") ? nil : host + "\u{1}" + kind
        }
    }
}

/// The privileged rules of the bundled data (the scriptlet / JS rule files inside the
/// signed app bundle), against which an update's privileged rules are resolved:
///
/// - the same rule, byte for byte: kept;
/// - the same code with another site list (AdGuard adds sites to its JS rules all the
///   time): the bundled rule(s) with that code are used instead, so the code keeps
///   running exactly where the shipped rule put it;
/// - anything else (new code): left out, and the bundled rules of the same kind (the same
///   scriptlet, or raw JS) for its sites are used instead (`replacements`). The lists edit
///   such rules in place: uBlock Origin changed its YouTube scriptlets about 19 times in
///   seven weeks (autumn 2026). Without this, the first such edit after a release took
///   the rule away altogether (the new text is not pinned, the old one is gone from the
///   list) and the site was left with no rule of that kind until the next release; with
///   it the shipped rule keeps running until then.
///
/// Every privileged rule that comes out of an update is therefore identical to one
/// the app was built and tested with; a rule the list dropped without a successor is dropped.
struct RulePins: Sendable {
    private let rules: Set<String>
    private let byBody: [String: [String]]
    /// Site + kind (`RulePrivilege.slots`) → the bundled rules of that kind naming that site.
    private let bySlot: [String: [String]]
    /// The scriptlets the app ships (AdGuard Scriptlets' names and aliases, uBlock Origin's
    /// canonical names with `ubo:`): the only functions a downloaded scriptlet call may name.
    private let scriptletNames: Set<String>

    var count: Int { rules.count }

    /// `scriptlets`: the vendored scriptlet names (default: none, so no downloaded trusted
    /// scriptlet is accepted; `init(resources:)` reads the app's own library).
    init(rules: some Sequence<String>, scriptlets: some Sequence<String> = [String]()) {
        var set = Set<String>()
        var bodies: [String: [String]] = [:]
        var slots: [String: [String]] = [:]
        for rule in rules where RulePrivilege.isPrivileged(rule) && set.insert(rule).inserted {
            bodies[String(RulePrivilege.body(rule)), default: []].append(rule)
            for slot in RulePrivilege.slots(rule) { slots[slot, default: []].append(rule) }
        }
        self.rules = set
        byBody = bodies
        bySlot = slots
        scriptletNames = Set(scriptlets)
    }

    /// Every scriptlet name the app's libraries define: AdGuard Scriptlets (`scriptlets.json.lzma`,
    /// names and aliases) and uBlock Origin's (`UboScriptletTable`, compiled in, as `ubo:<name>`).
    static func vendoredScriptletNames(resources: URL) -> Set<String> {
        var names = Set(UboScriptletTable.canonical.values.map { UblockSyntax.uboPrefix + $0 })
        if let data = try? DataCodec.read(resources.appendingPathComponent("scriptlets.json.lzma")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let table = object["names"] as? [String: Int] {
            names.formUnion(table.keys)
        }
        return names
    }

    /// From the bundled data's advanced rule files; a missing or damaged file pins
    /// nothing from it (no privileged rule from any download).
    init(resources: URL) {
        var lines: [String] = []
        if let manifest = try? BundledManifest.load(from: resources) {
            for file in [manifest.advanced.file] + (manifest.componentAdvanced ?? [:]).values.map(\.file).sorted() {
                guard let text = try? DataCodec.readString(resources.appendingPathComponent(file)) else { continue }
                lines += text.split(whereSeparator: \.isNewline).map(String.init)
            }
        }
        self.init(rules: lines, scriptlets: Self.vendoredScriptletNames(resources: resources))
    }

    func contains(_ rule: String) -> Bool { rules.contains(rule) }

    /// A privileged rule a list that `FilterList.updatesTrustedScriptlets` may bring with an
    /// update although the app did not ship it: a call of a scriptlet the app ships, for named
    /// sites. Its arguments are data: the call is parsed (`ScriptletCall`, which
    /// rejects anything after the closing quote of an argument) and the page receives them as
    /// JSON string literals passed to the vendored function (`InjectionBuilder`). Raw JS
    /// (`site#%#code`) is never accepted here, nor a call without a site (every shipped
    /// privileged rule names its sites), nor a name the libraries lack.
    func acceptsDownloadedScriptlet(_ rule: String) -> Bool {
        guard let marker = rule.range(of: "#%#") else { return false }
        let body = String(rule[marker.upperBound...])
        guard ScriptletCall.isCall(body), body.hasSuffix(")"), !body.contains("\n"), !body.contains("\r"),
              !RulePrivilege.slots(rule).isEmpty,
              let parsed = ScriptletCall.parse(body) else { return false }
        return Self.knows(parsed.name, in: scriptletNames)
    }

    /// As `ScriptLibrary.scriptletFunction(named:)` resolves names (`ubo-x` is also `ubo-x.js`).
    private static func knows(_ name: String, in names: Set<String>) -> Bool {
        if names.contains(name) { return true }
        if name.hasPrefix(UblockSyntax.uboPrefix) { return false }
        if name.hasSuffix(".js") { return names.contains(String(name.dropLast(3))) }
        return name.hasPrefix("ubo-") && names.contains(name + ".js")
    }

    /// What a downloaded privileged rule becomes (see the type comment).
    func resolve(_ rule: String) -> [String] {
        if rules.contains(rule) { return [rule] }
        return byBody[String(RulePrivilege.body(rule))] ?? []
    }

    /// For a downloaded privileged rule that is not pinned (`resolve` gave nothing): the
    /// bundled rules it most likely replaces, i.e. those of the same kind for its sites.
    func replacements(for rule: String) -> [String] {
        var seen = Set<String>()
        return RulePrivilege.slots(rule).flatMap { bySlot[$0] ?? [] }.filter { seen.insert($0).inserted }
    }
}
