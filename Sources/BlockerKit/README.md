# BlockerKit

The browser's built-in ad blocker: ClamBlock (the Safari content blockers plus
the AdGuard scriptlet/extended-CSS web extension) rebuilt natively on
WKWebView, with Brave Shields' default lists. It works on first launch with no
setup, updates itself every hour in the background, has no toolbar button
(the per-site switch lives in each preset's site menu and in Settings), and costs
a few milliseconds per page.

| | BlockerKit |
|---|---|
| Lists (bundled and updated) | **ads** component: AdGuard Base (EasyList + AdGuard English), EasyPrivacy, uBlock filters (ads, privacy, badware, quick fixes, unbreak), Peter Lowe's, Brave First Party, Hufilter (Hungarian), Kite's `local-rules.txt`; AdGuard's CNAME-cloaked trackers (a setting, **off** by default). **cookies** component (setting, on by default as in Brave): EasyList Cookie, and uBlock's cookie list **refusals only** (`CookieRejectFilter`: reject / necessary-only clicks and stored refusals, never an accept) |
| Conversion | all lists of a component converted together (uBlock's unbreak and EasyPrivacy's `@@` rules reach every list), de-duplicated, by `RuleBuilder` — the same code for the bundled data and the updates |
| uBlock Origin syntax | rewritten before conversion (`UblockSyntax`): `##+js()` rules run **uBlock Origin's own scriptlets** (vendored, 1.77.4) with uBO's arguments, as in uBO and Brave; HTML filters, `:remove-attr()`, `$redirect`, `$denyallow`; `$badfilter` cancels only the rule with the same options |
| YouTube | two layers: AdGuard's scripts edit the player's requests (as in AdGuard for Safari); uBlock Origin's data rules prune what still comes back (player, playlist, prefetch and Shorts responses, initial data) and guard iframes. uBO's own request rewriting is left out (two rewriters fight). Checked against live YouTube by `scripts/blocker-compare/youtube-ads.py` |
| Page-world code from lists | raw JS and trusted scriptlets run only from AdGuard's and uBlock Origin's own lists. A *downloaded* list brings trusted scriptlet **calls** as written (vendored scriptlets only, arguments as data), **raw JS** only as the app shipped it (`RulePins`); lists arrive over https only, size-checked |
| WebKit lists | "wildshard" layout (`RuleBuilder.wildcardShards`, identical decisions): plain host blocks with the exceptions that can reach them (138k), wildcard / unanchored / hiding rules with all exceptions (48k, wildcard exceptions compiled once instead of per shard), `$removeparam` (145), the CNAME-cloak hosts (110k, compiled last); cookies: 1 (9.7k); `$redirect` stand-ins first in every list, `$denyallow` groups first after them (their exceptions reach only them) |
| Redirect actions | `$redirect` stand-ins (uBlock's resources: noop scripts, pixels, IMA / gpt / adsbygoogle / GA stubs) and `$removeparam` as WebKit `redirect` rules, applied through `_activeContentRuleListActionPatterns` (SPI, feature-checked; without it the old conversion decides) |
| Navigation privacy | tracking parameters (`fbclid`, `gclid`, `utm_*` …) removed from cross-site navigations (`QueryFilter`); known tracking redirectors skipped (`Debouncer`, Brave's debounce rules); Global Privacy Control is the app's (`NavigationPrivacy`) |
| Generic element hiding | not in WebKit's global stylesheet (10–30 ms per page): only the selectors keyed by the page's ids / classes / tags / link hosts are injected (`GenericCosmetics`, as Brave and uBlock Origin do) |
| Site-specific element hiding | native `css-display-none` rules, scoped to document loads |
| Scriptlets, extended CSS | AdGuard Scriptlets and uBlock Origin's scriptlets (each list's rules run its own project's code) + ExtendedCss, only what a lookup names, document start, CSP-proof |
| Popups | native rules + `shouldAllowPopup(url:opener:)` so no empty window opens |
| Robustness | a rule WebKit refuses is found by bisection and dropped (not the whole list); lists apply as each compiles; until then the previous rule set's compiled lists keep blocking (app update, conversion change) or, with none, the starter list (first launch, macOS update); a failing, shrunken or oversized download keeps the last copy; broken downloads fall back to the bundled lists; downloads older than the bundled lists yield |
| Blocked frames / images | collapsed (hidden) in the main frame, as uBlock Origin does, so no empty box is left |
| Anti-flicker | a page an A/B-testing snippet hides until the vendor's library answers (Adobe Target, Adobe Web SDK, VWO, Kameleoon, Google Optimize) is shown at once when Kite blocks that vendor (`AntiFlicker`); Firefox's Optimizely shim stands in where the lists block the snippet anyway (`RedirectRules.kiteRules`) |
| Counter | per tab, each blocked request once (also when two shards block it; a stand-in counts as blocked), lifetime total |

## Public API (`@MainActor`)

```swift
public final class ContentBlocker {
    public static let shared: ContentBlocker

    // Lifecycle
    public func start(appSupportDirectory: URL, options: Options = Options()) // returns in ~1-3 ms
    public func whenReady() async                    // native lists in place
    public private(set) var isReady: Bool            // native lists ready
    public private(set) var isAdvancedReady: Bool    // scriptlet / CSS engine ready
    public var onRulesChanged: (@MainActor () -> Void)?  // after an update was applied everywhere

    // Tabs
    public func attach(to controller: WKUserContentController)   // once per tab, before its first load
    public func detach(from controller: WKUserContentController)
    public func prepareMainFrame(url: URL, in controller: WKUserContentController)
    public func prepare(for navigationAction: WKNavigationAction, in webView: WKWebView)     // main frame only
    public func prepare(for navigationResponse: WKNavigationResponse, in webView: WKWebView) // main frame only; resets the tab's count

    // Popups
    public func shouldAllowPopup(url: URL, opener: URL?) -> Bool
    public nonisolated static func isContentBlockerError(_ error: Error) -> Bool  // WebKitErrorDomain 104

    // Per-site toggle (registrable domain, e.g. "bbc.co.uk"; persisted)
    public func isEnabled(for host: String, isPrivate: Bool = false) -> Bool
    public func setEnabled(_ enabled: Bool, for host: String)
    public func setEnabled(_ enabled: Bool, for host: String, persistent: Bool)   // false: session only
    public func clearSessionOverrides()
    public static func site(for host: String) -> String                         // the toggle's registrable domain
    public var disabledSiteList: [String]

    // Blocked counter
    public func blockedCount(for webView: WKWebView) -> Int
    public func resetBlockedCount(for webView: WKWebView)
    public var onBlockedCountChanged: (@MainActor (WKWebView, Int) -> Void)?
    public private(set) var sessionBlockedCount: Int
    public private(set) var lifetimeBlockedCount: Int      // persisted (UserDefaults, debounced)
    public func webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                        performedAction action: NSObject?, forURL url: URL?)   // forward WebKit's private callback here

    // Updates (automatic by default; this is for a menu item)
    public func checkForUpdates(force: Bool = true) async -> UpdateOutcome  // .updated / .unchanged / .notDue / .busy / .failed

    // Diagnostics
    public private(set) var metrics: Metrics
    public func debugLookup(url: URL, topURL: URL? = nil) -> [String: [String]]?
    public func debugPlanSizes(url: URL) -> (isolated: Int, page: Int, extendedCss: Bool)
}

public struct Options {   // all optional
    var resourceDirectory: URL?            // default Bundle.main.resourceURL/Blocker
    var automaticUpdates = true
    var updateInterval: TimeInterval = 3600
    var additionalAdvancedRules: String?   // user rules in AdGuard syntax (#%#, ##, #?#, #$#)
    var updateActivityIdentifier: String?  // default "<bundle id>.BlockerKit.update"
    var workerExecutable: URL?             // the app's own executable: compiles / updates run in a worker process
}

public enum BlockerWorker {                // call BlockerWorker.runIfRequested() first thing in main
    static let argument = "--blockerkit-worker"
}
```

Added for redirect actions and navigation privacy (all `@MainActor`):

```swift
public static func registerResources(on configuration: WKWebViewConfiguration)   // stand-ins' URL scheme, every configuration
public func prepare(_ preferences: WKWebpagePreferences, for navigationAction: WKNavigationAction, in webView: WKWebView)
                                                     // decidePolicyFor navigationAction, every frame: grants the redirect actions
public func debouncedURL(for navigationAction: WKNavigationAction) -> URL?   // a tracking redirector's destination
public func prepareLink(_ preferences: WKWebpagePreferences, for navigationAction: WKNavigationAction, in webView: WKWebView)
public func finishLink(in controller: WKUserContentController)   // both: link tracking alone, in a tab that is not attached
public var stripsTrackingParameters: Bool            // Options.stripsTrackingParameters = true
public struct Debouncer { init(json:), init(resources:), destination(for:) }
```

Added with the list overhaul (all `@MainActor`):

```swift
public var blocksCookieNotices: Bool          // EasyList Cookie on/off, live (Options.blocksCookieNotices = true)
public static var filterListNames: [(name: String, component: String)]
public func debugGenericSelectors(url: URL, tokens: [String]) -> [String]?   // tests
// Metrics: firstListReadyMilliseconds, droppedInvalidRules, rulesUpdated
public enum BlockerData { fetchSources(into:), buildRules(...), shardRuleList(_:limit:) }   // data tool / tests
```

Added for engines BlockerKit doesn't drive (Kite's Chromium tabs, docs/chromium-engine.md; all `@MainActor`):

```swift
public func noteBlockedRequests(_ count: Int, in webView: WKWebView)   // another engine's blocked requests: tab count + totals
public func disabledSites(isPrivate: Bool) -> Set<String>               // the switch's state as those windows see it now
public var onSiteBlockingChanged: (@MainActor () -> Void)?              // after setEnabled / allowUntilQuit / clearSessionOverrides
public enum ExternalBlocking {                                         // ExternalEngine.swift
    static var filterLists: [FilterList]                               // id, name, url, component, refusalsOnly
    static func downloadedList(_ id: String) -> String?                 // the latest download (raw text)
    static func cookieRefusals(fromList: String) -> [String]            // CookieRejectFilter, `!#if` kept
    static func localRules() -> [String]                                // local-rules.txt in uBlock Origin syntax
    static func trackingParameterFilters() -> [String]                  // QueryFilter as `$doc,removeparam=`
    static func debounceFilters() -> [String]                           // debounce.json as `$doc,urlskip=`
}
```

## Integrating it into Kite

`BlockerBridge` can forward to it one to one:

```swift
import BlockerKit

@MainActor
final class BlockerBridge {
    private let blocker = ContentBlocker.shared
    func start() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Kite", isDirectory: true)
        blocker.start(appSupportDirectory: support)          // at launch; nothing heavy on the main thread
    }
    func attach(to controller: WKUserContentController) { blocker.attach(to: controller) }
    func prepareMainFrame(url: URL, in controller: WKUserContentController) { blocker.prepareMainFrame(url: url, in: controller) }
    func isEnabled(for host: String) -> Bool { blocker.isEnabled(for: host) }
    func setEnabled(_ enabled: Bool, for host: String) { blocker.setEnabled(enabled, for: host) }
    var totalBlocked: Int { blocker.lifetimeBlockedCount }
}
```

`TabWebDelegate`:

1. **Navigation.** The current calls are right: `prepareMainFrame` in
   `decidePolicyFor action` (main frame) and in `decidePolicyFor response`
   (`isForMainFrame`, final URL), before calling the decision handler. Calling
   `blocker.prepare(for: response, in: webView)` instead also resets the tab's
   blocked count at the new document. `loadHTMLString` / `loadSimulatedRequest`
   never reach `decidePolicyFor response`; the action call covers them.

2. **Blocked counter.** Add this to `TabWebDelegate` (WebKit only checks
   `respondsToSelector:`, so no protocol conformance is needed):

   ```swift
   @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
   func _webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                 performedAction action: NSObject, forURL url: URL) {
       ContentBlocker.shared.webView(webView, contentRuleListWithIdentifier: identifier,
                                     performedAction: action, forURL: url)
   }
   ```

   This is `WKNavigationDelegatePrivate`. `action` is a `_WKContentRuleListAction`;
   BlockerKit counts it when `blockedLoad` is true and the list is one of its own
   (`blockerkit.*`). It is verified on macOS 27. If WebKit ever drops the selector, it
   is simply never called and the count stays 0. Use `onBlockedCountChanged`
   for the badge (it fires on the main actor).

3. **Popups** (`createWebViewWith`). WebKit hands you the opener's configuration,
   and with it the opener's `WKUserContentController`. BlockerKit swaps
   per-navigation scripts on that controller, so a popup needs its own (verified:
   assigning a new controller to the given configuration works):

   ```swift
   guard let url = action.request.url,
         ContentBlocker.shared.shouldAllowPopup(url: url, opener: webView.url) else { return nil }
   let controller = WKUserContentController()
   configuration.userContentController = controller
   InternalPages.shared.register(on: configuration)   // whatever makeConfiguration adds per controller
   if Preferences.shared.adBlocking { WebEngine.shared.blocker.attach(to: controller) }
   ```

   `shouldAllowPopup` catches the lists' `$popup` / `$document` rules (AdGuard
   semantics: `$domain` and `$third-party` refer to the opener). For a popup
   whose document the *full* lists block (e.g. a `||ads.example^` rule),
   WebKit fails the first load with `WebKitErrorDomain` 104. If
   `ContentBlocker.isContentBlockerError(error)` is true in
   `didFailProvisionalNavigation` and the popup tab never committed, close it
   instead of showing an error page.

4. **Redirect actions, tracking parameters, redirectors.** Register the stand-ins' scheme on
   every configuration before its web view is made (`ContentBlocker.registerResources(on:)`),
   and in `decidePolicyFor navigationAction:preferences:` (every frame), after `prepareMainFrame`:
   `if let url = blocker.debouncedURL(for: action) { cancel; webView.load(URLRequest(url: url)) }`
   and `blocker.prepare(preferences, for: action, in: webView)` before calling the decision handler.
   Kite does both in `TabWebDelegate` / `WebEngine.configureFresh`.

5. **Per-site toggle.** After `setEnabled`, reload the tab. BlockerKit has
   already removed or restored that tab's lists and scripts. In Kite,
   `SiteBlocking` (`Web/BlockerBridge.swift`) does this for every preset's site
   menu (Brave site-info panel, Arc site controls, Safari website settings), and
   Settings ▸ Shields lists the exceptions and adds new ones.

Each tab must have its own `WKUserContentController`, which `WebEngine` already
does. Compiled lists are shared and memory-mapped, so that costs nothing.

## How it works

**Native rules.** `Resources/Blocker/native-<component>-<n>.json.lzma`
(ads: 2 shards, cookies: 1; 2.5 MB together, ~29 MB of JSON) are decompressed off
the main thread and compiled once each into
`<appSupport>/BlockerKit/ContentRuleLists/` under `blockerkit.g<n>.<sha256>`
(cookies: `blockerkit.cookies.g<n>.<sha256>`). The hash comes from
`manifest.json`, so nothing is hashed at launch; later launches only call
`lookUpContentRuleList`. Lists compile one at a time (one compiler's peak memory)
and each goes into the open tabs as soon as it is ready; on a first launch a small
starter list blocks before them (below).
Shards: WebKit's `ignore-previous-rules` only reaches rules in its own list, so
every shard carries all of the component's exceptions in their original order
plus its share of the other rules; for any request it decides exactly as one
big list would (`RuleBuilder.shard`). Site-specific `css-display-none` rules
(`url-filter` `.*`, scoped by domain) are limited to `"resource-type":
["document"]`: WebKit would otherwise re-evaluate ~30,000 of them for every
subresource. For a document it still collected all of them and only then asked which name
the page's site, so most are also indexed by their sites' first two letters just before the
list is compiled (`HidingIndex`: a reload's page process 100.5 → 90.2 M instructions, 79 M without lists; same decisions, checked with `scripts/research/dfa/decide.c` over
the bundled lists).

*Fewer hiding rules per document (`HidingIndex`).* What a document's address matches is collected before any condition is
asked, for the navigation policy and again for the load, and once more for every change of the address behind `#` (WebKit
checks those as navigations while `$redirect` actions are allowed): about 5,000 hiding rules in the wildcard and cookie
lists. 1,860 of them were `name.*` rules (`amazon.*##.x`), written as `.*` with `if-frame-url`; the pattern is now the
rule's `url-filter`, so only the named sites' documents meet them. Rules that differ only in their selector are joined.
About 2,800 are left: those with `unless-domain`, and those for sites of many different first letters (an index for these
too would save ~840 more, and cost 10 MB on disk and 0.5 s of every compile). For a frame's first document WebKit asks
`if-frame-url` about the blank document before it, so `name.*` rules missed frames; now they hide there as well.
Checked with `decide.c`: no difference on 7,453 requests of real pages and 53,402 documents made from the rules' own sites.
Timing: no measurable change (Perf-Dashboard 41.25 → 41.75 ms, local pages 3,260 M instructions both, n = 6): the
cost that remains is the address walk and, in frames, the ~24,500 child-frame copies of the site hiding rules, which
WebKit adds for every frame document.

