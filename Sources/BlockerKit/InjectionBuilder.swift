import Foundation
import WebKit

/// The scripts that apply one advanced-rule lookup to a document. Built natively,
/// so a page only receives what it needs:
///
/// - `isolatedSource` runs in BlockerKit's own content world (invisible to the
///   page): plain CSS via a constructed, adopted stylesheet (no DOM node to remove),
///   `{ remove: true }` rules as hiding CSS plus a load-time sweep, and AdGuard ExtendedCss
///   (42 KB) only when a selector really needs it (`:contains`, `:upward`, `:xpath`,
///   `:matches-css` ...). `:has()`, `:is()`, `:not()` are native in WebKit.
/// - `pageSource` runs in the page world (where scriptlets must run, and which page
///   CSP does not restrict for user scripts): only the scriptlet functions that the
///   lookup names, from the AdGuard Scriptlets corelibs build, plus raw JS rules.
/// - uBlock Origin's rules (`ubo:<name>`) run uBO's own scriptlets, in the world uBO runs
///   each in: most in the page world, the ones that only touch the DOM, cookies or storage
///   (`remove-node-text`, `set-cookie`, `trusted-click-element`, …) in the isolated one.
///
/// Compared with ClamBlock's Safari extension, which injected a 1.1 MB runtime
/// into every frame, a typical page now gets 1–3 KB.
struct InjectionPlan: Sendable, Equatable {
    var isolatedSource: String?
    var pageSource: String?
    /// Identity used to skip no-op script swaps on navigation.
    var key: String
    /// Whether the ExtendedCss library is part of `isolatedSource`.
    var usesExtendedCss = false
    var scriptletCount = 0
    /// `isolatedSource` is BlockerKit's own code with the rules as data (plain CSS, elements to remove),
    /// without ExtendedCss or a uBlock Origin scriptlet.
    var isOwnCode = false

    /// Where `isolatedSource` runs.
    @MainActor var isolatedWorld: WKContentWorld { isOwnCode ? BlockerWorld.own : BlockerWorld.world }

    static let empty = InjectionPlan(isolatedSource: nil, pageSource: nil, key: "")
    var isEmpty: Bool { isolatedSource == nil && pageSource == nil }
    /// Both scripts' text.
    var byteCount: Int { (isolatedSource?.utf8.count ?? 0) + (pageSource?.utf8.count ?? 0) }

    /// Wraps both scripts so they do nothing if the frame has navigated to another
    /// document by the time an asynchronous (subframe) injection arrives.
    func guarded(documentURL: String) -> InjectionPlan {
        let check = "if (document.URL !== \(InjectionBuilder.literal(documentURL))) return;\n"
        var copy = self
        copy.isolatedSource = isolatedSource.map { "(() => {\n\(check)\($0)\n})();void 0;" }
        copy.pageSource = pageSource.map { "(() => {\n\(check)\($0)\n})();void 0;" }
        return copy
    }
}

enum InjectionBuilder {
    /// Marker that identifies BlockerKit's per-navigation user scripts.
    static let navigationMarker = "/*blockerkit:navigation*/"

