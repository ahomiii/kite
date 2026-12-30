# Ad blocking and privacy on iPhone and iPad

Kite for iOS uses the Mac app's ad blocker unchanged: `Sources/BlockerKit`, with the same
bundled lists (Brave Shields' defaults plus EasyList Cookie, 195,860 WebKit rules in 3
lists), the same AdGuard scriptlet / extended-CSS engine, generic element hiding, popup
rules, per-site switch and counter. This page covers what is different on iOS, what was
checked, and the measurements.

## What works (checked by `iOS/KiteTests`, in the app, offline)

| | How it is checked |
|---|---|
| Network rules | A page from a loopback HTTP server (Network.framework, in the test) asks for `/script/oneAds.js` (generic EasyList rule): the server never receives it; an ordinary image from the same page arrives. On simulated pages `securepubads.g.doubleclick.net` (AdGuard Base), `ad.depo.hu` (Hufilter) and `*.invalid/script/oneAds.js` are blocked. |
| Blocked counter | WebKit's private `_webView:contentRuleListWithIdentifier:performedAction:forURL:` **does fire on iOS 27**: `Tab.blockedCount` goes up per blocked request and back to 0 on the next page. |
| Element hiding | Generic `##.ad-slot-wrapper` (GenericCosmetics), EasyList Cookie's OneTrust banner, Kite's local `hvg.hu##.sidebar-brandlab`. |
| Scriptlets | youtube.com `set-constant` scriptlets run before the page's inline script, under a strict `script-src 'nonce-…'` CSP. |
| Popups | `||greekexternal.com^$popup` refused (`window.open` returns null, no tab appears), an ordinary pop-up opens as a tab; with Block Pop-ups on, WebKit refuses pop-ups without a tap. |
| Per-site switch | Off → the reload sends the ad request, counter 0, persisted in the allowlist; on → blocked again in the same tab. In a private tab the choice is session-only (never written) and is forgotten when the last private tab closes. |
| Global switches | Settings ▸ Block Ads & Trackers off/on applies to open tabs (lists detached / attached); Hide Cookie Notices off keeps the banner and still hides ads. |
| Privacy report | Each blocked request of a normal tab recorded once (tracker domain, site, day); private tabs leave no record; persisted and read back. |
| Link Tracking Protection | Unit tests for the stripping; in tabs: a URL the app loads and a link on a page reach the server without `utm_*` / `fbclid` / `gclid`; a server redirect and a page's own `location.href` keep theirs; Off and Private Browsing modes. |
| Update while browsing (NETWORK, opt-in) | A full online update in the app process; a page loaded every second during it stays blocked (the previous lists stay attached until the new ones are swapped in). |

Run: `KITE_SIM_SPEC=id=<udid> scripts/ios-build.sh test -only-testing:KiteTests`
(`TEST_RUNNER_KITE_NETWORK_TESTS=1` adds the online update, `TEST_RUNNER_KITE_BLOCKER_LOG=1`
prints `KITE_BLOCKER` footprint lines; `KITE_SHOTS=<dir>` receives screenshots of the
Exceptions, Filter Lists and Privacy Report screens).

Also shared unchanged, checked only on the Mac (`Tests/BlockerKitSmoke`): anti-flicker (a page an A/B
vendor's snippet hides is shown as soon as Kite blocks that vendor; it uses the same blocked-request
callback as the counter) and Kite's own stand-ins (Firefox's Optimizely shim, `Blocker/standins/`).

## Measurements

iPhone 17 Pro simulator (iOS 27), **debug build** (BlockerKit unoptimized), on a Mac shared
with other builds; `KITE_BLOCKER_MEASURE` lines of `BlockerLaunchTests` / `BlockerUpdateTests`.
A device will be slower at compiling; the ratios and the memory behaviour are what matter.