*Fewer state machines (`HostUnions`).* WebKit checks every request of a page against every list, images from its memory
cache included, and walks the address through one state machine per group of wildcard patterns: 1,614 in the wildcard
list, 87 % of what the lists cost a request (0.12 ms for each repeated image). Just before a list is compiled, 2,619 rules
of the form `||host/path*more` become 231 that each stand for up to 24 hosts, and wildcard rules that another rule covers
go: 1,175 machines, 20 % fewer steps for a request to a host the page has not used yet, 5 % fewer for one it has.
Checked with `scripts/research/dfa/decide.c`: 7,453 requests of 54 sites' front pages and 244,000 addresses made from the
rules themselves are decided the same. What is left is the ~950 rules without a host (`/ads/*.gif`): their machines stay
awake to the end of every address. One machine for many of those must remember which of the first parts it has seen, so its
size doubles with each rule: joined up to a size that still compiles they took 14 % fewer steps and 4 s more to compile,
and were left as they are.

If WebKit refuses a list, `NativeRuleLists` bisects it with
temporary identifiers, drops the refused rules (at most 32) and compiles the rest
under the real identifier; the bundled lists are verified at build time.

**The starter list (`StarterList`).** The first list to compile, the plain host list, holds 127,000 hosts but
almost none of the ones on every page: doubleclick, googlesyndication, google-analytics, taboola, hotjar and
scorecardresearch have wildcard exceptions, so wildshard puts their blocks in the wildcard list, the last big one
to compile. A new Kite therefore let them all through for 15 s (over a minute on a busy Mac). Now
`starter-ads.json.lzma` (33 KB) goes first: ~500 blocks on about 170 of the biggest ad and tracker hosts, taken from
the bundled lists, with their stand-ins. It blocks no more than the full lists: third-party subresources only
(never a page or a frame), and with every exception that could lift one of its blocks. The per-site exceptions
would be most of its compile time, so they are merged: a site with any exception for a host gets that host
lifted until the full lists are in. The app compiles it itself (~0.25 s; the worker takes as long to start) while the worker starts on
the full lists, and drops it when those are in. Used only where an ads list is missing and no earlier one stands in for it; no page
waits for it. `BlockerKitData starter Resources/Blocker` rewrites it (part of `blocker-build-data.sh`), and the
smoke test checks that it matches the bundled lists.