    static func plan(for lookup: AdvancedLookup, library: ScriptLibrary, key: String) -> InjectionPlan {
        if lookup.isEmpty { return .empty }

        var plainCSS: [String] = []
        var removeSelectors: [String] = []
        var extended: [String] = []
        for rule in lookup.css where isSafeCSS(rule) {
            if let css = cssRule(rule) { plainCSS.append(css) }
        }
        for rule in lookup.extendedCss where isSafeCSS(rule) {
            switch classify(rule) {
            case .plain(let css): plainCSS.append(css)
            case .remove(let selector): removeSelectors.append(selector)
            case .extended(let css): extended.append(css)
            case .skip: break
            }
        }

        // `{ remove: true }` with a native selector: hidden by the stylesheet at once (so it
        // can neither show nor take clicks) and removed from the DOM at DOMContentLoaded
        // and load — no MutationObserver running for the page's lifetime.
        let nativeRemovals = extended.isEmpty ? removeSelectors : []
        plainCSS += nativeRemovals.map { "\($0) {display:none!important;}" }

        var isolated: [String] = []
        if !plainCSS.isEmpty {
            isolated.append("""
            const css = \(literal(plainCSS));
            try {
              const sheet = new CSSStyleSheet();
              for (const rule of css) { try { sheet.insertRule(rule, sheet.cssRules.length); } catch (e) {} }
              document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
            } catch (e) {
              // No constructed stylesheets (Safari before 16.4): one rule at a time here too, so
              // a list's text can never become more than the one rule it is.
              const style = document.createElement('style');
              (document.head || document.documentElement).appendChild(style);
              for (const rule of css) { try { style.sheet.insertRule(rule, style.sheet.cssRules.length); } catch (e) {} }
            }
            """)
        }
        var usesExtendedCss = false
        if !extended.isEmpty, let extendedCss = library.extendedCssSource() {
            // `{ remove: true }` rules go through ExtendedCss as well when it is loaded anyway.
            let rules = extended + removeSelectors.map { "\($0) { remove: true; }" }
            removeSelectors = []
            usesExtendedCss = true
            isolated.append("""
            \(extendedCss)
            try { new ExtendedCss({ cssRules: \(literal(rules)) }).apply(); } catch (e) {}
            """)
        }
        if !nativeRemovals.isEmpty {
            isolated.append("""
            const removable = \(literal(nativeRemovals.joined(separator: ", ")));
            const sweep = () => { try { for (const node of document.querySelectorAll(removable)) node.remove(); } catch (e) {} };
            document.addEventListener('DOMContentLoaded', sweep, { once: true });
            window.addEventListener('load', sweep, { once: true });
            """)
        }

        var page: [String] = []
        var scriptletCount = 0
        var uboPage: [AdvancedLookup.Scriptlet] = []
        var uboIsolated: [AdvancedLookup.Scriptlet] = []
        if !lookup.scriptlets.isEmpty {
            var functions: [Int: String] = [:]   // function number -> variable name
            let version = literal(library.scriptletsVersion)
            var declarations: [String] = []
            var calls: [String] = []
            for scriptlet in lookup.scriptlets {
                if scriptlet.name.hasPrefix(UblockSyntax.uboPrefix) {
                    // uBlock Origin's own scriptlet (below); a name this build's library lacks is skipped.
                    guard let isolated = library.uboScriptletIsIsolated(String(scriptlet.name.dropFirst(UblockSyntax.uboPrefix.count))) else {
                        blockerLog.debug("Unknown uBO scriptlet \(scriptlet.name, privacy: .public)")
                        continue
                    }
                    if isolated { uboIsolated.append(scriptlet) } else { uboPage.append(scriptlet) }
                    scriptletCount += 1
                    continue
                }
                guard let function = library.scriptletIndex(named: scriptlet.name) else {
                    blockerLog.debug("Unknown scriptlet \(scriptlet.name, privacy: .public)")
                    continue
                }
                let variable: String
                if let existing = functions[function] {
                    variable = existing
                } else {
                    variable = "s\(functions.count)"
                    functions[function] = variable
                    declarations.append("const \(variable) = \(library.scriptletFunction(at: function));")
                }
                let source = "{\"name\":\(literal(scriptlet.name)),\"args\":\(literal(scriptlet.args)),\"engine\":\"safari-extension\",\"version\":\(version),\"verbose\":false}"
                calls.append("try { \(variable)(\(source), \(literal(scriptlet.args))); } catch (e) {}")
                scriptletCount += 1
            }
            if !calls.isEmpty { page.append((declarations + calls).joined(separator: "\n")) }
        }
        if let block = uboBlock(uboPage, library: library) { page.append(block) }
        for code in lookup.js {
            page.append("try { (function () {\n\(code)\n})(); } catch (e) {}")
        }

        // uBO's scriptlets are sloppy-mode code, like raw JS rules: outside the strict part.
        let uboIsolatedBlock = uboBlock(uboIsolated, library: library)
        func wrap(_ parts: [String]) -> String? {
            if parts.isEmpty, uboIsolatedBlock == nil { return nil }
            let strict = parts.isEmpty ? "" : "(() => {\n'use strict';\n\(parts.joined(separator: "\n"))\n})();"
            return "\(navigationMarker)\(strict)\(uboIsolatedBlock.map { "\n" + $0 } ?? "")void 0;"
        }
        // Raw JS rules are sloppy-mode code; keep the page script non-strict.
        func wrapPage(_ parts: [String]) -> String? {
            parts.isEmpty ? nil : "\(navigationMarker)(() => {\n\(parts.joined(separator: "\n"))\n})();void 0;"
        }
        // Cached for long: without the spare capacity that joining leaves (up to as much again).
        func trimmed(_ source: String?) -> String? { source.map { var text = $0; return text.withUTF8 { String(decoding: $0, as: UTF8.self) } } }
        let isolatedSource = trimmed(wrap(isolated))
        let pageSource = trimmed(wrapPage(page))
        return InjectionPlan(isolatedSource: isolatedSource, pageSource: pageSource, key: key,
                             usesExtendedCss: usesExtendedCss, scriptletCount: scriptletCount,
                             isOwnCode: !usesExtendedCss && uboIsolatedBlock == nil)
    }

    // MARK: - uBlock Origin scriptlets

    /// uBO's scriptlets for one world, assembled as uBO does: every function the calls need
    /// (each scriptlet and the helpers it depends on, once) declared in one private scope
    /// with `scriptletGlobals`, then one guarded call per rule with its arguments as strings.
    static func uboBlock(_ scriptlets: [AdvancedLookup.Scriptlet], library: ScriptLibrary) -> String? {
        var declared = Set<String>()
        var declarations: [String] = []
        var calls: [String] = []
        // Helpers first: three of them are classes, which must be declared before they are used.
        func declare(_ name: String) {
            guard declared.insert(name).inserted, let scriptlet = library.uboScriptlet(named: name) else { return }
            for dependency in scriptlet.dependencies { declare(dependency) }
            declarations.append(scriptlet.code)
        }
        for scriptlet in scriptlets {
            let name = String(scriptlet.name.dropFirst(UblockSyntax.uboPrefix.count))
            guard let ubo = library.uboScriptlet(named: name) else { continue }
            declare(name)
            calls.append("try { \(ubo.function)(...\(literal(scriptlet.args))); } catch (e) {}")
        }
        if calls.isEmpty { return nil }
        return "(function () {\nconst scriptletGlobals = {};\n\(declarations.joined(separator: "\n"))\n\(calls.joined(separator: "\n"))\n})();"
    }

