# Predictive preloading ("Performance mode")

The spec every part of the feature is built against. If code and this file disagree,
fix one of them in the same commit.

## What the user gets

Settings ▸ Performance ▸ **Performance mode** (a 3-way segmented control), also a step in the
welcome flow (`kite://welcome` → `setPerformanceMode` takes `efficiency`, `balanced` or
`performance`; today's page offers two):

| Mode | Typing in the address bar / command bar | Pointer heading to the tabs | Nets | Memory |
|---|---|---|---|---|
| **Efficiency** | as before: connection warm-up only | as before: hover warm-up only | never loaded, nothing collected; learned data stays on disk | hidden tabs give memory back after a minute hidden and when the displays sleep (`TabLifecycle.hiddenReleaseAfterIdle`), and sleep after 1 hour unless the user picked a time |
| **Balanced** (since 2026-12-21) | nothing ahead of time: no hidden page, no connection opened for a guess | nothing ahead of time: no wake, no spare web view or connection on hover | loaded, collect and train exactly as in Low Power Mode (`Predict.collects`), never act: a switch to Performance finds them trained | tabs keep everything, as in Performance |
| **Performance** (default on a new install since 2026-12-15; existing users keep their choice) | the search net ranks (fixed rules until it has earned it); up to 3 qualifying guesses load hidden (one search results page at most), up to 5 get a connection | the pointer net predicts the landing; #1 sleeping tab loads, #2 and #3 get process + connection; the sleeping tab the pointer rests on loads (2 woken at most) | all of them | tabs keep everything |

Balanced is a plain browser: what it still does in every mode is what any browser does
(sleeping tabs after the user's setting, critical-pressure relief, back/forward cache trims,
the Tier 1 compaction of tabs idle 20 minutes and its resume on hover, a hidden page's
suspension). A load that starts now still connects at once (`Preconnect.hint(predictive:
false)`). The address bar orders its rows by the learned pick statistics, as in Performance.
In code: `PerformanceMode.preloads` (Performance), `.learns` (Balanced and Performance),
`.warmsConnections` (not Balanced), `.releasesHiddenTabMemory` (Efficiency).

Also in Performance: links in pages (hovered same-site links and search results, any link
the mouse button goes down on, a search page's first result and a "next page" link on
screen) and a new tab page's usual first destination load hidden. See "Links" and "New tab page".

Stored values of the earlier modes "balanced" (retired on Dec 6, a preloading mode) and
"aggressive" read as Performance and are rewritten as such (`Preferences.performanceMode`).
Today's Balanced is stored as "balanced" too, together with
`performanceModeBalancedChosen` (set whenever Balanced is chosen), which tells the two apart;
`-performanceMode balanced` as a launch argument means today's. An install that never chose
keeps its fallback: Performance on a new install, Efficiency on an older one.

"Loads hidden" means the whole page, in a web view that is not on screen. When the
user then opens exactly that page, the tab takes over that web view: the page is
already there. There is no partial ("first 40 %") load: a page's memory cost is mostly
its web content process, so half a page costs nearly as much as a whole one.

Layout names: the UI says Horizontal (code: `brave`, tab strip on top) and Vertical
(code: `arc`, sidebar on the left). The pointer part follows the layout in use.

## Hard rules (every part; a violation is a bug)

1. `Predict.allowed` is checked before anything is predicted or preloaded. It is false
   in Efficiency and Balanced, Low Power Mode, a hot Mac, for 60 s after memory pressure, on a
   constrained/expensive network, in agents' headless runs and in benchmarks. When it
   turns false (the network becomes metered, Low Power Mode, heat), whatever is loaded
   ahead of time goes at once (`Preloader.disallowed`), not when its time is up.
2. Never for private windows or private tabs: no preload, no sample, no trace, no count.
3. Never for agents' tabs or windows (`agentClient != nil`, `AgentHeadless`).
4. Only `https` (and `http` to a host the user has visited). Never `kite://`, `file:`,
   `data:`, `javascript:`, downloads, or a URL whose path or query looks like it changes
   something: `logout`, `signout`, `sign-out`, `log-out`, `delete`, `remove`,
   `unsubscribe`, `checkout`, `pay`, `purchase`, `confirm`, `cancel` (word match,
   case-insensitive). One function decides: `Preloader.isSafeToPreload(_:)`.
5. A hidden page can never reach the user: it is muted, cannot show a JavaScript dialog,
   a permission, sign-in (HTTP auth) or passkey prompt, cannot open a window or tab,
   start a download, go fullscreen or picture in picture. Any of those requests
   cancels that preload (the page is dropped, nothing is shown).
6. A hidden page is not in history, top sites, the session, the tab strip, the task
   manager's tab list or `list_tabs` until a tab adopts it. Adoption records the visit.
7. Budget: at most **6** hidden pages and woken tabs together in the whole app (4 on a Mac
   with 16 GB of memory, 2 below), of which at most 2 woken tabs. When it is full, the load that
   has the lowest expected benefit makes room for a stronger guess (never a pressed link). Typing guesses 4 and 5 only
   ever get `Preconnect.hint` (and the spare web content process).
8. No overall rate limit since 2026-12-11 (the owner's rule; it was 60 a minute). Two limits
   stay: at most 20 search results pages a minute (a search engine counts every hidden load as a real search and
   answers too many with a CAPTCHA) and 12 per site (bot protection would challenge the
   user's own visits). Within a site's 12, guesses stop at 6 and what the pointer is on at 10, so
   typing always has some left. A pressed link is exempt (the click is on its way). Typing loads at
   most one search results page at a time, starting at two characters.
9. Memory pressure (`TabLifecycle.handleMemoryPressure`) drops every hidden page and
   calls `Predict.noteMemoryPressure()`.
10. Everything learned lives in `Predict.directory` and is removed by `Predict.forget()`,
    which Clear Browsing Data ▸ History and a button in Settings call. No typed text or
    URL is stored in clear: features are numbers, keys are salted 64-bit hashes (salt:
    a random value in `Predict.directory/salt`, so `forget()` invalidates them).
11. Efficiency mode costs nothing: no event monitor, no timer, no file read beyond one
    defaults read at launch. Switching back to Performance resumes from the files. Balanced
    costs what learning costs (the pointer monitor, the link net's logging script, the
    journal), nothing that loads or connects.
12. Tests: background self-tests only (`-KiteBackground YES`, own `-KiteDataDir`), pages
    from a loopback fixture server, never the real network, never a window on screen,
    always muted. Nothing in a test may change the user's real defaults or profile.

## Admission and ranking (macOS, 2026-12-13)

All sources share the same slots. The existing safety, privacy and resource checks run first.
A model can control admission only after it has earned control of ranking.

| Confidence | Action |
|---|---|
| Under 10% | Ignore |
| 10% to under 20% | Warm the connection |
| 20% to under 50% | Load only if a slot is free |
| 50% or above | Load immediately if a slot is free or this guess beats the lowest eligible held score |
| Pressed link | First priority, exempt from rate limits and protected against eviction |

Confidence is the source's probability corrected by what became of its earlier loads (a Platt fit
per source, from 30 outcomes on), or how often that source was used when it gives none. The link
or sleeping tab the pointer rests on, and a tab picked in tab search, always qualify here: what Kite
learned only decides who keeps a slot. (A live link net has its say before a hover gets this far:
see Links.) One request in 20 goes through below the thresholds (by id),
so a source that stopped being useful can prove itself again.

A site that handles its own clicks never takes a hidden page over: after 4 pressed links with fewer
than 1 in 4 taken over, hovers, presses and predictions stop loading that site's own links (again
with the 1 in 20 exception). Only clicks the site's own script handled count: when the tab opened the
link itself, because Kite was late or could not hand the page over, the load is censored
(`DropReason.navigated`). Until 2026-12-24 those counted too, and banned sites whose links are
ordinary page loads (7 of the owner's 44, about a third of their same-site link clicks); such old counts
are dropped once (`SlotStats.rules` 2). A held load whose reason is gone and only waits out its grace makes
room first.

A held load keeps its host key. Its score is probability multiplied by the expected head start,
capped at the typical load time for that host. WebKit progress and completed layout give credit
for work already done. Successful adoptions update the expected head start per source with a
20% weight on the latest observation. The former cost-based policy runs only for comparison.
There is no minimum time before starting a qualified load or replacing a stale prediction.

## Lifetimes

| Thing | Starts | Dropped when unused |
|---|---|---|
| Hidden page, typing | up to three qualifying guesses at once, on every keystroke | new text whose list no longer has it (at once); the bar opens something else (at once); the bar closes without opening anything (at once); memory pressure; `Predict.allowed` turns false |
| Hidden search results page | at once, typed text ≥ 2 characters | same |
| Hidden page, hovered link | the pointer was on it for 50 ms (same-site link without a query, or a result on a search page) and, where the link net is live, the net gave it at least 0.2 before that; a link the link net predicts, at once | at once when the pointer leaves the link, or the link net's top guess changes or drops below its threshold before the pointer got there (once it is on the link the prediction holds until it leaves); at once when the link leaves the screen (scrolled away, another tab, window hidden) or its page navigates |
| Hidden page, pressed link | the mouse button goes down on it | the click takes it over; 3 s unused |
| Hidden page, search result / next page | the link is on screen in the selected tab | at once when it leaves the screen or its page navigates |
| Hidden page, new tab page | the new tab page is shown | that page is left, or the bar's list no longer has it |
| Sleeping tab woken by the pointer | the pointer was on it for 50 ms, or the prediction passes the thresholds below | the prediction changes to another tab, or the pointer leaves the strip or stops elsewhere: it sleeps again after 0.45 s (`tabGrace`) (`Tab.discard`), keeping its saved state |
| Anything above | | 60 s after it was last needed, whatever the callers say |

## Parts and owners

All new code is in `Sources/Kite/Predict/`. One owner per file; nobody edits another
owner's file. Hooks in existing files are a line or two calling into `Predict/`.

| Part | Files | Hooks in existing files |
|---|---|---|
| Shared (frozen) | `Predict.swift`, `PerformanceMode.swift` | `AppDelegate.swift` (2 lines, done) |
| ML core | `TinyNet.swift`, `SampleStore.swift`, `Trainer.swift`, `MLCoreSelfTest.swift` | none |
| Preload engine | `Preloader.swift` (+ helpers), `PreloadSelfTest.swift` | `Model/Tab.swift`, `Web/TabWebDelegate.swift`, `Web/TabLifecycle.swift` |
| Settings + onboarding | none in `Predict/` | `App/Settings.swift`, `Resources/Pages/settings.html`, `Resources/Pages/welcome.html`, `Features/Onboarding/*`, `App/SettingsSelfTest.swift` |
| Search prediction | `SearchPredictor.swift` (+ helpers), `SearchPredictSelfTest.swift` | `Model/Suggestions.swift`, `UI/Brave/BraveOmnibox.swift`, `UI/Shared/CommandBar.swift`, `UI/Arc/ArcAddressPill.swift`, `Model/HistoryStore.swift` (additive) |
| Pointer prediction | `PointerPredictor.swift` (+ helpers), `PointerPredictSelfTest.swift` | `Web/Preconnect.swift` (tab hover), `UI/Brave/BraveTabStrip.swift`, `UI/Arc/ArcSidebarView.swift` (geometry, read-only) |
| Link net (Net C) | `LinkNet*.swift`, `LinkNetSelfTest.swift` (spec: `docs/predict-nets/link-net.md`) | `Web/WebEngine.swift` (install), `Predict.start` (→ `Preloader.predictedLink`) |
| Navigation journal + next site (Net D) | `NavJournal*.swift`, `NextSite*.swift`, `NextSiteSelfTest.swift` (spec: `docs/predict-nets/netd.md`; its new tab guess is used only at the confidences where it did at least as well as the time-of-day rule) | `Model/Tab.swift` (didCommit, new tab page), `Web/TabWebDelegate.swift` (navigation type), `Model/BrowserModel.swift` (tab switch), `SearchPredictor.barCommitted` (typed), `Preloader.didAdopt`, `NewTabPredictor.predict`, `Features/Import/ImportEngine.swift` (seed from a history import) |
| Slot allocator | `SlotAllocator.swift`, `SlotAllocatorSelfTest.swift` (spec: `docs/predict-nets/slots.md`) | `Preloader.claimSlot` (start, eviction, outcomes), `Web/TabWebDelegate.swift` (load times) |

## ML core

Pure Swift + Accelerate, CPU only. Both nets together are under 3,000 parameters; one
inference is a few thousand multiply-adds (about a microsecond), so the Neural Engine
would cost more in dispatch than it saves. Training a day's samples takes well under a
second on a utility-priority background queue.

- `TinyNet`: a dense feed-forward net, Float32. `init(sizes: [Int], seed: UInt64)`
  (He initialisation, deterministic for a seed), ReLU on hidden layers, linear output.
  Inference without allocation on the hot path (caller-provided scratch). Backward pass
  given dLoss/dOutput. Serialises to one small file: magic, format version, **feature
  schema version** (a net trained on another feature layout is ignored, not misread),
  sizes, sample count, extras (calibrated thresholds), weights. Atomic writes.
- `Trainer`: mini-batch Adam (lr 1e-3, β 0.9/0.999, L2 1e-4), batch 64, up to 8 epochs,
  early stop on a holdout (the newest 10 % of samples, never trained on). The objective is
  per row (`.rows(Loss)`: `(output, target, gradientOut) -> loss`) or per group
  (`.groups(GroupLoss, column:)`: the rows of one address-bar snapshot or one moment's
  links, batched and held out whole), optionally weighted per row (`Options.weightColumn`).
  Losses: `binaryCrossEntropy`, `landingLoss`, `softmaxGroup(label:none:)` (listwise, with an
  implicit "none of them" option at logit 0, so outputs are absolute probabilities),
  `softmaxClass(width:)` (Net D). `Trainer.platt` calibrates a net's outputs. Returns
  the candidate net and its holdout metrics; **the caller keeps the old net unless the
  new one is no worse on the holdout** (never regress).
- `SampleStore`: fixed-width Float32 records in a ring file (`width`, `capacity`),
  append and read-all, crash-safe (a torn tail record is ignored), `removeAll`.
- Schedule (user decision, 2026-12-07: a training takes ~10–75 ms in a release build): any
  time Kite runs, as soon as a net has one new sample (since 2026-12-11; it was Net A 5 commits,
  Net B 50 rows, link net 10 clicks, Net D 20 navigations, debounced a few seconds), with no
  debounce. A training that finishes starts the next one at once when samples came in
  meanwhile, so each net trains back to back while the user is active, always on all kept
  samples, warm-started from the current net, and adopted only when no worse on the holdout. No idle wait, no daily
  floor, no heat ban. Not in Low Power Mode (2026-12-11: a due training waits for it to end).
  Training data is collected also in Low Power Mode, on a hot Mac, after memory pressure and on
  a metered network (`Predict.collects`); predicting and preloading still need `Predict.allowed`.
  Balanced and Performance, never on the main thread, one training per net at a time, never regress.
  Training weights rise linearly from 0.5 to 1 in chronological order. Validation and calibration
  retain their original weights. A net takes over as soon as it beats its rule on the user's own
  held-out or prequential data: no minimum counts (2026-12-11).

## Net A: search ranker

Scores every candidate the address bar already has (the typed URL or search, history
hits, the search engine's suggestions, open tabs) with P(the user opens this one).
It ranks; it does not invent candidates ("Jensen Hu" → "Jensen Huang" comes from the
search engine's suggestions, the net decides it is worth loading).

- Shape: **29 → 32 → 16 → 1** (ReLU, ReLU, logit). **1,505 parameters**, 5.9 KB. Schema 2; inputs
  24–28 and the list-wise loss (softmax over the list plus "none of them") are in
  `docs/predict-nets/net-a-search.md`. Schema 1 was:
- Loss: binary cross-entropy. One sample per candidate per snapshot; label 1 for the
  candidate the user finally opened (same URL after normalisation, or same search
  query), 0 for the others. Snapshots: the candidate lists of the last 3 distinct typed
  texts before the commit. An abandoned bar (Esc, blur) logs nothing.
- Features (all in [0, 1] or [-1, 1] by construction; schema version 1):

| # | Feature |
|---|---|
| 0 | typed length / 20, clamped |
| 1 | typed length / candidate text length |
| 2 | typed text is a prefix of the candidate's host (without `www.`) |
| 3 | typed text is a prefix of host + path |
| 4 | typed text is a prefix of a word of the title or query |
| 5 | typed text is a substring of title, query or URL |
| 6–10 | kind, one-hot: typed URL, search as typed, search suggestion, history, open tab |
| 11 | rank within its source list / 5 |
| 12 | log1p(visit count) / log1p(1000) |
| 13 | log1p(times picked from the bar) / log1p(200) |
| 14 | exp(−hours since last visit / 72) |
| 15 | share of this prefix's past picks that went to this candidate (decayed counts, prefix = first ≤ 8 typed characters) |
| 16 | log1p(that candidate's picks for this prefix) / log1p(50) |
| 17 | share of the candidate's picks that fell in the current 3-hour block of the day (smoothed) |
| 18 | share of the candidate's picks on this part of the week (weekday / weekend, smoothed) |
| 19, 20 | sin, cos of 2π · hour / 24 |
| 21 | weekend |
| 22 | same host as the page in the current tab |
| 23 | the candidate's text starts with the typed text (a completion) |

- The winning model supplies probabilities in the same order as the ranked URLs.
  When the rules rank, their choices stand. The top three candidates may load and
  candidates four and five may get connections. Typed but unvisited URLs are excluded
  from full loads. Search results require at least two characters.

## Net B: pointer landing

> **Since 2026-12-30 (schema 3)** the net corrects the cold-start baseline instead of finding the landing itself, and
> one in eight movements that end elsewhere is stored. Where the text below differs, `docs/predict-nets/net-b.md`,
> "Schema 3", is right.

Predicts, while the pointer is still moving, where along the tab strip (Horizontal:
top, x axis) or sidebar (Vertical: left, y axis) it will stop.

- Shape: **36 → 32 → 16 → 3**. **1,763 parameters**, 6.9 KB (schema 2; inputs 30–35 are in
  `docs/predict-nets/net-b.md`). Outputs: μ (landing
  position along the strip, 0…1 of its length), log σ (its uncertainty), gate logit
  (P(the movement ends on a tab)).
- Loss: BCE(gate) + [ended on a tab] · Gaussian NLL(μ, σ).
- Canonical frame, so one net serves both layouts: "along" = the strip's long axis,
  "across" = toward the strip. The first 30 features:

| # | Feature |
|---|---|
| 0–19 | the last 10 pointer samples, resampled every 12 ms (a 120 ms window): (along, across) offset from the current point / 400 pt, clamped to ±1 |
| 20 | position along the strip, 0…1 |
| 21 | distance across to the strip's edge / 1000 pt |
| 22 | speed / 3000 pt/s |
| 23 | peak speed of this movement / 3000 pt/s |
| 24 | time since the movement started / 1 s |
| 25 | path length so far / 1500 pt |
| 26, 27 | heading: cos toward the strip, sin along it |
| 28 | speed / peak speed (the deceleration phase) |
| 29 | layout: 0 Horizontal, 1 Vertical |

- Hard pre-gate (cheap arithmetic, no inference otherwise): the pointer is outside the
  strip, speed ≥ 50 pt/s (any real movement), moving toward the strip within 70° of
  straight at it. Since 2026-12-11 there is no minimum path (it was ≥ 250 pt/s after ≥ 40 pt):
  the net runs on every pointer event that heads for the tabs.
- Decision: act when the gate output ≥ 0.6. Tab probability Pᵢ ∝ priorᵢ · ∫ over tab
  i's extent of N(μ, σ²). Candidates are **sleeping tabs only** (a live tab switches
  instantly). The first candidate qualifies for a free slot at P₁ ≥ 0.20; when #1
  changes, the new #1 wakes at once and the tab woken before sleeps again at once; no cap per
  movement (it was 4 decisions over 60 ms in Horizontal, 3 over 40 ms in Vertical, 0.6 for a
  second wake, 2 a movement; more wrong tabs are woken on the way, which the owner accepts). Process + preconnect for #1–#3 when P ≥ 0.10, at once.
- Tab prior (counts, not a net): 1 + Σ exp(−age / 7 days) over the tab's past
  selections, normalised over the strip.
- Samples: a movement = from leaving rest (speed > 50 pt/s after ≥ 100 ms still) to a
  click or to rest again. Label: ended on a tab (mouse-down on a tab row) with its
  position along the strip, or not. Up to 4 samples per movement, at 30/45/60/75 % of
  its duration, only points that pass the pre-gate. Ring of 24,000 samples (≈ 3.2 MB).
- Takes over only when it has earned it (no minimum count since 2026-12-11; it was 400 movements):
  holdout mean absolute error of μ below the baseline's. Baseline (cold start): the
  straight ray from the current heading to the strip, σ = 0.18 · remaining distance +
  20 pt, gate = the pre-gate.
- The monitor runs only in Balanced (logging only) and Performance, only while a browser window
  is key, and does constant work per mouse event with no allocation.

## Links

- Hover (`TabWebDelegate` mouseDidMoveOverElement → `Preconnect.hover` → `Preloader.hoverLink`):
  50 ms after the pointer reaches a link (`Preconnect.hoverDelay`; a link it only crosses loads nothing), its page loads hidden only when it cannot be an action: a link on the
  page's own site without a query (an article, a section), or a result without a query on a
  results page of Kite's own engines or search keywords (by host and path, never a guess from
  the name). Google's result links are redirects of its own (`/goto?url=…`): since 2026-12-21 they load too
  (the owner's decision, Google counts each as a click), as search pages do at most 20 a minute, and the page may
  go on to the result's site (`Preloader.isResultRedirect`). Where the link net is live (2026-12-18), the page loads
  only if the link's probability just before the pointer reached it was at least 0.2 (`PreloadTier.available`, as for the net's
  own predictions); a less likely link, or one the net did not score, gets its connection opened.
  Where the net is not live, every such link loads (`docs/predict-nets/link-net.md`, "Hover").
  Any other link gets its connection opened. Loading every hovered link would follow
  one-click links in e-mails and GET links that do something (an upvote with a token) that
  no word list can see.
- Press (`KiteWebView.mouseDown`, before the page sees the event; left or middle button, not
  with ⌥ or ⌃): any eligible link on the page's own site loads hidden, another site's only as
  hovering allows (Kite's own load carries SameSite=Strict cookies a click from another site
  would not; a page must not choose such a request). A "next page" candidate: as hovering
  allows, or the same path with another query (`?page=2`). The click then takes it over in
  `TabWebDelegate`'s policy (`Tab.adoptPreloadedLink`): a main-frame link activation (or a
  script's navigation to the link pressed within 1.5 s), GET, no redirect, a user gesture,
  from the main frame, in a tab no page opened. target=_blank without an opener: Kite opens
  the tab itself, which takes the page over. ⌘-click / middle-click: the new tab takes it over. ⇧-click opens a Peek and ⌘⌥-click a little window
  (`UI/Shared/LittleWindow.swift`); either takes it over the same way (`Tab.isFloatingPage`: a page shown
  outside the tab strip may adopt; `-KiteModifierClickSelfTest`).
- Never for: links in frames, downloads (`download`, a file extension), the same document,
  a page the user typed into (its "unsaved changes" prompt and form state stay), the answer
  to a submitted form (Back would send it again), a site that handles its own links (a press
  followed by history.pushState to another path: not again in this run), private and agents'
  tabs, a tab not on screen.
- The hidden load sends the Referer a click sends to the page's own origin, none to another
  origin, and on the same origin starts with the page's session storage.
- `LinkPreload` (Kite's content world, main frame): reports watched links leaving the screen
  (scroll-throttled, once a second while watching), a search page's first result (Google,
  Bing, DuckDuckGo, Brave Search, Kagi, Startpage) and `rel=next` once on screen, and the
  first input. Installed in Performance only (open tabs get it when the mode is switched on).
  The link net's script (`LinkNet`) is installed in Balanced too, where it only logs clicks
  (`live` off, as in Low Power Mode).
- Back after a link or typed page was taken over in a tab that showed a page: the previous
  web view is kept (muted, media held, out of every window; at most 3 in the app, 120 s;
  anything it tries drops it) and swapped back in, so Back is instant (1 ms on the fixture
  instead of a reload); Forward swaps again. Swipe-back and `history.back()` reload as before.

## New tab page

`NewTabPredictor`: the last 400 openings from a new tab page as (salted hash of the URL,
time) in `Predict.directory/newtab`. When a new tab page shows, the URL whose openings score
best around this time of day (each counts exp(−h²/4.5) by the hours h between, halved every
21 days) loads hidden if it scores ≥ 1.2 and ≥ 30 % of all. The URL is found again among
this run's openings or in history (never stored in clear).

## As built (search)

- Hooks: the address bar's candidates changed / the bar closed / commit, in both bars
  (`BraveOmnibox`, `CommandBar`). History rows carry their visit count and last visit.
- A later result for the same text with nothing to load keeps the hidden pages (results
  arrive in stages; dropping them caused a second request). New text always reaches the
  engine: its guesses not in the new list go at once.
- A typed URL that is in history counts as one history candidate, with the URL Return
  opens. A typed URL never visited is not loaded early, by rules or net.
- "Idle 60 s" before training: no keyboard or mouse input anywhere on the Mac.
- "Switch to Tab" rows have keys of their own: picking one never labels the row that would
  load that page. Text an input method is still composing is neither acted on nor logged.
  Deleting the text ends the session (nothing typed before it is credited to the next pick).
- θ is calibrated only on top picks that would load hidden (no open tab, typed URL or
  search under 3 characters).
- Known wrong guess: only `site/x` was ever visited and the user types `site`: the rule
  preloads `/x`, Return opens the root (the preload is dropped unused).
- Simulated user (400 commits, 92 holdout snapshots): top-1 17 % rules, 78 % net; shows
  that learning works, not real-world accuracy. Cost per candidate update (debug, 10
  candidates): 117 µs with the rules, 144 µs with the net.
- Typing pause, from the typing bench in `-KiteSearchPredictSelfTest` (rules, 600 simulated
  sessions over 16 visited sites with shared prefixes and searches, keys every 160 ms median,
  history rows 15 ms after each key, Return 300 ms after the last key): page pause 150 ms →
  Return found the opened page loading in 79 % of commits, 175 ms ahead (median), 166 ms
  saved per commit for a 600 ms page, 252 of 729 hidden loads unused; **50 ms** → 81 %, 267 ms,
  239 ms, 274 of 763; 0 → 81 %, 301 ms, 259 ms, 274 of 763 (50 ms waits for the history stage
  of the keystroke). A 200 ms search pause would reach 93 % but loads 593 search pages instead
  of 262 (rule 8), so it stays 300 ms.
- The bar says when it opens a row (`SearchPredictor.barCommitted` → `Preloader.committed`):
  a hidden page not adopted then goes after 1 s instead of 8 s (never later than its grace).
- The statistics' prefix → pick pairs also order the bar's rows (`Model/SuggestionRanking.swift`,
  2026-12-09): `SearchPredictor.pickStats(in:)` hands them, read-only, to the history stage in
  Performance for windows that may predict (never private or agents' windows; nothing is
  counted by ranking). They load when a bar opens (`SearchPredictor.barOpened`), not at the
  first keystroke. Opening a bar also warms the search connections where `Predict.allowed`
  (`SuggestionEngine.barOpened`: engine preconnect, a HEAD to the suggestion endpoint with an
  empty query, ≤ 1 per 30 s). See docs/performance.md, "App side: session file, address-bar
  ranking and warm-up".

## As built (pointer)

- Mouse-moved events come from a `.mouseMoved` tracking area of the predictor's own over
  the key window's content view (owner: the predictor's receiver). The windows'
  `acceptsMouseMovedEvents` stays off, so pages don't get moves twice. A local monitor
  only catches the mouse-down that ends a movement.
- `Predict.modelsAllowed` is read once per movement (at its first pre-gated point); when
  false that movement predicts and logs nothing. The tracking area stays installed.
- A click up to 2 s after the pointer came to rest on the strip still labels the movement
  "ended on a tab".
- Vertical favourites grid: tiles in one row share that row's probability, so a row of four
  doesn't count four times. Within the row it is split by prior × where across the sidebar
  the pointer is expected to stop (`PointerMath.Cross`, 2026-12-21): the kinematic endpoint once
  confident, and the current heading followed to the landing along (a slanted approach), blended
  by inverse variance; by prior alone when neither says anything (a straight horizontal
  approach early in the movement). Self-test: a net that knows the row and slanted movements
  wake the right tile 6 of 6 (by prior alone 2); human-like movements with the cold-start rule,
  the right tile awake when the pointer reaches the sidebar 4 to 5 of 18 (by prior alone 1).
  The rule's along estimate aims at a line 60 pt into the sidebar, so deep tiles approached
  at a slant often land on the next row until the net has learned the user's movements;
  the 50 ms hover wake covers the rest.
- A sidebar on the right (`PointerTabStrip.pointerStripIsTrailing`: the sidebar's middle is
  right of the window's): the frame is mirrored, "toward" is +x and depth runs from the left
  edge, so the features (and the nets) are the same for either side.
- Favourites and pinned tabs are targets like any tab in both layouts (Horizontal: the strip's
  first tiles). A favourite that never loaded wakes with its own address; a tab put to sleep
  before its page committed in the spare web view keeps its address and saves no history (it
  came back as about:blank: `Tab.discard`, `Tab.showsSparePage`).
- Performance: the tab-hover path (50 ms rest on a sleeping tab) wakes it;
  leaving the tab starts the 0.45 s grace.
- `pointer.priors` keys tabs by SHA-256(salt + tab id); the salt is in the file and goes
  with it at `Predict.forget()`. Writes run on one queue that `forget` drains, so nothing
  is written back after it (the net after a training in flight included).
- No training in Low Power Mode or when the Mac is hot.
- Tab probabilities are normalised over the tabs **and** "no tab": the mass that lands on
  none of them weighs like one average tab. (The plain "∝" form made the nearest tab
  certain for a pointer heading well past the strip's last tab.)
- Only the tab named first is woken; when the engine may not wake it (rule 4, an agent's
  tab), its neighbour is not woken instead. Candidates are exactly the tabs the engine wakes.
- A split view is one target: a click on any of its panes (a pill of the Vertical sidebar's
  split row, a tab of the strip's band) shows them all, so waking one pane (hover rest or a
  prediction) wakes its sleeping partners with it (`Preloader.wakePartners`, partners from
  `BrowserModel.splitPartners`, the window's split records). They count as targeted while the
  pointer is on any pane, a prediction keeping one keeps the others, and selecting one hands
  all of them to the user. Room for them comes from stale wakes of other tabs; past `maxWoken`
  the rest only get their connection warmed. A live pane with sleeping partners still wakes
  them. Same gates as any wake (`Predict.allowed`; Balanced: nothing; Efficiency: every
  sleeping pane's connection warmed).
- A small movement (≤ 30 pt) on the strip between coming to rest there and the click belongs
  to the movement before it (its samples keep waiting, 2 s from the nudge); farther along
  the strip the approach is labelled "not on a tab".
- A click without a drag does not restart the still time: moving off right after it is a movement.
- After ≥ 100 ms without events, a point more than 60 pt away is a new start, not a step
  (the pointer left the window, or a drag ended): nothing is measured from the old point.
- A training on switching to Performance needs ≥ 100 new rows, like a scheduled one.
- Synthetic check (300 movements to a tab and 200 that end elsewhere per layout, trained
  net): right tab woken before the click in 207 (Horizontal) and 84 (Vertical), median ≈
  400 ms ahead; a wrong tab woken in 70 and 40 of the movements to a tab; 99 and 28 wakes in
  the movements that ended elsewhere. Vertical with Horizontal's 4 over 60 ms: 59 right, 19
  wrong, 24 elsewhere (right / all wakes 58 % against 55 % now); Horizontal with 3 over 40 ms:
  223 right, 127 wrong, 121 elsewhere (47 % against 55 %). The self-test prints these and
  other rules (`… bench, wake at …`) and the tab-hover dwell (80 ms: the right tab before the
  click in all 300, ~210 ms ahead, 6 / 22 wrong tabs on the way; 50 ms: ~250 ms ahead for 15 /
  107 wrong; the owner chose 50 ms on 2026-12-15). Gate output on the holdout: 0.65 for movements that end on a
  tab, 0.46 for the others (thin). Real numbers come from `Predict.stats` in use.

## As built (engine)

- Typing in a tab that already shows a page is preloaded too: the hidden web view gets
  that tab's back/forward list first (WebKit SPI, runtime-checked), so Back still works.
  Cost: the previous page's back/forward cache (Back reloads it: ~190 ms instead of ~20–45 ms
  on the fixture). Without the SPI such navigations load normally.
- Nothing preloaded stays loaded unused. Normally it goes 1 s after the bar opened
  something else, 12 s after the bar closed without opening anything (hidden page: closed)
  or 12 s after the pointer is on another tab or off the strip (woken tab:
  asleep again, the tab stays in the strip); whatever the callers do, 60 s after it was last needed. A woken
  tab is muted and its media held until the user opens it, and it sleeps again even if its
  page plays. Checked by `-KitePreloadSelfTest` down to the web views leaving memory.
- Rule 4 is checked on every main-frame navigation of a hidden page, not only its first
  URL: a redirect or a script taking it to a URL that changes something, to plain http on
  a host never visited, or back in the list it carries drops it before the request.
- A hidden page whose load ended without a page (stopped by the blocker, cancelled) is
  never adopted; the tab loads the URL itself.
- A results page of a search engine counts against the search limit whatever row it came
  from (history rows too): `Preloader.isSearchResults`.
- A tab woken ahead of time and not selected leaves no trace: no history visit (recorded
  when the user selects it), `lastActive` unchanged, a download it starts is cancelled and
  the tab sleeps again. It stays awake while the pointer is on it or it is still the top
  guess; selecting it lets saved-login fill on load run.
- A woken tab is "woken" only while it is awake, in the window it was woken in and not
  selected. Moved to another window it is the user's (its visit is recorded then, it is
  not put to sleep); put to sleep by something else it can wake again. The idle sweep
  leaves it to the Preloader's own clock.
- Never woken ahead of time: a tab whose page answered a submitted form (its main-frame
  request was a POST: loading it again would send the form again). Known for pages loaded
  in this run.
- A tab woken with the hidden page's URL loads itself (adopting would count as opening it).
- A tab with its Web Inspector open keeps its web view: no adoption into it.
- A hidden page may hop through plain http on its own host (with or without "www.").
- Started headless (an agent's run) and opened by the user later: preloading follows the
  mode from then on, without a restart.
- A hidden page is never filled with a saved login (it is no tab's page). At adoption its
  password script asks again (`PasswordManager.webViewDidAdopt`), so fill on load works as
  on a page loaded normally.
- Adoption and "the same #1 again" compare with `Preloader.sameTarget`: the same request
  spelled another way ("https://Example.com" and "https://example.com/", a default port) is
  adopted; path, query, fragment and scheme must match.
- Same site (Dec 18): a page the user opens (typed, picked in the bar, a bookmark; never a link
  click) that is not the address bar's guess but another page of its site (the same host, with
  or without "www.") takes over the guess's web view all the same and goes on to the address
  opened: the site's process, connections and caches are already there. A guess that committed
  replaces itself (`location.replace`, so Back skips it); one still loading simply loads the
  address opened. The guess is never a visit (no history, no journal record). Never for a
  search engine's results page, nor a guess that left its site on its own (a sign-in redirect).
  `Preloader.sameSitePage`, `Tab.continueAdopted`; counted as `feedback.bar.sameSite`, and in
  the search model's counters as `guessSameSite`. It counts as used for the slot statistics,
  which is how admission learns that such guesses pay off.
- The bar's search results pages learn their own admission (`SlotKind.barSearch`, Dec 18):
  their outcomes no longer pull the bar's pages down (or up). A `slots.stats` from before starts
  them from what the bar had learned.
- Adoption or the user taking a woken tab gives the page the tab's sound, and keeps it muted
  in runs that mute every page (`-KiteMuteAll`, benchmarks: `Preloader.mutes`); before, it
  was unmuted there.
- Starting a hidden load costs ~4 ms on the main thread (debug build, a new web view and
  its first load call; `-KitePreloadSelfTest` prints it), once per new #1.

## What is measured

Settings → Performance shows cumulative usage and, since this update, these local counters.

- Coverage counts committed web navigations opened by typing, links, bookmarks or new tabs,
  including pages adopted before commit. Tab wakes contribute to readiness and usage separately.
- Readiness means WebKit reported a first visually non-empty layout before adoption or selection.
- Head start is elapsed awake time up to opening, capped at first non-empty layout or load end
  when known. It estimates work done early. Actual latency saved would require a control load.
- Unused time sums the lifetimes of discarded loads up to load end or discard, whichever came
  first. Parallel loads overlap, so the sum can exceed elapsed time.

`predict.outcomes` holds aggregate counts by kind and reason for skips, drops and readiness.
There are no URLs or typed strings in these counters. Forgetting prediction data clears them.
The isolated preload test also measures time to presentation on a local fixture.

## Nets, version 2 (2026-12-07)

The parts below have their own spec and as-built notes, which override the older sections
above where they differ:

- `docs/predict-nets/net-a-search.md`: Net A schema 2 (29 inputs; listwise, calibrated, a
  prequential gate after 30 commits instead of 300, pretraining from history, every typed
  text logged with weights, abandoned bars logged).
- `docs/predict-nets/net-b.md`: Net B schema 2 (the Vertical strip bug that kept it from
  logging, kinematic endpoint features, 12 rows per movement, take-over at 150 movements).
- `docs/predict-nets/link-net.md`: Net C, the link the pointer is heading for.
- `docs/predict-nets/netd.md`: the navigation journal and Net D, the next site.
- `docs/predict-nets/slots.md`: the slot allocator. Wiring: `Preloader.claimSlot`. In
  `.fixed` mode the Preloader's own rules decide exactly as before and the allocator only
  learns. Production runs `.ranked`; the two others are replayed against it.

## No waiting (2026-12-11)

The owner's rule: no wait times; load and drop after every change of a prediction; run the
models as often as they can say something; train as soon as there is anything new. Changed:

| Value | Now | Was |
|---|---|---|
| `Preloader.Timings` pageGrace / tabGrace / commitGrace | 0 / 0.45 s / 0 | 12 s / 12 s / 1 s |
| `Preloader.Timings.rateLimit`, `SlotPolicy.Limits.perMinute` | none | 60 a minute |
| `SearchPredictor.Timings` pagePause / searchPause | 0 | 50 / 100 ms |
| `Preconnect.hoverDelay` / `tabRestDelay` | 50 ms each (2026-12-15; 0 from 2026-12-11) | 65 / 80 ms |
| `PointerMath` gateSpeed / gatePath | 50 pt/s / 0 | 250 pt/s / 40 pt |
| `PointerMath` wake rule | 1 decision, qualify at 0.20, no cap | 4 over 60 ms, 0.6, 2 a movement |
| Link net script | scores every pointer move; posts a new leader or every 10% step of its confidence, and "unpred" below 10% or when the pointer leaves the page; silent while the pointer is on the predicted link | 400 ms per link, 4 posts a second; pages kept 12 s |
| Link net takeover streak | 1 update | 3 over 40 ms |
| Training trigger (A / B / link / D) | 1 new sample, no debounce, back to back | 5 commits / 50 rows / 10 clicks / 20 navigations, debounced |

Kept on purpose: a pressed link's page waits 3 s for its click (`pressGrace`); anything
unused for 60 s is dropped (`maxUnused`); 20 search pages and 12 loads per site a minute
(guesses 6, hovers 10; CAPTCHAs and bot blocks); link samples are logged every 100 ms (the rows stay comparable);
no training in Low Power Mode.

## Code switches (2026-12-11)

Two parts are switched off by constants in `Predict.swift` (flip and rebuild; nothing removed):

- `slotLearningSwitch = false`: the slot allocator uses ranked admission; it still logs every
  request and outcome and runs its replay check, so its learned policy keeps its data.
- `spaBanSwitch = false`: sites seen routing their own links (pushState) are still recorded in
  `predict.spaOrigins`, but their same-origin links preload like any other site's.

## Seeing the nets

Run `python3 docs/nets/serve.py --history` and open http://localhost:4174 for the local
interactive demos. Each model has its own controls alongside its weights and current
activations. Type to rank suggestions, move toward sleeping tabs or links, or change the
context and choose a site to simulate the next visit. The address and link lists show raw
probabilities including “none”, with calibrated confidence for the inspected candidate.
The tab percentages include the chance of ending on the strip. Last pick shows the selected
candidate’s probability at pointer-down or Enter. Lead time starts when that candidate last
took first place and stayed there. A miss shows the leading alternative. This measures the
demo’s top candidate, independently of whether a real preload would start. Without the flag the demos
use sample history.
The server binds to loopback only. With history enabled it reads up to 20,000 recent visits
from History.sqlite in read-only mode. Its same-origin feed contains search terms from
recognized engines, hostnames, visit counts and rounded ages. The server matches next-site
classes to known hostnames locally and sends labels only when available. The page checks the
vocabulary fingerprint before displaying them. Other local processes on this
Mac can also access the server. Stop it when done. Full URLs, titles, journals and training
examples are not served. The page ranks a simulated shortlist with approximate context
features. Demo interactions stay in the page and leave saved weights unchanged.

## Immediate feedback (macOS, 2026-12-15)

This supersedes the training schedule above. A resolved action queues a utility-queue update.
The deployed model is scored on the new examples first. Search and link lists push the chosen
row up and competing rows down in proportion to their probabilities. A click outside the link
shortlist teaches “none”. The page keeps the latest admitted prediction's features for the
click or idle outcome. A dismissed search that spent a load gets full weight. The pointer
keeps the sample nearest a real wake and learns where the user actually clicked. A technical
drop alone never creates a negative training example. Slot statistics still learn load reuse.
The models keep their existing feature shapes, gates, load budgets and confidence thresholds.

A small update reads up to 512 recent rows, takes up to 16 new units at a time and reserves
one quarter of batch weight for up to four recent and four high-loss examples. The step is
clipped and kept only if the loss on new examples improves. The learning rate is 0.0005 for
pointer landing, 0.01 elsewhere. The next-site model uses the journal with the prior vocabulary
between fits. Startup without a model, a backlog over 256 rows or every 32nd update triggers
a full fit. It uses a separate local `*.net.base` checkpoint for validation and calibration.
Only after evaluation does the live copy learn the reserved examples. Cold-start minimums,
the existing bounded sample rings, low-power deferral and reset rules still apply. The daily
results are described in [telemetry.md](telemetry.md#prediction-training-results-on-macos).
