# Kite for iPhone and iPad: performance

Same philosophy as the Mac app ([performance.md](performance.md)): measured, not guessed.
This document covers how the iOS app is measured, the numbers before → after this round,
what changed, and what was tried and dropped.

Measured 2026-12-03 on an M1 Pro Mac (32 GB) running the iOS 27.0 simulator (iPhone 17 Pro),
Xcode 27.0, while five other agents were building on the same machine (load average 500–900
during the timing runs). On the simulator WebKit's web content, GPU and networking
processes are Mac processes, so absolute launch and load times are the Mac's, not an
iPhone's; every timing below is an interleaved A/B of two builds under the same load, and
only the differences are meant to transfer. Size is measured on an (unsigned) arm64 device build.

## Round 1 (2026-12-03): the iOS app's first pass

"Base" is the app skeleton as merged (`9e7ee4b`) plus the measurement tooling only
(`b977467`); "kite" is this branch. Bench builds (Release flags), interleaved round by round,
3 rounds unless noted; median [p25–p75], n.

In short: launch into a restored window paints its page **~310 ms sooner** (3,286 → 2,976 ms
after `willFinishLaunching`, n = 9), the window of a start-page launch is up **16 ms sooner**;
no blank page between pages; tab overview snapshots cost ≤ 32 MB in all instead of ~12.6 MB per
tab; no repeating timer and no timers in the background; every SPI the Mac uses checked on iOS;
the app is **6.4 MB** to download on an iPhone (+38 KB for this round). Two of the Mac's
measured wins did not transfer and were dropped after measuring (web view after the first
frame; release-before-sleep on a memory warning).

### What changed