    // MARK: - CSS classification

    enum CSSKind: Equatable {
        case plain(String)
        case remove(String)
        case extended(String)
        case skip
    }

    /// ExtendedCss-only pseudo-classes. Anything else WebKit parses natively.
    private static let extendedPseudo = try! NSRegularExpression(
        pattern: #":(?:-abp-has|-abp-contains|-abp-properties|has-text|contains|matches-css(?:-before|-after)?|matches-attr|matches-property|xpath|nth-ancestor|upward|remove|if-not|if|min-text-length|watch-attr)\("#)

    static func classify(_ rule: String) -> CSSKind {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .skip }
        var selector = trimmed
        var declarations: String?
        if trimmed.hasSuffix("}"), let open = trimmed.range(of: "{", options: .backwards) {
            selector = String(trimmed[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
            declarations = String(trimmed[open.upperBound..<trimmed.index(before: trimmed.endIndex)])
        }
        let range = NSRange(selector.startIndex..., in: selector)
        let needsExtendedSelector = extendedPseudo.firstMatch(in: selector, range: range) != nil
        if let declarations {
            let compact = declarations.replacingOccurrences(of: " ", with: "").lowercased()
            if compact.contains("remove:true") {
                return needsExtendedSelector ? .extended(trimmed) : .remove(selector)
            }
            if compact.contains("debug:") { return needsExtendedSelector ? .extended(trimmed) : .skip }
        }
        if needsExtendedSelector { return .extended(cssRule(trimmed) ?? trimmed) }
        return cssRule(trimmed).map(CSSKind.plain) ?? .skip
    }

    /// What a list's CSS must not contain: anything that makes the page fetch a URL (a
    /// tracking beacon, or attribute-selector exfiltration such as `input[value^=a]{background:url(…)}`).
    /// The converter refuses only a lowercase `url(` in `#$#` rules; CSS function names are
    /// case-insensitive and `image-set("…")` takes a bare string.
    private static let fetchingCSS = ["url(", "image-set(", "image(", "src("]
    private static let fetchingAtRules = ["@import", "@font-face", "@namespace"]

    /// Whether a list's CSS rule (a selector, or a selector with declarations, possibly inside
    /// `@media`) is safe to apply: one rule, whose declarations fetch nothing (`fetchingCSS` in
    /// any case) and have no escapes (`\75 rl(` is `url(`). A selector alone loads nothing (its
    /// `:matches-css(background: /url(…)/)` only reads styles). Quoted strings and regex
    /// quantifiers (`{2}`) are not blocks. 0 of the 6,270 bundled CSS rules are refused.
    static func isSafeCSS(_ rule: String) -> Bool {
        var text = rule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if fetchingAtRules.contains(where: { text.contains($0) }) { return false }
        text = text.replacingOccurrences(of: #"\{\d+(,\d*)?\}"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"'[^'\n]*'|"[^"\n]*""#, with: "\"\"", options: .regularExpression)
        if text.hasPrefix("@media"), let open = text.firstIndex(of: "{"), text.hasSuffix("}") {
            text = text[text.index(after: open)..<text.index(before: text.endIndex)].trimmingCharacters(in: .whitespaces)
        }
        guard let open = text.lastIndex(of: "{") else { return !text.contains("}") }
        let selector = text[..<open], declarations = text[text.index(after: open)...]
        guard !selector.contains("{"), !selector.contains("}"), declarations.hasSuffix("}"),
              !declarations.dropLast().contains("}"), !declarations.contains("\\") else { return false }
        return !fetchingCSS.contains(where: { declarations.contains($0) })
    }

    /// AdGuard's `toCSSRules`: a bare selector hides the element.
    static func cssRule(_ rule: String) -> String? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return trimmed.hasSuffix("}") ? trimmed : "\(trimmed) {display:none!important;}"
    }

    /// A JavaScript literal for a string or an array of strings (JSON is valid JS).
    static func literal(_ value: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])
        return latin1(String(decoding: data.dropFirst().dropLast(), as: UTF8.self))
    }