**uBlock Origin syntax.** AdGuard's converter reads AdGuard syntax; what only uBO
writes was dropped or mangled on the way (measured on the pinned lists: 353 scriptlet
rules the engine could not parse because the converter splits arguments at every
`", "` and never escapes inner quotes, 597 more naming scriptlets AdGuard has under
another name, 1,440 `$redirect` rules, 411 HTML filters, 281 `$denyallow` rules).
`UblockSyntax.adapt` rewrites each such rule before conversion:

- `##+js(name, args)`: arguments are split as uBO does (quotes, `\,`), re-quoted so
  the engine's parser reads them back exactly, and the rule becomes
  `#%#//scriptlet('ubo:<canonical name>', args…)`: **uBO's own scriptlet** runs it, with
  the arguments as written (`UboScriptletTable`: the 140 names and aliases of uBO 1.77.4's
  99 builtin scriptlets; the code is `scriptlets-ubo.json.lzma`, see "uBlock Origin's
  scriptlets" below). Until December 2026 these rules went to AdGuard's `ubo-<name>` aliases,
  which read arguments by position only: rules using uBO's named options matched nothing
  (the 75 fetch / XHR response-pruning rules with `propsToMatch`, the 70 `rmnt` rules whose
  options were read as a parent selector), lost their options (`sedCount`, `stay`, …) or were
  dropped (`rpnt` with `includes` / `excludes`), and the 183 rules for scriptlets AdGuard
  lacks (`json-edit`, `trusted-edit-inbound-object`, `trusted-prevent-dom-bypass`, …) were dropped. A name uBO
  resolves to a redirect resource instead of a scriptlet (`nofab`, `popads-dummy`, `noeval`:
  ~65 rules) still maps to AdGuard's `ubo-<name>`.
- `##^script:has-text(x)` (WebKit cannot filter a response body) → `remove-node-text`,
  which removes the same inline script before it runs.
- `:remove-attr()` / `:remove-class()` → the scriptlets of the same name.
- `$redirect=` to an empty resource (`noopjs`, `1x1.gif`, `noopmp4-1s`, …) → a plain
  block. To a stub AdGuard implements as a scriptlet (`google-ima.js` → `google-ima3`:
  239 video sites keep their player; `googletagservices_gpt.js`, `amazon_apstag.js`, …)
  → the block plus that scriptlet on the rule's sites. A stub redirect *without* a site
  list stays unconverted here: blocking e.g. `gpt.js` everywhere with nothing in its place
  breaks pages (`googletag.pubads is not a function`). These are the fallback: where WebKit
  applies redirect actions, the stand-in redirect (below) decides first.
- `$denyallow=a|b` → the rule without it plus `@@||a^` / `@@||b^` with the same options, converted
  apart from everything else and placed at the top of the WebKit list (`RuleBuilder.denyallowPrefix`):
  an `ignore-previous-rules` only reaches rules before it, so these exceptions lift that one rule and
  nothing else, as in uBO. Mixed into the list's other exceptions (before, and in the converter's
  own `$denyallow` expansion) they lifted every list's blocks for those hosts on those sites:
  AdGuard Base's `*$script,third-party,denyallow=…scorecardresearch.com|quantserve.com|…,domain=…fandom.com|telegraph.co.uk|…`
  let EasyPrivacy's and Peter Lowe's blocks of scorecardresearch, quantserve, outbrain, GTM, clarity, … lapse on
  ~1,000 sites (277 rules). A `$badfilter` of such a rule cancels its group.
- `$~object`, `$reason=`, `$strict3p` beside `3p`: dropped from the options.
- `site>>##+js(…)` (uBO's ancestor context: every frame below `site`, at any depth, not `site`'s own page; 66
  rules, mostly pop-under and ad-player guards in third-party player frames): stored under a hex-encoded name per
  site that no host can equal. The subframe bootstrap reports `location.ancestorOrigins`, and a subframe also
  gets the rules of the names its ancestors answer to (`AdvancedEngine.addAncestorRules`, exact-name lookups;
  subframe lookup 82 → 88 µs). `~site` names the frame's own host and is checked against it.

`$badfilter` (vendored converter, local patch `badfilter-exact-options`): uBO replaces
an over-broad rule with a narrower one (`||chartbeat.com^$badfilter` +
`||chartbeat.com^$3p`). The converter compared neither `$third-party` nor `$important`,
so the badfilter removed the replacement too and chartbeat.com, cxense.com and
crazyegg.com were not blocked at all.

**Redirect actions (`$redirect` stand-ins, `$removeparam`).** WebKit compiles `redirect` and
`modify-headers` actions for any app, but applies them only for lists the navigation's
`WKWebpagePreferences._activeContentRuleListActionPatterns` names (Safari fills it from a web
extension's host permissions; SPI since macOS 13). `ContentBlocker.prepare(_:for:in:)` names the
tab's lists for every navigation (`ActiveActions`, both SPIs feature-checked). Measured on macOS 27
(`Tests/BlockerKitSmoke`, scripts/research/redirect-actions): within one list the first matching
action decides (a redirect before a block wins, an exception after both clears both); across lists
the order is not defined (hash order of the identifiers), and once a list blocks, the others report a
block too. So:

- `$redirect=<resource>` (uBO; 825 rules after conversion) → a `redirect` rule with `"extension-path"`
  put **first in every ads list** (`RedirectRules`); its usual conversion (a block, or AdGuard's stub
  scriptlet on the rule's sites) stays further down as the fallback. The stand-ins (`StandIn`): noop
  js / css / html / txt / json, transparent gif and png, empty VAST / VMAP, and stub scripts built from
  the bundled AdGuard scriptlets (IMA SDK, gpt.js, adsbygoogle, Google Analytics, GTM, apstag,
  scorecardresearch, fingerprintjs, FuckAdBlock / BlockAdBlock, popads, prebid). The lists are added
  with `_addContentRuleList:extensionBaseURL:`; a `WKURLSchemeHandler` answers
  `blockerkit-resource://<random per launch>/<file>` (any origin, so `fetch` / XHR stand-ins pass CORS).
  Works for scripts, images, `fetch`, in cross-site frames, on https pages and under a strict CSP. Media
  stand-ins (`noopmp3-0.1s`, `noopmp4-1s`) are not shipped: those rules keep blocking.
  `$redirect-rule` (a stand-in only when another rule blocks) has no WebKit form: old conversion.
  A stand-in counts as a blocked request; blocked-element collapsing leaves it alone.
- **Kite's own stand-ins** (`RedirectRules.kiteRules`, Firefox's SmartBlock: a shim only where the request
  is blocked anyway): a table of library URLs (host, path prefix, stand-in), each turned into a `$redirect`
  rule **only if** the component's lists block every script under it unconditionally (`||host^` or
  `||host/path`, `$third-party` carried over, `$badfilter` respected) and no exception the redirect would miss
  can reach it. Exceptions without a wildcard are in every list (they clear the redirect everywhere); a
  wildcard exception anchored to the host lives only in the wildcard list, so its `$domain=` sites are left
  out of the redirect (`$domain=~site`), and one without sites drops the stand-in. Bundled result:
  `cdn.optimizely.com/public/` (EasyPrivacy `||optimizely.com/public/`, Optimizely's Performance Edge snippet)
  → `optimizely.js`, `$domain=~mobile.de` (EasyPrivacy's `@@||cdn.optimizely.com/public/*.json/tag.js`). The
  classic snippet (`/js/`) is not blocked (uBlock filters lift Peter Lowe's `||optimizely.com^` because
  blocking it breaks sites), so it gets no stand-in; uBO's own `redirect=optimizely.js` rule is in a
  `!#if ext_devbuild` block. `optimizely.js` is Firefox's shim (MPL-2.0, unmodified,
  `ThirdParty/FirefoxShims`, shipped as `Blocker/standins/optimizely.js`): `window.optimizely` with `get` /
  `push` and empty state, no request.

**Anti-flicker (`AntiFlicker`).** A/B-testing tools hide the page until their library has applied the
experiment: Adobe Target's prehiding snippet (`<style id="at-body-style">body{opacity:0!important}`, 3 s),
the Adobe Web SDK's (`alloy-prehiding`, 3 s), VWO's SmartCode (`_vis_opt_path_hides`, its tolerance,
~2.5 s), Kameleoon's (`kameleoonLoadingStyleSheet`, `* { visibility: hidden }`, ~1 s), Google Optimize's
(`html.async-hide`, 4 s). When Kite blocks the library or the request that decides the experiment, the page
stays blank until that timeout. `webView(_:contentRuleListWithIdentifier:…)` (already called per blocked
request) matches the URL against the vendors' hosts (and self-hosted file names such as `/at.js`; measurement
beacons on those hosts excluded) and runs `InjectionBuilder.unhideScript` once per vendor and page in
BlockerKit's content world: it removes that vendor's `<style>` and `<html>` class, and while the document is
still parsing (a request blocked by the preload scanner before the snippet ran) watches until
`DOMContentLoaded`. Pages without a blocked request of these vendors get no script at all; the request stays
blocked. With the bundled lists the triggers that occur are Adobe Target (`||omtrdc.net^`, EasyPrivacy and
Peter Lowe's), VWO's library (`/cdn/edrv/`; uBlock lifts the block of its loader), Kameleoon
(`||kameleoon.eu^`) and Google Optimize; the Adobe Web SDK's edge only with the CNAME list on (EasyPrivacy blocks
only its `collect` beacons, which do not trigger).