| Change | Where | Measured effect |
|---|---|---|
| **Preconnect** (port of the Mac's): while typing, the top suggestion's site, the typed address, or the search engine; a tab's first URL when its web view is made (the connection starts while WebKit launches the page's process). `-[WKWebView _preconnectToServer:]` in the page's session (the tab's web view, or the spare); never private tabs, never in Low Power Mode, each origin once per 30 s. Suggestions are wrapped after every part's `install()`, so the data layer's engine is used as is. | `Web/Preconnect.swift`, 2 lines in `Model/Tab.swift` | Not measurable with local pages: on loopback there is no DNS or TLS to save. Restored launch, same build without it: first paint 2,976 vs 2,689 ms (ranges 2,536–3,232 vs 2,660–2,824, n = 9): neutral to slightly worse here. Kept for real sites (the Mac's 18-site measurement: time to first byte 99 → 55 ms); **unverified on iOS**: measure on a device with real sites |
| **No blank page before the first paint.** A web view that hasn't painted (typed in a new tab, a restored or slept tab shown, the restored tab at launch) goes in under what was there: the start page stays (≤ 4 s, as Safari), else the tab's snapshot (≤ 3 s), else the page background (no white flash in dark mode). Until WebKit's first visually non-empty layout (`WebHooks.firstPaint`) or `didFinish`. | `UI/PageCover.swift`, 3 lines in `UI/BrowserViewController.swift` | Blank time → 0 by construction (the old content stays until the new paints); no timing cost: same paint times (below) |
| **Tab overview snapshots: small, compressed, cached.** Taken at most 720 px wide (WebKit renders them at that size: `snapshotWidth` = 720 px / screen scale), kept decoded in a 32 MB / 40-image `NSCache`, stored as JPEG (q 0.72) in Application Support/Snapshots, excluded from backups (was Caches, which iOS empties when storage runs low; moved over once) (private tabs: in memory only, never on disk), files of closed tabs deleted, orphans pruned 20 s after launch. A snapshot stays readable while its JPEG is being written (leaving the screen used to take one and drop the decoded cache at once: a read in between found neither and marked the tab as having none), and writes run in a background task. Taken when a tab leaves the screen, when the overview opens, when the app leaves the screen, and 0.6 s after a page on screen finishes loading (not while the finger is on the page); skipped only for a page that has drawn nothing yet. `tab.snapshot` keeps its API (get / set). | `Model/SnapshotStore.swift`, `Tab.snapshot`, `TabSnapshots.capture` | Per iPhone 17 Pro tab: **12.6 MB** (1206 × 2622 px, held as long as the app ran) → **4.5 MB** decoded while cached, ~100 KB of JPEG on disk (unit test: < 200 KB). 20 tabs: 252 MB → ≤ 32 MB. (On the simulator WebKit's snapshot bitmaps are IOSurfaces not counted in the app's `phys_footprint`: the app process measured 30.2 vs 30.8 MB with 5 tabs either way; on a device IOSurfaces count.) |
| **Lifecycle timer: one one-shot timer for the next deadline, none in the background.** Before: a 120 s repeating timer from launch to quit, also while the app ran in the background (audio). Now the next due action only (back/forward trim 2 min after a tab was hidden, 5 min after the last navigation on screen; sleep after `tabSleepMinutes`), with 25 % tolerance; nothing due (one tab, trimmed): no timer. | `Web/TabLifecycle.swift` | Unit test: timer while a trim/sleep is due, none in the background, back on return. With hidden live tabs a timer exists in both builds (`lifecycleTimer` 1 / 1); it now fires at most once per deadline instead of every 2 min |
| **Idle clock counts foreground time only** and starts when a tab leaves the screen (the Mac's round-3 fix). A night in the background no longer makes every tab "unused for 8 hours": they slept at the first sweep after returning. `lastActive` of the tab on screen is stamped when the app goes to the background and comes back. | `Web/TabLifecycle.swift` | Behaviour |
| **Back/forward cache trimming** (port): a hidden tab's cache (for another site a whole suspended web content process) goes 2 min after it was hidden, the visible tab's 5 min after its last navigation, every tab's on a memory warning. | `Web/TabLifecycle.swift` | Behaviour (the local pages keep no cross-site cache to measure) |
| **Memory warning**: the URL cache and decoded snapshots go too, and UIKit's warning and the kernel's pressure source are one event (deduplicated). Hidden tabs still sleep at the first warning (see "Tried"). | `Web/TabLifecycle.swift` | 5 tabs: web content 178 → 30 MB in both builds |
| **Background**: the spare web view, URL cache and decoded snapshots go. | `Web/TabLifecycle.swift` | — |
| **Jetsam**: a web content process that ended (iOS reclaims background apps' first) restarts for the tab on screen when the app is back in front, not while in the background, and not a third time within a minute (crash loop: reload by hand); a hidden tab becomes a record that reloads where it was. | `Web/TabLifecycle.swift`, 1 line in `Web/TabWebDelegate.swift` | Unit test (`_killWebContentProcess` on a hidden tab: record with its back list) |
| **Spare web view only where it will be used**: when editing the address of a tab without a web view (new, restored, slept), not of a live tab (it navigates in its own web view: the Mac measured no gain), never in Low Power Mode or in the background; its `about:blank` back item is removed at the first commit (before: Back after the first page of a new tab led to a blank page). | `Web/WebEngine.swift` | New tab, typed address, the address field focused 1 s before: **1,780 → 1,427 ms** to first paint in this build (base 1,788 → 1,336): the spare saves 350–600 ms of a new tab's load here (process launch under load) |
| **Pages at 120 Hz** on ProMotion: `PreferPageRenderingUpdatesNear60FPSEnabled` off (Mac port, `WebFeatureFlags`) and `CADisableMinimumFrameDurationOnPhone` in Info.plist (without it an iPhone app's own animations and scrolling are capped at 60 Hz; iPad needs no key) Kite's own Core Animation motion (the tabs button's pop) asks for 80 to 120 Hz (`Design.highFrameRate`; fades are left to the system, which may run them lower to save power), and the bench's frame meter runs its display link at up to 120 Hz so a device run judges every frame. Low Power Mode caps everything at 60 Hz (iOS), and WebKit drops pages to 30 fps there. | `Web/WebEngine.swift`, `project.yml` | Not measurable on the simulator (no ProMotion display); unit test checks the flag |
| **A tab coming back never waits for its page to repaint**: `_setWaitsForPaintAfterViewDidMoveToWindow:` NO (exists on iOS). | `Web/WebEngine.swift` | Within noise on these pages (select a slept tab, below) |
| **BlockerKit's update timers stop in the background** (iOS `UpdateScheduler` only: they ran while the app stayed alive in the background, e.g. playing audio) and are set again on return. | `Sources/BlockerKit/FilterUpdater.swift` (iOS branch) | Behaviour |
| Bench code only in Debug/Bench builds; Release carries the launch marks (a few lines) and nothing else. | `App/Bench.swift`, `App/BenchScenario.swift` | — |

### Before → after

Launch into a restored 10-tab window (the selected tab a local article), ms after
`willFinishLaunching`, n = 9 per build:

| | Base | Kite | Kite without preconnect |
|---|---|---|---|
| Window visible | 230 [207–276] | 223 [206–248] | 224 [210–226] |
| First frame | 427 [402–479] | 454 [415–483] | 435 [399–446] |
| Web view created / first `load` call | — | 167 / 187 | 174 / 187 |
| First commit | 3,282 [2,938–3,375] | **2,973** [2,534–3,225] | 2,680 [2,653–2,823] |
| First paint (visually non-empty) | 3,286 [2,942–3,375] | **2,976** [2,536–3,232] | 2,689 [2,660–2,824] |
| `didFinish` | 3,297 | **2,995** | 2,697 |

(Commit → paint is ~2.5 s here because WebKit's processes launch on a machine at load
average 200–700; on an idle Mac the Mac app's equivalent is ~250 ms.)

Launch to the start page (no tabs restored), ms after `willFinishLaunching`, n = 9:

| | Base | Kite |
|---|---|---|
| Features installed | 3.5 | 3.0 |
| Engine (ad blocker) started | 40.0 | 37.4 |
| Window visible | 165 [160–166] | **149** [142–151] |
| `viewDidAppear` | 254 [243–271] | **219** [216–225] |
| First frame committed | 301 [286–329] | 291 [288–307] |
| `XCTApplicationLaunchMetric` (process start → responsive, incl. harness) | 3.8 s | 3.4 s |

Page loads (pages delayed 80 ms by the test's server), ms from the action to first paint,
n = 9 per build:

| Action | Base | Kite | Kite without preconnect |
|---|---|---|---|
| New tab, typed address | 1,788 [1,303–2,480] | 1,780 [1,454–2,948] | 1,746 |
| New tab, typed address, field focused 1 s before (spare) | 1,336 [907–1,454] | 1,427 [704–1,650] | 1,127 |
| Typed address, other site, same tab | 2,182 | 2,326 [1,520–2,439] | 2,136 |
| Same-site page | 151 | 141 | 138 |
| Back | 21 | 23 | 27 |
| Reload | 106 | 109 | 120 |
| Select a slept tab | 1,897 [1,773–2,134] | 2,018 [1,914–2,482] | 2,267 |

All within noise: nothing in this round changes how a page itself loads; the new tab's spare
(both builds) is the one large effect.

Memory, 5 tabs (local articles and heavy pages, each shown once), MB of `phys_footprint`,
median of 3 interleaved runs:

| | Base | Kite |
|---|---|---|
| App process, start → loaded | 26.3 → 30.2 | 25.9 → 30.8 |
| Web content (5 processes) | 178.2 | 178.1 |
| GPU / networking processes | 12.4 / 9.2 | 12.7 / 9.2 |
| After a memory warning: web content (live tabs) | 30.4 (1) | 29.9 (1) |
| Tab overview snapshots held (computed, iPhone 17 Pro) | 5 × 12.6 MB, all kept | ≤ 32 MB decoded, rest ~100 KB each on disk |


### Tried, measured, not changed

| Idea | Result |
|---|---|
| **Make the selected tab's web view only after the first frame** (the Mac's biggest launch win: window −85 to −102 ms there) | Restored 10-tab launch, same build with and without it (`KITE_BENCH_NO_DEFERWEBVIEW`), ms after `willFinishLaunching`, n = 4–9: first frame **428 → 318**, but the page's first paint **2,759 → 3,290** (commit 2,753 → 3,281): WebKit starts the page's process only at the first `load`, and starting it ~340 ms later costs more than the frame gains. Dropped: the snapshot cover shows the tab meanwhile. |
| **Memory warning: WebKit's suspension release in hidden tabs first, sleep only if pressure continues** (the Mac's round-3 change: −23 % there) | 5 tabs (article and a heavy page: 10 MB of live JS objects, 80 MB of garbage, four 1024² canvases), web content after the first warning **178.1 → 177.4 MB**: nothing to release. On iOS hidden tabs' processes are suspended (`.suspend`), and WebKit runs that same release (`PrepareToSuspend`) when it suspends a process, also when the app goes to the background. Dropped (and with it the SPI calls, which could resume a process WebKit holds suspended). |
| `-Osize` for BlockerKit and the filter engine too (a command-line `SWIFT_OPTIMIZATION_LEVEL` applies to package targets) | Binary 1,513 → 1,343 KB, but the zipped download only 6,392 → 6,375 KB (−17 KB): machine code compresses well. Not taken: lookups and list conversion are the blocker's hot paths (the Mac keeps them `-O` for that). |
| actool flags for the app icon (`--minimum-deployment-target 18/26`, `--skip-app-store-deployment`, `--standalone-icon-behavior none`, iPhone only) — the Mac's catalog shrank to 0.2 MB with target 26 | Identical 4,859,448-byte catalog every time: for iOS, actool always stores the flattened 1024 px renditions per idiom and appearance (any 958 KB, dark 1,008 KB, tinted 388 KB, × iPhone + iPad). Icon effects (specular, shadow, translucency, glass) change it by ≤ 10 % (flat: 2.50 vs 2.77 MB per device). See Size. |

### Size

Unsigned Release device build (arm64), `scripts/ios-bench-size.sh`:

| | Base | Kite |
|---|---|---|
| `Kite.app` on disk (universal: iPhone + iPad) | 10,236 KB | 10,304 KB |
| Main binary (`__TEXT`) | 1,513 KB (1,280) | 1,581 KB (1,344): +68 KB for this round's code |
| `Assets.car` (universal / thinned for iPhone @3x / iPad @2x) | 4,746 / 2,391 / 2,391 KB | same |
| `Blocker/` (lzma lists, already compressed) | 3,936 KB | same |
| Thinned iPhone app / zipped (≈ download) | 7,864 / 6,392 KB | 7,932 / 6,430 KB |
| Frameworks embedded / static initializers | none (BlockerKit linked statically) / 0 | same |

Where it goes per iPhone: **the icon (2.4 MB) is the largest single item**, then the ad-block
lists (3.9 MB, needed offline) and the binary (1.6 MB). The icon's three flattened 1024 px
appearances (any, dark, tinted) are what iOS 18–25 show; dropping dark + tinted would save
~1.4 MB per device but changes the icon (a design call, not taken here).

For comparison, App Store listings looked up on 2026-12-03 (approximate: they vary by storefront
and version; [Chrome](https://apps.apple.com/app/id535886823),
[Firefox](https://apps.apple.com/app/id989804926), [Brave](https://apps.apple.com/us/app/-/id1052879175)):
Google Chrome ~439 MB, Firefox ~372–388 MB, Brave ~331–349 MB; Safari ships with iOS.
Kite's iPhone download is about **6.4 MB**, **~50× smaller than Brave**.

### WebKit on iOS (27.0), checked

- Every SPI the Mac app's performance work uses exists in iOS WebKit (`KiteTests/PerfSPITests`
  prints the list): `WKContextSetCacheModel` / `GetCacheModel` (the shared pool runs the
  primary-web-browser model, test), `_preconnectToServer:`, `_clearBackForwardCache`,
  `-[WKBackForwardList _clear]`, `_processWillSuspendForTesting:` / `_processDidResumeForTesting`,
  `_setObservedRenderingProgressEvents:`, `_doAfterNextPresentationUpdate:`,
  `_webProcessIdentifier`, `_gpuProcessIdentifier`, `-[WKWebsiteDataStore _networkProcessIdentifier]`,
  `_killWebContentProcess`, `+[WKProcessPool _webContentProcessInfo]`, `_warmInitialProcess`,
  `-[WKWebViewConfiguration _setWaitsForPaintAfterViewDidMoveToWindow:]`, `+[WKPreferences _features]`
  with `PreferPageRenderingUpdatesNear60FPSEnabled`.
- An explicit `about:blank` load (the spare web view) leaves a back item; `-[WKBackForwardList _clear]`
  removes it (test).
- Snapshots from `takeSnapshot` are IOSurface-backed; the simulator doesn't count them in the
  app's `phys_footprint`.

### Launch path audit

- Process start → `willFinishLaunching` can't be measured under XCUITest (~3 s of harness);
  `XCTApplicationLaunchMetric` (process start → first frame, responsive): 3.8 → 3.4 s, n = 9,
  mostly harness.
- `willFinishLaunching` → `didFinishLaunching` 1 ms, `Features.installAll()` 2–3 ms (this
  branch's parts included), **ad blocker start ~34 ms** (of which ~36 ms is WebKit's own first-use set-up, `webKitInitialized`: the blocker's start itself is ~1 ms), window visible ~150 ms,
  first frame ~290 ms (start page). Since round 3 WebKit and the blocker start after the
  start page's first frame, or right after the session is read when a page will load
  ("Launch path now" in Round 3).
- No `+load`, no static initializers (`__mod_init_func` / `__init_offsets`: none), no embedded
  frameworks, no storyboards; the launch screen is a color.
- Restored tabs stay records (no web view) except the selected one.

### Notes and follow-ups

- **Measure on a device.** No Apple account is signed into Xcode here, so no signed device
  build could run. The simulator runs WebKit's processes as Mac processes, so absolute times
  (and the IOSurface accounting) differ; the A/B differences are what this round claims.
- Under the load of this session (other agents building: load average 200–900), a local page
  took 0.8–2 s to load; differences under ~10 % are noise.
- One restored launch per run (the first after another test) restores no tabs (UIKit gives the
  scene a new session); those runs have no page marks, hence n < runs.
- Idle CPU at rest (10 s, n = 3) moved both ways and its spreads overlap: web content 142 → 6 ms
  with a page on screen (ranges 79–155 vs 5–77), app 14 → 41 ms on the start page (probably the
  one-off JPEG encode of the tab that just left; wakeups 35 vs 43). Not claimed either way; worth
  a longer run (`KITE_BENCH_IDLE_SECONDS=60`) on a quiet machine.
- Tab sleep under real pressure (jetsam of the app itself) can't be produced on the simulator.
- (Done in round 3.) **Start-page launch: WebKit's first-use set-up (~36 ms) runs before the first frame** because
  the ad blocker's start touches `WKContentRuleListStore`. A launch to the start page creates no
  web view before its first frame, so starting the blocker right after that frame (and at the
  latest when the first configuration is made) could take ~36 ms off it. Not done: what reads
  the blocker's state early (the start page's privacy report, per-site settings) must then
  wait for it; that belongs with the ad-blocking part. A restored launch pays the set-up for its
  web view anyway.
- Preconnect, back/forward trimming and the jetsam path need real sites and a device to show
  numbers; the simulator's loopback pages have no DNS/TLS and no memory limit.

## Round 3 (2026-12-09): after two rounds of features

Measured on the merged result of the second round of feature work (start page, Settings,
passwords and their iCloud sync, autofill, login sync, tab groups and pinning, private lock,
Help Improve Kite, Spotlight, predictive preloading). Same machine and method as round 1:
Bench builds, interleaved A/B round by round under the same load (other agents were building
and running simulators throughout), median [p25–p75], n. "R1" is round one's last commit
(`8c57d214`), "merged" the feature work as merged (`b35ac345` plus the bench fix below, so its
restored launches measure the same thing), "now" this round.

In short: a launch to the start page draws its first frame **38 ms sooner** than the merged
build (394 → 356 ms after `willFinishLaunching`) and its window 39 ms sooner; WebKit's one-time
set-up no longer runs before the start page's first frame. Restored windows show 17–19 ms
sooner; their first frame is unchanged (the selected page needs WebKit anyway). Against round
one the start page is still **+62 ms** (was +112) and a restored window +55 ms (was +68): the
rest is spread over the richer chrome and start page (no single Kite item over ~8 ms) and
UIKit's own default menu (~18 ms, see "Launch path now"). Memory: +3.5 MB fixed for the new features, nothing more per tab. No repeating timer at
rest; one forgotten 30 s timer fixed. Spotlight re-indexed everything at every launch (fixed).
Preloading works and Efficiency mode loads nothing; on an ordinary 20-step browsing script the
**rate limits**, not the security rules, cost most of the hit rate (5 → 13 of 20 with them
lifted). The download grew from 6.4 to 9.3 MB, all of it feature code and new blocker
lists; nothing debug-only ships. The tab overview's zoom lost 1–2 frames opening and closing
(fixed: none now); scrolling drops none.

### What changed

| Change | Where | Measured effect |
|---|---|---|
| **WebKit starts after the first frame on a start-page launch.** `WebEngine.start()` (the process pool, `WKContentRuleListStore`, the blocker's start) ran in `didFinishLaunching` (~30 ms on the main thread, round 1's follow-up). Now: right after the session is read when the selected tab has a page (its web view is made before the first frame anyway), else in the run-loop turn after the first frame, and in any case before the first configuration or a background list refresh. Once. The process pool is made on first use. | `Web/WebEngine.swift`, `App/SceneDelegate.swift`, `UI/BrowserViewController.swift`, `App/AppDelegate.swift`, `Features/Privacy/BlockerBackgroundUpdates.swift` | Start page: features installed 34.9 → 6.4 ms, window visible **198 → 160**, first frame **394 → 356** (n = 15). `webKitInitialized` now 364 ms (after the frame). Restored: unchanged first frame (WebKit's set-up moved from before the scene to right after the session) |
| **History database opens off the main thread.** The start page's frequently visited sites read `topSitesNow` synchronously on the main queue at its first layout (opening SQLite, ~5–8 ms in the profile). The query now starts on the history queue at launch; the start page takes the warmed result (or waits for that same query). | `Model/HistoryStore.swift`, `Model/BrowserData.swift` | Part of the start-page numbers above (profile: no SQLite open on the main thread before the first frame) |
| **No menu bar is built on iPhone.** `buildMenu(with:)` built Kite's whole menu (~10 ms right after the first frame of every launch) on iPhone too, which has no menu bar (the browser carries the key commands). | `UI/Shared/KeyCommands.swift` | ~10 ms of main thread per iPhone launch (profile) |
| **The favicon store's `URLSession` is made on first use** (it was made at launch, ~2 ms). | `Model/FaviconStore.swift` | Profile |
| **Spotlight: an unchanged list is not indexed again.** The index kept a digest of what it indexed to skip unchanged lists, but used Swift's `Hasher`, which is seeded per process: every launch saw a "changed" list and re-indexed every bookmark and reading list item. Now SHA-256. | `Features/SpotlightIndex.swift` | Re-index at every launch → only when the list changed (unit test with a fixed digest) |
| **Settings: no leftover 30 s timer.** A back swipe started and cancelled ran `viewWillAppear` again and added a second repeating timer (the first one kept firing for the life of the app); the timer now also stops itself once Settings is gone. | `UI/Settings/SettingsViewController.swift` | A repeating wakeup every 30 s after one cancelled swipe → none |
| **iPad tab bar: close and speaker buttons made when first shown.** Every tab cell made two system buttons (with a pointer style, a symbol image each) that only the selected or hovered tab (✕) or a tab playing audio (speaker) ever shows; now they are made in the same pass that first shows them (no pop-in: made in place, then faded in as before), and the ✕ image is shared. | `UI/Pad/PadTabBar.swift` | iPad, 20 restored tabs: tab bar code before the first frame 13 / 14 / 10 / 10 → 9 / 8 / 12 / 8 main-thread samples (1 ms each, Time Profiler, n = 4): ~3 ms |
| **Tab overview: the zoom drops no frames.** Opening and closing faded the overview's grid, bars and background, and the browser's bars, to alpha 0 inside the animation. A view crossing UIKit's "hidden" line (alpha < 0.01) inside an animation makes UIKit walk its subtree and start every view's own show/hide animation (the glass bars, the cards): 20–40 ms of main thread in the zoom's first frame. They now fade to 1.1 % (invisible) and come back from there. | `UI/Shared/TabOverviewController.swift` | 30 tabs: opening 1.5 → **0** late frames, longest frame 63 → **22** ms; closing 2 → **0**, 66 → **17** ms (n = 12) |
| **Bench: restored launches always restore.** UIKit sometimes starts with no saved scene (the system drops a scene state after rapid kills); the bench then seeded no session, the app opened the start page, and the test waited 60 s for a page that never loaded (3 of 9 launches in a loop; whole A/B rounds timed out). The new window now gets the seeded session. | `App/Bench.swift`, 1 line in `App/SceneDelegate.swift` | Restored-launch A/B: 0 time-outs in 90 launches |
| **Debug: a stall watchdog in the launch log.** With `KITE_LAUNCH_LOG=1` (not in bench runs), a background thread pings the main thread every second for the first 60 s and logs `KITE_LAUNCH stallStart` / `stall <ms>` when an answer takes over 2 s, so a script can `sample` the process while it hangs. Launch marks are flushed at once. | `App/AppDelegate.swift` | Debug only |
| Launch marks `sessionRestored`, `chromeInstalled`, `browserViewLoaded`; bench builds time each feature's `install()` (`cost.install.<n>`, FeatureList order). | `App/*`, `KitePerfTests` | — |

### Before → after

**Launch** (iPhone 17 Pro simulator, ms after `willFinishLaunching`, n = 15 per build, 3
interleaved rounds; R1 from the same kind of A/B against the merged build):

| | R1 | merged | now |
|---|---|---|---|
| Start page: features installed | 3.2 | 34.9 [35–37] | **6.4** [6–7] |
| Start page: window visible | 149 [134–166] | 198 [191–200] | **160** [158–185] |
| Start page: view did appear | 216 | 342 [328–377] | **305** [291–347] |
| Start page: first frame | 294 [271–321] | 394 [386–432] | **356** [349–383] |
| Restored 10 tabs: window visible | 219 | 265 [236–280] | **247** [221–251] |
| Restored 10 tabs: first frame | 443 [415–477] | 501 [486–514] | 498 [462–531] |
| Restored 10 tabs: first paint | 2,761 | 2,947 [2,678–3,054] | 2,637 [2,567–2,857] (noise: same path) |
| 5 groups × 20 tabs: window visible | — | 240 [236–269] | **223** [221–227] |
| 5 groups × 20 tabs: first frame | — | 512 [507–536] | 510 [498–538] |

**Memory** (`phys_footprint`, 10 tabs of local pages, R1 vs now, n = 3, interleaved):

| | R1 | now |
|---|---|---|
| App, start page | 26.5 MB | 30.0 MB |
| App, 10 tabs loaded | 36.9 MB | 40.5 MB |
| App, after a memory warning | 35.7 MB | 39.3 MB |
| Web content, 10 tabs | 954 MB | 963 MB |
| Web content after the warning (1 live tab) | 102.6 MB | 103.1 MB |

The app's +3.5 MB is the same at every step (start page, 10 tabs, after warnings): the new
features' fixed cost, nothing retained per tab (10 tabs add 10.4 MB in R1, 10.5 MB now).
Web content +1 MB per process: the new page scripts (passwords, autofill). A new unit test
(`RetentionTests`) closes 6 tabs, with and without a sign-in form, and checks that the tabs and
their web views are freed (they are).

**Idle** (10 s at rest, R1 vs now, n = 3): app with a page on screen 31.6 → 30.5 ms CPU, 49 →
49 wakeups; start page 3.7 → 7.2 ms, 14 → 15 wakeups; web content with a page 97 → 113
wakeups (the password script's form checks back off and stop ~20 s after a load: 7 timers in
all, not a repeating one). Sampled with `sample` (Debug build, 10 s, `IdleUITests` holding each
state): start page main thread waiting in 7,424 of 7,425 samples; a page with its link's
context menu open 7,507 of 7,510.

### Idle: the timers judged

| Timer | Verdict |
|---|---|
| Settings' 30 s ticker | Only while Settings is on screen (it refreshes "last synced" times). Fixed: a cancelled back swipe left a second one running forever. |
| BlockerBridge 0.05 s probe | Debug builds only, and stops once the blocker has settled. Not in Release. |
| Preloader 0.5 s sweep | Performance mode only (off by default), and only while a link or new-tab page is held hidden. Then it wakes the app twice a second for as long as that page stays held (a page read for minutes keeps it). Proposed, not built (it is the preloading part's): sweep on the events that make a page stale (tab selection, the base tab's commit, the window leaving the screen, the app going to the background) and drop the timer. |
| ImproveKite hourly timer | Starts 90 s after launch and only when Help Improve Kite is on. |
| Long-press menu "never idle" | Settled by sampling: on a page, the link menu's app is idle. A start-page tile's menu shows a **live web preview** (`StartPagePreviewController`): its web content process commits layer trees (`RemoteLayerTreeDrawingAreaProxy::commitLayerTree`) and the app commits them (2.7 % of main-thread samples, 3.3 % CPU). No Kite code animates; it is the previewed page rendering. |

### Preloading, end to end (Performance mode)

`PreloadScriptTests`: a 20-step script on two local sites (a news site on 127.0.0.1, a forum
on localhost, every response 150 ms late): 5 typed addresses, 2 typed searches, 13 links
tapped after reading 1.5 s (the press 100 ms before the click, as `LinkPreload` does). A step
is a hit when the tab shows the hidden page.

| | Performance | Performance, rate limits lifted | Efficiency (default) |
|---|---|---|---|
| Typed addresses shown preloaded | 3 of 5 (38 ms vs 922 cold) | **5 of 5** (36 ms) | 0 of 5 (277 ms) |
| Links shown preloaded | 2 of 13 | **7 of 13** (27 ms vs 209 cold) | 0 of 13 (207 ms) |
| Searches with the results page ready | 0 of 2 | 1 of 2 | 0 of 2 |
| Requests to the servers for 18 pages opened | 22 | 32 | **18** (+1 Back), no hidden page |

Commit-to-shown, preloaded vs cold (`PredictPreloadTests`): **18 ms vs 313 ms** median (n = 5).

What the misses are: 5 of the 13 links have a query (`/forum/item?id=1`, `?story=2`): the
security rule gives them a connection only, in every run. The other 6 misses in the
Performance run were links the rules allow but nothing started: the per-site limit (12 starts
a minute) was used up, mostly by the typed predictions for the same site. With the limits
lifted all 6 hit (and the typed ones too), for 10 more requests.

So on ordinary same-site browsing the **rate limits cost most of the hit rate, not the security
rules**. Proposed (not built): count a start against the per-site limit only when it sends a
request (a typing prediction replaced before its request goes, or a page already loaded for the
same URL, should not count), and give same-site links from the page on screen their own small
allowance (they are already capped by the 3-page budget and the visible-link picks). The query
rule stays: a same-site link with a query can change something on the server.

One more thing seen: a press-started page adopted while still loading took 672 and 720 ms to
show in two runs (step 3), against ~205 ms cold; the same kind of hit elsewhere took 120–127 ms.
Worth a look by the preloading part.

Efficiency mode: no hidden page, no request but the pages opened, no link script injected.

### The 2-minute stall after launch

**Not reproduced** in 34 launches watched with the new stall watchdog (Debug build, launch log
on): 26 on the iPad (each watched until 4 s after its first frame; first frame 265 ms
[257–504] after `willFinishLaunching`, the largest gap between two marks 110 ms) and 8 on the
iPhone (each watched for 45 s). None of the ~250 bench launches of this round stalled either
(a stall would have hit the test's 60 s timeout; the only time-outs were the forgotten scene
above, fixed). The watchdog stays in Debug builds: run with `KITE_LAUNCH_LOG=1` and a stall
prints `KITE_LAUNCH stallStart` while it lasts (time to `sample` the process) and
`KITE_LAUNCH stall <ms>` when it ends.

### Scrolling and animations

Instruments' Animation Hitches does not run on the simulator ("Hitches is not supported on this
platform"), so the new `scroll` bench scenario counts frames with a display link: a frame more
than half a frame late is a hitch (Apple's definition). 30 restored tabs, iPhone 17 Pro
simulator (60 Hz), median [p25–p75], n = 12 (4 for the scrolls):

| | merged | before the fix | now |
|---|---|---|---|
| Long page scrolled down and up (481 frames) | 0 hitches | 0 | **0** |
| Tab overview scrolled (255 frames) | 0 hitches | 0 | **0** |
| Tab overview opens (zoom from the page): late frames, longest frame | 1, 55 ms [49–64] | 1.5, 63 ms [54–65] | **0, 22 ms** [19–27] |
| Tab overview closes: late frames, longest frame | 2, 67 ms [63–70] | 2, 66 ms [57–69] | **0, 17 ms** [17–17] |

The zoom's hitch was not new in this round (merged and this round's first changes are within
noise of each other); the profile put it in UIKit's visibility handling, started by Kite's
fade (see "What changed"). Scrolling is clean at 60 Hz here; 120 Hz (8.3 ms frames) needs a
ProMotion device.

### Size

Unsigned Release device build (arm64), `scripts/ios-bench-size.sh`, R1 vs now:

| | R1 | now |
|---|---|---|
| `Kite.app` on disk (universal) | 10,304 KB | 15,208 KB |
| Main binary (`__TEXT`) | 1,581 KB (1,344) | 5,060 KB (4,448) |
| `Assets.car` (universal / thinned for iPhone) | 4,746 / 2,391 KB | same |
| `Blocker/` (lzma lists) | 3,936 KB | 4,932 KB |
| Thinned iPhone app / zipped (≈ download) | 7,932 / 6,430 KB | 12,836 / **9,324 KB** |
| Frameworks embedded / static initializers | none / 0 | same |

The binary's code by module (`__text` of the object files): the app 2,321 KB (largest: tab
overview 77 KB, preloader 75, tab store 69, iPad sidebar 63, start page 57, passwords 55,
downloads 53, autofill 53), BlockerKit 1,106 KB, LoginSyncKit (iCloud sync) 604 KB, public
suffix list 20 KB. Zipped, the binary is 2.3 MB of the 9.3. The lists grew by 1 MB: a new CNAME
list (909 KB) and uBlock scriptlets (37 KB). Release is already `-Osize`, whole-module, thin LTO,
dead-stripped and stripped; the size is feature code and data, nothing to win without
removing features. Still ~35× smaller than Brave.

No debug-only code in Release: `strings` finds none of `KITE_BENCH`, `KITE_LAUNCH_LOG`,
`BenchScenario`, `UITestSupport`, `KiteTestURLs`, `skipLoadForTesting`, `watchForStalls`,
`seedNewScene`, `KITE_MEASURE` (the binary is stripped: `nm` lists only its 2,096 imports).
One test hook is compiled in: `FeatureSupport.lastErrorForTesting` (a tab's last load error,
kept for a unit test; a few bytes per tab).

### Launch path now (profile)

Start page on the iPhone, main thread from `willFinishLaunching` to the first frame (~350 ms
in a profiled launch; Time Profiler, Bench build):

- Before the scene: UIKit builds its default main menu even on an iPhone
  (`_immediatelyUpdateSerializableKeyCommands`, ~18 ms, most of it Swift conformance scans).
  It carries the system's ⌘C / ⌘V / ⌘Z for hardware keyboards; not touched.
- Features installed: 6 ms (was 35: WebKit's set-up no longer in it).
- The scene: session read, chrome built (~24 ms: the bars' glass, symbols, the address field's
  first `UITextField` ~8 ms, as in round one), start page (~5 ms of it the diffable data
  source's first bridging of its item type).
- WebKit (`WKContentRuleListStore`, process pool, the blocker's start): in the run-loop turn
  after the first frame, ~30 ms.

A restored window starts WebKit right after the session is read (its selected tab's web view
comes before the first frame). On the iPad, UIKit's menu bar update (~34 ms, the menu bar is
real there) and focus set-up (~24 ms) are the largest items; the tab bar of 20 tabs ~9 ms.

### Tried, measured, not changed

| Idea | Result |
|---|---|
| Lazy address field on iPhone (the first `UITextField` costs ~8 ms: TextKit set-up) | Round one made one at launch too; not new, and the field is what the pill shows when tapped. Kept. |
| The start page's diffable data source with an `NSObject` item (bridging Swift `Item` values costs a one-off conformance scan, ~5 ms per launch) | Below the A/B's noise; not changed. |
| Skip UIKit's default main menu on iPhone (~18 ms in `_immediatelyUpdateSerializableKeyCommands` before the scene connects) | It carries the system's ⌘C / ⌘V / ⌘Z for hardware keyboards; not touched. |
| Free a closed tab's `WKUserContentController` | Tabs and web views are freed; their content controllers outlive them (WebKit keeps them while any script message handler is registered; a plain web view's goes at once). Removing the handlers frees one with only Kite's handlers, but not one made by `makeConfiguration` (the shared process pool with Safari's cache model): left to WebKit, worth a check on a device. |

### Found, not part of this round

- **Tabs can be lost when UIKit forgets the scene session.** Each window's tabs are saved under
  its scene's persistent identifier. When iOS starts the app with no saved scene (seen here in
  1 of 3 relaunches after rapid kills; also when the user closes the window in the app switcher,
  after which `didDiscardSceneSessions` deletes the file), the new window opens empty and the
  saved tabs stay on disk unused. `SessionStore`'s own comment promises the fallback ("or, new
  scene, a copy of the most recent window's when it is the app's first window after launch"),
  but it was never written. Needs checking on a device, by hand: swipe Kite away in the app
  switcher, reopen.

## App side (2026-12-10): address-bar ranking, warm-up, session writes

The Mac's "App side" round ([performance.md](performance.md#app-side-session-file-address-bar-ranking-and-warm-up-2026-12-09)),
ported where it applies. Tests: `KiteTests/SuggestionPicksTests`, `AddressBarPicksTests`, `SessionStoreTests`
(14 new; the whole `KiteTests` suite 352, 2 skipped as before). Timings are debug builds in the Simulator on
the M1 Pro, with other agents building: only the order of magnitude is meant.

| Change | Where | Measured |
|---|---|---|
| **Rows ordered by past picks.** Within each kind (open tabs, bookmarks, history, reading list), rows opened before after the same typed prefix come first, most picked first; fewer than 0.3 decayed picks move nothing. The statistics are the typing predictor's (`SearchPredictorStats`, the Mac's file, already filled on iOS by `AddressBarPrediction`; counted and saved there as on the Mac), read only, through `SearchPredictor.pickStats(in:)`: Performance only, never private windows. A port, not the Mac's `SuggestionRanking.swift`: iOS already had bookmark rows (Safari's sections, scored), so only the pick lookup carries over. | `Model/SuggestionPicks.swift`, `Model/SuggestionEngine.swift` | Per keystroke on the main thread: one hash when nothing was picked after the prefix (**~1 µs**); otherwise ~130 µs for 35 open-tab and saved rows. History rows' picks are looked up on the history queue, in the search's completion |
| **The picked page as Top Hit.** A page picked ≥ 1.5 times (decayed) after the prefix whose address starts with the text is the Top Hit itself (before: always the site's root), and the iPhone field completes it to its full address (`PhoneAddressPill.completion(…page:)`). "Switch to Tab" picks rank the tab row only. | `SuggestionEngine.topHit`, `UI/Phone/PhoneAddressPill.swift`, `PhoneChrome.swift`, `App/Extensions.swift` (`Suggestion.picks`) | — |
| **Bookmark matching from an index.** `BookmarkStore.search` (every keystroke, main thread) parsed and lowercased every bookmark's URL again; it now matches lowercased titles and addresses made on the first search after a change. Same results. | `Model/BookmarkStore.swift` | 1,000 bookmarks: **1.2 ms vs 2.6 ms** per keystroke (debug) |
| **Search connections warmed at focus.** When an address field (either chrome's, `addressField`) takes focus: the predictor's statistics load (first rows ranked by them), and where `Predict.allowed` and not private, the search engine's origin is preconnected (`Preconnect`, once per origin per 30 s) and, with suggestions on, an empty-query HEAD goes to the suggestion endpoint on the suggestions' own `URLSession` (1 s timeout, ≤ 1 per 30 s). Nothing typed is sent. Watched through the text field's notification: no chrome hooks. Before, iOS preconnected the engine only from the second typed character. | `SuggestionEngine.barOpened`, `installWarmUp` | Not measured (needs real network); expected one handshake off the first suggestions |
| **Session: identical content not rewritten.** The writer keeps the SHA-256 of each file's last plist (encoding the same record gives the same bytes) and skips the write when the file still exists. | `Model/SessionStore.swift` (`Writer`) | e.g. `sceneDidEnterBackground` after nothing changed: no write |
| **Session: only changes in the file schedule a save.** Favicons, snapshots, blocked counts and private tabs' changes scheduled one before (none is in the file); a background tab's title ("Inbox (3)") schedules none now (written with the next save or when the window leaves the screen); the selected tab's title saves within 10 s. | `Model/TabStore.swift` `emit` | — |
| **Session: changes no longer postpone the save.** Each change cancelled and re-armed the 1 s save, so a title ticking faster than that postponed it until the window left the screen. Now a save already due sooner covers the change; a later one is brought forward. | `SessionStore.save` | Unit test: written ~1 s after the first of five changes 0.4 s apart |

**Not done: compressing the session file.** Measured with real `WKWebView` interaction states (local pages, five
back items each, Simulator): ~3.7 KB per tab; a 12-tab window 47.6 KB, LZFSE 9.2 KB (5.2×), compress 0.4 ms,
decompress 0.08 ms; the atomic write 0.37 ms plain vs 0.25 ms compressed. The Mac's file is 2 MB for 26 tabs; on iOS
the gain is a fraction of a millisecond per write on the utility queue, against a format older builds can't read
(a downgrade would open empty and then overwrite the tabs). The format is unchanged, so every existing file loads as
before (tests: a file in the first builds' shape, one with today's keys, one with keys from a newer build, and an XML
plist round trip). Writing was already off the main thread (encoding included); the record is built on the main
thread as before.
## Round 4 (2026-12-10): the Mac's tab unloading policy, explicit page close, engine checks

Ports of the Mac's 2026-12-09/10 work (performance.md "Tab unloading policy", "WebKit engine settings").
HTTPS-First and advanced tracking protection: privacy-protections.md, "iOS".

| Change | Where | Measured / verified |
|---|---|---|
| **A memory warning sleeps one hidden tab, not all.** The caches go first (back/forward caches, spare web view, URL cache, decoded snapshots, preloads, as before); then one hidden tab sleeps: not protected, hidden for 5 foreground minutes or more, the least recently used first (soft-protected tabs after every other one). UIKit's warning and the pressure source's count as one event (2 s), as before. A **critical** level (pressure source) starts an episode: one more tab every 5 s (timer tolerance 1 s) while the level stays critical (the kernel's `kern.memorystatus_vm_pressure_level` when readable, else the source's last level, which now also reports `.normal`), at most half of the hidden live tabs. The timer exists only during an episode. "Never" (Sleep Inactive Tabs) keeps every tab under pressure too. Before: every hidden tab slept at the first warning, also one left seconds ago. iOS still reclaims suspended web content processes itself when it must (the jetsam path, unchanged: the tab becomes a record). | `Web/TabLifecycle.swift` | Unit tests (`TabUnloadingTests`, `TabLifecycleTests.testMemoryWarningSleepsOneHiddenTab`) |
| **Protections** (`TabLifecycle.protection`, the Mac's rules). *Hard* (never slept): on screen, playing sound, camera or microphone, **picture in picture** (WebKit's `_webView:hasVideoInPictureInPictureDidChange:`, also `_allMediaPresentationsClosed`). *Soft* (never by the clock, last under pressure): **typed into** (the Mac's autofill loader already posted `{t:'edit'}` on iOS, unanswered; now handled: one trusted `input` listener per document, no new script; cleared at the next commit or same-document URL change; a tab slept with typed text stays protected when it comes back), **PDF** (main-frame MIME type), **sound in the last minute**, **still loading** (at most 2 min). Tab groups leaving the screen keep hard-protected tabs (PiP added). | `Web/TabLifecycle.swift`, `Model/Tab.swift`, `Web/TabWebDelegate.swift`, `Autofill/AutofillManager.swift` | Unit tests |
| **No one-second timer loop for an overdue protected tab.** A hidden tab past its sleep time but protected (playing audio, now also typed text) made the one-shot timer fire every second (interval clamped to 1 s, 5 s tolerance) for as long as it stayed so. Now it is looked at again after 120 s. | `Web/TabLifecycle.swift` `nextDue` | Unit test (`testProactiveSleepSkipsProtectedTabs`) |
| **Pages closed explicitly** (`-[WKWebView _close]`) when a tab sleeps or closes, a preloaded page is dropped (it sleeps its host tab) and the spare web view goes: the web content process exits even if something still holds the web view. Next main-queue turn; skipped in element fullscreen and with picture in picture / video fullscreen open. Slept and closed tabs come back from their record in a new web view. | `WebKitPrivate.closePage` (`Web/WebEngine.swift`), `Tab.sleep`, `WebEngine.dropSpareWebView` | Unit test: a held web view is `_isClosed` after its tab sleeps |
| **Scroll position and typed text come back** after a sleep (WebKit's `interactionState`, taken when the tab sleeps; WebKit saves the page's state when it leaves the screen). No code change needed beyond the protection; now covered by a test. | `Model/Tab.swift` | Unit test: a page scrolled to 1500 with text in its field is slept and shown again: `scrollY` 1500, the text back |

Not done:
- **Speculation rules** (`SpeculationRulesPrefetchEnabled`, on on the Mac): the flag exists in the iOS 27.2 WebKit,
  but not turned on. On a touch screen there is no hover, so "moderate" rules never fire and "conservative" ones
  gain only the touch-down-to-tap time, while "eager" / "immediate" rules fetch pages over cellular data that may
  never be opened, with no Low Data Mode check of Kite's around them. Unmeasured gain against a data cost: left
  off until it can be measured on a device.
- **Adaptive frame rate**: Mac-only. iOS check: `PreferPageRenderingUpdatesNear60FPSEnabled` is **off** in every
  tab's configuration (`WebFeatureFlags.defaults`, unit test `testPagesRenderAtDisplayRate`), so WebKit uses the
  display's maximum rate; `CADisableMinimumFrameDurationOnPhone` is `true` in the built app's Info.plist; the app's
  only display link (bench) asks for 80 to 120 Hz; no animation asks for 60 fps (`.preferredFramesPerSecond60`) or
  sets a low frame-rate range. No concrete cause of 60 Hz rendering found in the code. Things that cap an iPhone at
  60 Hz outside the app: Low Power Mode (and WebKit then renders pages at 30 fps), Settings ▸ Accessibility ▸
  Motion ▸ Limit Frame Rate. Unverified on a device (the simulator runs at 60 Hz).

Effect on `scripts/ios-bench-memory.sh`: its "warning" and "secondWarning" samples now show the caches released
and at most one tab slept (its tabs are hidden for less than 5 minutes, so usually none); the "slept" sample is
unchanged.

## Method

All tools run through the test runner (no simulator driving) and hold a build slot
(`scripts/build-slot.sh`).

| Tool | What it does |
|---|---|
| `scripts/ios-bench-launch.sh [--loads]` | Builds the `KitePerf` scheme (configuration **Bench** = Release flags + the `KITE_BENCH` hooks) and runs `KitePerfTests`: launch to the start page, launch into a restored 10-tab window and into 5 groups × 20 tabs, `XCTApplicationLaunchMetric`; `--loads`: page loads; `KITE_PERF_TESTS=testScroll`: frames while things move. Prints median [p25–p75] n per build |
| `scripts/ios-bench-memory.sh` | Same runner: memory with N tabs (`KITE_PERF_TABS`, default 5) through load / memory warning / second warning / sleep, idle CPU and wakeups, `XCTMemoryMetric` + `XCTCPUMetric` of a launch |
| `scripts/ios-bench-size.sh [--variant NAME 'SETTING=value']` | Unsigned Release device build (`CODE_SIGNING_ALLOWED=NO`): `.app`, binary, `__TEXT`, asset catalog (and thinned for iPhone @3x / iPad @2x with `assetutil`), `Resources/Blocker`, thinned iPhone app zipped (≈ download), frameworks, static initializers |
| A/B | `KITE_PERF_SAVE=<label>` keeps a build's products; `KITE_PERF_BUILDS="a=…/Products;b=…/Products" KITE_PERF_ROUNDS=3` runs them interleaved round by round and pools the raw values (`scripts/ios-bench-summary.py`) |
| `KiteTests/PerformanceTests.swift` | Unit tests: the WebKit SPI inventory on iOS (prints `KITE_SPI YES/no …`, fails if one Kite uses is gone), cache model, 120 Hz flag, snapshot store, spare back item, lifecycle timer, staged memory warning, jetsam path, preconnect |

Pieces:

- `iOS/Kite/App/Bench.swift`: inert unless `KITE_BENCH=1`; the marks and results go to
  `KITE_BENCH_LOG` (the simulator shares the Mac's file system). Launch marks
  (`Launch.mark`, in every build) are ms since the kernel created the process.
  **XCUITest holds a launched process ~3 s before `main`** on the simulator, so marks are
  also reported relative to `willFinishLaunching` (`launch.*.rel.*`), and the end-to-end
  number is `XCTApplicationLaunchMetric`'s. `KITE_BENCH_SESSION` writes a saved window
  (UIKit keeps the scene session between the test's launches), so a launch restores it
  through the normal path. Bench-only A/B switches: `KITE_BENCH_NO_<NAME>=1`
  (`Bench.off`), e.g. `NO_DEFERWEBVIEW`, `NO_COVER`.
- `iOS/Kite/App/BenchScenario.swift` (Debug and Bench builds only): `loads`, `memory`,
  `idle`, `scroll`, run in the app after the first frame and after the blocker is ready.
  `scroll` (`KitePerfTests.testScroll`, `KITE_PERF_TESTS=testScroll`) counts late frames with
  a display link while a page and the tab overview scroll and the overview opens and closes:
  Instruments' Animation Hitches does not run on the simulator ("Hitches is not supported on
  this platform"). The simulator's display runs at 60 Hz.
- Profiles: `xcrun xctrace record --template 'Time Profiler' --device <simulator> --launch --
  <Bench Kite.app>` with `--env KITE_BENCH=1 --env KITE_BENCH_LOG=…`, then
  `xctrace symbolicate --dsym <Kite.app.dSYM>` and `xctrace export` of the `time-profile`
  table; the bench log's marks bound the launch window.
- Memory of WebKit's processes: `-[WKWebView _webProcessIdentifier]`,
  `_gpuProcessIdentifier`, `-[WKWebsiteDataStore _networkProcessIdentifier]`, then
  `proc_pid_rusage` (`phys_footprint`, CPU, wakeups). On the simulator these are the Mac's
  processes of the same user, so the app can read them; on a device the sandbox allows only
  the app's own.
- Pages: `KitePerfTests/PageServer.swift`, an HTTP server in the test runner (Network
  framework) on 127.0.0.1; `127.0.0.1` and `localhost` are two sites (cross-site loads swap
  processes). Every response is delayed 80 ms. **Other `*.localhost` names take ~6 s to
  resolve in the simulator** (found in the first baseline: every load to `n1.localhost`
  committed 6.5 s late); don't use them.
- The first launch on a fresh simulator compiles the ad-block lists in the app (seconds);
  every measured run comes after a warm-up launch that waited for `blockerReady`.