    static func literal(_ values: [String]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: values, options: [.withoutEscapingSlashes])
        return latin1(String(decoding: data, as: UTF8.self))
    }

    /// `source` with the characters beyond Latin-1 as `\uXXXX` (for text inside JavaScript literals):
    /// one such character makes WebKit keep the whole script in two bytes per character, in the app
    /// and in every web content process that runs it.
    static func latin1(_ source: String) -> String {
        // UTF-8 lead bytes from 0xC4: U+0100 and up.
        guard source.utf8.contains(where: { $0 >= 0xC4 }) else { return source }
        var out = ""
        out.reserveCapacity(source.utf8.count)
        for scalar in source.unicodeScalars {
            if scalar.value <= 0xFF { out.unicodeScalars.append(scalar); continue }
            for unit in String(scalar).utf16 { out += String(format: "\\u%04x", Int(unit)) }
        }
        return out
    }

    // MARK: - Static scripts

    /// Document-start bootstrap for every frame, in BlockerKit's world (so pages
    /// cannot see the message handler). The top frame returns at once; a subframe
    /// tells the app its URL, and the app injects that frame's rules if it has any.
    /// Generic element hiding (`GenericCosmetics`), document start, every frame, in
    /// BlockerKit's world. Reports the tag names, ids, classes and link hosts the document
    /// uses (parser and script additions, via one MutationObserver) in batches; the app
    /// answers with the selectors keyed by them (and the unkeyed ones first). `null`
    /// means generic hiding is off here: the observer stops.
    ///
    /// Kept light because it runs in every frame for the page's whole life:
    /// - attributes are read with `getAttribute` (`classList` would give every element a
    ///   permanent token list), and a value already seen costs one Set lookup, no strings;
    /// - additions are noted by parent and looked at once, when the batch is sent: a list rendered
    ///   anew for every item (`innerHTML` in a loop) has a record of every node of every version,
    ///   and only the last version is on the page;
    /// - all answers go into one constructed stylesheet (no growing list of sheets);
    /// - a frame smaller than 2×2 px (tracking pixels, hidden helpers) waits until it is
    ///   resized to something visible;
    /// - once the page has loaded, class/id changes that keep bringing nothing new (2,000
    ///   in a row: carousels, animations, hover states) stop being watched; added
    ///   elements still are, and the rules for a piece of an id or class, which a change could
    ///   have called for, are all asked for then.
    static let genericCosmeticsScript = makeGenericCosmeticsScript(lazyFrameSize: !ResearchSwitches.off.contains("lazyframesize"))
    /// Same script, returning immediately for the main frame and same-origin subframes when the
    /// top host has a whole-host `$generichide` / `$elemhide` / `$document` exception. Cross-origin
    /// subframes (e.g. third-party ad frames) still run full generic element hiding.
    static let genericCosmeticsCrossOriginScript = makeGenericCosmeticsScript(
        lazyFrameSize: !ResearchSwitches.off.contains("lazyframesize"),
        crossOriginFramesOnly: true
    )

    /// What the generic hiding script takes a new filter by, in BlockerKit's world (`GenericCosmetics.TokenFilter`).
    static let filterFunction = "blockerKitAdoptFilter"

    static func makeGenericCosmeticsScript(lazyFrameSize: Bool, crossOriginFramesOnly: Bool = false,
                                           tokenFilter: GenericCosmetics.TokenFilter = .init()) -> String {
        let topGuard = crossOriginFramesOnly ? """
        if (window === window.top) return;
        const ao = location.ancestorOrigins;
        if (ao && ao.length) {
          const topOrigin = ao[ao.length - 1];
          if (location.origin === topOrigin || (location.protocol === 'about:' && ao[0] === topOrigin)) return;
        }
        """ : ""
    return """
    (() => {
    \(topGuard)
    const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(GenericCosmeticsHandler.name);
    if (!handler || !/^(https?|about):$/.test(location.protocol)) return;
    // While the app swaps this script for a newer one, a document may get both.
    if (window.\(filterFunction) && window.\(filterFunction).document === document) return;
    const tags = new Set(), svgTags = new Set(), classAttributes = new Set();
    let ids = new Set(), classes = new Set(), hosts = new Set(), olderIds = ids, olderClasses = classes;
    const pendingParents = new Map(), pendingAttrs = new Set();
    const space = /[\\t\\n\\f\\r ]+/;
    let queue = [], scheduled = false, first = true, observer = null, sheet = null, rules = 0, styleElement = false;
    let text = null, applied = null;   // the rules of the sheet: the first answer as it came, every rule once a second one comes
    let loaded = false, fruitless = 0, pendingAttrEvents = 0, attributesWatched = true, stopped = false;
    // `GenericCosmetics.TokenFilter`: whether some rule may know a name. No filter (`possible` null), or one that may
    // be outdated (`filterInDoubt`): the app is asked for every name.
    let possible = null, filterVersion = 0, filterInDoubt = false;
    const makeFilter = (bits, fragments) => {
      const prefixes = atob(bits);
      return t => {
        const k = t.charCodeAt(0);
        if ((k !== 35 && k !== 46) || t.length < 6) return true;
        const a = t.charCodeAt(1), b = t.charCodeAt(2), c = t.charCodeAt(3), d = t.charCodeAt(4), e = t.charCodeAt(5);
        if ((a | b | c | d | e) > 127) return true;
        const h = ((((k * 131 + a) * 131 + b) * 131 + c) * 131 + d) * 131 + e;
        const step = (Math.floor(h / 4096) | 1);
        let i = 0;
        for (; i < 4; i++) {
          const bit = (h + i * step) & 65535;
          if (!(prefixes.charCodeAt(bit >> 3) & (1 << (bit & 7)))) break;
        }
        if (i === 4) return true;
        for (let i = 0; i < fragments.length; i++) if (t.includes(fragments[i])) return true;
        return false;
      };
    };
    // Also called by the app when the rules change (`ContentBlocker.refreshTokenFilter`): what the filter before
    // kept back and this one knows is asked for now.
    const adoptFilter = (version, bits, fragments) => {
      const before = possible;
      filterInDoubt = false;
      if (version === filterVersion) return;
      filterVersion = version;
      possible = version ? makeFilter(bits, fragments) : null;
      if (!before || stopped) return;
      const again = (names, kind) => {
        for (const name of names) { const t = kind + name; if (!before(t) && (!possible || possible(t))) queue.push(t); }
      };
      again(ids, '#'); again(classes, '.');
      if (olderIds !== ids) again(olderIds, '#');
      if (olderClasses !== classes) again(olderClasses, '.');
      if (queue.length) schedule();
    };
    adoptFilter.document = document;
    window.\(filterFunction) = adoptFilter;
    \(tokenFilter.version == 0 ? "" : "adoptFilter(\(tokenFilter.arguments));")
    // A page from the back/forward cache was not there when the app pushed a new filter.
    addEventListener('pageshow', e => { if (e.persisted) filterInDoubt = true; });
    const scan = el => {
      const tag = el.localName;
      if (!tags.has(tag)) { tags.add(tag); queue.push('<' + tag); }
      let id = el.id;
      if (typeof id !== 'string') id = el.getAttribute('id');   // a form with a field named "id"
      if (id && !ids.has(id)) { ids.add(id); queue.push('#' + id); }
      // SVG's `className` is an object, made for each element asked: ask one per tag.
      const cn = svgTags.size && svgTags.has(tag) ? null : el.className;
      let cls = cn;
      if (typeof cn !== 'string') { if (cn) svgTags.add(tag); cls = el.getAttribute('class'); }
      if (cls && !classAttributes.has(cls)) {
        if (classAttributes.size < 20000) classAttributes.add(cls);
        if (cls.indexOf(' ') < 0 && cls.indexOf('\\t') < 0 && cls.indexOf('\\n') < 0 && cls.indexOf('\\r') < 0 && cls.indexOf('\\f') < 0) {
          if (!classes.has(cls)) { classes.add(cls); queue.push('.' + cls); }
        } else {
          const list = cls.split(space);
          for (let i = 0; i < list.length; i++) {
            const c = list[i];
            if (c && !classes.has(c)) { classes.add(c); queue.push('.' + c); }
          }
        }
      }
      if (tag === 'a') { const host = el.hostname; if (host && !hosts.has(host)) { hosts.add(host); queue.push('@' + host); } }
    };
    const scanBelow = parent => {
      if (!parent.firstElementChild) return;
      const all = parent.getElementsByTagName('*');
      for (let i = 0, n = all.length; i < n; i++) {
        const child = all[i];
        scan(child);
        // Everything below `child` is scanned here too.
        if (pendingParents.size > 1) pendingParents.delete(child);
      }
    };
    // Parent -> its added elements (or lists of added nodes), `true` when all its children are new.
    const note = records => {
      let parent = null, known, settled = false;
      for (let i = 0, n = records.length; i < n; i++) {
        const r = records[i], target = r.target;
        if (r.type === 'attributes') { pendingAttrEvents++; pendingAttrs.add(target); continue; }
        if (target !== parent) {
          parent = target; known = pendingParents.get(target);
          settled = known === true || !target.firstElementChild;
        }
        if (settled) continue;
        const added = r.addedNodes, count = added.length;
        if (!count) continue;
        const only = count === 1 ? added[0] : null;
        if (only && only.nodeType !== 1) continue;
        // Nothing beside the change: at that moment these were all the parent's children.
        if (!(only && known) && !r.nextSibling && !r.previousSibling) { pendingParents.set(target, true); settled = true; }
        else if (!known) pendingParents.set(target, known = [only || added]);
        else known.push(only || added);
      }
    };
    const scanPending = () => {
      const done = new Set();
      const visit = node => {
        if (!node.isConnected || done.has(node)) return;
        done.add(node);
        scan(node);
        if (pendingParents.size > 1) pendingParents.delete(node);
        scanBelow(node);
      };
      for (const [parent, added] of pendingParents) {
        if (!parent.isConnected) continue;   // a child that has moved on is in the record of its new parent
        if (added === true) { scanBelow(parent); continue; }
        for (const item of added) {
          if (item.nodeType) visit(item);
          else for (let i = 0, n = item.length; i < n; i++) { const node = item[i]; if (node.nodeType === 1) visit(node); }
        }
      }
      pendingParents.clear();
    };
    // Reply: CSS text (one rule per line), "" for nothing new, null when generic hiding
    // is off here. Rules this frame already has are skipped: any change to the sheet makes
    // WebKit restyle the whole document. The first answer is parsed at once; later rules
    // are inserted one by one (an invalid selector is dropped alone).
    const apply = css => {
      // An answer with the present filter beside it: the question came with an outdated one.
      if (Array.isArray(css)) { adoptFilter(css[1], css[2], css[3]); css = css[0]; }
      filterInDoubt = false;
      if (css === null || css === undefined) {
        stopped = true;
        pendingParents.clear(); pendingAttrs.clear(); queue = [];
        if (observer) observer.disconnect();
        return;
      }
      if (!css) return;
      if (!sheet) {
        text = css;
        try { sheet = new CSSStyleSheet(); sheet.replaceSync(css); rules = sheet.cssRules.length; }
        catch (e) {
          // No constructed stylesheets (Safari before 16.4, early macOS 13): a <style>
          // element, its rules inserted one by one like the later answers.
          const style = document.createElement('style');
          (document.head || document.documentElement).appendChild(style);
          sheet = style.sheet; rules = 0; styleElement = true;
          for (const rule of css.split('\\n')) { try { sheet.insertRule(rule, rules); rules++; } catch (e) {} }
        }
      } else {
        // Most frames (ads, widgets) never get here: they keep one string, not a set of every rule.
        if (!applied) { applied = new Set(text.split('\\n')); text = null; }
        const fresh = [];
        for (const rule of css.split('\\n')) if (rule && !applied.has(rule)) { applied.add(rule); fresh.push(rule); }
        if (!fresh.length) return;
        for (const rule of fresh) { try { sheet.insertRule(rule, rules); rules++; } catch (e) {} }
      }
      if (styleElement) return;
      const adopted = document.adoptedStyleSheets;
      if (!adopted.includes(sheet)) document.adoptedStyleSheets = [...adopted, sheet];
    };
    // Scan pending mutations right before sending (same macrotask tick, so ad hiding timing
    // is unchanged, while keeping DOM traversal out of MutationObserver microtasks).
    const drain = () => {
      if (pendingParents.size) scanPending();
      const attrEvents = pendingAttrEvents;
      pendingAttrEvents = 0;
      if (pendingAttrs.size) {
        const before = queue.length;
        for (const el of pendingAttrs) if (el.isConnected) scan(el);
        pendingAttrs.clear();
        if (attributesWatched && attrEvents) {
          fruitless = queue.length > before ? 0 : fruitless + attrEvents;
          if (loaded && fruitless >= 2000 && observer) {
            attributesWatched = false;
            const pending = observer.takeRecords();
            observer.disconnect();
            observer.observe(document, { childList: true, subtree: true });
            note(pending);
            pendingAttrs.clear(); pendingAttrEvents = 0;
            scanPending();
            queue.push('\(GenericCosmetics.allTextKeys)');
          }
        }
      }
    };
    const flush = () => {
      scheduled = false;
      if (stopped) return;
      drain();
      // A discarded entry can be rediscovered. Already applied rules stay in the sheet.
      if (ids.size > 4096) { olderIds = ids; ids = new Set(); }
      if (classes.size > 4096) { olderClasses = classes; classes = new Set(); classAttributes.clear(); }
      if (hosts.size > 4096) hosts = new Set();
      if (possible && !filterInDoubt && queue.length) queue = queue.filter(possible);
      if (!queue.length && !first) return;
      const message = { t: queue, f: first, u: document.URL, v: filterVersion };
      queue = []; first = false;
      handler.postMessage(message).then(apply, () => {});
    };
    const schedule = () => { if (!scheduled) { scheduled = true; setTimeout(flush, 0); } };
    const options = { childList: true, subtree: true, attributes: true, attributeFilter: ['id', 'class'] };
    const start = () => {
      observer = new MutationObserver(records => {
        note(records);
        if (pendingParents.size || pendingAttrs.size) schedule();
      });
      observer.observe(document, options);
      pendingParents.set(document, true);
      schedule();
    };
    addEventListener('load', () => { loaded = true; }, { once: true });
    // A subframe's size is not read here: asking for innerWidth at document start makes WebKit lay out the whole
    // parent page first (the frame's size depends on it), once for every frame a page creates (measured on CNN's
    // front page: ~100 ms of forced style and layout per load). On a visible page a ResizeObserver reports the
    // frame's root during the next rendering update instead, when layout is up to date anyway. A hidden page has
    // no rendering updates (and nobody waiting for its first paint), so it asks at once as before; so does a
    // frame whose page stops rendering before the observer fired (the timer).
    const tiny = () => innerWidth * innerHeight < 4;
    const whenSized = () => {
      const resized = () => { if (!tiny()) { removeEventListener('resize', resized); start(); } };
      addEventListener('resize', resized);
    };
    if (window === window.top) start();
    else if (\(lazyFrameSize) && document.visibilityState === 'visible' && typeof ResizeObserver === 'function' && document.documentElement) {
      let decided = false;
      const sized = new ResizeObserver(() => decide());
      const decide = () => { if (decided) return; decided = true; clearTimeout(late); sized.disconnect(); if (tiny()) whenSized(); else start(); };
      sized.observe(document.documentElement);
      const late = setTimeout(decide, 1500);
    } else if (tiny()) whenSized();
    else start();
    })();void 0;
    """
    }

    /// Removes anti-flicker hiding (`AntiFlicker`) from the main frame: the `<style>` elements with
    /// `styles` as `id` and the `rootClasses` on `<html>`. Run in BlockerKit's content world, only after
    /// Kite blocked that vendor's request. While the document is still being parsed, a request can be
    /// blocked before the snippet that hides the page has run (the preload scanner fetches ahead of the
    /// parser), so it also watches until `DOMContentLoaded`.
    static func unhideScript(styles: [String], rootClasses: [String]) -> String {
        "((ids,cls)=>{const d=document;const run=()=>{for(const i of ids){const e=d.getElementById(i);"
            + "if(e&&(e.localName==='style'||e.localName==='link'))e.remove()}const h=d.documentElement;"
            + "if(h)for(const c of cls)if(h.classList.contains(c))h.classList.remove(c)};run();"
            + "if(d.readyState==='loading'){const o=new MutationObserver(run);o.observe(d,{childList:true,subtree:true});"
            + "if(cls.length&&d.documentElement)o.observe(d.documentElement,{attributes:true,attributeFilter:['class']});"
            + "d.addEventListener('DOMContentLoaded',()=>{o.disconnect();run()},{once:true})}})"
            + "(\(literal(styles)),\(literal(rootClasses)));void 0;"
    }

    static let frameBootstrap = """
    (() => { if (window === window.top) return;
    try { window.webkit.messageHandlers.\(FrameMessageProxy.name).postMessage([document.URL].concat(Array.from(location.ancestorOrigins || []))); } catch (e) {} })();void 0;
    """
}