Measured (9 December 2026, machine shared with other builds, load average ~190–220): smoke pages with each
snippet and its vendor's request blocked become visible 12–49 ms after navigation start instead of after the
snippet's 1–4 s timeout (Adobe Target, VWO, Kameleoon, Google Optimize; 426–453 ms when the request is blocked
before the snippet runs, behind a 400 ms parser-blocking script); the request stays blocked, and the same snippet
next to another blocked tracker stays hidden (no script). Speedometer 3.1 (bench build, off-screen, 8 interleaved
rounds × 5 iterations): before median 29.3 (mean 29.6), after median 30.1 (mean 30.0), no regression within the
noise (pages that block no A/B vendor run nothing new). `blocker-bench.sh --only on`, 16 sites (news, US retail
and travel, welt.de, index.hu, telex.hu): ad requests left 5 → 5, visible ads 1 → 1, breakage 0 → 0 sites.
- `$removeparam=<name>` / bare `$removeparam` (137 rules and 8 exceptions; regex and `~name` forms left out) →
  `query-transform` redirects in **a list of their own** with their `@@…$removeparam` exceptions,
  so those exceptions reach only removals. A removal never unblocks: the changed request goes through
  the lists again.

**Tracking parameters and redirectors (Brave's query filter and debouncing).** `QueryFilter`: a
small runtime-compiled list (`blockerkit-query.<hash>`) removes click / campaign identifiers (`fbclid`,
`gclid`, `msclkid`, `utm_*`, Mailchimp / HubSpot / Marketo / … ids, 70 names) from **top-level
navigations that cross sites** (the page that started it, if any, is on another registrable domain;
also after a cross-site server redirect; GET only): `prepare(_:for:in:)` names the list in the
navigation's grant only then, as Brave applies its filter. `Debouncer` (Brave's 44 debounce rules,
`Resources/Blocker/debounce.json`, MPL-2.0): a main-frame GET to a known tracking redirector
(`go.redirectingat.com/?url=…`, linksynergy, awin, Google ad clicks, e-mail click trackers …) goes
straight to its destination, which must be http(s) on another site (chains followed up to five hops).
Both follow `stripsTrackingParameters` (Settings ▸ Shields "Remove tracking from links", on) and are off
where the per-site switch is off. They also work with the blocker off, in tabs that are not attached: `prepareLink(_:for:in:)`
gives the tab the parameter list for that navigation and `finishLink(in:)` takes it back at the response, so the
page's own requests are never matched against it (left in place it would cost ~14,000 instructions, ~3 µs, per request).

**Cookie notices: refusals only.** Besides EasyList Cookie (hiding), the cookies component takes
uBlock's cookie-notice list (Brave's default) through `CookieRejectFilter`: a button-clicking rule only
if every control it presses is a reject / decline / necessary-only one (or a neutral step on the way:
settings, save) and nothing reads as accept / agree / allow / OK; a cookie / local-storage rule only if
the stored value is a refusal (`deny`, `rejected`, or every non-essential choice false / 0 / denied).
~510 of its 2,409 rules (e.g. weather.com's "Reject all", nytimes' Fides reject, Cookiebot / OneTrust /
Didomi / Usercentrics reject buttons); none of the Guardian's or the Independent's "Accept" rules.
`site>>` (uBO: the frames below the site, where consent dialogs often live) stays an ancestor rule.
These are trusted scriptlets from uBO's own host, so an update brings new ones (`RulePins`).

**CNAME-cloaked trackers (a setting, off by default).** AdGuard's list of first-party subdomains that are
aliases of trackers (`smetrics.example.com` → Adobe, Eulerian, Act-On, stape …), what Brave's CNAME
uncloaking catches with a DNS lookup per request. 294k entries; `RuleBuilder.minimizedHosts` leaves out
subdomains of hosts the list itself names and hosts other lists already block: 99,901 rules. They are
converted with the ads lists, whose exceptions so apply to them, but their lists belong to a component of
their own (`FilterCatalog.cname`) that is neither compiled nor attached unless
`ContentBlocker.blocksCloakedTrackers` is on (Settings ▸ Shields "Block disguised trackers"). The owner's
decision of 3 December 2026: the list costs ~50 MB per page process and ~4 s on a first launch, with no
measured benefit. Switching it on compiles the list in the worker and adds it to the open tabs (the bundled
copy until the next update); while it is off an update neither downloads nor converts it.

**Wildshard.** WebKit gives every rule group with a wildcard after the host prefix (`||host/path/*/x.js`)
a state machine of its own and interprets all of them for every request URL; with the even split, the
~2,000 wildcard exceptions were in both shards. `RuleBuilder.wildcardShards` puts plain host blocks
(literal host, fixed path, no wildcard; on hosts no wildcard exception tied to a literal host can touch)
with the exceptions that can reach them into the plain list, and everything else with all exceptions
into the wildcard list. Same decisions (an exception left out of a plain list matches only URLs on its
own literal host or below; a plain block can share such a URL only if one host is a suffix of the other,
and those blocks stay in the wildcard list), verified on real pages (identical blocked-URL sets, see
`docs/performance.md`). Not done: anchoring wildcard rules to the exact host (−50 % of the matching work
in Fable's measurement, but `||a.b.com/x/*/y` would stop matching `z.a.b.com`).
**uBlock Origin's scriptlets.** `ThirdParty/uBlockScriptlets/scriptlets.ubo.json` holds every
builtin scriptlet and helper of the pinned uBO release exactly as uBO injects it
(`fn.toString()`), with its dependencies, its world and whether uBO requires a trusted list
for it; `scripts/blocker-ubo-scriptlets.mjs <uBlock checkout>` regenerates it together with
`UboScriptletTable.swift` (names, aliases, trust: compiled in, so neither the conversion nor
the trust decision depends on a data file; the data tool refuses to pack a JSON of another
version). `InjectionBuilder.uboBlock` assembles a lookup's uBO rules the way uBO does: the
functions the calls need, each once, in one private scope with `scriptletGlobals`, then one
guarded call per rule with its arguments as strings. Scriptlets uBO runs in the isolated
world (`remove-node-text`, `trusted-replace-node-text`, `set-cookie`, `trusted-click-element`, …:
22) run in BlockerKit's content world, the rest in the page's. The smoke test checks, on
WebKit, that an isolated-world rewrite of an inline script lands before that script runs.

**Which lists may run page-world code.** Two kinds of rule put list-written code into
the page's own JavaScript world: raw JS (`site#%#code`, 245 in the bundled lists) and
trusted scriptlets (`trusted-replace-fetch-response`, `trusted-click-element`, … and the 34
scriptlets uBO marks `requiresTrust`), which write arbitrary strings into the page:
1,176 rules together. Every other rule is a block, a
selector, or an ordinary AdGuard scriptlet with a fixed vocabulary (`RulePrivilege`).

- A list is trusted or not by its entry in `FilterCatalog`, compiled into the app:
  AdGuard Base and uBlock Origin's five lists are; EasyPrivacy,
  Peter Lowe's, Hufilter and EasyList Cookie are not. Nothing in a list's text or
  headers changes that; an `!#include` only reaches a file beside the list on the same
  https host.
- A list that is not trusted never contributes a privileged rule (before this, only
  its trusted scriptlets were removed, not raw JS).
- **Trusted scriptlet calls update with the lists** (December 2026; before, a YouTube fix by uBO waited for
  an app release). A list from its project's own https host (`FilterCatalog.scriptletHosts`:
  `filters.adtidy.org`, `ublockorigin.github.io`; compiled in, and the list and each `!#include` must have
  been served by such a host, also after redirects) brings its trusted scriptlet calls as written, if
  (`RulePins.acceptsDownloadedScriptlet`) the scriptlet is one the app vendors, the call names its sites
  (every shipped privileged rule does) and it parses as a clean call (nothing after an argument's closing
  quote). Arguments are data: they reach the page as JSON string literals passed to the vendored function
  (`InjectionBuilder`); the code that runs is always the app's.
- *Why this is the same trust uBlock Origin and Brave give.* uBO runs trusted scriptlets from its own lists
  (`trustedListPrefixes: ublock-`), Brave from its default ads component, uBO's lists among them
  (`permission_mask` in its catalog). What it means: such a scriptlet can write list-given text into a page
  (`trusted-replace-node-text` rewrites an inline script), so whoever controls one of those two hosts could run
  code on the sites their rules name, now within an hour. Raw JS (`#%#code`) stays pinned: neither uBO
  (`static-filtering-parser.js` takes only `#%#//scriptlet(…)`) nor Brave (`adblock-rust`: unsupported
  syntax) runs it.
- Raw JS, and a scriptlet call that fails those checks, come from a downloaded trusted list only as the app
  shipped them (`RulePins`, built from the scriptlet / JS rule files inside the signed
  app bundle): the same rule byte for byte is kept; the same code with another site
  list (AdGuard adds sites to its JS rules all the time) is replaced by the bundled
  rule, so shipped code runs exactly where the shipped rule put it; anything else is
  left out, and the bundled rules of the same kind (the same scriptlet, or raw JS) for
  its sites are used in its place: the lists edit such rules in place, and without this
  the first edit after a release removed the rule altogether (the new text is not pinned,
  the old text is gone from the list). New raw JS arrives with an app release
  (`scripts/blocker-build-data.sh --fetch` re-pins). Missing or damaged bundled rule files pin nothing.
- **YouTube** (`RuleBuilder.YouTubeScripts`): AdGuard's request scripts there are raw JS, so they run as
  shipped. When AdGuard's list carries YouTube JS the app did not ship, an update runs uBlock Origin's
  complete set instead (all scriptlets, so current with every update) until a release ships AdGuard's code.
  On 3 December 2026 AdGuard's were still the shipped ones; 21 trusted scriptlet calls newer than the app
  applied, 2 raw-JS rules (a Facebook "sponsored" script, content.st) stayed as shipped.
- Updates: https only (the list, its includes and every redirect; the app itself
  allows plain-http loads for web pages, so this is checked in the updater), at most
  32 MB per file (read with a cap), and a list that shrank below 40 % of its last
  accepted (or bundled) size is refused and the previous copy kept. If the downloaded
  scriptlet / CSS rules do not open, the bundled ones are used.