| | First launch (fresh install) | Warm launch |
|---|---|---|
| First list (network rules) blocking | 7.9–9.9 s after `start()` | ~0.5 s (lookup) |
| All lists ready | 17.6–23.4 s (compile 13.9–19.5 s, decompress 3.2–3.4 s, 3 lists one at a time) | 0.5–0.6 s |
| Advanced engine | built in 3.5 s (in parallel) | opened in 3.5–4.7 ms |
| A page loading while the lists compile | loads at once (~1.1 s for the first web view of the run), not held | — |
| Main thread, longest stall while compiling (50 ms probe from 1 s after launch, 336–451 samples) | 20–48 ms | — |
| App footprint at `start()` → after start-up settled | 12.2 → 41.7–42.1 MB (with one tab open) | 12.3 → 22.4 MB |
| Peak footprint during start-up | **348–356 MB** | 22.7 MB |
| `prepareMainFrame` (new site / revisit) | 0.2 / 0.4 ms | same |
| `shouldAllowPopup` | 3.1–3.4 ms (debug; the Mac's release build: ~0.45 ms) | same |

Online update in the app process (all lists downloaded, converted, compiled, swapped in):
52 s with all 3 lists recompiled, 105–108 s in two earlier runs (debug build, background QoS,
download included); footprint 45.0 → 49.1 MB (+4 MB), **peak 348–393 MB**; the page probe
stayed blocked throughout.

### Memory after compiles and updates (no worker process)

On the Mac, malloc keeps the compiler's and the converter's freed blocks (~100 MB), which
is why the Mac runs this work in a worker process. iOS apps cannot start processes, so it
runs in the app. Measured on the simulator:

- After every heavy step BlockerKit calls `malloc_zone_pressure_relief(nil, 0)` and now
  records the footprint before and after (`MemoryRelief.log`), e.g. engine build 216.2 → 216.2 MB,
  list 1 99.6 → 99.6, list 2 38.3 → 38.3, cookie list 42.0 → 42.0, update conversion
  50.3 → 50.3, the update's lists 109.2 / 100.2 / 62.5 (unchanged), after the swap 49.1 → 49.1 MB. The relief reports **0 MB** released
  every time: the freed memory had already gone back to the system by itself (the footprint
  falls from the 350–390 MB peaks to 40–49 MB without it). The iOS runtime's allocator
  returns large freed blocks, unlike macOS 27's.
- The bridge's own relief after start-up settles and after an update (`BlockerBridge.relieveMemory`)
  also finds nothing left. WebKit's heap (`WTF::releaseFastMallocFreeMemory`, via `dlsym`)
  was tried too and released nothing measurable either, so it is not called (private symbol).
- What stays after a first launch: the same as a warm launch plus a few MB (42 MB with a tab
  vs 22 MB without one on a warm launch; an update left +2–4 MB).
- Not measured on a device: the device allocator is expected to behave like the simulator's
  runtime, but `MemoryRelief.log` and `BlockerBridge.memory` are there to check it.
- The peaks (350–390 MB for ~20 s on a first launch, ~400 MB during an update) are the
  real cost of having no worker: well inside the foreground limit of current iPhones and iPads,
  but a background update could be jetsammed on a small device under pressure (see below).

## Differences from the Mac

| | Mac | iOS |
|---|---|---|
| Compiles and updates | worker process (`--blockerkit-worker`) | in the app process, off the main thread |
| Scheduled updates | `NSBackgroundActivityScheduler` | `BGAppRefreshTask` `local.kite.browser.blocker-update` (submitted when the app goes to the background, earliest a day after the last check) + in-app timers while the app is in the foreground only (cancelled in the background, re-armed on return, not armed in a background launch) |
| Per-site switch | each preset's site menu | the page menu (order 160): "Turn Off / On Ad Blocker" (subtitle: the site, or "in this private session"), and while it is on and something was blocked, "Privacy Report" with "N blocked on this page" under it. Nothing when nothing was blocked |
| Settings | Shields page | Settings ▸ Privacy (order 300): Block Ads & Trackers, Hide Cookie Notices, Block Disguised Trackers, Block Pop-ups, Link Tracking Protection, Send Global Privacy Control; then (340) Privacy Report, Ad Blocker Exceptions (swipe to turn back on, add by name), Filter Lists (status, Update Now), Cookies and Site Data |
| Disguised (CNAME) trackers | Shields ▸ cloaked trackers | Block Disguised Trackers, off by default: `ContentBlocker.Options.blocksCloakedTrackers`, applied at once to open tabs; turning it on frees memory 10 s later (the uncloaking table costs memory on every page) |
| Ad popups | `shouldAllowPopup` for every new window | same (core change: also for link activations, as on the Mac) |
| Block Pop-ups | — | `javaScriptCanOpenWindowsAutomatically = !blockPopups` (Safari's setting) |
| Link Tracking Protection | — | strips click / campaign IDs from links and URLs the app loads; Off / Private Browsing / All Browsing (default) |
| Privacy report | — | 30 days per day / tracker / site, normal tabs only, `DataSources.privacyReport` + its own screen |

Other privacy settings Safari has, set in `WebEngine`: `upgradeKnownHostsToHTTPS`,
`isFraudulentWebsiteWarningEnabled`, private tabs on a non-persistent data store.

## For the other parts of the app

- **Shield state:** `Shields.state(for: tab)` → available / enabled / blockedCount / site /
  `badgeText` ("12 blocked", "Ad Blocker Off"). Observe `Tab.Change.blocked` and
  `SiteBlocking.didChange`.
- **Privacy report:** `DataSources.privacyReport()` (start page); `PrivacyReportViewController()`
  for the full report; `PrivacyReportStore.shared.clear()` for "Clear History and Website Data".
- **Hooks used:** `WebHooks.rewriteMainFrameRequest` (link activations) and
  `WebHooks.rewriteUserURL` (`Tab.load`) for Link Tracking Protection.

## Link Tracking Protection

Removed (names compared case-insensitively, percent-decoded): every `utm_…` parameter, and
`fbclid gclid gclsrc dclid gbraid wbraid msclkid yclid twclid ttclid li_fat_id epik igshid igsh
srsltid rb_clickid s_cid wickedid _kx mc_eid mc_cid _hsenc _hsmi __hssc __hstc __hsfp
hsctatracking mkt_tok vero_conv vero_id oly_anon_id oly_enc_id _openstat ml_subscriber
ml_subscriber_hash bsft_clkid bsft_eid bsft_mid bsft_uid ss_email_id ck_subscriber_id
elqtrackid elqtrack oft_* (Brave's set) __s guce_referrer guce_referrer_sig sc_cid`
(Brave's and Firefox's query-stripping lists). Everything else in the address stays byte for
byte. Applied to: links the user follows (`.linkActivated`, main frame, GET, not a redirect)
and URLs the app loads (`Tab.load`: typed, pasted, opened from another app). Not applied to
redirects, form submissions, reloads, back/forward or a page's own script navigations, which
may need their parameters.

## Bug fixed in BlockerKit on the way

The first online check on a fresh install got HTTP 573 from filters.adtidy.org for
EasyPrivacy, Peter Lowe's and EasyList Cookie (rate limiting after repeated test runs). The
updater kept going with the lists it had: the new rule set had 116,855 rules in 1 list
instead of 195,860 in 3, and no cookie rules, until the next successful check a day later
(the Mac has the same code). Now a component with a list that has never downloaded keeps
its bundled rules; if that is every component the check fails and is retried after an hour.

## Known gaps

- A background refresh gets ~30 s. A check that finds a changed list converts and compiles
  for longer (on the simulator's debug build 50–110 s): iOS suspends the app mid-way and the
  work continues the next time the app runs; if the app is jetsammed meanwhile, the
  downloads are kept and the next check (≥ 20 h later) converts them. A `BGProcessingTask`
  (needs the `processing` background mode) would suit the heavy part better.
- No device measurements (no device was attached); all numbers are from the simulator in a
  debug build.
- The memory relief is kept although it released nothing on the simulator: it is cheap and
  devices may differ; `MemoryRelief.log` shows it either way.
- The first-launch window (~9 s without network blocking, ~20 s without all lists on the
  simulator) is the same as on the Mac, longer because of the debug build.