/// Scriptlet functions (AdGuard Scriptlets corelibs build), uBlock Origin's scriptlets and
/// ExtendedCss, shared by every tab.
///
/// Their 0.9 MB of code stays in a memory-mapped file (`<BlockerKit>/Mapped/<key>-s1.bin`, written
/// once per library version): only the names are in memory, and a script's text is read when a
/// page's scripts are built. File: "KSL1" | header length (UInt32, little-endian) | header (JSON,
/// `Header`) | text.
final class ScriptLibrary: @unchecked Sendable {
    private let resources: URL
    private let cache: URL?
    private let lock = NSLock()
    private var table: Table?
    private var files: [String: Data] = [:]

    /// One of uBlock Origin's scriptlets or helpers (`scriptlets-ubo.json.lzma`).
    struct UboScriptlet: Sendable {
        /// The JavaScript name its code declares (a function, an async function or a class).
        let function: String
        let code: String
        /// Names of the helpers (`safe-self.fn`, …) it calls.
        let dependencies: [String]
        /// Runs in the isolated world (uBO's `world: 'ISOLATED'`), else in the page's.
        let isolated: Bool
    }

    /// Where a script's UTF-8 is in the table's text.
    private struct Span: Codable { var start: Int; var count: Int }

    private struct Header: Codable {
        struct Ubo: Codable { var function: String; var code: Span; var dependencies: [String]; var isolated: Bool }
        var version = "2.4.2"
        /// Scriptlet name → its place in `functions`.
        var names: [String: Int] = [:]
        var functions: [Span] = []
        var ubo: [String: Ubo] = [:]
        var extendedCss: Span?
    }