**Collapsing blocked elements.** WebKit leaves a blocked `<iframe width=728 height=90>` or image as an
empty box. Each blocked request the private delegate callback reports (the counter's) is queued per tab;
after 50 ms one script in BlockerKit's world hides the main frame's `iframe` / `img` / `embed` / `object` /
`video` elements whose `src` is among them (one `querySelectorAll` and a `Set` lookup per element, a few
passes per page). Brave and uBlock Origin collapse blocked elements too.

**Cookie notices.** EasyList Cookie hides notices. AdGuard Cookie Notices was tried
next to it and dropped (measured, see "Tried and dropped" below).

**Generic element hiding.** `##.ad-banner`-style rules without a domain (13.8k
selectors from the ads lists, 15k from EasyList Cookie) are exported by the
converter (local patch `generic-cosmetics-export`) into `generic-<component>`
indexes: each selector is keyed by a token an element of the page must have
(`#id` or `.class` from any compound, `@host` of an `a[href^="https://host/…"]`,
or a `<tag>`). A selector that has only a tag or nothing, but wants an id, class or link host that
begins with, contains or ends with some text (`div[id^="google_ads_iframe"]`: 173 of them, 68 texts), is
keyed by that text instead (`GenericCosmeticIndex.textKey`, when the mapped table is written) and sent once
the page reports such a name. Failing that, a rule waits for the rarest tag it names (`amp-ad-exit + div…`
for an `<amp-ad-exit>`, not for a `<div>`): three such AMP rules with a sibling `:has()` made WebKit's style
pass over a 6,000-element page ~60 ms longer on every load. 93 cannot be keyed and are always applied. A frame of ordinary elements
(`div`, `a`, `p`, `span`, `img`) so gets 261 rules (19.1 KB of CSS) instead of 441 (33.1 KB), and the app builds
that answer from cached text (6 µs instead of 500). A document-start
script in BlockerKit's world (`ContentBlocker.ownScriptsWorld`: in Kite the app's own; every frame) reports the page's tokens (one
MutationObserver, batched with `setTimeout(0)`; typically 3 messages per page)
and native code answers with the matching selectors as CSS text, added to one
constructed stylesheet. `$generichide` / `$elemhide` / `$document`
exceptions (kept in the index) and the per-site switch answer `null`, which stops
the observer. The script stays light because it runs for every frame's whole life:
it reads `id` / `class` with `getAttribute` (`classList` would give every element a
permanent token list), a value already reported costs one `Set` lookup, a frame
smaller than 2×2 px waits until it is resized to something visible, and after
`load`, 2,000 class/id changes in a row that bring no new token (carousels,
animations) stop the attribute watching (added elements are still seen; every text-keyed rule is
asked for at that moment). On a
3,000-element page with 6 frames it costs ~6 MB of web content memory (was 10 MB).

*Names no rule knows* never leave the page: the script carries an 8 KiB Bloom filter of the rules' names
(`GenericCosmetics.TokenFilter`: their kind and first five characters, plus the pieces `textKey` rules look for anywhere).
On a feed of 120,000 new names that saves nine tenths of the app's part. A filter older than the rules would hide a new
rule's names from the app, so it has a version: every question carries it, an answer to an outdated one brings the present
filter, and when the rules change `refreshTokenFilter(pushing:)` swaps the script in every attached tab and pushes the
filter into the frames already there (`_addUserScriptImmediately:`; without that SPI no page gets a filter). The page then
asks for the names it had kept back and the new filter knows. A page from the back/forward cache missed the push: it
asks for every name until an answer has confirmed its filter. The app's own extra rules (`additionalAdvancedRules`) are
part of the page's scripts and never depend on it. `KiteBlockerSelfTest` covers each case, and that every name of the rules passes.

*Restyles.* Every change to that stylesheet once a page's DOM is large makes WebKit
restyle the whole document, however few rules it adds (measured on CNN's front page:
~70–80 ms per answer, 5–7 such answers per load, while the first answers at document
start cost ~0 ms). So the answers are shaped to change the sheet as rarely and as early
as possible, with the same rules in the end: the script drops rules the frame already has
(an answer with nothing new leaves the sheet alone), and `GenericCosmetics` remembers, in
memory, which tokens with selectors each site's documents used (main frames and frames
apart; 256 sites, 2,000 tokens each): a new document of the site gets their selectors in
its first answer. A generic rule whose token the
page lacks matches nothing, so applying it early changes nothing but the timing. On a
same-site revisit the restyle time after answers on CNN went from ~316 to ~100 ms (51 ms
of that is CNN's own pending work). A site's first page is unchanged (also tried: tokens
two or more sites used, sent to every document; no measurable gain on first visits).

**Memory-mapped tables.** The generic indexes and the popup rules are decoded once
per rule set (first launch, list updates) into compact binary tables in
`<appSupport>/BlockerKit/Mapped/` (`<sha>-g2.bin` + `<sha>-g2.exceptions.bin` per
component, `<sha>-p1.bin` for popup rules; `GenericIndexFile`, `PopupRuleTable`) and
memory-mapped from then on, as is the advanced-rule index (`AdvancedIndex`). Mapped pages are clean and shared with the file cache, so
they don't count as the app's memory, and a warm launch decodes nothing. Lookups
are binary searches over sorted byte tables. Stale tables are pruned with the
engine caches.

**Advanced rules.** BlockerKit's own index (`AdvancedIndex`, `Engines/<sha>-k1.bin`),
built once per rule set from `kite-filter-tool export-advanced` (below) and memory-mapped:
keyed by each rule's sites (`d<site>`; a lookup asks for the host, its parents and their
`name.*` forms), exceptions without sites by the host or first label of their `||` pattern,
and the rules for every site under one key. A lookup applies restricted sites, `[$path=]`
expressions and the `$elemhide` / `$generichide` / `$specifichide` / `$jsinject` /
`$document` exceptions (those of the highest priority, `$important` first, together).
Until December 2026 this was AdGuard's `FilterEngine` linked into the app; the index
gives the same results on every URL `Tests/BlockerParity` checks (below) and is faster.
Results are cached in two levels: URL → lookup (LRU 512) and lookup → built scripts
(LRU 64, shared by the pages of one site).

**The converter is a separate program.** AdGuard's SafariConverterLib (GPL-3.0-only) is
compiled into `kite-filter-tool` (`Tools/kite-filter-tool/`, shipped as
`Kite.app/Contents/Helpers/kite-filter-tool`), never into Kite: BlockerKit runs it
(`FilterTool`) where rules are built, i.e. in the worker on a first launch, for the hourly
update and in the data tool, and reads plain data back: `convert` (rule lines in, WebKit
JSON + the advanced rules + generic selectors and their exceptions out; several jobs per
run, e.g. all `$denyallow` groups) and `export-advanced` (advanced rules in, NDJSON out:
kind, content, parsed scriptlet call, permitted / restricted sites, path expression, and
the exceptions with their URL expression and what they switch off). The formats are
documented at the top of its `main.swift`. If the program is missing or fails, the
conversion fails and the rules in use stay. Scriptlet calls in rule text are read by Kite's
own `ScriptletCall` (trust checks, `RulePins`); the index keeps only calls whose name the
converter reads the same way. `scripts/stage-open-components.sh <version> <dir>` collects the
third-party sources that are attached to each release.

- **Main frame.** `prepareMainFrame` runs synchronously in the navigation
  delegate and swaps that controller's per-navigation `WKUserScript`s (document
  start, main frame only). It uses WebKit's `_removeUserScript:` when available.
  Otherwise it removes all scripts and re-adds everything that is not BlockerKit's
  per-navigation script, so the app's own scripts survive. What gets installed:
  - nothing, when the lookup is empty (e.g. github.com, wikipedia.org);
  - a ~1.3 KB script in BlockerKit's content world for most sites: one constructed,
    adopted stylesheet (no DOM node the page can remove). AdGuard Base has a few
    generic CSS rules, so ~89 % of lookups are non-empty;
  - AdGuard ExtendedCss (42 KB), only when a selector needs it (`:contains`,
    `:upward`, `:xpath`, `:matches-css`, …). `:has`/`:is`/`:not` are native in
    WebKit, and `{ remove: true }` becomes hiding CSS plus a load-time sweep, with
    no observer;
  - a page-world script with only the scriptlet functions the lookup names
    (AdGuard Scriptlets corelibs build) plus raw JS rules. User scripts bypass the
    page's CSP, so scriptlets work under `script-src 'nonce-…'`.

  The smoke test proves that scripts swapped in `decidePolicyFor
  navigationResponse` reach the about-to-load document, including after a
  cross-site server redirect (a process swap). It also shows that WebKit asks
  `decidePolicyFor navigationAction` again for redirects.
- **Subframes.** A one-line document-start bootstrap in BlockerKit's world
  (invisible to pages, so it adds no `window.webkit` fingerprint) returns at once
  in the top frame. In a subframe it posts `document.URL`. Native code checks it
  against `frameInfo.securityOrigin`; about:blank and srcdoc frames use their
  creator's origin. It looks the frame up with the top URL (third-party aware)
  and injects only if there is something to inject, via
  `evaluateJavaScript(_:in: frame, in: world)`. The injected script is guarded by
  the document URL, so a frame that navigated meanwhile is left alone.
