# Predictive preloading on iPhone and iPad (as built)

The iOS side of "Performance mode" (docs/predictive-preload.md is the spec and the Mac's
record). In Efficiency nothing here runs; in Performance the app loads, in hidden web views,
the page the user is about to open, and the tab takes that web view over when they open it.

Code: `iOS/Kite/Predict/` (`Predict`, `Preloader`, `PreloaderGuard`, `AddressBarPrediction`,
`LinkPreload` with `LinkRanking`, `SharedPredictSupport`, `PredictFeature`), plus the Mac's own
predictor files compiled into the iOS target (below). Tests: `iOS/KiteTests/Predict*.swift`.

## What decides

1. **Typing** (address field, both chromes). Every answer of `DataSources.suggestions`
   becomes the Mac's row list (`AddressBarPrediction.rows`: the typed address or search,
   open tabs, the Top Hit, history, bookmarks and reading list as history rows with their
   visit counts, the engine's suggestions as search rows) and goes to the Mac's
   `SearchPredictor`, unchanged: the fixed rules first (a history hit the text prefixes, at
   least 2 characters, at least 3 visits: load it; else text that is no address, at least 3
   characters: load its search results page), then Net A once its gate opens (at least 30
   commits scored, the net's recent top-1 at least the rules'). Return or a picked row
   (`BrowserViewController.navigate`) is the commit; the field ending without one is the
   close; marked text (an input method) is not typing.