    private struct Table {
        var header: Header
        var data: Data
        var textStart: Int

        func text(_ span: Span) -> String {
            data.withUnsafeBytes { bytes in
                let start = textStart + span.start
                return String(decoding: bytes[start..<(start + span.count)], as: UTF8.self)
            }
        }
    }

    private static let magic = Data("KSL1".utf8)
    private static let sources = ["scriptlets.json.lzma", "scriptlets-ubo.json.lzma", "extended-css.js.lzma"]

    /// `cache`: the folder the table is written to and mapped from (nil: it stays in memory).
    init(resources: URL, cache: URL? = nil) {
        self.resources = resources
        self.cache = cache
    }

    var scriptletsVersion: String {
        lock.withLock { loadLocked().header.version }
    }

    /// The number of the function that runs scriptlet `name` (several names can share one).
    func scriptletIndex(named name: String) -> Int? {
        lock.withLock {
            let header = loadLocked().header
            guard let index = header.names[name] ?? header.names[Self.canonical(name)], header.functions.indices.contains(index) else { return nil }
            return index
        }
    }

    func scriptletFunction(at index: Int) -> String {
        lock.withLock {
            let table = loadLocked()
            return table.text(table.header.functions[index])
        }
    }

    func scriptletFunction(named name: String) -> String? {
        scriptletIndex(named: name).map(scriptletFunction(at:))
    }