- **YouTube.** ClamBlock needed `early-youtube.js` because its extension applied
  scriptlets asynchronously. Here all youtube.com scriptlets (including the four
  `set-constant ytInitialPlayerResponse.*` rules) run at document start of every
  youtube.com document, so an SPA navigation from the home page to `/watch` keeps
  them. During the short window on first launch before the engine has opened,
  those four rules are installed from a built-in fallback.

  Which scripts run there (`RuleBuilder.YouTubeScripts`, default `layered`): AdGuard and uBO
  each ship a complete, separately maintained set, and both take charge of the same things
  (they rewrite the player's API requests so YouTube answers without ads, rewrite the
  bootstrap script, reload a refused playback); two of those at once work against each
  other. Kite keeps AdGuard's scripts in charge of the requests, as in AdGuard for Safari,
  where they are written and tested for WebKit, and takes from uBO everything that only
  edits what comes back or guards the page: the pruning of player, playlist, prefetch and
  Shorts responses, the initial-data constants, the iframe guard (28 rules). uBO's request
  machinery (the bootstrap rewrite and the eight request edits) is left out. Before
  December 2026 this layering existed by accident and with holes: uBO's fetch / XHR pruning
  matched nothing (named `propsToMatch`), so the player data that comes prefetched with an
  in-page navigation (`navigation/resolve_url`) kept all three ad fields, and the iframe
  guard was dropped. Measured on live YouTube, signed out, same videos (direct loads and
  videos reached by clicking a related one): no ad with AdGuard's set, uBO's set or the
  layered one, an ad on every video with blocking off. With uBO's set alone a video
  reached by a click was requested twice (uBO waits for the stalled playback, then reloads
  with an edited request) and started ~1.0 s later (1.57 s against 0.60 s; layered 0.82 s). `ublock`,
  `adguard` and `both` remain as build options (`BLOCKERKIT_YOUTUBE_SCRIPTS`) for when
  YouTube changes and the comparison has to be made again. Every list's element hiding
  and network rules apply in every mode, as does Kite's masthead rule.