2. **The new tab page**: `NewTabPredictor` (the Mac's counts by hour, no net) loads what is
   usually opened from a new tab at this time of day. No Net D, no slot allocator.
3. **Links** (`LinkPreload`'s page script, Kite's content world, main frame):
   - a finger (or the pointer's button) goes down on a link: it loads hidden at once; the
     tap ~100 ms later takes it over. A touch that becomes a scroll (`pointercancel`) drops it.
   - iPad with a trackpad or mouse: the pointer rests 65 ms on a link that cannot be an
     action (the Mac's hover rule, no pointer net).
   - a search results page's first result and a "next page" link, once on screen (the Mac's).
   - **links on screen**: 300 ms after scrolling stopped, the best one or two by
     `LinkRanking` (below) load hidden; the next four only get their connection opened.

   **Which links may load at all** (`Preloader.linkLoads`, every kind above). A hidden load is
   started by Kite, not by the page: it carries the user's cookies, SameSite=Strict ones too,
   and no cross-site Referer, and the page it loads runs as a first party for up to 60 s. A
   page that could choose what loads hidden on another site would have a request forgery that
   SameSite no longer stops. So:
   - a link on the page's own site without a query loads (an article, a section);
   - a link to another site without a query loads only from the results page of one of Kite's
     own engines or search keywords (`isSearchResults`: their host and path over https, with a
     query; no "the path says search" guess, any site can say that);
   - the next page also on the same path of the same site with another query (`?page=2`, an
     engine's next results page), never another path with a query;
   - anything else (another site with a query, another site from an ordinary page, the own
     site with a query) only gets its connection opened (`Preconnect.hint`). That holds for a
     pressed link too: a touch that turns into a scroll must not send a request the user never
     meant to send. A result with a query on a real results page (a video's `watch?v=`) opens
     its connection and loads at the tap as usual.
   - every hidden load sends `Sec-Purpose: prefetch;prerender` (what Chrome sends), so a site
     can tell a speculative load apart; redirects of it follow without the header.

The mouse nets (B, C) are not on iOS; Net A is the Mac's, file for file, so phone and Mac
nets can be averaged.

## The Mac's files in the iOS app

`iOS/project.yml` compiles `Sources/Kite/Predict/{TinyNet, Trainer, SampleStore,
SearchPredictor, SearchPredictorFeatures, SearchPredictorFiles, SearchPredictorNet,
SearchPredictorPretrain, SearchPredictorStats, NewTabPredictor}.swift` into the iOS target.
The only change to them: four `#if os(macOS)` spots in `SearchPredictor.swift` (AppKit
import, the field editor's marked text, the system idle time, hidden agent windows). What
they reach is supplied by small iOS types with the Mac's names (`Predict`, `BrowserModel` =
`TabStore`, `NavJournal`, `NextSiteNet`, `AgentHeadless`, `URLFixup`, `URLDisplay`,
`SearchKeywords`) and a Mac-shaped row (`PredictRow`, named `Suggestion` only inside the
shared files). So the iOS app uses the same features (29), shape (29 → 32 → 16 → 1),
listwise loss, Platt calibration, gate, training schedule (3 s after the 5th new commit,
never regressing, the first one pretrained from history), file names (`salt`,
`search.stats`, `search-v2.samples`, `search.net`, `newtab` in Application Support/Predict)
and file format.

Checked (`PredictNetTests.testNetFilesAreInterchangeableWithTheMac`): an untrained net is
written byte for byte as the Mac writes it, and a net trained and written by the Mac's build
loads on iOS and predicts the same (Measurements).

## The engine (`Preloader`)

A hidden page is a real `Tab` without a store, so the tab's own policy path applies (ad
blocker, Link Tracking Protection, content rules, per-site preferences), in a web view of
the page area's size that is in no window, muted, media suspended, with
`inactiveSchedulingPolicy = .none` (WebKit would otherwise suspend a web view out of the
window). Its commit and finish hooks are held back: no history visit, no snapshot, no
session entry, no feature hook until a tab adopts it.

**Adoption.** `Tab.load` (typed, a row, the new tab page) asks `Preloader.adopt` first; a
tap on a link reaches `TabWebDelegate`'s policy, which cancels the navigation and swaps the
web view. (1) A new tab simply takes the hidden web view. (2) A tab showing a page takes it
only if the hidden web view was given that tab's back/forward list before it loaded (WebKit
SPI `_sessionState` / `_restoreSessionState:andNavigate:`, present on iOS) and the tab has
not navigated since, so Back goes to the page it showed. `Tab.takeOver` installs the tab's
delegates and observers, then the held-back hooks run (history records the visit), saved
passwords may fill again (`PasswordManager.webViewDidAdopt`, the script's `reinit`), pop-up
blocking and scheduling go back to normal. A page that already painted shows at once
(`PageCover` knows it painted); one that has not keeps the previous page on screen, inert,
until it paints (at most 3 s), as WebKit does inside one web view: no blank flash.

**The hard rules** (docs/predictive-preload.md), as on iOS:

| Rule | iOS |
|---|---|
| 1 `Predict.allowed` | false in Efficiency, Low Power Mode, thermal state serious or critical, 60 s after a memory warning, Low Data Mode (`NWPath.isConstrained`), the app in the background, benchmarks. Watched (path monitor, notifications) only in Performance; when it turns false everything hidden goes at once. |
| expensive network | cellular or a hotspot (`isExpensive`): only the first typing guess and a pressed link load; the rest only open their connection; turning expensive drops the others. |
| 2 private | never for a window in private mode or a private tab. |
| 4 safe URLs | `Preloader.isSafeToPreload`, the Mac's words; also for every redirect and script navigation of a hidden page (`isSafeNavigation`). |
| 5 never reaches the user | `PreloaderGuard` (UI delegate) drops the page on alert, confirm, prompt, beforeunload, window.open, window.close, camera/microphone/location/notification/display/storage access, passkeys, print, fullscreen, picture in picture; `TabWebDelegate` drops it on HTTP sign-in, downloads, external-app URLs, failed loads and a crashed web content process. |
| 6 not in history | held-back hooks, no store. |
| 7 budget | below. |
| 8 rate | 60 hidden loads a minute, of them 20 search results pages and 12 per site; pressed links and links on screen are loads like any other. |
| 9 memory | `TabLifecycle.handleMemoryWarning` drops everything and closes the gate for 60 s. |
| 10 forget | `PredictFeature.forget()` empties the folder, the counters and every part's memory. |
| 11 Efficiency | no file, timer, monitor or page script; switching to Efficiency removes the link script from open pages and stops its listeners. |

**Budget.** Hidden pages at once: 3 with 8 GB of memory or more, 2 with 6 GB, 1 below. A
hidden page is a web content process of its own (50 to 200 MB on real sites) and iOS ends
background apps, then this one, when memory runs short; on a 4 GB iPhone one hidden page
next to the tab on screen is what fits without pushing other apps out. Before each hidden
load the app also needs 200 MB of headroom before its own limit
(`os_proc_available_memory`). When the budget is full a pressed link pushes out anything
but another press, typing pushes out links and the new tab page's guess (never a better
guess of its own list), the other kinds only each other.

**Lifetimes.** The Mac's table: typing guesses go at once when the list no longer has
them, 1 s after the bar opened something else, 12 s after it closed; a pressed link 3 s
without its tap; a hovered link 12 s after the pointer left; links on screen at once when
they leave the screen, their page navigates or the tab is no longer the one shown; the new
tab page's guess when that page is left; anything 60 s after it was last needed.

## Traces of pages never opened (`PreloadTraces`)

A hidden page that is dropped without being opened has still talked to its site: cookies, cache
and storage of a site that is in no history. When such a page goes, its site (the host asked for
and the one it ended on) is noted; 10 s after the last such drop the website data of every noted
site is removed (`WKWebsiteDataStore.removeData(ofTypes:for:)` on the records whose name, the
registrable domain, is that host or a parent of it), except a site the user has: in History, open
in a tab, or held by another hidden page. Until then the noted sites are kept in the Predict folder
as salted hashes (`traces`, with its own `traces.salt`), so a run that ends first is cleaned up by
"Forget What Kite Learned" (`PredictFeature` registers `PreloadTraces.forget` before the
Preloader's forgetter, which drops the hidden pages). Third parties a hidden page loaded are not
attributed to it and stay (WebKit partitions them under the page's site). Measured in the
simulator (`PreloadTracesTests`, printed as `PRELOAD TRACES`): see docs/ios-security.md.

The Predict folder is excluded from backups (its hashes are keyed by the salt next to them).

## Ranking links on screen (`LinkRanking`)

Only links that cannot be an action may load: on the page's own site without a query, or
results without a query on a built-in engine's results page (`linkLoads`), not in the page's chrome
(`nav`, `header`, `footer`, `aside`, navigation/banner/menu/tab/dialog roles), not a page of
the tab's back/forward list, not a file, not `target`-ed. Among them, what the eye goes to:

    score = log2(1 + visible area / 2000 px²)
          + 1.5 if it is or holds a headline (h1 to h3)
          + 0.5 if its text has 20 characters or more
          - 1   if its text is under 4 characters and it holds no picture
          + clamp((font size - 16) / 8, -0.5, 1)
          - 1.5 × |its center's height on screen - 0.4|
          - 0.5 if partly off screen

The best loads at 1.5 or more, the second only at 2.5 or more. On a 390 pt wide phone a
plain inline link (2000 px², middle of the screen) scores about 1, a list entry with a title
about 3, a news card 5 to 7: a feed loads its top story, an article with inline links loads
nothing. Size and headline come first because on phones the story cards are what people
tap; the 0.4 height is where the eye rests after a scroll (just above the middle).
Typed-into pages, sites that handle their own links (a tap changed the address without a
load) and pages a link left drop out.

## Measurements

Commit (Return) to the page on screen (`PredictPreloadTests.testCommitToShownWithAndWithoutPreload`:
a new tab, a page whose server answers after 250 ms, painted with nothing over it; iPhone 17 Pro
and iPad Pro simulators, debug build, on a Mac shared by eight agents' builds and simulators):

| Run | Without preloading | Preloaded |
|---|---|---|
| whole suite, iPhone 17 Pro | 1079 to 2144 ms, median 1254 ms | 17 to 45 ms, median 19 ms |
| alone, iPad Pro 11-inch | 839 to 7250 ms, median 2640 ms (one outlier of 102 s) | 16 to 18 ms, median 16 ms |
| Predict tests, iPad Pro 11-inch, quieter machine | 46 to 1099 ms, median 325 ms | 8 to 12 ms, median 9 ms |

The Mac's figures: 12 ms vs 187 ms. The preloaded side is the swap of a painted web view
(one frame); the cold side here is inflated by the loaded machine (a web content process
launch, the 250 ms server, layout and first paint), on a phone expect a few hundred ms.

Engine costs: the link script's pass over the links on screen once scrolling stopped is one
`getBoundingClientRect` per link and computed styles for the ones on screen (capped at 80); the
typing hook adds the Mac's ~0.1 ms per answer of the suggestion list after the list is shown.

Nets: an untrained net written by the shared code is byte for byte the Mac's file (6,083
bytes, SHA-256 `126998f1…80424150`); a net the Mac's build trained and wrote
(`swiftc -O` of `TinyNet.swift` and `Trainer.swift` with the test's `referenceNetFile()`)
loads in the iOS app and predicts the same values to 1e-5. Training itself is not
bit-identical between macOS and the iOS Simulator (their vector libraries round
differently): the same samples give nets within 0.05 of each other.

## Tests

`KITE_SIM_SPEC=id=<udid> scripts/ios-build.sh test -only-testing:KiteTests/PredictPreloadTests
-only-testing:KiteTests/PredictLinkTests -only-testing:KiteTests/PredictNetTests`, offline
(a loopback server with per-page latency, a temporary Predict folder, simulated Low Power
Mode, heat, background and network conditions).

## Trying it by hand

`xcrun simctl spawn <udid> defaults write <bundle id> performanceMode performance` (or
Settings ▸ Performance once that screen ships), then type a site you have visited 3 times:
the page is there on Return. Settings shows "used of loaded".