    func extendedCssSource() -> String? {
        lock.withLock {
            let table = loadLocked()
            return table.header.extendedCss.map(table.text)
        }
    }

    /// uBO's scriptlet (or helper) by its canonical name, nil if the library lacks it.
    func uboScriptlet(named name: String) -> UboScriptlet? {
        lock.withLock {
            let table = loadLocked()
            return table.header.ubo[name].map {
                UboScriptlet(function: $0.function, code: table.text($0.code), dependencies: $0.dependencies, isolated: $0.isolated)
            }
        }
    }

    /// Whether uBO's scriptlet runs in the isolated world, nil if the library lacks it (reads no code).
    func uboScriptletIsIsolated(_ name: String) -> Bool? {
        lock.withLock { loadLocked().header.ubo[name]?.isolated }
    }

    /// A small file of the resources (`standins/optimizely.js`), read once; nil when missing.
    func resourceFile(_ name: String) -> Data? {
        lock.withLock {
            if let data = files[name] { return data }
            guard !name.contains(".."), let data = try? Data(contentsOf: resources.appendingPathComponent(name)) else {
                blockerLog.error("Stand-in file missing: \(name, privacy: .public)")
                return nil
            }
            files[name] = data
            return data
        }
    }

    /// Opens the table now (off the main thread, during start-up), writing it first if needed.
    func preload() {
        lock.withLock { _ = loadLocked() }
    }