- **Embedded players.** A YouTube player embedded in another site gets its rules as user
  scripts WebKit itself injects at document start, by URL pattern
  (`EmbeddedPlayers`: `www.youtube.com/embed/*`, `www.youtube-nocookie.com/embed/*`; the
  initializer Safari's web extensions use, feature-checked), not through the asynchronous
  subframe path: the embed writes its player from an inline script, before a late rule
  could act. Built once per rule set, in a tab only while blocking is on for its site.

**Per-site toggle.** WebKit's `ignore-previous-rules` only acts within its own
list, so a separate allowlist list cannot cancel the big lists. Instead the
tab's controller drops the lists when its main frame goes to a disabled site,
and restores them when it leaves. This happens in `prepareMainFrame`, before the
request starts. Advanced and subframe injection are skipped as well. The list of
disabled sites is stored in `BlockerKit/allowlist.json`.

**A new rule set at launch.** After an app update with new bundled lists (or a
conversion change) the lists have to compile again, 5–14 s. The compiled lists of the
previous rule set are still in the store then: BlockerKit attaches them at once and
replaces each (component + shard) as its successor compiles, so restored tabs load
blocked instead of open. Only a profile's very first launch, and the first launch
after macOS changed WebKit's bytecode format, start with nothing compiled: there the
starter list blocks first.

**Partitioned updates (`PartitionedRules`).** AdGuard Base is rebuilt about hourly, and a typical build adds
6–30 network or hiding rules (48 builds; 28 of them changed nothing else). An update converts and compiles only the parts that
changed, in wildshard's layout:

- a **wild** part: everything that is not a plain host block, with all exceptions (wildshard's wildcard list);
- a **plain** part: the plain host blocks with the exceptions that can reach them;
- the **CNAME** part; the `$removeparam` list;
- an **overlay**: plain lines added since their part was built, with the exceptions, rebuilt each update.

A part is rebuilt only when a line it was built from is gone and produced a WebKit rule, when a line added to
the wild or CNAME part produces one, or when a `#@#` / `$badfilter` line acting on its rules changed.
Scriptlet, extended-CSS and generic-selector lines go into or out of the merged outputs without a compile.
Everything is rebuilt when a network exception, a `$denyallow` group or a `$redirect` stand-in changed (they are
in every list), or the overlay passes 5,000 lines. Each part has fixed group numbers (a list's identifier
includes its group), so the others' compiled lists stay. Same decisions as one conversion, by wildshard's
argument part by part; `BlockerKitData joint` + a replay of real hourly lists gave identical rules, advanced
rules and generic selectors.

| One hourly update (M1 Pro, 3 December 2026, replay of real AdGuard builds, `BlockerKitData profile-update`) | CPU | peak memory | WebKit compiles |
|---|---|---|---|
| before, `main`'s layout: everything, every hour | 15–18 s | 734–820 MB | both ads lists (2 × 93k) |
| everything rebuilt (an exception changed, first update) | 19–21 s | 920–970 MB | all lists (130k + 56k + 10k) |
| a hiding / wildcard rule added or removed (2 of 6 hours) | 13–14 s | 790–850 MB | overlay + wild list |
| only plain hosts added (4 of 6 hours) | 5.5–6.2 s | 300–309 MB | the overlay, ~10k |
| uBO Quick fixes changed | 5.6 s | 182 MB | nothing |

Page loads with the overlay list, same rules, 4 runs each: new tab 109.0 ms against 110.6 ms without it; same tab
51.8 against 49.1 ms (overlapping ranges).

**Updates.** Hourly: `NSBackgroundActivityScheduler` (QoS `.utility`, interval 1 h,
tolerance 10 min, so it fires 50–60 min after the previous one). If the last check is overdue there is also a one-off check
1–3 minutes after launch (or after the Mac slept through it), so short sessions still update. A scheduled check
skips if the last one finished < 40 min ago or one started < 10 min ago. An hour with no list
change costs one conditional GET per list (304s, no conversion); only a component whose
lists changed is converted, compiled and swapped in, so new page loads use it at once. Updates use
conditional GETs, never use expensive or Low Data Mode networks (an update the
user starts in Settings does), and take a
cross-process `flock`. Changed components are converted part by part (`PartitionedRules`, above); only
changed lists are compiled, then swapped into
every attached controller, after which `onRulesChanged` fires. Outputs are LZFSE-compressed in
`BlockerKit/Lists/`; stale compiled lists and engines are pruned. If a
downloaded list fails to load, BlockerKit falls back to the bundled ones.

**Worker process.** With `Options.workerExecutable` (Kite passes its own executable and
calls `BlockerWorker.runIfRequested()` first thing in `main`), everything that is done
once per rule set runs in a short-lived child process started as `<executable>
--blockerkit-worker <request>`: WebKit's list compiles (`lists`), the engine caches,
generic indexes and popup tables (`advanced`, in parallel with the lists) and the hourly
update (`update`: download, conversion, then `lists` + `advanced` for a changed rule
set). WebKit's compiler and the conversion free hundreds of MB, and on this macOS malloc
keeps freed blocks over 64 KB in the process (`malloc_zone_pressure_relief` returns
none), so before this the app carried ~140 MB after a first launch and ~170 MB after
each list update for the rest of the session. The worker writes exactly what the
in-process code writes (same functions, same files) and reports on stdout (`list <id>`
as each list lands, so the app attaches it at once, as before); the app then only looks
up and maps, the warm-launch path. It quits when the app quits (it watches its parent).
If a first-launch worker cannot start or fails, the app compiles the lists and builds
the indexes itself; a failed update is not redone (the rules in use stay). It runs
on the main run loop of its own process (WebKit delivers the compile callbacks through
it), at `.userInitiated` QoS at launch and `.background` for the hourly update.

## Measurements (M-series, macOS 27, release build, `bash scripts/blocker-smoke.sh`)

| | |
|---|---|
| `start()` on the main thread | ~1 ms |
| **First launch** — starter list ready (blocking starts) | 0.3 s after `start()` (18 December 2026, busy machine) |
| First launch — first full list ready | 4.9–5.0 s (plain host list first; was 5.4–5.7 s) |
| First launch — all lists ready | 12.3 s (196,113 rules in 4 lists; 16.9 s with the CNAME list, a setting now off by default) |
| Launch with a new rule set (app update) — previous lists blocking | from 66 ms after `start()`, until each new list is ready |
| First launch — app footprint added by BlockerKit / peak | **1.8 MB / 30 MB** with the worker (the worker peaks at ~250 MB and exits); in-process: 122 MB / 247 MB. The starter list, compiled in the app, adds 1–2 MB / ~30 MB for a moment |
| **Warm launch** — native lists ready | 3–5 ms |
| Warm launch — advanced engine + generic index ready | ~10 ms (mapped tables) |
| Memory footprint added (warm) | ~4 MB (was ~22 MB before the mapped tables: engines ~8, popup matcher ~6, generic index ~5, decoding leftovers); in Kite's UI process 54 → 31.5 MB with a page open |
| Advanced lookup / `prepareMainFrame` (new URL / revisited) | ~73 µs / ~0.45 ms / ~0.09 ms |
| `shouldAllowPopup` | ~0.45 ms (mapped table; was 0.35–0.4 ms in memory) |
| **Page load, same tab**, local article with 37 subresources | +4–6 ms with the blocker (was +11 ms with the old lists; +44 ms with the new lists before the cosmetic changes) |
| Page load, new tab (new web process), same page | +12–16 ms (was +31 ms) |
| Page load, 3,000-element page on an ordinary domain | +20 ms (old lists in WebKit's global stylesheet: +34 ms; new lists that way: +58 ms) |
| Online update (all lists: download, convert, shard, compile, swap) | ~20 s at background QoS; app footprint after it **53 MB** (38–68, peak 72) with the worker, 237 MB (218–253, peak 383) in-process (n=3 each); conditional recheck ~1.6–5 s → `.unchanged` |
| Bundled data (`Resources/Blocker`) | 4.8 MB (was 4.0: the CNAME list, uBlock's cookie refusals) |
| Compiled lists (memory-mapped in each web content process) | 133.5 MB (183.6 MB with the CNAME list on) |
| Matching work per request (`scripts/research/dfa/dfabench.c`, 2,087 real request URLs) | 404,660 interpreter steps (−4.3 % against `main`'s lists; −11 % without the CNAME list, which adds ~29,500) |
| Scripts per main frame | generic hiding script 3.5 KB (every frame) + plan: 0 B (github, wikipedia), 1.3 KB (most sites), 45 KB (google: ExtendedCss), 57 + 166 KB (youtube; was 43 + 129 KB before uBO's data rules ran their own code) |

## Real-site benchmark (`bash scripts/blocker-bench.sh`, debug build, 1 December 2026)

39 sites (10 Hungarian news/weather sites, international news, recipe and weather
sites, YouTube home and three watch pages, two ad-block test pages), each in a fresh
background tab with the blocker on and off: network idle, a scroll through the page,
then the page is measured. "Trackers left" are Resource Timing hosts on Disconnect's
tracking-protection list (not one of Kite's lists), without the site's own company.
Before = main (`d01c75b`), after = this work; both with test windows fully off-screen.

| 39 sites | blocker off | before | after |
|---|---|---|---|
| Requests blocked | 0 | 610 | 600 |
| Third-party tracker requests that loaded | 601 | 78 | **66** |
| Visible ad elements | 38 | 5 | 5 |
| Cookie / consent banners visible | 28 | 5 | 5 |
| Sites with a breakage signal | — | 3 | 2 |
| `load` event, median | 1457 ms | 1280 ms | 1287 ms |
| Web content memory, median | 698 MB | 303 MB | 319 MB |

- Fixed by the exact `$badfilter`: blikk.hu 5 → 1, independent.co.uk 7 → 1, nytimes.com
  2 → 0, bbc.com 1 → 0, forbes.com 1 → 0 (chartbeat, cxense, crazyegg).
- Of the 66 left, 33 are reddit's own `redditstatic.com` and 15 are video thumbnails
  from connatix on accuweather (uBO's unbreak list allows its player there); the rest
  are site-specific exceptions in the lists (`gpt.js` on telex.hu, weather.com's
  prebid) and single requests.
- The 5 ad elements are the same before and after (hvg.hu, allrecipes, simplyrecipes,
  fandom, tomshardware: containers matching `sponsor` / `ad-container` / `advert`
  selectors); they were not checked one by one.
- The 5 banners: Sourcepoint "consent or pay" on the Guardian, Independent and
  weather.com, Forbes' Ketch banner, and Reddit's sidebar (a detector false positive).
- Breakage signals after: only more uncaught JS errors on the Guardian and Tom's
  Hardware (rejected fetches of blocked trackers), as before. YouTube: 0 ad placements
  on all three watch pages with the blocker on (1–15 with it off), videos play.
- Runs differ: a site that is slow or shows a bot check that minute is flagged
  (cnn.com timed out twice and loaded three times out of three when repeated). The
  numbers move by a few requests between runs; memory is every web content process
  of the run, not one tab.

### Leaks closed, 3 December 2026 (A/B against main)

45 well-known ad-heavy sites (US/UK news, tech, gaming wikis, recipes, weather, sports, video,
social, three Hungarian news sites), `bench.py run --only on`, main's build and this one in the
same bench-slot hold, order alternated between the two rounds (15-site chunks). "Trackers
loaded": Resource Timing hosts on Disconnect's list (not one of Kite's lists), third-party only.

| 45 sites, median of 2 rounds | main | this |
|---|---|---|
| Tracker requests that loaded | 105 (round 1: 104, round 2: 106) | **83** (82, 84) |
| … without reddit's own `redditstatic.com` | 73 | **49** |
| Visible ads (after checking each hit) | 0 real (4 detector hits: an "Advertise" footer, an editorial `sponsor_*` layout class, a `lazyload-container`) | 0 real (same 4) |
| Empty ad boxes | 3 on gamerant.com (kept on purpose, below) | same |
| Breakage signals (text, images, scroll lock, walls, JS errors, YouTube player) | — | none new; Telegraph +7 console errors in one round (rejected fetches of the now-blocked cxense) |
| YouTube watch page | plays, 0 ad placements | plays, 0 ad placements |

Per site: fandom 4 → 0 (scorecardresearch, quantserve, cloudflareinsights, wknd.ai), telegraph 3 → 0
(cxense), reuters 24 → 10 (outbrain, connatix, doubleclick, dianomi, singular), espn 1 → 0 and the
verge 2 → 1 (legacy `gpt.js`), others unchanged. The requests the blocker no longer even sees
(scripts blocked earlier that would have made more requests) show as fewer blocked requests:
932 → 868. Page `load`: round 1 (main first) 0.70× per-site median, round 2 (this first) 1.04×:
the run order (CDN / DNS warm-up) dominates; no load-time claim from two rounds.

What is left is mostly what the lists allow on purpose, as in uBlock Origin and Brave: Segment and
ABTasty on reuters (EasyPrivacy's `@@||cdn.segment.com/analytics.js/$domain=…reuters.com`), weather.com's
prebid, connatix's player on accuweather (uBO unbreak), Tealium on cbssports, disqus comments on ign,
npttech's `advertising.js` bait on independent.co.uk. Fox News shows its Admiral "ad blocker" notice:
its loader now comes from `coachingalerts.com`, which upstream EasyPrivacy added after the bundled
snapshot (29 Nov); the hourly list update fetches it. gamerant.com and the other Valnet sites keep empty
`ad-zone-container` boxes: AdGuard Base turns generic hiding off there and excepts those boxes because
hiding them trips the sites' anti-adblock wall.

Rule impact: ads 185,946 → 186,170 WebKit rules (+224; still 2 shards, ~93k each), advanced rules
24,786 → 24,874, generic selectors 13,796 → 13,894; Brave's list is 221 KB of source, about 3,200 of
its rules duplicate other lists'. Bundled rule files +9.5 KB compressed (3,258,868 → 3,268,380 bytes).

### uBlock Origin's own scriptlets and YouTube, 3 December 2026 (A/B against main's rule data)

The same debug binary with `main`'s `Resources/Blocker` and with the new one, so only the rules
differ; rounds alternated; every page muted, nothing on screen. Details and the method:
`docs/research/fable2-adblock-coverage.md`.

| 40 ad-heavy sites, blocker on, 2 rounds each | main's rules | new rules |
|---|---|---|
| "Ad blocker detected" walls | 1 in both rounds: foxnews.com (Admiral) | **0** in both rounds |
| Tracker requests that loaded, without reddit's own `redditstatic.com` | 30, 30 | 31, 30 |
| Visible ads (the same detector hit on allrecipes' empty `ad-container`) | 1, 1 | 1, 1 |
| Uncaught JS errors, all sites | 75, 77 | 77, 76 |
| Cookie banners visible | 8, 7 | 8, 7 |

Fox News: uBO's `rmnt, script, adblockerDisabled, excludes, …` removes Admiral's inline loader. With
AdGuard's alias the named `excludes` option was read as a parent selector and the rule matched
nothing (the earlier note below blamed a list snapshot).

| YouTube, signed out, 28 videos per rule set (16 direct loads, 12 reached by a click) | blocking off (8 videos) | main's rules | uBO's set alone | layered (shipped) |
|---|---|---|---|---|
| Videos with an ad in the player | 8 | 0 | 0 | 0 |
| Played / ad-blocker walls / player errors | 8 / 0 / 0 | 28 / 0 / 0 | 28 / 0 / 0 | 28 / 0 / 0 |
| A clicked video starts playing (median) | — | 0.60 s | 1.57 s | 0.82 s |
| Search ×8, Shorts ×28, home ×2: promoted items | — | 0 | 0 | 0 |

The earlier YouTube rows in this file ("plays, 0 ad placements") came from a probe that read the page
once after load and never started the player (a signed-out EU visit gets a consent dialog that keeps
it paused); `youtube-ads.py` answers the dialog, plays, seeks and clicks through.

### Tried and dropped

| Tried | Result |
|---|---|
| WebKit `redirect` actions with default preferences | They compile but do nothing until the navigation's `_activeContentRuleListActionPatterns` names the list (research/fable-gap §6.3). Now used: "Redirect actions" above. |
| uBO's cookie-notice list as published (Brave's default next to Fanboy's) | 231 of its 901 click rules press an accept / agree / allow button (theverge.com: `#onetrust-accept-btn-handler`). Only its refusals are used (`CookieRejectFilter`). |
| Brave's unbreak, specific and iOS lists | Mostly exceptions (statcounter allowed everywhere, …) and Brave-only scriptlets: they block less. Only the first-party list was added. |
| Hiding gamerant's empty `ad-zone-container` boxes | AdGuard Base deliberately excepts them on Valnet sites (anti-adblock). Left. |
| AdGuard Cookie Notices next to EasyList Cookie | As published it answered independent.co.uk's Sourcepoint dialog with "Accept All" (about 300 of its ~780 click rules press an accept button). With those rules filtered out it hid one more banner on 75 sites (36 European sites: 9 → 9 banners, alza.hu fixed; the 39 above: 5 → 5), for 11,000 more rules, +0.36 MB, ~1 s more first-launch compile and 1,450 more trusted scriptlets to pin. Not kept. |
| uBlock Origin's complete YouTube set alone (what Brave runs), instead of AdGuard's scripts + uBO's data rules | No ads either, but a video reached by a click in the page was requested twice (`get_watch`, then `player` + `next` again: uBO waits for the stalled playback and reloads with an edited request) and started ~1.0 s later (1.57 s against 0.60 s, n=12 each). Forcing YouTube's streaming watch off did not change that. Kept as a build option (`BLOCKERKIT_YOUTUBE_SCRIPTS=ublock`). |
| Blocking `gpt.js`, Google Analytics, GTM for every site where uBO redirects them to a stub | Without the stub pages throw (`googletag.pubads is not a function` on nemzetisport.hu); a stub scriptlet on every page would cost every page. Only the per-site stub rules are converted. |
| Pinning privileged rules by exact text only | AdGuard adds sites to existing JS rules all the time; every such edit would have dropped the rule until the next release. The shipped rule is used instead. |

## Verification

```sh
bash scripts/blocker-smoke.sh            # first + warm launch (with and without the worker), stale-download, bad-rule and previous-lists scenarios (1,166 checks)
bash scripts/blocker-smoke.sh --update   # NETWORK: + online update and a launch on the downloaded lists
bash scripts/blocker-build-data.sh [--fetch]   # regenerate Resources/Blocker (--fetch: refresh the pinned sources)
Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteBlockerSelfTest YES
python3 -I scripts/blocker-compare/youtube-ads.py [--off] [--runs N]   # NETWORK: plays real YouTube videos (muted, headless): ads, walls, errors, playback; exit 1 on any
python3 -I scripts/blocker-compare/youtube-ads.py --sign-in --data ~/kite-youtube-profile     # the owner only: opens a muted Kite on screen to sign in by hand
python3 -I scripts/blocker-compare/youtube-ads.py --signed-in --data ~/kite-youtube-profile   # the same check with that account (headless)
BlockerKitData profile-update <Resources/Blocker> <support dir> <lists dir>   # one hourly update from local lists: phases, CPU, peak memory
BlockerKitData joint <Resources/Blocker> <lists dir> <out dir>                # the same lists in one conversion, to compare
node scripts/blocker-compare/youtube-brave.mjs                        # NETWORK: the same check in headless Brave (muted, throwaway profile)
node scripts/blocker-ubo-scriptlets.mjs <uBlock checkout>             # re-vendor uBlock Origin's scriptlets (then blocker-build-data.sh)
bash scripts/blocker-bench.sh [--out DIR] [--label NAME]   # NETWORK: real-site benchmark, blocker on vs off (below)
python3 -I scripts/blocker-compare/kite.py URL…   # NETWORK: real sites in Kite (agent API); brave.mjs = headless Brave
```

The smoke test (`Tests/BlockerKitSmoke`) runs headless AppKit and WKWebView
against a loopback HTTP server and real rules (offline except one harmless
allowed request). It covers: network blocking by each list (EasyList/AdGuard,
EasyPrivacy, Peter Lowe's, uBlock ads and badware, Hufilter); a cross-list
exception across shards; exact per-tab counting; sharding semantics in WebKit;
cookie notices on/off; generic hiding by class, escaped id, tag, link host and
unkeyed selectors, for late insertions, class changes and srcdoc frames, its
exceptions and the per-site switch; Hufilter / local site rules; YouTube
scriptlets (set-constant, json-prune, masthead ad, SPA navigation) under a strict
CSP; the response-time script swap across a cross-site redirect; subframe,
srcdoc and about:blank injection; popups; the per-site toggle; page-load
benchmarks; downloaded lists older than the bundled ones; a downloaded list with
a rule WebKit refuses; a compiled list of an earlier rule set blocking while the new
one compiles; uBO syntax conversions; list trust and pins (a
list's new raw JS is left out of an update, new trusted scriptlet calls come only from the two list hosts and
only as clean calls of vendored scriptlets, an untrusted list's never, the bundled data's are all pinned, https
only, size plausibility); partitioned updates against one conversion; `site>>` rules in frames below a site;
with `--update`: hot swap and the conditional-GET recheck. Added with the research findings: the
redirect-rule converter, a three-shard list on loopback with and without the navigation's grant
(stand-in first in every shard, exception clears it, `$redirect-rule` keeps blocking, `$removeparam` and
its exception), the bundled stand-ins (IMA on espn.com, gpt.js anywhere, counted once), tracking
parameters (browser-started, same-site, cross-site, after a cross-site redirect, setting off), Brave's
debounce rules, cookie refusals kept / accept rules left out, the CNAME list minimization, and later
generic answers as `<style>` (also under a CSP that refuses it, and after the page removes it).
`-KiteBlockerSelfTest` checks the app wiring in all three presets (counter, site
switch and its menu title, reload, private windows, Settings exceptions, the
cookie and global settings).

## Known limitations

- **First launch:** pages loaded in the first ~0.5 s get no network blocking, then only the
  starter list's, and no site-specific element hiding for ~12 s while WebKit compiles 200k rules
  (advanced rules and generic hiding are ready after ~0.7 s). It happens once;
  macOS updates that change WebKit's bytecode format trigger the same background
  recompile.
- Generic element hiding is asynchronous: an element matched only by a generic
  rule can show for a frame or two before its selector arrives (site-specific
  rules and the 93 unkeyed generic selectors apply from document start).
- "Consent or pay" walls (Guardian, Independent, Spiegel, weather.com) stay: hiding
  them breaks the page and the only answers are "accept" or a subscription.
- Raw-JS fixes from the lists arrive with app releases, not with the hourly update (`RulePins`); an
  edited rule keeps running as shipped until then. So does a call of a scriptlet newer than the vendored
  uBO 1.77.4 / AdGuard Scriptlets 2.4.2.
- uBO rules with no WebKit or AdGuard equivalent are still dropped: regex `$removeparam`,
  `$csp`, `$replace`, `$urlskip`, `$to=`, `$header`, `$redirect-rule` stand-ins, media stand-ins.
- Redirect actions, the tracking-parameter list and stand-ins depend on two SPIs
  (`_setActiveContentRuleListActionPatterns:`, `_addContentRuleList:extensionBaseURL:`); without them
  the lists block as before and parameters stay.
- Subframe rules arrive asynchronously, after the frame's own inline scripts
  start. CSS hides at once on arrival, but a scriptlet may miss a value set during
  parsing. Main frames have no such gap.
- In-page SPA navigations do not re-run lookups, so `$path`-scoped rules for
  the new path are not applied until a reload. This matches Safari content scripts.
- `shouldAllowPopup` covers `$popup` / `$document` rules. Other rules that
  block a popup's document are caught only by WebKit, as error 104.
- A user-initiated navigation that ends in a download or is cancelled still
  leaves the lists in the state for the target site until the next navigation.
  If the user clicks from a normal site to a disabled one, the current page
  stays unblocked for that time.
- An update peaks at ~300 MB (~850 MB–1 GB when a large list compiles again). With
  `workerExecutable` (Kite) that is the worker process and none of it stays;
  without one it is the app process and malloc keeps ~100 MB of it.
- Uses four WebKit SPIs, all feature-checked and degrading gracefully:
  `_removeUserScript:` (fallback: remove all scripts and re-add the others),
  the `_webView:contentRuleListWithIdentifier:performedAction:forURL:` delegate
  callback (fallback: no counter), and the two of redirect actions (above).

## Files

- `ContentBlocker.swift`: public API, tab bookkeeping, toggle, counter, popups, updates.
- `NativeRuleLists.swift`: `WKContentRuleListStore` lookup and compile.
- `AdvancedEngine.swift`: advanced-rule lookups (per component), LRU caches, site keys (PSL).
- `AdvancedIndex.swift`: the mapped advanced-rule index, built from the converter's export.
- `FilterTool.swift`: runs `kite-filter-tool` (the GPL converter, a separate program).
- `ScriptletCall.swift`: Kite's reader of `//scriptlet(…)` calls.
- `InjectionBuilder.swift`: builds the injected scripts; scriptlet and ExtendedCss library.
- `FrameMessageProxy.swift`: subframe bootstrap handler, BlockerKit content world.
- `PopupRuleExtraction.swift`, `PopupMatcher.swift`: popup rules (`PopupRuleTable`: the mapped binary form).
- `FilterUpdater.swift`: list catalog, updater and `UpdateScheduler`.
- `RuleBuilder.swift`: conversion, sharding, document-scoped cosmetics.
- `PartitionedRules.swift`: the hourly update's conversion, part by part.
- `GenericCosmetics.swift`: generic element hiding (mapped index `GenericIndexFile`, runtime, message handler).
- `UblockSyntax.swift`: uBlock Origin-only syntax rewritten to AdGuard's before conversion.
- `RedirectRules.swift`: `$redirect` / `$removeparam` as WebKit `redirect` rules.
- `StandIns.swift`: stand-in resources, their scheme handler, `ActiveActions` (the SPIs).
- `AntiFlicker.swift`: A/B-testing vendors whose page hiding is removed when Kite blocks them.
- `QueryFilter.swift`, `Debouncer.swift`: tracking parameters, tracking redirectors.
- `CookieRejectFilter.swift`: which rules of uBlock's cookie list are refusals.
- `UboScriptletTable.swift` (generated): uBlock Origin's scriptlet names, aliases and trust.
- `EmbeddedPlayers.swift`: document-start rules for embedded YouTube players (match-pattern user scripts).
- `RulePins.swift`: which rules are page-world code (`RulePrivilege`) and the app's pins.
- `BlockerData.swift`: public entry points for the data tool (`Tests/BlockerKitData`) and test hooks.
- `Storage.swift`: paths, manifest, compression.
- `RuleWorker.swift`: `BlockerWorker` (the worker process: list compiles, updates, cache builds) and its client.

Third-party code and data live in `ThirdParty/` (see `ThirdParty/NOTICE.md`).
SafariConverterLib (in `kite-filter-tool` only), AdGuard Scriptlets, uBlock Origin's scriptlets, ExtendedCss, AdGuard Filters, EasyList /
EasyPrivacy / EasyList Cookie (GPL option) and uBlock filters are GPL-3.0, Hufilter is CC BY 4.0, swift-psl and PunycodeSwift are MIT, and the PSL
data and Firefox's Optimizely shim are MPL-2.0. Their license texts ship in `Resources/Blocker/licenses/`.