    /// The mapped table's file name: the library's compressed files by their contents.
    var tableName: String {
        var all = Data()
        for name in Self.sources {
            let data = (try? Data(contentsOf: resources.appendingPathComponent(name), options: .mappedIfSafe)) ?? Data()
            all.append(contentsOf: "\(data.count)\n".utf8)
            all.append(data)
        }
        return "\(DataCodec.sha256(all).prefix(24))-s1.bin"
    }

    private func loadLocked() -> Table {
        if let table { return table }
        let loaded = open()
        table = loaded
        return loaded
    }

    private func open() -> Table {
        let file = cache.map { $0.appendingPathComponent(tableName) }
        if let file, let data = try? Data(contentsOf: file, options: .alwaysMapped), let table = Self.parse(data) { return table }
        let data = autoreleasepool { build() }
        if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? data.write(to: file, options: .atomic)) != nil,
               let mapped = try? Data(contentsOf: file, options: .alwaysMapped), let table = Self.parse(mapped) { return table }
        }
        return Self.parse(data) ?? Table(header: Header(), data: Data(), textStart: 0)
    }

    private static func parse(_ data: Data) -> Table? {
        guard data.count >= 8, data.prefix(4) == magic else { return nil }
        let length = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))) }
        guard 8 + length <= data.count,
              let header = try? JSONDecoder().decode(Header.self, from: data.subdata(in: 8..<(8 + length))) else { return nil }
        let available = data.count - 8 - length
        let spans = header.functions + header.ubo.values.map(\.code) + [header.extendedCss].compactMap { $0 }
        guard spans.allSatisfy({ $0.start >= 0 && $0.count >= 0 && $0.start <= available - $0.count }) else { return nil }
        return Table(header: header, data: data, textStart: 8 + length)
    }

    private func build() -> Data {
        var header = Header()
        var text = Data()
        func add(_ string: String) -> Span {
            let start = text.count
            text.append(contentsOf: string.utf8)
            return Span(start: start, count: text.count - start)
        }
        func object(_ name: String) throws -> [String: Any] {
            let data = try DataCodec.read(resources.appendingPathComponent(name))
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        do {
            let file = try object("scriptlets.json.lzma")
            guard let list = file["functions"] as? [String], let names = file["names"] as? [String: Int] else { throw BlockerError("bad scriptlets.json") }
            header.functions = list.map(add)
            header.names = names
            header.version = file["version"] as? String ?? header.version
        } catch {
            blockerLog.error("Scriptlet library unavailable: \(error.localizedDescription, privacy: .public)")
        }
        do {
            guard let list = try object("scriptlets-ubo.json.lzma")["scriptlets"] as? [[String: Any]] else { throw BlockerError("bad scriptlets-ubo.json") }
            for entry in list {
                guard let name = entry["name"] as? String, let function = entry["fn"] as? String,
                      let code = entry["code"] as? String else { continue }
                header.ubo[name] = .init(function: function, code: add(code), dependencies: entry["dependencies"] as? [String] ?? [],
                                         isolated: entry["world"] as? String == "isolated")
            }
        } catch {
            blockerLog.error("uBO scriptlet library unavailable: \(error.localizedDescription, privacy: .public)")
        }
        if let source = try? DataCodec.readString(resources.appendingPathComponent("extended-css.js.lzma")) {
            // Its few characters beyond Latin-1 are in string and template literals.
            header.extendedCss = add(InjectionBuilder.latin1(source))
        } else {
            blockerLog.error("ExtendedCss library missing")
        }
        let encoded = (try? JSONEncoder().encode(header)) ?? Data()
        var out = Self.magic
        withUnsafeBytes(of: UInt32(encoded.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(encoded)
        out.append(text)
        return out
    }

    /// uBlock Origin spellings such as `ubo-set.js` or `set.js` map to AdGuard names
    /// through the corelibs alias table; this handles the `.js`-less `ubo-` forms too.
    private static func canonical(_ name: String) -> String {
        if name.hasSuffix(".js") { return String(name.dropLast(3)) }
        return name.hasPrefix("ubo-") ? name + ".js" : name
    }
}

/// Research A/B only (`BLOCKERKIT_RESEARCH_OFF=lists,generic,plan,bootstrap,cookielist,lazyframesize` in the
/// environment): parts of the blocker left out or switched back, to measure what each costs on real pages.
/// Empty in normal use.
public enum ResearchSwitches {
    #if DEBUG || KITE_BENCH
    /// The bench scenario `navcost` switches parts between page loads of one run.
    nonisolated(unsafe) public static var off = initial
    #else
    static let off = initial
    #endif
    private static let initial = Set((ProcessInfo.processInfo.environment["BLOCKERKIT_RESEARCH_OFF"] ?? "")
        .split(separator: ",").map(String.init))
}
