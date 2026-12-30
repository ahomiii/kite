# Kite performance

Goal: the lightest, fastest browser on the machine. RAM, launch time, idle
CPU/battery and size are measured, not guessed. This document covers how to
measure, the current numbers, what was changed and what it bought, and rules
for anyone adding UI.

Measured 2026-11-28 to 2026-12-06 on an M1 Pro (10 cores, 32 GB), macOS 27.0.1, Kite at
`main` + this branch, Chrome and Brave current stable. Newest round first.

The Safari preset (`UI/Safari`) was removed on 2026-12-02; Kite now has the Horizontal
(`brave`) and Vertical (`arc`) layouts. Rows below that mention the Safari preset, its
toolbar, suggestions or tab-overview thumbnails record measurements of that code at
the time. (Other mentions of Safari are the Safari app or its WebKit, as a reference.)

## Efficiency mode: hidden tabs' memory really goes (2026-12-22)

**Cause.** macOS runs a hidden page's process at its lowest priority (4). While other apps keep the CPU busy it gets none
at all: 11 hidden pages used 0 ms of CPU in 21 s (load 130). So the memory release Efficiency mode asked for sat unread
until the user came back to the tab, and slowed that switch; and a slept tab's process had no CPU to exit with and kept
its memory. WebKit holds a foreground assertion on a process while it evaluates a script, so one evaluation around the
message carries it through (`WebKitPrivate.hurry`).

| Change | Where |
|---|---|
| Every mode (the owner's decision, Dec 22): a memory release (in Performance and Balanced only under memory pressure and at display sleep) and the closing of a page get the priority to run now. A page playing sound is closed directly: it does run | `WebKitPrivate.releaseProcessMemory`, `closePage` |
| Efficiency only: a tab gives memory back, and its back/forward cache goes, a minute after it leaves the screen (before: at the next 2-minute tick, the cache after 2 minutes). One earlier page of another site is a process of its own: two of them were 372 MB | `TabLifecycle.tabLeftScreen` |
| Efficiency only: tabs sleep after 1 hour unless the user picked a time (before: 3 hours, as the other modes); both engines | `Preferences.sleepTabsAfterMinutes` |

Real sites, Efficiency, debug builds, both builds running side by side, load 100 to 200, MB `phys_footprint` of all
processes, median (range):

| | Before | After |
|---|---|---|
| WebKit, 12 tabs, 75 s after the last one was opened (n = 3) | 2,612 (2,542–2,824) | **1,880 (1,786–1,914)** |
| …back to a hidden tab, page on screen (33 switches) | 134 ms (max 509) | 98 ms (max 297) |
| WebKit, 8 s after 11 of the 12 tabs were put to sleep (n = 3) | 2,271 (2,046–2,594) | **659 (648–673)** |
| Chromium, 8 tabs unused for an hour (n = 2) | 1,749 (1,706–1,792) | **507 (490–524)** |

The price is the reload of a tab unused for one to three hours: content after about 0.45 s and loaded after 1.2 s in
WebKit, loaded after 0.7 s in Chromium (medians). On an idle Mac the old release and exit do get CPU, so the first and
third rows gain less there.

Measured and not done: compacting sooner than 20 minutes (12 MB more than the release gives); for Chromium, purging hidden
renderers after 10 s, freezing all of them and ANGLE's memory trimming (no saving; Chromium purges by itself after 1 to 4
minutes), and DevTools' memory pressure notification ("moderate" gives nothing back, "critical" makes the engine discard
its tabs without asking `TabLifecycle.protection`). Most of the engine's GPU process (about 300 MB with 8 tabs) is the
frames of recently hidden tabs, which no switch limits. The engine can't unload: it runs the app's event loop.

## Freezes of seconds (2026-12-18)

The owner's freeze counters held 441 main-thread freezes of 1 s or more (longest 55.6 s), in clusters while many
agents used Kite.

**Cause: App Nap.** Kite never told macOS it was working for agents. Once other windows covered it, macOS gave it the
lowest CPU and disk priority (4 instead of 46 in the process table), and with builds running next to it (load 100 and
more) any step of the main thread took seconds. Of the 29 freezes ≥ 1 s the window server's log still covered, 28 fell
in times another app was in front (all 16 of ≥ 2 s); the stalls sat at random places, such as WebKit making a web view.
Reproduced with `-KiteFreezeWatch YES` in a background test Kite, 10 agents over `--mcp-stdio` on heavy real pages for
80 s (debug build): normal priority at load 340, **0** freezes ≥ 1 s (longest 0.7 s); the same at App Nap's priority,
**17** (longest 12.9 s), and a median `snapshot` of 1.2 s instead of 0.14 s.

| Change | Where |
|---|---|
| **No App Nap while agents work**: a `ProcessInfo` activity from an agent's request until no agent made one for 10 minutes (or its session ended). The Mac may still sleep. Nothing changes without agents. | `AgentHub.keepAwake` |
| **A wait while macOS throttles Kite isn't counted as a freeze** the user saw (tag `napped`, `freezesNapped` in telemetry-health.json). It is told by the main thread's base priority at the end, so a freeze the user waits for counts: coming back to Kite ends the throttling. Mac sleep was never counted (uptime clock). | `HealthMonitor.recordFreeze` |
| **Full-page screenshots are drawn, scaled and compressed off the main thread**: they were 88 % of the agent tools' main-thread time under that load. | `AgentTools.screenshot` |
| **Login sync converts and digests cookies off the main thread**: each look at a jar of 3000 cookies took it 96 ms (debug), now 8 ms, and one look serves a whole send instead of two per site. | `LoginSyncEngine.jar` |
| **The main thread's stack of a freeze ≥ 2 s** is kept in `freeze-stacks.json` (last 30; symbol names and offsets only, never uploaded). Freezes come in bunches, so it looks once a second for two minutes after one ≥ 0.5 s (that would have covered 109 of 127 recorded ones); without freezes there is no timer or thread. | `FreezeRecorder`, `StackCapture` |

### Disk writes

macOS reported Kite's writes every day (over 2 GB a day). Whole files were rewritten for small or no changes:

| File | Before | Now |
|---|---|---|
| `LoginSync/*.state` (300 KB), `*.cloudkit` (1.25 MB) | whole, every ~11 s and ~74 s, also unchanged | the change only, ~0.5 and ~2 KB (docs/login-sync.md) |
| `Session.kses` (159 KB) | every save: tabs' visit counts decay with time, so no two saves were equal | only when something else changed (still within 10 s) |
| `telemetry-health.json` (110 KB) | every active minute, and 15 s after an event | after ten active minutes, and a minute after an event |

Login sync with a 190 KB state, one minute of made-up use (page reports without news, a cookie change every 11 s;
`proc_pid_rusage`): **5.5 MB → 84 KB** written to the disk.

## Force dark mode (2026-12-21)

The engines recolor pages while they paint. The script that walked and recolored every element is gone.

- **Chromium** has it built in: `ac_adaptive_dark_set` (Blink's forced dark mode), one call for every tab, live. A
  whole page that asks for `color-scheme: only light` (apple.com) stays light; where only some blocks ask for it
  (cnn.com), a one-time script takes the `only` out.
- **WebKit**: the color filter Mail uses (`-apple-color-filter`, `WKPreferences._colorFilterEnabled`), switched on by the
  user style sheet `website-dark.css`. It is inherited, so new content is dark from its first frame. System colors and
  native controls skip it and follow `color-scheme: dark`. Computed styles keep the site's own colors.
- `website-dark.js` decides which WebKit pages are light and marks big blocks that differ (a dark header, a photo with
  white text, a dialog's backdrop). It reads at most 1,500 big blocks and uses no MutationObserver: once a document has had
  any `childList` observer, every `innerHTML` in it keeps mutation bookkeeping (TodoMVC-jQuery about +25%). A
  ResizeObserver on the page, late pictures, clicks and WebKit's report of a new page background have it look again.

Web content process, median instructions in millions (saved pages until 1.5 s after the load, 3 interleaved rounds;
Speedometer 3.1 with 6 iterations, 5 rounds; debug builds, `scripts/bench/webbench.py`, off-screen, load around 100):

| | Off | Before | Now |
|---|---:|---:|---:|
| Wikipedia, "World War II" | 3,667 | 6,401 | 3,854 |
| react.dev | 747 | 1,579 | 844 |
| MDN (dark by itself) | 199 | 491 | 327 |
| BBC News | 743 | 994 | 871 |
| Speedometer 3.1 | 105,400 | 143,800 | 114,500 |

Speedometer's score swung with the load. In two sets of five rounds the median was 7% and 13% under off before, and level
with off and 11% under it now. The filter itself costs nothing measurable; the rest is the script marking blocks. Every
page starts as a light one: deciding only after WebKit had styled the page made it style everything twice (Wikipedia
+1,800 M).

Test: `-KiteDarkSelfTest YES`, also through `scripts/chromium-test.sh` (header of `WebsiteDarkSelfTest.swift`).

## Startup and the command bar (2026-12-15)

Kite against its own baseline `494ffe23` on an M1 Pro. App comparisons used isolated
debug bundles with Performance mode selected, local pages and no competing browser.
The fresh benchmark profile skips onboarding, so pass `-performanceMode performance`
explicitly. Launch runs discard a warm-up and use the same compiled blocker rules.

### Launch

In the app, two sets of nine interleaved pairs with `scripts/bench/harness.py launch --restore-tabs 30`
put the baseline first in one set and the updated build first in the other. The candidates were
`eba5b5ca` and `0a0e28c4`. Across both sets, median time from process start to `windowFlushed`
fell from 234 to 222 ms and `firstMeaningfulPaint` from 526 to 513 ms. Kite was quicker in 14 of 18
pairs for each. The 30-tab fixture creates records in memory. It measures window construction and
loading the active page. It skips reading a saved session from disk.

For the saved-session work, a separate `-Osize` AppKit harness ran the actual session and warm-up
code against synthetic records. The launch reader checks both file versions after the profile lock
is acquired so a save during startup takes priority. If either changed, Kite reads the files again.
The swap of Last Session now uses a single atomic rename. The font, renderer and Writing Tools loads
can proceed while symbol masks wait for AppKit.

| Session | Main-thread session work before | After | Faster launches in the harness |
|---|---:|---:|---:|
| 22 tabs, 1.6 MB | 3.6 ms | 0.7 ms | 44 of 51 |
| 100 tabs, 7.4 MB | 7.6 ms | 0.8 ms | 56 of 61 |
| 300 tabs, 9.5 MB | 12.5 ms | 1.3 ms | 44 of 51 |

The same single-use reader handles bookmarks and, on interactive launches only, the local health
log. A standalone check seeded 2,200 events, verified the 2,000-event cap and stored counters,
and timed first access at 4.8 ms cold and 0.08 ms after a 60 ms head start. The log format, contents
and upload schedule are unchanged.

### Command bar

- Opening the new-tab or split bar in a window eligible for prediction schedules the existing
  blank WebKit spare before typing. It still expires after 60 seconds. Taking or dropping the
  spare also cancels a queued creation. An idle new tab page still starts no process.
- Open-tab matching uses the same text comparison as tab search and stops after three hits.
  With 1,000 synthetic Latin titles and URLs, an unmatched query took 6.06 ms before and
  0.16 ms after in a standalone `-Osize` harness. This measures filtering only.
- Bookmark indexing starts when a bar first needs the changed bookmark list. With 10,000 synthetic
  bookmarks and 65 ms between opening the bar and typing, the first lookup took 4.1 ms before and
  0.05 ms after in the same compiler mode. Indexing still costs CPU on a background queue.

### Quick new tabs and large sessions

For a quick new tab, the test opened the new-tab command bar, waited 220 ms, dismissed the bar
and immediately opened a fresh local article without a keystroke. Two rounds ran in opposite orders
with one warm-up and 12 measured navigations per build per round. Search network warm-up was stubbed
and the loopback fixture used the prediction tests' network override. Across 24 opens per side the
spare was ready 0 times before and 24 times after. From navigation to first nonempty layout, the
median fell from 87.3 to 28.9 ms. To load completion it fell from 93.6 to 33.6 ms. These timings
exclude the 220 ms and apply to the previously cold path. A user who spends time typing could already
have a spare process ready.

In separate `-Osize` fixtures, with UI and WebKit replaced by stubs, two model selections including
undo snapshots for 500 tabs in one space took 252 µs before and 151 µs after. The selected index is
invalidated on any edit of the pinned or ordinary tab list or the selected ID. For pointer prediction,
the existing 10% hint cutoff now precedes address checks. A 60-tab decision fell from about 500 µs
to 20 µs in the best of 15 passes. These are isolated costs, not total tab-switch latency.

### Navigation on local pages (2026-12-16)

The final navigation change (`e6a0b972`) hands the new request or saved history to WebKit before
preparing the blocker plan in the same main-thread turn. Navigation and response policy still prepare
the rules for their actual URLs. The new and restored tab tests check the request on the loopback
server and the page's error event. The bundled generic hiding exception on 127.0.0.1 still applies.

A third set of nine 30-tab launches with that change took the combined sample to 27 pairs.
The median within-pair savings were 14 ms to flush the window and 14 ms to first meaningful paint,
with 18 wins each. The last nine alone were close to even by paired differences. Across all 27
runs per build, the separate medians were 221 vs 220 ms for the window and 511 vs 497 ms for
meaningful paint. Background load varied between sets.

Two navigation sweeps compared `494ffe23` and `388edfed` with `scripts/bench/harness.py loads`.
The first used three interleaved pairs with four rounds per launch, baseline first. The second
used four pairs with three rounds per launch and reversed the order every pair. Each sweep
discarded one warm-up per build. All 384 measured navigations succeeded. Each cell below shows
the median of 24 navigations in ms from the action. The new-tab fixture types a character and
waits half a second before submission. Both builds have time to make a spare. These are local
results with a ready blocker, excluding network time to external sites.

| Navigation | First layout before | After | Completed before | After |
|---|---:|---:|---:|---:|
| typed (new site) | 65.7 | 65.8 | 72.6 | 72.7 |
| typed (same site) | 28.2 | 30.1 | 29.0 | 30.8 |
| typed (other site) | 34.1 | 33.7 | 36.3 | 34.9 |
| link click | 25.7 | 25.7 | 26.6 | 26.8 |
| back | 21.2 | 18.9 | 26.1 | 24.6 |
| forward | 19.9 | 21.8 | 24.9 | 27.1 |
| reload | 20.8 | 20.6 | 24.5 | 24.3 |
| new tab | 38.7 | 40.2 | 42.7 | 45.8 |

New-site and Forward timings were slower in the first sweep, but the differences did not
reproduce in the alternating run. Treat ordinary navigation as mixed. The repeatable result
was the quick submission path above, where the old build had no spare ready.

### Speedometer 3.1 and frame scripts

Four pairs of offscreen runs compared `494ffe23` with `e764dd1f`, reversing order every pair.
Each run used a fresh profile, the same blocker data and the official Speedometer 3.1 page with
`?startAutomatically&iterationCount=5`. The app benchmark kept its usual prediction gate, with
page scripts and ad blocking enabled. Median scores were **31.7 and 32.05**. The change is small
relative to the reported uncertainty of each run (±4.1 to ±5.0). Treat this as inconclusive.

| Build | Run 1 | Run 2 | Run 3 | Run 4 |
|---|---:|---:|---:|---:|
| Before | 31.7 | 31.1 | 31.7 | 32.1 |
| After | 31.7 | 31.9 | 32.2 | 32.2 |

The same runs measured the cost of constructing 100 WebKit configurations after a warm-up batch.
The median dropped from 21.4 to 19.5 ms. Link and fullscreen scripts are reused across content
controllers. Frames create a message channel only when the fullscreen shortcut needs it.

Generic hiding now combines DOM additions by parent. On pages where those rules apply, one
WebKit fixture rebuilding a list 40 times reduced the script's added work from 583 to 100 µs.
Inserting a single 750-element tree was unchanged. This workload is separate from Speedometer,
whose site has a generic hiding exception in the bundled filters.

## Autofill and password page scripts (2026-12-15)

Old and new scripts run in the `jsc` shell on a small scripted DOM that counts what WebKit would be asked for; no
browser ran, so these are counts and not page times. 18 000 random pages and visits (forms, labels, shadow roots,
styles, edits, fills) gave the same messages, events and field values; 23 visibility rules, 46 cases, also the same.

| Work | Asked of WebKit | Before | Now |
|---|---|---|---|
| Address field focused 10x, 40 labelled fields | style reads / hit tests / live label lists | 50 840 / 240 / 40 | 3 140 / 110 / 5 |
| 100 cell editors made, typed in, removed; 4 800 elements | elements walked / live label lists | 963 000 / 100 | 484 500 / 0 |
| 100 button clicks after a name was typed, 60 labelled fields | elements walked / live label lists / layouts forced | 23.2 M / 6 000 / 100 | 0.77 M / 1 / 0 |
| 100 button clicks and 20 focuses, empty sign-in form, 60 other fields | attribute reads / size reads | 9 058 / 292 | 1 311 / 92 |
| 100 items added, completed, deleted (a task list) | event path entries / elements walked | 7 234 / 8 330 | 0 / 4 830 |

Password script in a new frame of a running process: 15 to 11 µs. The first frame of a process is mostly parsing
(about 0.45 ms) and did not change measurably. These per-script counts come from a fixture. The app-level results above include all changes together.

## App side: session file, address-bar ranking and warm-up (2026-12-09)

From the engine survey (docs/research/engine-survey/app-side.md §1.1, §1.3, §2.5, §2.7;
preload.md F2). Self-test: `-KiteAppSideSelfTest YES` (`Model/AppSideSelfTest.swift`).

### Session file

| Change | Where |
|---|---|
| **`Session.kses`**: "KSZ1", the plist's length (UInt32 LE), then the binary plist compressed with LZFSE (`SessionFile`). Both forms are recognised by content, so either file name holds either form. | `Model/Session.swift` |
| **Identical content is not rewritten**: the writer keeps the SHA-256 of the plist it last wrote (encoding the same session twice gives the same bytes; self-test). | `SessionStore.Writer` |
| **Background title ticks schedule no save** ("Inbox (3)", chats, timers in tabs that aren't the window's selected tab). Their titles go out with the next save for anything else, or at quit. URL and structure changes, and the selected tab's title, still save 10 s later. | `Model/BrowserModel.swift` `emit` |
| **Older files and downgrades**: `Session.plist` (what Kite wrote before) is still read. Kite rewrites it, uncompressed, only at a clean quit, an update relaunch and when the last window closes (one 2 MB write per quit instead of one per 10 s), and marks it with an extended attribute (`com.arturberkovics.kite.session-mirror`). An older Kite reads that mirror after a downgrade; its own atomic writes drop the mark. At launch the unmarked `Session.plist` wins only when it is newer than `Session.kses` (an older build ran since); after the first compressed write any unmarked `Session.plist` is marked as superseded. | `SessionStore.sources()` |
| **Damaged files**: moved aside as `Session (unreadable <date>).kses` / `.plist` (as before), then the other form is tried. `Last Session` is kept as before, as a copy in the form it was read in (`Last Session.kses` or `Last Session.plist`; the other is removed). | `preserveLastSession` |
| **One decode at launch instead of three**: `preserveLastSession` hands its decoded session to `load()` and seeds the last-session tab ids the restore-bar check asks for (both used to decode the file again). | `SessionStore` |

Measured (self-test, debug build, M1 Pro): a synthetic 26-tab session of 1,979,598 B → 69,710 B
(28×; the owner's real file compresses 18×, 2.0 MB → 110 KB, survey §0). Reading + decoding it
(warm cache): plist 0.4 ms, compressed 0.9–1.0 ms; compressing it 6.6–6.9 ms on the `kite.session`
utility queue. At launch the extra ~0.5 ms of decompression is paid once, against the two decodes
removed (0.2–0.4 ms each, round 3). `scripts/bench-launch.sh 9` with
`--session 30` (release, A/B in one run, eight other agents building): window ordered in **228 vs
227 ms** before (median, n=9). In that run the bench's local page server reset connections, so
neither build's pages loaded (no `load` numbers, back lists only partly seeded); the 2 MB case is
the self-test's measurement above.

### Address bar: rows ranked by past picks, bookmarks

| Change | Where |
|---|---|
| **History rows ordered by what the user opened before after the same typed prefix**: `SearchPredictorStats`' prefix → candidate pairs (first ≤ 8 characters, salted hashes, 30-day half-life), stable, most picked first; fewer than 0.3 decayed picks don't move a row. Read only (ranking counts nothing). Only in Performance (Efficiency loads and collects nothing, so its rows keep history order) and never for private or agents' windows (`SearchPredictor.pickStats(in:)`). | `Model/SuggestionRanking.swift`, `Predict/SearchPredictor.swift` |
| **Inline completion of the picked page**: when the top row was picked ≥ 1.5 times (decayed) after this prefix and its address starts with the typed text, it is completed to its full address. Below that, the host-root rules as before. | `UI/Brave/BraveOmnibox.swift` |
| **Bookmarks in the rows**: up to 2 http(s) bookmarks above history, matched at the start of the URL (without scheme and "www.") or title, or every typed word at a word start (≥ 2 characters). A page that is both is one bookmark row with its visits. Star icon; ⇧⌫ doesn't delete a bookmark row from history. Also in private windows (bookmarks aren't the statistics). | `SuggestionRanking.swift`, `BraveOmniboxPopup.swift`, `CommandBar.swift` |
| **No new main-thread work per keystroke**: the main thread hands the history search two references (the bookmark index, the statistics as a copy-on-write value); matching, deduplication and ranking run in the history search's completion on the history queue, then one hop to the main thread as before. The bookmark index is made when the bookmarks change, on first use (usually at bar open); its words are made on first match, off the main thread. | `SuggestionEngine.query` |

Measured: ranking + bookmark matching with 1,000 bookmarks ~100 µs per keystroke on the history
queue (debug); `scripts/bench-input.sh` A/B (release, 3 runs + warm-up, medians): type 6.0 / 6.0 ms
(arc / brave) vs 5.8 / 6.3 before, ⌘L 7.2 / 4.5 vs 7.7 / 5.4, ⌘K 10.1 / 10.5 vs 10.6 / 9.4: within
noise. (Benchmarks run with prediction off, so this measures the bookmark and statistics plumbing,
not warm-up.)

### Search connections warmed when a bar opens

When the omnibox takes focus or the command bar shows (`SuggestionEngine.barOpened`), where
`Predict.allowed` (Performance, no Low Power Mode, heat, memory pressure or metered network) and
the window may predict (not private, not an agent's): the search engine's origin is preconnected
in the page's session (`Preconnect`, once per origin per 30 s), and with search suggestions on a
`HEAD` with an empty query goes to the suggestion endpoint on the suggestions' own ephemeral
`URLSession` (WebKit's pool isn't shared with it), cache ignored, 1 s timeout, at most once per
30 s. Nothing typed is in either request. The search predictor's statistics also load then
instead of at the first keystroke. Expected gain (survey): one handshake (50–150 ms) off the
first suggestion row and the first search page; **not measured here** (needs real network and
the bar's first suggestion timed end to end).

## HTTPS-First and advanced tracking protection: cost (2026-12-10)

Details in `docs/privacy-protections.md`. HTTPS-First: https pages untouched; an http-only site pays its TLS
attempt plus ~200 ms once per session (WebKit alone: on every load), at most 1.5 s when port 443 drops packets
(WebKit alone: ~3.9 s). Advanced tracking and fingerprinting protection (all bits, normal window): Speedometer
32.5 vs 32.4, local loads and web content memory within noise, network process up to +0.7 MB; on in private windows
only by default.

## Tab unloading policy: fewer lost pages, same memory (2026-12-09)

The owner saw tabs reload "randomly". Two causes besides F1 (awake-time idle clock, already on `main`): critical
memory pressure slept every background tab idle for 5 min in one pass (and then nothing more while pressure
stayed), and the proactive sleep (default 3 h) ignored what a reload loses. Findings F2, F3, F4, F10 of
`docs/research/engine-survey/memory.md`.

| Change | Where | Effect |
|---|---|---|
| **Critical pressure sleeps one tab at a time.** The cheap steps run first (back/forward caches, hidden-tab release, spare web view, preloads, URL cache, favicons); then **one** tab sleeps, and one more every 5 s (timer tolerance 1 s) while `kern.memorystatus_vm_pressure_level` stays critical (4), at most half of the live background tabs per episode. Order: hard-protected tabs never, tabs used in the last 5 min never, soft-protected tabs last; then least recently used (by the minute, awake clock), then the larger web content footprint. The timer exists only during an episode; the sysctl is read only then. | `Web/TabLifecycle.swift` (`beginCriticalRelief`, `criticalReliefTick`, `criticalCandidates`) | One reload instead of every tab idle ≥ 5 min; relief continues while pressure lasts (before: one pass per level change) |
| **Protections** (`TabLifecycle.protection`). *Hard* (never slept): on screen / split / agent-driven, playing sound, camera or microphone, **picture in picture** (WebKit's `_webView:hasVideoInPictureInPictureDidChange:`), **Web Inspector open** (only checked with developer tools on). *Soft* (never by the clock, only under critical pressure after all others): **the user typed into the page** (trusted `input` event in any frame, from the existing autofill loader script in Kite's isolated world: one capture listener that removes itself after the first trusted input, no new script; cleared at the next main-frame commit or same-document URL change; a page slept under critical pressure comes back with its typed text and stays protected), **PDF** (main-frame response MIME type), **sound in the last minute**, **still loading** (for at most 2 min after the load started). Vertical's auto-unload (`SharedFeatures.unloadIdleTabsIfNeeded`) uses the same rules. Tier-1 compaction no longer suspends a picture-in-picture video. | `Web/TabLifecycle.swift`, `Model/Tab.swift`, `Autofill/AutofillScript.swift` + `AutofillManager.swift`, `Features/Features.swift` (`pageEdited`), `Web/TabWebDelegate.swift`, `UI/Shared/SharedFeatures.swift` | No lost typing, PiP, PDF position or paused playlist on the 3 h sleep |
| **Visits** (F4): a stay of 3 s or more on a tab adds one, halving every day, kept in the session (`TabRecord.visits`). **Off by default** (`-KiteKeepFrequentTabs YES`): with it, tabs visited ≥ 10 times lately and pinned tabs / favorites are soft-protected from the proactive sleep. It keeps more pages loaded (Tier-1 compacted) than today, a memory cost the benchmarks cannot show as neutral, so it waits for the owner's decision. | `Model/Tab.swift`, `UI/BrowserWindowController.swift`, `Model/Session.swift` | — (flag) |
| **MemorySelfTest from a bare debug binary**: its 7 ad-blocker checks failed when run as `.build/debug/Kite`. Cause: outside Kite.app there is no `Contents/Resources`, so BlockerKit found no lists ("BlockerKit data missing"), reported ready with no rules, and the mapped tables, popup rules and generic hiding were absent. Debug builds now fall back to the source tree's `Resources/Blocker` and `Resources/Pages` when the bundle has none (`AppPaths.bundledResource`; release builds unchanged), the test checks the lists are found and waits for `ContentBlocker.whenSettled()` (popup tables included) instead of a 10 s poll plus 1 s sleep. | `Model/Session.swift`, `Web/BlockerBridge.swift`, `Web/InternalPages.swift`, `App/MemorySelfTest.swift` | 72/0 from the bare binary and from Kite.app before the last two checks were added (was 63/8 bare) |

Not done: F11 (discard a hidden tab whose footprint grows 100 MB while frozen). It does not fall out of F2's
sampling, which runs only during critical pressure; it would need footprint reads on every 120 s tick.

Tests: MemorySelfTest **73/0** (33 new checks: the blocker lists are found, one-at-a-time order, ticks, stop when the level drops, cap, footprint
tie-break, each protection, the flag, visit counting, typing detection, and F10: a slept tab comes back at
`scrollY` 1500 with the text typed into its `<input>`, served from a local HTTP server); ArcSelfTest 240/0;
AutofillSelfTest 27/0; PerfSelfTest 108/1 (the failure is the Window-menu check, which finds no visible window in
`-KiteBackground` mode; unrelated to this change).

### Before → after (release bench builds, `main` at bc8e8bc9 = base vs this branch = new; machine shared with ~8 agents building)

`scripts/bench-tabs.sh --pressure`, 6 real sites, two sessions of 4 interleaved runs each, MB phys_footprint, median (min–max):

| Session | Build | Loaded total | Later total | After pressure warning: total | …web content |
|---|---|---|---|---|---|
| 1 | base | 1696 (1095–2976) | 1735 (1463–2887) | 1472 (1363–2587) | 1068 (966–1107) |
| 1 | new | 1628 (1536–1732) | 1636 (1490–1817) | 1537 (1392–1831) | 1224 (1022–1472) |
| 2 | base | 1591 (1258–1667) | 1590 (1451–1653) | 1425 (1332–1476) | 1068 (1011–1138) |
| 2 | new | 1639 (1300–1822) | 1515 (1365–1862) | 1350 (1314–1613) | 1072 (1055–1277) |

In session 1, two of the four new-build runs showed no drop at the warning (web content unchanged within 20 MB);
in session 2 (kernel pressure level logged every second: stayed 1) all four dropped like base. The warning path
calls exactly the same functions in the same order as before (the reordering only moved the critical-only tab
sleep after them), so session 1's misses are not explained by the change; noted as unexplained.

`scripts/bench-memory.sh` (local pages), 5 and 20 tabs, four runs each build (one run from `bench-memory.sh`, three
from `harness memory` with alternating order), total MB / idle CPU ms per 30 s:

| Tabs | base total | new total | base idle CPU | new idle CPU | after tab sleep base / new |
|---|---|---|---|---|---|
| 5 | 221.1, 208.2, 212.1, 209.7 | 220.3, 215.2, 215.1, 213.7 | 103, 252, 224, 239 | 302, 228, 253, 86 | 126–132 / 128–130 |
| 20 | 551.9, 552.6, 545.9, 558.6 | 553.0, 564.6, 551.8, 563.4 | 520, 610, 1036, 1143 | 1207, 1125, 1034, 624 | 133–203 / 134–137 |

Memory medians: 5 tabs 210.9 → 215.2 MB, 20 tabs 552.3 → 558.2 MB (+1 %), within the run-to-run spread (base
alone spans 546–559). Idle CPU swings by 500 ms in both directions between rounds (round 3: new 624 vs base 1143).
Nothing the change adds runs while idle: no timer outside a critical episode, the protections are read only by
the 120 s sweep for tabs already past the sleep setting, the visit count only on tab switches, and the typing
listener only on input events (synthetic, untrusted ones return at once).

## WebKit engine settings from the engine survey (2026-12-10)

Findings 1–4 and 6 of `docs/research/engine-survey/webkit-knobs.md` (plus network.md 1–2, memory.md F5).
M1 Pro, macOS 27.2.1 (WebKit 22625.2.8), debug builds for the self-tests, release bench builds
(`-DKITE_BENCH`) for the A/B, all off-screen and muted. New self-test: `-KiteEngineSelfTest YES`
(`App/EngineSelfTest.swift`).

### What changed

| Change | File(s) | Default | Measured |
|---|---|---|---|
| **Adaptive 120 Hz.** Pages render near 60 fps at rest (WebKit's and Safari's default) and at the display's rate while the user scrolls, types, clicks, drags or pinches in their window, and for 1.5 s after. An `NSEvent` local monitor switches every page shown in that window at the first event (a trackpad touch sends `mayBegin` before anything moves); momentum scrolling sends events, so it counts as input; at most two preference changes per burst (up, down). A tab shown while its window is in use starts at the display's rate; agents' off-screen pages stay at 60; mouse moves count only for a page in element fullscreen (games); windows on a 60 Hz display change nothing. WebKit's own scrolling and accelerated CSS animations run at the display's rate either way. | `Web/AdaptiveFrameRate.swift`, `WebFeatureFlags` (`Web/WebEngine.swift`), `KiteWebView.viewDidMoveToWindow` | on (`-KiteAdaptiveFrameRate NO`: always the display's rate, as before) | Switch within one event (< 100 ms in the test, in practice the next run-loop turn); a preference change costs 0.05–0.08 ms of UI main thread and no measurable web content CPU (40 changes in 2 s: 56–86 ms vs 59–83 ms for the same animating page untouched) |
| **Shared pool from `_WKProcessPoolConfiguration`** (`+[WKProcessPool _processPoolWithConfiguration:]`, falls back to `WKProcessPool()`), identical to WebKit's defaults plus `suspendsWebProcessesAggressivelyOnMemoryPressure`: under memory pressure a page that left the screen suspends after 10 s instead of 4 min. Onboarding and the localStorage importer now use the shared pool too (they had pools of their own). | `Web/WebEngine.swift` (`makeProcessPool`, `useSharedPool`), `Onboarding.swift`, `ImportLocalStorage.swift` | on (`-KiteAggressiveSuspension NO`) | No change without pressure (benches below) |
| **Pages closed explicitly** (`-[WKWebView _close]`) when a tab closes or sleeps, a parked or preloaded page is dropped, and the spare web view goes: the process exits even if something still holds the web view (an animation, a pending callback, a menu item's closure). Runs on the next main-queue turn (never inside the WebKit callback that dropped the page); skipped while the page is in element fullscreen or has picture in picture / video fullscreen open (those go with the web view, as before). ⇧⌘T and undo reopen from the tab's record in a new web view, never the closed one. | `WebKitPrivate.closePage` (`Web/WebEngine.swift`), `Model/Tab.swift` (`close`, `discard`, `dropParked`), `WebEngine.dropSpareWebView` | on (`-KiteClosePages NO`) | With the web view still referenced: closed tab, slept tab and dropped spare each close and their processes exit within 3 s (previously they lived as long as the reference) |
| **WebKit's web process cache** (`usesWebProcessCache`) with Kite's trim: ≤ 3 cached processes (else the cache is emptied), 10 min lifetime (`_setCachedProcessLifetimeForTesting:`), emptied on memory pressure and whenever a tab sleeps. | `Web/WebProcessCache.swift` | **off** (`-KiteProcessCache YES`) | A closed tab's process (small page, 32 MB) stays 32 MB for 30 s, then 11 MB suspended, for up to 10 min, where it otherwise exits at once; reopening its site took 255 vs 289 ms (simulated load). Higher memory for ~35 ms: not shipped. |
| **Sites' own speculation rules** (`SpeculationRulesPrefetchEnabled`, preview in 27.2's WebKit). Not in normal windows in Performance mode: there Kite's Preloader loads the same links as whole hidden pages, and both together requested a hovered or pressed link twice (PreloadSelfTest, conservative and moderate rules: 1 + 1 → 1 + 0). The ad blocker's content rule lists apply to WebKit's prefetches (EngineSelfTest). | `WebFeatureFlags.defaults`, `WebFeatureFlags.speculationPrefetch` | on (Efficiency, private windows) | See below |

### Adaptive 120 Hz: what is and isn't verified

- Verified (EngineSelfTest): rest = 60, a real event posted through the app's queue switches the window's
  page at once, continuous input makes no further changes, 1.5 s after the last input it goes back,
  one burst = two preference changes, a tab switched to during input starts at 120, agents' off-screen
  pages ignore input, input in another window leaves this one alone. AgentTabs self-test updated.
- Not verifiable here: the frame rate itself. Off-screen windows render at 60 fps in every state (59–60
  rAF/s at rest, during input and after), so the 120 Hz part must be checked on screen: ScrollProbe now
  feeds its trackpad flicks and key presses to AdaptiveFrameRate (as real events would through the
  monitor) and has a `jsscroll_input` leg plus `rendersNear60_after_input` / `_after_calm` fields.
  The owner's on-screen check: ScrollProbe flicks keep ~8 ms frames, and Speedometer 3.1 on screen
  with the default vs `-KiteAdaptiveFrameRate NO` (expected 0 to +6 %, from the GC-window mechanism).
- What runs at 60 without input: script and canvas animations, JS transitions, ads, games without
  input. Video is not affected (its frames don't go through the page's rendering updates). The earlier
  round measured what 120 Hz costs such a page: +70 % web content and +65 % UI main-thread CPU.

### Speculation rules: the A/B and the 5xx check

- Over plain http WebKit never prefetches (127.0.0.1 and localhost tried, list and document rules, every
  eagerness): the self-test serves https with a throwaway self-signed certificate (`SelfTestHTTPServer(tls:)`,
  imported in memory only).
- Local https A/B (same run, flag set per configuration; WordPress-style document rules, "moderate"): off 0
  prefetches, on 3; the click took the prefetched pages (click → page 455 → 441 ms and 479 → 458 ms with a
  400 ms server; in the test the prefetch starts at pointer-down, so the gain is the press-to-click time).
  A link whose prefetch got **503** opens the real page in both modes (the April 2026 blank-page regression,
  WebKit bug 312221, does not reproduce in 22625.2.8).
- onemileatatime.com (the site of that bug; WordPress document rules), real clicks, flag on: every link
  opened a full page; two of four were served by the prefetch (`deliveryType` `navigational-prefetch`,
  request → response 346 → 0 ms and 466 → 358 ms vs off).
- Not checked: whether BlockerKit's rules apply to prefetch requests (the rules are the site's own
  same-site URLs); in Performance mode a pressed link may be fetched by both the prefetch and Kite's Preloader.

### Before → after (release bench builds, base = `main` at bc8e8bc9)

Memory and idle cost (`scripts/bench-memory.sh 1,5,20`, local pages, three interleaved runs; MB phys_footprint
of all Kite processes, idle CPU over 30 s). The first new-build launch of the first run compiled the blocker's
lists (an extra 92 MB helper, 13.6 s CPU); that one sample is left out.

| Tabs | Total MB base → new | Web content MB | Idle CPU ms | After tab sleep MB |
|---|---|---|---|---|
| 1 | 129.6–129.7 → 126.1–130.1 | 69.3 → 69.2–69.4 | 10–11 → 10–11 | — |
| 5 | 220.8–221.4 → 216.8–220.9 | 152.3–152.5 → 152.3–152.6 | 299–302 → 277–287 | 130.5–134.4 → 129.9–130.4 |
| 20 | 552.7–569.3 → 565.0–568.5 | 467.7–483.9 → 483.1–483.6 | 1024–1054 → 1053–1091 | 136.2–137.4 → 135.7–137.0 |

The 20-tab spread is the same in both builds (base alone: 468–484 MB web content, 1024–1054 ms CPU).
"+30 s after sleep" varies 130–224 MB in both builds (WebKit's lingering page-less processes, "WebKit facts").

Everyday navigations (`scripts/bench-perceived.sh 3`, medians over 12, ms to visually complete):
typed other site 179 → 176, typed new site 176 → 178, typed same site 140 → 149 (p25–p75 8–160 vs 147–151),
link click 151 → 150, back 61 → 60, forward 58 → 60, back without cache 160 → 159, forward without cache
61 → 63, reload 5 → 5, ⌘-clicked tab 38 → 36, slept tab 164 → 170, slept tab hovered 149 → 153, live tab
21 → 17, new tab typed 167 → 168. Page loads (`scripts/bench-loads.sh "" 3`, first paint, n=15): typed new
site 83.0 → 83.7, same site 34.5 → 31.5, other site 39.9 → 37.4, link click 30.0 → 33.8, back 32.5 → 33.0,
forward 41.2 → 41.3, reload 32.9 → 32.8, new tab 53.7 → 54.4. All within the runs' spread: no change.
Local pages are http, so speculation rules don't act in these benches.

### Tests

- `-KiteEngineSelfTest YES`: 39 passed, 0 failed (process cache off); with `-KiteProcessCache YES` all
  cache checks pass (the closed tab's process is taken back by the next tab of its site, the cache is emptied
  above 3 processes and when a tab sleeps).
- Perf 108/1, Memory 40/0, Preload 231/0, AgentTabs 79/0, Undo 455/0, Fullscreen 171–173 of 175.
  Perf's one failure ("the Window menu lists the windows opened before the menu") and the Fullscreen raster
  timing failures happen identically with `-KiteClosePages NO -KiteAdaptiveFrameRate NO -KiteAggressiveSuspension NO`:
  not from this change. One Undo run had 9 Vertical-layout failures that did not repeat in two later runs
  (with and without the changes).

## Speedometer 3.1: the autofill script made DOM-heavy pages up to 4x slower (2026-12-09)

The owner measured Speedometer 3.1 on screen (M1 Pro, macOS 27): Chrome 37.1, Brave 34.7, Safari 30.9, **Kite 23.3**.
Speedometer drives 20 real web apps (TodoMVC in 12 frameworks, two news sites, two editors, three chart libraries, a
dashboard) through scripted clicks and key presses, and times each step's script plus the rendering work up to the
next frame; the score is runs per minute (higher is better), so it rates how fast pages react, not how fast they
load.

Measured off-screen with the research driver (`scripts/research/xb/lib.mjs`, bench build, `?startAutomatically
&iterationCount=5`, browsers one at a time, two interleaved rounds; off-screen windows render near 60 fps in every
variant). A bench-only switch, `KITE_BENCH_SKIP=password,autofill,loginsync,fullscreen,media,video,linkpreload,linknet`,
leaves Kite's page scripts out one by one (`Bench.skippedScripts`, `WebEngine.configureFresh`).

| Variant | Score |
|---|---|
| Plain WKWebView (`-KiteBenchPlain YES`, WebKit's defaults) | 34.5 |
| Kite before | 20.9 to 21.3 |
| Kite without its page scripts (`-KiteBenchNoPageScripts YES`) | 28.1 to 29.3 |
| Kite without the autofill script only | 28.6 (every other script alone: within ±1 %) |
| **Kite with the fix** | **28.3** (= without autofill) |
| Kite with the fix, ad blocker off | 34.5 (= plain WebKit) |

Cause: the address and card script (`Autofill/AutofillScript.swift`) read the whole form, or the whole document, on
every Enter and every button click, to decide whether to offer saving an address: every field classified, with
its `<label>` text. TodoMVC adds, completes and deletes 100 items by key presses and clicks, so the suites ran 2 to
4x slower (ES6-Webpack 3.8x, Backbone 3.2x, Preact 3.1x, Vue 2.7x, Angular 2.0x). Now a field is classified once, at
its first `input` or `change` event, and a form is read when sent only if one of its fields changed and is an address
or card part. Autofill self-test 27/0.

What is left is the ad blocker (fixed Kite 26.8 to 28.3, blocker off 32 to 34.5, same rounds): BLOCKERKIT_RESEARCH_OFF
`generic,bootstrap` alone gives 32.9 (generic 30.4, bootstrap 28.5, lists 30.0, plan 29.4, cookielist 28.8; noisier
round). The generic element-hiding script runs in every frame and Speedometer makes a new frame for every suite.

### Speedometer 3.1, part 2: generic element hiding without compromising ad blocking (2026-12-09)

Per-suite breakdown (`kite` 26.6 vs `BLOCKERKIT_RESEARCH_OFF=generic` 30.7 vs `-adBlocking NO` 32.0) showed two causes
in `GenericCosmetics` / `InjectionBuilder`:
1. **Cross-component `$generichide` / `$elemhide` / `$document` exceptions (`GenericCosmetics.swift`).** Each component
   checked only its own exception table, so the 2,867 `$generichide` exceptions in `generic-ads` (including
   `@@||browserbench.org^$generichide`, Google Docs, GitHub) did not disable `generic-cookies` (15,066 selectors),
   leaving its `MutationObserver` running on every suite (TodoMVC-jQuery 159.8 ms vs 79.5 ms without generic). Now an
   exception in any active component disables generic hiding across all active components (AdGuard / uBO semantics).
2. **Microtask-free scanning + whole-host exception fast path (`InjectionBuilder.swift`, `ContentBlocker.swift`).**
   For all normal sites without `$generichide`, `genericCosmeticsScript` now defers DOM tree/attribute scanning out of
   the `MutationObserver` microtask into the existing `setTimeout(flush, 0)` macrotask (skipping disconnected nodes and
   using direct `el.id`/`el.className` fast paths; identical selectors and hiding timing). For sites with a whole-host
   `$generichide` exception (checked across the URL, origin root, and a probe path), the main frame and same-origin
   subframes return before creating any observer, while cross-origin ad subframes still run full generic hiding.

Measured off-screen (same driver, 2 interleaved rounds × 5 iterations, strictly sequential):

| Variant | Round 0 | Round 1 | Mean |
|---|---|---|---|
| **Kite (full ad + cookie blocking)** | **32.34** | **32.95** | **32.65** |
| Kite (`-adBlocking NO`) | 32.01 | 32.99 | 32.50 |
| Plain WKWebView (`-KiteBenchPlain YES`) | 34.29 | 34.88 | 34.58 |

`blocker-smoke.sh`: ALL PASS (0 failures); `BlockerSelfTest`: 54/0.

## Launch, round 5: one-time work off the main thread (2026-12-06)

Release bench builds (`-DKITE_BENCH`, ad hoc, unhardened, symbols kept), `main` (`f5f7308`) against this
branch, `bench-launch` harness (or the same `Kite` class with a seeded profile), interleaved launches, warm
profile, median [quartiles]. Other agents were building and testing throughout (load average 8–35). Found with
`sample` attached during `KITE_BENCH_PAUSE` (xctrace cannot attach in this environment); `sample` inflates
every `dlopen` (dyld waits for the sampler), so each candidate was confirmed by an A/B, not by sample counts.

| Change | Where | Measured alone (A/B, n = 9) |
|---|---|---|
| **OpenGL's renderer query warmed on the warm-up queue.** The first `WKWebView` collects the screens' properties for the GPU process on the main thread (`CGLQueryRendererInfo`); the first query in a process loads OpenGL's renderer plugins. | `App/LaunchWarmup.swift` (`warmRendererInfo`) | `WKWebView` init 12 → 6 ms; window flushed 182 → 168, first `load` call 222 → 204, first visually non-empty layout 394 → 373, first paint 439 → 410 |
| **Bookmarks read and decoded on another core.** `BookmarkStore.init` decoded `Bookmarks.plist` with `PropertyListDecoder` (~7 µs per bookmark: 7 ms for 1,000, 35 ms for 5,000) and the Horizontal chrome needs it before the first window. `main` starts the read; `init` takes the result (waits if needed) or reads the file itself. Not in headless mode. | `Model/BookmarkStore.swift` (`Prefetch`), `App/main.swift` | 2,000 bookmarks: chrome installed 161 → 150, window flushed 185 → 168, first `load` call 219 → 204, first layout 392 → 377 |
| **Favicon lookups start neither ImageIO nor a URL session.** For a host without a raw icon, `cachedIcon` called `NSImage(contentsOf:)` on a `.png` that is usually missing, which still builds ImageIO's reader list (the "~30 ms once" of round 3, and why its raw-pixel change showed no gain in the app); the store also made its ephemeral `URLSession` when created. The `.png` is opened only when it exists; the session is lazy. | `Web/FaviconStore.swift` | Vertical, 20 restored tabs: chrome 24 → 21 ms after the window, first `load` call 226 → 221 |
| **Writing Tools UI library preloaded on the warm-up queue.** AppKit soft-links it from `+[NSTextInputContext initialize]` during `finishLaunching` (~10 ms of main thread; 5–16 ms standalone). Not in headless mode; `KITE_BENCH_WARMUP_WT=0` turns it off for A/B runs. Every other library AppKit/WebKit soft-link at launch measured < 0.5 ms (MenuBarClientCore, TextInputUI, ScreenTime, WebPrivacy, SafariSafeBrowsing…): not preloaded. | `App/LaunchWarmup.swift` | `didFinishLaunching` 117 → 103, window 198 → 189, menu installed 244 → 235, first `load` 407 → 397, first paint 433 → 423 |

### Before → after (`main` vs this branch, all four changes)

| Launch | n | Window ordered in | First `load` call | Main menu installed (shortcuts) | First visually non-empty layout | First paint / `load` event |
|---|---|---|---|---|---|---|
| Horizontal, one page | 11 | 212 → **186** | 240 → **206** | 264 → **233** | 414 → **387** | 455 → **424** / 428 → **398** |
| Vertical, restored window of 20 tabs | 9 | 218 → 213 | 250 → **233** | 274 → **256** | 425 → **405** | 472 → **451** / 439 → **420** |
| Horizontal, real session restore (20 tabs with back lists) | 9 | 213 → **198** | (web view 229 → **201**) | 264 → **243** | 413 → **394** | — |
| Horizontal, 2,000 bookmarks (seeded profile) | 9 | (flushed 224 → **173**) | 270 → **215** | 295 → **240** | 442 → **389** | — |
| First launch on a fresh profile (n = 1, indicative) | 1 | 305 → 224 | 333 → 253 | — | — | 560 → 464 / 532 → 436 |

Self-tests (debug, background, muted), both builds: Perf 109/0, Brave 156/0, Arc 238/0, Focus 201/0,
Shortcut 419/0, Undo 444/0, Settings 251/0, Security 148/0 (base 139/0: its network-dependent certificate
checks were skipped in that run), Memory 36/0, Import 92/0, Parity 133/0. A first pass at load average ~33
failed timing-dependent checks in Perf, Arc, Focus and Shortcut; rerun base and branch interleaved, both passed
everything.

### Looked at, not changed

| Idea | Result |
|---|---|
| Suggestion popup: skip `setFrame(display: true)` when the frame is unchanged (each result stage moves the window to where it is: a layout pass and a window-server fence) | Typing, 4 × 360 keys per build interleaved: median 5.4–6.0 ms per key in both. Not kept. Typing is AppKit text layout and drawing (CoreText); Kite's own share (suggestions, popup rows) is ~1 ms per key. |
| ⌘T / ⌘W | 20 / 14 ms; Kite's share is the model events, tab strip and window title (~2–3 ms); the rest is AppKit layout, text and the commit. |
| The ad blocker's first navigation at launch (policy → commit ~95 ms, ~10 ms without the blocker) | Holding the first load until the lists are attached: 93 → 67 ms (not shipped, it delays the request). Sampling the new WebContent process during a pause after the first `load` call: its main thread spends ~18 ms in `processContentRuleListsForLoad` for the main document (cold DFA bytecode in a new process) before the request goes out. A list-layout question (fewer DFA steps per URL), BlockerKit's area. |
| `WKProcessPool` creation (~10 ms, `WebEngine.init`) and `NSWindow` init (~20 ms) | Main-thread-only API, already after the window is drawn / unavoidable. |

## Ad blocker and page load: the research findings implemented (2026-12-03)

Branch `feat/research-findings`: what the three research reports of 3 December (`research/fable-gap`,
`research/astra-gap`, `research/astra2-brave-teardown`) proposed, implemented and measured. BlockerKit's
side is described in `Sources/BlockerKit/README.md`. All runs: bench build, `-KiteBackground YES` (off-screen
window, page `visible`), muted, its own profile and data store per variant, warm disk cache with new
processes per round, variants interleaved within each round in rotating order (`scripts/research/xb/loads.mjs`),
n = 10 relaunch rounds after one cold round; paired = the two variants' loads of the same site in the same
round. Other agents were building and testing on the machine throughout (load average 8–20): ranges are wide,
the paired ratios and how many pairs went which way count more than single medians.

| # | Item | Outcome |
|---|---|---|
| 1 | No `innerWidth` read at document start in subframes (generic hiding; Fable's `4a70d61`) | shipped |
| 2 | Batch late generic-hiding stylesheet changes | built two ways, measured, **not shipped** (below) |
| 3 | WebKit `redirect` actions: `$redirect` stand-ins, `$removeparam`, tracking parameters | shipped |
| 4 | Global Privacy Control | shipped, on |
| 5 | uBlock's cookie list, refusals only | shipped (510 rules) |
| 6 | Debouncing (Brave's 44 rules); CNAME-cloaked trackers (AdGuard, 99,901 hosts) | shipped |
| 7 | Site-specific hiding rules out of WebKit's lists | **not done** (below) |
| 8 | Wildcard sharding ("wildshard"), same decisions | shipped; exact-host anchoring measured by Fable, not shipped |
| 9 | `BenchScenario.runSites` pages visible; research tooling | shipped |
| 10 | First-navigation wait with the blocker on | investigated; not reproduced outside the app, no fix |

### Matching work per request (`scripts/research/dfa/dfabench.c`)

The compiled lists of `main` and of this branch, WebKit's interpreter (port) over 2,087 real request URLs of the
four A/B sites (mean 317 characters; every request of every variant's loads):

| Lists | Compiled size | DFAs | Steps per URL | Universal-rule tests per URL | µs per URL (port) |
|---|---|---|---|---|---|
| `main`: 2 even shards + cookies | 136.6 MB | 2,201 | 422,640 | 29,210 | 1,080 |
| this branch: plain + cookies + wildcard + `$removeparam` + CNAME | 183.6 MB | 1,938 | 404,660 (−4.3 %) | 29,347 | 1,034 (−4.3 %) |
| … without the CNAME list | 133.5 MB | 1,804 | 375,184 (−11.2 %) | 29,224 | 962 (−10.9 %) |

The wildcard list does the matching (334,613 steps, 1,613 state machines); a plain list costs ~26,000 steps,
nearly all of it the ~9,400 exceptions it must carry, so the CNAME list (a plain list of its own) adds ~29,500 steps
and 50 MB of compiled list. The 825 stand-in redirects at the top of each list add ~3,400 steps per list.
Fable's −17 % for wildshard was measured on lists without redirects and a corpus of shorter URLs.

### Page loads: lists (`scripts/research/xb/loads.mjs`, `ab.py`, `blockdiff.py`)

Three variants of the same bench build, differing only in the bundled lists (`KITE_BENCH_BLOCKER_DIR`, no
updates): `main` (main's lists), `classic` (this branch's rules, the old even split), `new` (this branch). CNN,
Fandom (Harry Potter article), The Verge, BBC News. Sums of per-site medians; paired: median of the per-pair
ratios over the four sites, and the pairs in which the second variant was lower.

| Comparison | first contentful paint | DOMContentLoaded | `load` |
|---|---|---|---|
| rules added, same layout: `main` → `classic` (40 pairs) | 2,022 → 1,881 ms, ×0.99 | 3,030 → 2,948, ×0.99 | 10,302 → 9,994, ×1.01 |
| wildshard: `classic` → `new`, 40 pairs (see note) | 1,881 → 1,712 ms, **×0.943**, 25 / 40 | 2,948 → 2,924, ×0.96, 25 / 40 | 9,994 → 9,024, ×0.95, 26 / 40 |
| wildshard, clean run, 12 pairs | 2,008 → 1,852 ms, ×0.90, 7 / 12 | 3,188 → 3,012, ×1.00, 6 / 12 | 10,417 → 10,413, ×0.98, 7 / 12 |

Note: in the 40-pair run the `new` variant was the app's own bundle, whose hourly list update ran during the run
(downloaded lists, same conversion, a few hundred more rules); the clean run was stopped after three rounds by
the runner's guard (a bench Kite became frontmost: macOS handed one of the owner's links to it, the problem
`e056ee3` fixes; no more app runs were made). Read together: the added rules (stand-ins, `$removeparam`,
CNAME list, cookie refusals) cost nothing measurable; wildshard is a few per cent at most on first paint, as
Fable predicted for −11 % of the matching work.

**Same decisions.** `blockdiff.py`: over all loads, a request one variant blocked and the other loaded:
`classic` vs `new` 0, `main` vs `new` 0. The differences are requests the page did not make in the other variant's
loads (CNN rotates ad URLs) and the stand-ins: gpt.js (all four sites), apstag (Fandom, The Verge), noop scripts and
texts (CNN) are now answered with stand-ins instead of failing. Hidden elements per page identical (CNN 670,
Fandom 501, BBC 24, The Verge 290–350 in every variant).

### Generic hiding: batching late answers (item 2, not shipped)

Synthetic (20,000-element page, forced style after adding 16 rules, WKWebView in this process): 33–37 ms for
`insertRule` into the adopted sheet, a new adopted sheet or `replaceSync`; 2–4 ms for a new `<style>` element (WebKit's
additive invalidation). When the new rules hide 40 elements: 73–83 vs 54–55 ms (layout dominates). A `<style>` is
refused under a CSP `style-src` without `'unsafe-inline'` (an adopted sheet is not).

Real pages (BlockerKitSmoke `--ab-generic` / `--bench-parts`, one process, interleaved, pages visible in an off-screen
window):

| Variant against the shipped script | Fandom | CNN | The Verge | BBC News |
|---|---|---|---|---|
| a `<style>` per later answer, 10 pairs: FCP / DCL / `load` paired ratio | 0.89 / 1.00 / 0.96 | 0.92 / 1.32 / 0.93 | 1.07 / 1.06 / 0.99 | 1.30 / 0.69 / 0.79 |
| … restyle after answers (forced flush after each, 3 × 6 loads, ms) | 537 / 288 / 409 vs 282 / 286 / 286 | 152 / 85 / 114 vs 122 / 80 / 86 | — | — |
| answers coalesced per 250 ms, 10 pairs: FCP / DCL / `load` | 1.23 / 1.19 / **0.42** | 1.05 / 1.05 / 0.80 | 1.04 / 1.04 / 0.88 | 1.00 / 1.70 / 1.35 |
| hidden elements | same | same | same | same (`<style>`); Fandom 502 vs 503 in 10/10 (coalesced) |

On real pages the `<style>` route is not cheaper: pages have stylesheets after `<head>`, so a sheet added there is not
appended last and WebKit resets style as for the adopted sheet. Coalescing moved Fandom's `load` a lot (its ad stack
reacts to timing) but first paint the other way, slowed BBC, and hid one element fewer on Fandom. Not shipped;
`--ab-generic --ab-candidate <file>` stays for the next attempt. Astra's 406 ms was the cost of not applying the
answers at all, an upper bound that no applied variant gets near.

### First navigation with the blocker on (item 10)

Fable measured CNN's time to first byte at 220 ms with the blocker vs 58 ms without on a session's first load. Outside
the app (a probe with this branch's five compiled lists, 184 MB, loopback page, new web view and controller per tab,
four tabs, two runs): starting a tab's web content process takes 52–66 ms with or without lists; the lists add 3–5 ms
before the request (page `fetchStart` 4–5 vs 1 ms) and 4–5 ms to the response (provisional → response 6–7 vs 2 ms);
the first tab after the files were compiled 25 ms more (cold file cache). Swapping a 50 KB per-navigation script in
`decidePolicyFor` (what BlockerKit does) added nothing measurable, and making the page issue one request before the
navigation (pre-warming the network process's copy of the lists, Fable's candidate) did not remove the 3–5 ms. So the
lists cost a few milliseconds; the 100–160 ms is something else in Kite's launch path (main-thread work at launch,
engines opening, the spare web view), which needs Kite's own timeline (`BenchResearch` events) in a run where bench
apps can be started safely again. No change made.

### Tests (final build of the branch)

`scripts/blocker-smoke.sh`: 782 checks, 0 failures (six runs: first launch, warm, without the worker, three
scenarios). Debug app, `-KiteBackground YES`: Blocker 53/0 (and 52/0 on the macOS 14–26 GPC path,
`-KiteGPCFallback YES`), Perf 109/0, Memory 36/0, Security 148/0, Media 73/0, Parity 127/0, Settings 205/0.

### Site-specific hiding out of WebKit's lists (item 7, not done)

29,000 `css-display-none` rules (21,429 ads + 7,567 cookies) cost ~29,000 flag tests per request and 24 MB of top-URL
bytecode. Keeping *identical* hiding outside WebKit means reproducing WebKit's evaluation for document loads: the
rules' top-URL conditions, and the ~5,700 exceptions after them that can match a document load (`$elemhide`,
`$document`, and plain `@@` network exceptions without a type, which in WebKit also clear hiding for that document),
for every frame at document start. Not done in this round; the measured prize is bounded by the 29,000 flag tests,
far below the wildcard machines' 335,000 steps.


## Memory with real tabs, round 3 (2026-12-02)

The site measured 6 real sites open at 2.2 GB in Kite (Chrome 2.4, Safari 3.0, Brave 3.8).
Where it goes, measured with `scripts/bench-tabs.sh` (new: real sites as tabs of one
window, every process sampled, A/B interleaved; release bench builds, bench pool):

| Process | MB, 6 news/portal tabs, ~3 min after load | What it is (`vmmap -summary`) |
|---|---|---|
| Web content, 6 processes | ~1,150–1,250 | almost all "WebKit Malloc" (DOM, JS heap: the pages' live data); JIT code 1–17 MB, graphics 5–65 MB per process |
| GPU | ~250–280 | IOSurfaces ~180 MB (the tab on screen: tiles and composited layers), CoreMedia HTTP cache 26 MB |
| UI (Kite) | 37–43 | malloc 22–26 MB; nothing of Kite's own stands out |
| Networking | 21–29 | |

Hidden tabs: WebKit already drops a hidden page's tiles and decoded images ~10 s after
it leaves the window (a synthetic page with 8 big images: 115 → 48 MB), and runs a
further cleanup after ~2 minutes (6 heavy real sites, hidden: 1,696 → 1,327 MB). What
it keeps is the page's own data, and that is what Kite now asks it to trim.

### What changed

| Change | Where | Effect |
|---|---|---|
| **A memory-pressure warning makes hidden tabs give memory back, without unloading.** Before, a warning only dropped caches (and the spare web view); tabs slept only under critical pressure. Now every hidden tab not playing audio or capturing, whose process shows nothing on screen, also gets WebKit's own suspension path run once: `prepareToSuspend` (critical memory release: full GC, JIT code, caches, decoded data, volatile layers) and an immediate resume. The page, its process and its state stay; nothing reloads. Once per hiding. The same release after a minute hidden, on the lifecycle timer, is measured below and left off (`-KiteHiddenRelease YES`): it costs switch-back speed. | `Web/TabLifecycle.swift` (`releaseHiddenTabMemory`), `Web/WebEngine.swift` (`WebKitPrivate.releaseProcessMemory`) | After a pressure warning: 6 real tabs 1,733 → **1,331 MB** (−23 %), 20 real tabs 4,863 → **3,795 MB** (−22 %); no tab reloads |
| **A tab's idle time starts when it leaves the screen.** `lastActive` was stamped only when a tab was shown, and switching **spaces** stamped neither tab: a tab read for 3+ hours then left by a space switch counted as "unused for 3 hours" and slept (reloaded) at the next 2-minute sweep. Now every way a tab leaves the screen stamps it (model `select`, `selectSpace`, and the window's shown page). Tabs only sleep less often. | `Model/BrowserModel.swift`, `UI/BrowserWindowController.swift` | No early reload after a space switch |
| MemorySelfTest: hidden-tab release (smaller process, same process, page state intact, no reload, pressure path), idle time after tab and space switches, and no leaks: 18 tabs opened, layouts switched, closed one by one and with their windows: every web view deallocated, every web content process exited. | `App/MemorySelfTest.swift` | 36 checks |
| Bench: `scripts/bench-tabs.sh` (+ `bench/tabs.py`): N real sites as tabs, per-process memory after load and later, `--vmmap`, `--pressure`, `--switch` (BenchScenario `switch`: time to switch back to each background tab: main thread, next presentation update, two animation frames). `bench-spi.sh` checks the new SPI. | `scripts/` | |

### The release after a minute hidden: measured, left off

6 real tabs (CNN, Yahoo, Fandom, Speedtest, The Verge, Forbes; the first one on screen),
one launch each, cold website data, release bench builds, MB of `phys_footprint`, median
(min–max) of 5 launches per side, interleaved. "Loaded": 45 s after the ad blocker is
ready; "3 min": 150 s later (WebKit's own hidden-page cleanups have run in both). Off = `main`
(3 launches) and this branch without the timed release (2 launches); on = with it.

| | Total | Web content | GPU | UI | Networking |
|---|---|---|---|---|---|
| Loaded, off | 1,708 (1,511–1,757) | 1,374 (1,175–1,418) | 269 (257–273) | 38 | 24 |
| Loaded, on | 1,725 (1,658–1,837) | 1,385 (1,316–1,480) | 272 (259–279) | 39 | 26 |
| 3 min, off | 1,514 (1,482–1,557) | 1,177 (1,145–1,237) | 267 (250–279) | 38 | 26 |
| **3 min, on** | **1,338 (1,306–1,432)** | **1,016 (994–1,113)** | 250 (220–280) | 38 | 26 |
| Change | **−176 MB (−12 %)** | **−161 MB (−14 %)** | −17 | 0 | 0 |

Per hidden tab the process shrinks by 20–90 MB (e.g. 296 → 220, 190 → 116, 168 → 94); the
tab on screen is untouched.

Switching back to a hidden tab (BenchScenario `switch`, same build without and with the
timed release, 6 tabs × 2 launches each, first chunk): page presented again after a median 62 ms off vs 72 ms on (34–288 vs
27–246), two animation frames 93 vs 106 ms. Per site the pairs go both ways (Yahoo 288/111
off vs 103/109 on, Forbes 71/79 vs 246/126): the difference is within the noise of these
real pages. A second chunk (same setup) went the other way (67 vs 98 ms), so pooled
(n = 24 switches per side): page presented again after a median **65 ms off vs 92 ms on**,
two frames 88 vs 127 ms; per site Speedtest +12 ms and The Verge +8 ms every time, Forbes
75 → 126–246 ms. Switching back must stay instant, so the timed release is off by default
and only memory pressure triggers it (where a slower first switch beats swapping or a
slept tab's reload). The page's memory grows back while it is on screen anyway.

### Memory pressure: before → after

Release bench builds, `main` vs this branch, interleaved, cold website data; a memory-pressure
warning (Kite's handler via SIGUSR2, as macOS's warning runs it) 45 s (6 tabs) / 60 s
(20 tabs) after the ad blocker is ready, sampled 15 s later. MB of `phys_footprint`, median
(min–max). The 20 tabs: YouTube, X, Instagram, CNN, The Verge, Reddit, GitHub, Wikipedia,
BBC, NYT, Amazon, Google, Gmail, ESPN, IMDb, Stack Overflow, Yahoo, Forbes, Speedtest, Fandom.

| | n | Total before → after the warning | Web content | GPU | UI |
|---|---|---|---|---|---|
| 6 tabs, `main` | 3 | 1,745 → 1,733 (1,704–1,761) | 1,418 → 1,424 | 253 | 38 |
| 6 tabs, this branch | 3 | 1,741 → **1,331** (1,302–1,359) | 1,413 → **1,004** | 253 | 38 |
| 20 tabs, `main` | 2 | 4,927 → 4,863 (4,612–5,114) | 4,725 → 4,660 | 58 | 65 |
| 20 tabs, this branch | 2 | 4,864 → **3,795** (3,653–3,937) | 4,655 → **3,595** | 57 | 62 |

Every hidden process shrinks (20 tabs: 575 → 385, 466 → 372, 455 → 240 MB …); the tab on
screen is untouched (861 → 861). The pages here were only a minute or two old, so part of
this WebKit would also trim by itself ~2 minutes after hiding; the 6-tab "3 min" rows above
show what is left once it has (−12 %). Nothing reloaded in any run.

### Tried, measured, not changed

| Idea | Result |
|---|---|
| Stray web content processes | The owner's long-running Kite had several idle 15–26 MB web content processes. Not reproduced: spare web view, typed and cross-site navigations, back/forward trimming, `target=_blank`, popups, session restore and closing tabs all leave only WebKit's one prewarmed process (7 MB); the 6-tab bench always has exactly 6 content processes. |
| GPU process growth after Kite's pressure handler | One 6-tab sample showed GPU 270 → 852 MB after SIGUSR2; a local reproduction with the handler alone moved nothing (a page started video). Not Kite's. |
| The same release after a minute hidden (on the lifecycle timer) | −12 % of all memory with 6 real tabs, but switching back gets slower (above): on in Efficiency mode only (since Dec 18), off in Performance; `-KiteHiddenRelease YES` forces it |
| Releasing the tab on screen when the window is in the background | Would cost the instant return to the window; not done. |

### WebKit facts (added)

- `-[WKWebView _processWillSuspendForTesting:]` sends the web content process
  `PrepareToSuspend` (WebKit's critical memory release, layers volatile, media buffering
  suspended); `_processDidResumeForTesting` resumes it. Both act on the whole process.
  Kite resumes when the completion arrives and in any case within 1 s.
- A hidden page's process is not reported suspended by `-[WKProcessPool _isWebProcessSuspended:]`
  with `inactiveSchedulingPolicy = .suspend` here; WebKit's own hidden-page cleanups
  run on timers (≈10 s: graphics; ≈2 min: more), not on suspension.
- `+[WKProcessPool _webContentProcessInfo]` lists every web content process with its state,
  web views and service workers (diagnosis).

## UI responsiveness, round 4 (2026-12-03)

Same M1 Pro / macOS 27.0.1, release bench builds (`-DKITE_BENCH`), fully off-screen.
New benchmark: `scripts/bench-interact.sh` (Bench scenario `interact`) sets up the owner's
real window, 20 tabs (8 loaded, 12 not yet, as after a restore) in 4 colour-coded groups
plus a second space, in both layouts, and times every everyday interaction from its event
(real `NSEvent`s: mouse clicks on the tab rows/strip, key events through the menu path) to
the frame committed. Tab switches also record the **first frame** the app commits (it can be
earlier than the end, see below) and when WebKit commits the **page's** next frame
(`_doAfterNextPresentationUpdate`). `stall after …` rows (in the raw output) measure how late
the main thread wakes from the pause after each interaction, i.e. work left behind.
Builds interleaved launch by launch, `--warmup 0` chunks of ≤ 20 min on the shared slot.

### What changed

| Change | Where | Measured effect (median / p95, ms) |
|---|---|---|
| **One process pool for every web view.** Kite made a fresh `WKWebViewConfiguration` per tab, and a configuration without a pool gets *its own* `WebProcessPool`. Every new pool builds WebKit's defaults again and, for its first web content process, lists every user-installed font through a synchronous font-server call (`WebProcessPool::registerUserInstalledFonts`): ~30 ms of main thread before a tab's first page can even start. Each pool also re-collects screen properties on display changes (~6 ms per pool, so 20 tabs = 20×). Now one `WKProcessPool` (WebKit's default settings, as each tab's own pool had); data stores stay per configuration. Memory unchanged (20 tabs: 572 vs 568 MB, same 25 processes; after tab sleep 137 vs 137 MB). | `Web/WebEngine.swift` | Clicking a tab whose page isn't loaded yet (restored / slept): **47.7 → 11.9** (Vertical), **48.3 → 15.0** (Horizontal); ⌘1–9 to one **41.9 → 9.3**; page on screen **122 → 112 / 121 → 81**; kite://history **113 → 66 / 102 → 58**, kite://settings **120 → 105 / 115 → 80** |
| **A tab coming back on screen never waits for its page.** WebKit blocks the app when a web view re-enters a window until its web content process has painted (`waitsForPaintAfterViewDidMoveToWindow`, up to 250 ms): every click or shortcut that switched to a busy page froze the UI. Kite suspends hidden tabs, so their last frame is what the page shows; it appears at once and the page's next frame follows as before. `_setWaitsForPaintAfterViewDidMoveToWindow:` NO. Fullscreen self-test (frame by frame) passes. | `Web/WebEngine.swift` | Click a loaded tab **17.3 / 157 → 5.7 / 21** (Vertical), **14.3 / 147 → 7.7 / 11** (Horizontal); ⌘1–9 (Horizontal) **11.8 / 158 → 7.5 / 11**; ⌃Tab **10.4 / 17 → 5.6 / 10**, **11.9 / 172 → 7.6 / 10**; isolated: pool-only build 18.0 / 182 → 5.7 / 21 |
| **Selection first, page after.** Selecting a tab whose page isn't loaded yet made its web view (the ~10–45 ms above) before the tab list could show the new selection. The tab list now updates and the frame is committed first (`BrowserChrome.showSelectionEarly`). | `UI/BrowserWindowController.swift` (`showSelectedTab`, `showSelectionFirst`), `BrowserChrome.swift`, `ArcSidebarView.swift`, `BraveTabStrip.swift` | First frame after the click **47.7 → 1.0** (Vertical), **48.3 → 2.3** (Horizontal); ⌘1–9 **41.9 → 0.9** |
| **Address and command fields declare `NSTextContentType.URL`.** For a field without a content type, AppKit's AutoFill heuristic asks SafariPlatformSupport to prepare its one-time-code popup on every focus, which builds an `NSWindow` on the main thread. | `Shared/CommandBar.swift`, `Brave/BraveOmnibox.swift`, `Brave/Panels/NewTabPage.swift` | Standalone: focus 5.4 → 1.8 ms. ⌘L **21.5 → 17.7** (Vertical, command bar), **16.4 → 9.2** (Horizontal); ⌘T **29.3 → 20.8 / 27.9 → 20.6** |
| **Esc on a page no longer opens the Task Manager.** AppKit matches a ⇧⎋ menu item on a plain ⎋, so an Esc the page didn't use ran Window ▸ Task Manager (~90 ms the first time, and a window). Found in the first-use profile. | `App/ShortcutCommands.swift` | Behaviour fix; ⇧⎋ still opens it (shortcut self-test) |

### Before → after (base = `main` + the bench scenario, kite = this branch; ms)

11 interleaved launches per build (`--warmup 0`), n = events. Horizontal ⌘W (new) is ⌘T then ⌘W of the new tab.

| Interaction | Layout | base median / p95 | kite median / p95 | n |
|---|---|---|---|---|
| Click a tab whose page isn't loaded yet | Vertical | 47.7 / 56.7 | 11.9 / 18.9 | 44 |
| Click a tab whose page isn't loaded yet | Horizontal | 48.3 / 67.1 | 15.0 / 35.6 | 44 |
| Click a tab whose page isn't loaded yet → first frame | Vertical | 47.7 / 56.7 | 1.0 / 2.3 | 44 |
| Click a tab whose page isn't loaded yet → first frame | Horizontal | 48.3 / 67.1 | 2.3 / 4.5 | 44 |
| Click a tab whose page isn't loaded yet → page frame | Vertical | 122.2 / 129.5 | 111.7 / 122.6 | 44 |
| Click a tab whose page isn't loaded yet → page frame | Horizontal | 120.8 / 138.5 | 81.4 / 102.4 | 44 |
| Click a loaded tab | Vertical | 17.3 / 157.4 | 5.7 / 20.7 | 165 |
| Click a loaded tab | Horizontal | 14.3 / 146.6 | 7.7 / 11.1 | 165 |
| Click a loaded tab → first frame | Vertical | 17.3 / 157.4 | 5.7 / 20.7 | 165 |
| Click a loaded tab → first frame | Horizontal | 14.3 / 146.6 | 7.7 / 11.1 | 165 |
| Click a loaded tab → page frame | Vertical | 21.9 / 180.5 | 24.9 / 144.3 | 165 |
| Click a loaded tab → page frame | Horizontal | 21.2 / 146.8 | 24.4 / 193.0 | 165 |
| closeTab ⌘W | Vertical | 18.2 / 25.6 | 17.0 / 24.2 | 44 |
| closeTab ⌘W | Horizontal | 12.5 / 51.1 | 8.8 / 11.9 | 44 |
| closeTab ⌘W (new) | Horizontal | 24.8 / 56.0 | 16.2 / 22.2 | 44 |
| collapseGroup | Vertical | 5.6 / 10.1 | 7.7 / 9.6 | 33 |
| collapseGroup | Horizontal | 4.8 / 8.9 | 5.3 / 9.2 | 33 |
| escape | Vertical | 2.5 / 13.4 | 1.4 / 10.5 | 44 |
| escape | Horizontal | 7.1 / 13.5 | 6.4 / 11.1 | 44 |
| escape (bar) | Vertical | 8.3 / 10.6 | 5.7 / 10.1 | 44 |
| expandGroup | Vertical | 5.8 / 9.1 | 6.2 / 9.2 | 33 |
| expandGroup | Horizontal | 6.3 / 9.0 | 4.4 / 8.8 | 33 |
| find ⌘F | Vertical | 13.2 / 53.3 | 13.6 / 57.6 | 33 |
| find ⌘F | Horizontal | 9.3 / 15.2 | 10.5 / 13.6 | 33 |
| focusAddress ⌘L | Vertical | 21.5 / 36.2 | 17.7 / 30.4 | 22 |
| focusAddress ⌘L | Horizontal | 16.4 / 22.0 | 9.2 / 13.6 | 22 |
| newTab ⌘T | Vertical | 29.3 / 50.6 | 20.8 / 43.9 | 44 |
| newTab ⌘T | Horizontal | 27.9 / 88.3 | 20.6 / 75.7 | 44 |
| newWindow | Vertical | 25.0 / 40.7 | 30.4 / 37.8 | 22 |
| newWindow | Horizontal | 24.9 / 32.2 | 22.3 / 30.2 | 22 |
| ⌃Tab (loaded tab) | Vertical | 10.4 / 17.4 | 5.6 / 10.1 | 44 |
| ⌃Tab (loaded tab) | Horizontal | 11.9 / 171.7 | 7.6 / 10.2 | 66 |
| ⌃Tab to a tab not loaded yet | Vertical | 46.8 / 58.2 | 11.7 / 20.3 | 22 |
| ⌃Tab to a tab not loaded yet → first frame | Vertical | 46.8 / 58.2 | 1.4 / 3.6 | 22 |
| ⌃Tab to a tab not loaded yet → page frame | Vertical | 118.8 / 132.2 | 108.1 / 121.1 | 22 |
| ⌃Tab (loaded tab) → first frame | Vertical | 10.4 / 17.4 | 5.6 / 10.1 | 44 |
| ⌃Tab (loaded tab) → first frame | Horizontal | 11.9 / 171.7 | 7.6 / 10.2 | 66 |
| ⌃Tab (loaded tab) → page frame | Vertical | 20.5 / 28.1 | 13.9 / 28.7 | 44 |
| ⌃Tab (loaded tab) → page frame | Horizontal | 19.4 / 179.9 | 13.4 / 118.5 | 66 |
| open kite://history | Vertical | 112.5 / 114.2 | 65.8 / 75.9 | 11 |
| open kite://history | Horizontal | 101.6 / 128.1 | 57.9 / 67.6 | 11 |
| open kite://settings | Vertical | 119.9 / 128.5 | 104.8 / 109.8 | 11 |
| open kite://settings | Horizontal | 115.1 / 120.4 | 79.7 / 92.7 | 11 |
| ⌘1–9 (loaded tab) | Vertical | 5.2 / 5.6 | 4.4 / 4.9 | 11 |
| ⌘1–9 (loaded tab) | Horizontal | 11.8 / 158.1 | 7.5 / 10.7 | 66 |
| ⌘1–9 to a tab not loaded yet | Vertical | 41.9 / 57.6 | 9.3 / 21.8 | 55 |
| ⌘1–9 to a tab not loaded yet → first frame | Vertical | 41.9 / 57.6 | 0.9 / 4.7 | 55 |
| ⌘1–9 to a tab not loaded yet → page frame | Vertical | 114.2 / 130.8 | 105.0 / 121.4 | 55 |
| ⌘1–9 (loaded tab) → first frame | Vertical | 5.2 / 5.6 | 4.4 / 4.9 | 11 |
| ⌘1–9 (loaded tab) → first frame | Horizontal | 11.8 / 158.1 | 7.5 / 10.7 | 66 |
| ⌘1–9 (loaded tab) → page frame | Vertical | 12.4 / 14.0 | 8.1 / 15.5 | 11 |
| ⌘1–9 (loaded tab) → page frame | Horizontal | 18.6 / 162.0 | 13.7 / 104.3 | 66 |
| switchSpace | Vertical | 24.4 / 184.8 | 21.9 / 31.9 | 44 |
| switchSpace | Horizontal | 14.3 / 39.4 | 9.5 / 16.0 | 44 |
| toggleSidebar | Vertical | 10.4 / 14.7 | 11.2 / 14.4 | 44 |
| type | Vertical | 9.1 / 26.5 | 9.0 / 30.1 | 198 |
| type | Horizontal | 9.9 / 18.3 | 9.3 / 16.4 | 198 |

Rebased onto `main` after the other speed rounds merged (page covers, cache model, 120 Hz…),
confirmed with 6 more interleaved launches per build (`main` + the bench vs this branch),
median / p95: not-loaded tab click 46.1 / 57 → 8.8 / 14 (Vertical), 51.1 / 58 → 13.9 / 28
(Horizontal), its first frame → 0.6 / 1.8; loaded tab click 15.9 / 180 → 5.0 / 22 and
15.6 / 192 → 6.6 / 10; ⌃Tab 9.1 → 5.6 and 11.1 / 138 → 7.9 / 11; ⌘L 23.8 → 13.1 and 16.5 → 11.2;
⌘T 27.7 → 20.8 and 27.1 → 19.5; kite://history 102 → 60 and 91 → 54; space switch
(Horizontal) 15.4 → 8.2.

### Looked at, not changed

| Idea | Result |
|---|---|
| Arc sidebar: no frame animation for rows that keep their place on a reload | ⌘W (Vertical) 18.2 → 17.0, within noise: dropped. |
| Session save reads every loaded tab's `interactionState` on the main thread (3 s after any change) | 1.0–1.5 ms for 8 tabs with 5-deep back lists: not a hitch. |
| Work left behind after an interaction (`stall after …`: late wake-up with zero timer tolerance) | ~2 ms (the floor) after every interaction in every build; no hitch to remove. |
| Building the ☰ menu (before it opens) | Vertical 2.3 → 4.5 ms in every build with the UI changes, Horizontal unchanged; not explained (the menu code is unchanged), small next to the menu's own opening. |
| Reuse / prebuild the command bar | After the AutoFill fix ⌘T is mostly AppKit text drawing in the commit; a reused bar still redraws its rows. Not done (its colours are being reworked by another branch). |
| Prebuild the find bar | Only the first ⌘F per window (~45 ms p95, Auto Layout of the bar); left lazy (launch cost). |
| Context and ☰ menus | Built in 0.3–1 / 4–6 ms: fine. |

## Scrolling and rendering smoothness (2026-12-02)

M1 Pro (ProMotion, 120 Hz), macOS 27.0.1, debug builds, A/B interleaved (base = `main` +
the probe below, 10 launches each, medians with p95 in brackets). **The display was asleep
(lid closed) the whole time**, so nothing reached the screen: no display link fired (the Motion
self-test's frame probe also counts 0 frames then) and WebKit doesn't scroll from wheel or key
events at all (its scrolling runs off the display's refresh). What could be measured: page
rendering cadence (`requestAnimationFrame`, which WebKit drives from a timer when the display
sleeps), CPU per process, UI main-thread stalls, and Core Animation's GPU cost off-screen.

### What changed

| Change | File(s) | Effect |
|---|---|---|
| **Pages render at the display's rate (120 Hz on ProMotion).** WebKit's `PreferPageRenderingUpdatesNear60FPSEnabled` (on in WKWebView and Safari) caps rendering updates, `requestAnimationFrame` and layer-tree commits at 60 Hz on a 120 Hz display, while WebKit's own scrolling and CSS-accelerated animations run at 120: everything a page moves by script (smooth-scroll libraries, scroll-linked headers, parallax, canvas, JS transitions, `IntersectionObserver` effects) stepped at half the rate of the scroll under it. Chrome, Brave and Arc render at 120. Set by key through `-[WKPreferences _setEnabled:forFeature:]` (`WebFeatureFlags`). A page that doesn't animate renders nothing either way; Low Power Mode and thermal pressure still throttle (WebKit, 30 fps). | `Web/WebEngine.swift` | Script-driven scrolling: 265 → 530 frames in 4 s, frame interval 17 → 8 ms (p95 18 → 9.5 ms) |
| **Agents' off-screen windows stay near 60 fps** (nobody sees them); a tab moved into a user's window (Show agents' tabs) gets the display's rate back. | `Agent/AgentHeadless.swift`, `Model/AgentTabs.swift` | No extra CPU for agents' background work; AgentTabs self-test checks both |
| **Scroll probe** (debug): `-KiteScrollProbe <url>` loads a page, then measures the load (UI main-thread stalls: a no-op queued on the main queue every 2 ms, timed), 4 s of script-driven scrolling, 3 s idle, 3 s of a script animation (canvas + a resized box) and, with the display awake, trackpad flicks (scroll-wheel events with gesture and momentum phases, ~120 Hz through `sendEvent`) and keyboard scrolling. Fixtures: 300 photo cards with a blurred sticky header (`heavy.html`) and a growing timeline (`feed.html`), written to `$TMPDIR/kite-scrollprobe`. | `UI/Shared/ScrollProbe.swift` | — |

### Before → after (A/B, 10 + 10 launches)

| Scenario | Metric | Base | 120 Hz |
|---|---|---|---|
| Vertical, heavy page, script scrolling 4 s | frames rendered | 265 | **530** |
| | frame interval median (p95) | 17 (18) ms | **8 (9.5) ms** |
| | web content CPU | 261 ms | 441 ms |
| | UI process main thread CPU | 152 ms | 252 ms |
| Horizontal, growing feed, script scrolling 4 s | frames rendered | 266 | **530** |
| | frame interval median (p95) | 17 (17.5) ms | **8 (9) ms** |
| | web content / UI main CPU | 224 / 141 ms | 358 / 217 ms |
| Script animation 3 s (both layouts) | frames | 205 | **409** |
| | web content CPU | 126–154 ms | 207–283 ms |
| Still page 3 s (both layouts) | web content CPU | 2.7–4.1 ms | 3.1–4.7 ms (same: nothing renders) |
| Page load (both layouts) | UI main-thread stalls > 8 ms | 0 | 0 |

The cost is CPU while a page animates by script: about +25–40 ms/s in the web content process and
+8–25 ms/s on the UI main thread (applying twice as many layer-tree commits: WebKit's
`RemoteLayerTreeDrawingAreaProxy::commitLayerTree`, ~0.4 ms each, including AppKit's overlay
scroller timers). Pages at rest, video and CSS-accelerated animations cost the same as before.

### Measured, not changed

- **Kite adds no main-thread work while a page scrolls or animates**: `sample` of the UI process
  during script scrolling shows only WebKit's commit handling. Page loads of The Verge, YouTube
  and CNN: longest UI main-thread stall 4–14 ms, none over 16 ms. Wheel events and layer-tree
  commits (WebKit's UI-side compositing is on: `WKCompositingLayer`s in Kite's process) never
  wait on Kite.
- **Kite's page scripts don't cost frames**: a feed growing while it scrolls renders the same
  with ad blocking on or off (generic hiding observer, password and fullscreen scripts).
- **Chrome compositing is cheap.** Core Animation rendered off-screen (`CARenderer` into a
  Metal texture, 1280×820 @2x, page layer moving 8 pt a frame, update rect = page card):
  bare page 0.47 ms per frame; + rounded card clip 0.54; + masked shadow 0.60; same with the
  shadow rasterized 0.60; + titlebar backdrop 0.68 (medians of 200 frames, one exploratory run
  outside the benchmark slot, so indicative only).
  The Vertical card's rounded clip, its masked shadow and AppKit's titlebar backdrop layer each
  cost under 0.1 ms per frame; `shouldRasterize` on the shadow doesn't help. Nothing to win there.
- WebKit's other scrolling settings are already on in Kite: threaded scrolling, async overflow
  and frame scrolling, momentum animator, scroll animator (smooth keyboard and mouse-wheel
  scrolling, from AppKit's `NSScrollAnimationEnabled`), smooth keyboard scrolling, passive
  wheel listeners on the document, threaded scroll-driven animations, async image decoding.
  `AggressiveTileRetentionEnabled` (keep tiles scrolled away) would trade RAM for repaint; not
  measurable without a display, left off.
- Sidebar and tab-strip animations (group collapse, rows, sidebar toggle) are Core Animation
  animations (the view's frame is final at once, the layer animates in the render server), not
  main-thread steps.

## Navigation and perceived speed (2026-12-02)

What the user *sees* after an action, not only when WebKit fires an event. New tool:
`scripts/bench-perceived.sh` captures the window server's image of Kite's own (fully
off-screen) window every ~5 ms while an action runs (`CGWindowListCreateImage` on the
app's own window, the call WebKit makes for its swipe snapshots: no screen-recording
permission, nothing on a display) and reports, from the action: the first change of the
window (chrome feedback), of the page area, the first frame with content, visually
complete (equal to the last frame from then on), and how long the page area showed a
uniform fill (**blank**) and how much of that was bright while the final page is dark
(**white flash**). Local pages with a distinct header each; every document is delayed
(80 ms, or 300 ms) to stand in for the network.

Same M1 Pro / macOS 27.0.1, release bench builds, `main` + the bench tooling ("base") vs
this branch ("kite") vs this branch with the cover switched off (`-KiteBenchNoCover YES`,
"nocover", isolates background loading and hovering). Dark mode with pages that follow
it (the owner's setting), 4 launches × 3 rounds interleaved launch by launch: n = 12 per
cell, median [p25–p75], ms. Other agents were building throughout.
## Idle CPU and energy, round 4 (2026-12-02)

Release builds (`KITE_HARDENED=0 KITE_NO_STRIP=1`, bench flag), M1 Pro, every run in the
shared bench slot, builds interleaved, real sites, display awake. Other agents were building
the whole time; spreads are given.

**Where 30 s at rest goes with six real sites open** (CNN selected; Yahoo, Fandom,
Speedtest, The Verge, Forbes in background tabs; 45 s after launch; `main`, n=5):
8.97 s CPU [7.45–9.10] in all processes: GPU process 3.0 s, CNN's web content 3.3–4.8 s,
UI process 0.8 s with ~10,000 wakeups, each background tab 10–570 ms (they are suspended).
A `sample` of the UI process: the main thread is idle 98 % of the time; what runs is
WebKit's own display link (`WebKit::DisplayLink`, `RemoteLayerTreeDisplayLinkClient`) and
layer-tree commits for the animating page. **Kite's own code does not appear** (a few
samples in the content blocker callback). With a page on screen, idle cost is the page's and
WebKit's; there is no app-side idle work left to remove.
## WebKit configuration and process model, round 4 (2026-12-02)

Same M1 Pro / macOS 27.0.1, release bench builds; "base" is `main` (`c5c3724`). Ten agents
shared the machine and one benchmark slot, so every A/B is interleaved and small.
## Launch, round 4 (2026-12-03)

Release builds, M1 Pro / macOS 27, `main` (`c5c3724`) against this branch, interleaved
launches (other agents building and benchmarking at the same time: spreads are given).
Found with Time Profiler and System Trace attached by pid after `KITE_BENCH_PAUSE` (never
`xctrace --launch`: it resolves the bundle id and may start another Kite build).

### What changed

| Change | Where | Measured effect |
|---|---|---|
| **⌘-click / middle-click tabs load in the background** (Safari and Chrome do; Kite started them only when selected), laid out at the page area's size; window.open background tabs get that size too. Loads finish while detached under `.suspend` (PerfSelfTest checks). | `Web/TabWebDelegate.swift`, `Model/Tab.swift` (`loadInBackground`) | Switching to the tab: visually complete **195 → 21 ms** (80 ms delay), **425 → 24 ms** (300 ms) |
| **No blank page between pages.** A web view with nothing painted yet (typed on the new tab page, a slept or restored tab, a background-loaded tab) goes in *under* the view on screen, which stays until WebKit's first visually non-empty layout is on screen (`_setObservedRenderingProgressEvents:` + `_doAfterNextPresentationUpdate:`), as WebKit already does between pages of one tab. The same tab's new tab page stays up to 4 s; another tab's page at most 250 ms and takes no clicks, then a plain page in the system's page color (`textBackgroundColor`) until the page painted. | `UI/BrowserChrome.swift` (`WebContainerView.showPage`), `Model/Tab.swift` (first paint), 2 lines in `UI/BrowserWindowController.swift` | Blank 120–380 ms → 0 (or the 124 ms dark placeholder on 300 ms pages); **white flash in dark mode 116 / 340 ms → 0** |
| **Hovering a sleeping tab warms it**: the pointer resting 80 ms on a tab without a web view (restored at launch, or asleep) readies the spare web view (a running web content process the tab then takes) and preconnects its site. Never in private windows; the spare still expires after 60 s. | `Web/Preconnect.swift` (`hoverTab`), `UI/Brave/BraveTabStrip.swift`, `UI/Arc/ArcTabViews.swift` | Selecting it 250 ms later: first content **195 → 132 ms** (80 ms delay), **423 → 360 ms** (300 ms) |
| Bench: `scripts/bench-perceived.sh`, `App/BenchFrames.swift`, `perceived` scenario; bench-only A/B switches `-KiteBenchNo{BackgroundLoad,Cover,TabHover} YES` (inert without `KITE_BENCH=1`) | `scripts/bench/`, `App/Bench*.swift` | — |

### Before → after (80 ms per document)

| Action | Build | Window changes | First content | Visually complete | Blank | White flash |
|---|---|---|---|---|---|---|
| Switch to a ⌘-clicked tab (2.5 s later) | base | 43 [39–51] | 195 [192–203] | 195 [192–203] | 153 [149–156] | 0 |
| | nocover | 7 [7–8] | 26 [23–30] | 26 [23–30] | 19 [16–23] | 0 |
| | **kite** | **8 [7–11]** | **21 [14–31]** | **21 [14–31]** | **0** | 0 |
| Select a slept (or restored) tab | base | 42 [35–50] | 199 [193–208] | 199 [193–208] | 154 [150–160] | 116 [115–117] |
| | **kite** | 41 [38–50] | 196 [194–205] | 196 [194–205] | **0** | **0** |
| …after resting on it 250 ms | base | 42 [39–49] | 195 [192–203] | 195 [192–203] | 153 [153–158] | 115 [114–117] |
| | **kite** | **8 [7–10]** | **132 [128–139]** | **132 [128–139]** | **0** | **0** |
| New tab, typed address | base | 13 [10–17] | 136 [128–140] | 136 [128–140] | 121 [118–127] | 0 |
| | **kite** | 13 [10–16] | 133 [131–144] | 133 [131–144] | **0** (new tab page stays) | 0 |
| Select a live tab (reference) | base / kite | 8 / 9 | 8 / 9 | 8 / 9 | 0 / 0 | 0 / 0 |

Typed address (same / other / never-visited site), link click, back and forward (with and
without the back/forward cache) and reload: unchanged (every median within 2–12 ms, inside
the spread), e.g. typed other site 167 → 155, back 34 → 32, back without cache 120 → 121.
With 300 ms documents: ⌘-clicked tab 425 → 24; slept tab white flash 340 → 0 (the old page
for 250 ms, then 124 ms of the dark placeholder instead of 376 ms of white), first content
413 → 429 (nocover 430: not the cover; not seen at 80 ms, 199 → 196); hovered 423 → 360;
new tab blank 347 → 0.

### Tried and dropped

| Idea | Result |
|---|---|
| Prewarm a web content process while typing in a live tab's address bar (`-[WKProcessPool _warmInitialProcess]`; a cross-site navigation swaps processes) | Typed never-visited site 163 [154–166] vs 153 [150–159] without (n=12): no gain; WebKit's pool usually has one ready. Dropped. |

### Notes and follow-ups

- Selecting a tab without a web view changes the window only after ~40 ms (the tab strip's
  selection, base and kite alike): `showSelectedTab` creates the WKWebView (~35 ms)
  before the chrome handles the selection. With a spare (hover) it is 8 ms. Creating the
  web view after the chrome's frame is committed would fix it for every slept or restored
  tab, but changes the order in `BrowserWindowController.handle` (tab switching's area).
- Back without the back/forward cache (TabLifecycle drops the selected tab's cache 5 min
  after its last navigation) costs a reload: 120 vs 34 ms here, more on real sites. A
  RAM trade-off kept as is.
- WebKit's empty page is white in dark mode; the placeholder covers it only after a tab
  switch. A page that takes over 4 s to paint after a typed address still shows it.
| **Quiet agents' pages rest.** Agents' off-screen windows ignore window occlusion so their pages render as if visible, and kept doing so for as long as Kite ran (agent sessions live up to 24 h). Once no agent is active (`AgentHub.idleTimeout`, 10 min, nothing in flight) or the sessions end, those pages turn occlusion detection back on (WebKit treats them like a page in a covered window: no rendering, no animation frames, throttled timers) and their media is suspended unless it plays sound; background tabs an agent kept running are suspended again (before: only when every session ended). The agent's next call wakes every rested page and waits for WebKit's activity-state update first, so the call sees a visible page. | `Agent/AgentHeadless.swift`, `AgentHub.swift`, `AgentTools.swift` | CNN in an agent's window, 60 s windows, n=4: **18.8–20.5 s → 12.0–12.6 s** CPU (UI process 1.5–1.9 s → 0.19–0.27 s). Per 30 s, n=2: 13.0 s (29.9 s in a run with a GPU spike) → 5.2 s both times; what is left is the GPU process (4.3 s: CNN's muted video keeps decoding while hidden), content 0.5–0.6 s, UI 0.13 s. Media suspension targets those 4.3 s; its own A/B never got the bench slot, so it is **unmeasured** |

Agent tabs self-test checks rest and wake (page `hidden` after rest, the next call sees it
`visible`); agent-test.sh 397/397.
## Network and page load, round 4 (2026-12-02)

Where Kite's page-load time goes on real sites, measured with release bench builds of
`main`, other agents building in parallel (interleaved runs, medians).

| Finding | Numbers |
|---|---|
| CNN warm load (`sites`, same tab, n=3 each): the gap to plain WebKit is the ad blocker, not the network. TTFB and the main document are the same in all three; the late resources are the same chain (OneTrust consent files, `registry.api.cnn.io` bundles), and it starts ~300–400 ms later with blocking on | `load` Kite 1226 / blocking off 779 / plain WebKit 753 ms; FCP 407 / 305 / 271; cold `load` 2095 / 1970 / 1944 |
| HTTP disk cache size: WKWebView apps get WebKit's "document browser" cache model. Probe: 300 × 1 MB cacheable responses from a local server | NetworkCache after the run: 66 MB (document browser) vs 303 MB, everything kept (Safari's "primary web browser"). `WKContextSetCacheModel` is global: switching back after the networking process started shrank the cache to 52 MB |
| A data store made from `_WKWebsiteDataStoreConfiguration` with default paths (e.g. to turn on speculative revalidation) shares cookies and localStorage with `WKWebsiteDataStore.default()` both ways (probe) | — |
| Protocols on CNN: mostly HTTP/2; HTTP/3 only where an Alt-Svc is already known | — |
| **WebKit runs Safari's cache model** (`kWKCacheModelPrimaryWebBrowser`, exported C SPI `WKContextSetCacheModel`, set once with the first configuration). A WKWebView app gets the document-browser model: per WebKit's `CacheModel.cpp` on this Mac a **75 MB** HTTP disk cache (Safari: **1 GB**), and per web process a 96 MB memory cache keeping ≤ 24 MB of resources no page uses (Safari: 128 MB / 64 MB, whose decoded data is dropped after 60 s). A day of browsing overflows 75 MB, so revisited sites fetched their scripts, styles and images again. | `Web/WebEngine.swift`; PerfSelfTest checks the model | Disk cache kept after 300 × 1 MB cacheable responses (off-screen probe, from the network agent): **66 MB → 303 MB** (everything). Memory, 6 real sites as tabs (`harness realtabs`, interleaved, n = 3 each): web content **1704 → 1617 MB** median (ranges 1562–1736 vs 1442–1696), total 1861 → 1759 MB: no increase. Time per load on a 30-site browse then revisit (2 reps, real network): revisit median paired −125 ms, but the first, cold pass was −169 ms too, and that run always started the base build first (warm system DNS for the second): no timing claim. |
| Bench: `harness realtabs` (N real sites as tabs, each loaded in front, then every process's memory), `harness launchsite` (launch → real site, Kite's own marks, warm store), a 40-iframe local page (`local:frames`), `bytes`/`cached` per load in `sites`, build order alternating per repetition in `sites`, bench switches `-KiteBenchDocumentCacheModel YES` and `-KiteBenchNoPageScripts YES` | `scripts/bench/harness.py`, `App/BenchScenario.swift`, `Web/WebEngine.swift` | |

### Audit: what Kite sets, against Safari's WebKit defaults

Dumped with `+[WKPreferences _features]` / `_isEnabledForFeature:` and the data store's
`_configuration` (670 features). Kite matches Safari on everything that affects loading:
process swap on cross-site navigation, back/forward cache, lazy image/iframe loading,
async-script deferral until first paint, link preload/preconnect, GPU-process DOM/canvas
rendering, 60 fps rendering updates. Off in both (testable/preview): `requestIdleCallback`,
speculation-rules prefetch, `<link rel=prefetch>`, multi-process back/forward cache, site
isolation. `_clientNavigationsRunAtForegroundPriority` is already on by default on macOS.

At document start each frame receives the fullscreen shortcut in Kite’s isolated world, MediaCompat's `window.safari` (page world, ~2 KB),
BlockerKit's bootstrap and generic hiding (BlockerKit world, 4.4 KB); at document end the
password script (Kite world); per main frame BlockerKit's per-site scripts. That is two
isolated worlds per frame (Kite, BlockerKit).

### Tried and dropped (measured)

| Idea | Result |
|---|---|
| `invisibleAutoplayNotPermitted` (a Safari setting: muted autoplay videos pause while out of view) | A local page with a muted 1080p video below the fold: 0.5–1.1 s → 3–8 ms per 30 s. But **CNN went into a runaway loop** in 2 of 11 runs with it: the page made a new video element every frame (`PlaybackSessionManagerProxy` created every ~33 ms), each requesting a blocked ad resource: 480,000–560,000 "Resource blocked by content blocker" logs per run, CNN's process at 32 s CPU per 30 s and the UI process at 7 s (each block is logged through the UI process). No other Kite run on the machine in 4 h (many CNN loads by other benchmarks) logged more than ~3,300. Six sites, n=5: 8.12 s vs 8.97 s at the median, within the spread. Dropped. |
| `hiddenPageDOMTimerThrottlingAutoIncreases` (Safari has it on: hidden pages' timers are throttled more the longer they stay hidden) | No difference within 60 s of a hidden CNN page (12.2 vs 12.0 / 12.6 s). It made MemorySelfTest's windowless test page time out (60 `setTimeout` rounds), and it would slow agents' background tabs, which run hidden. Dropped. |
| App-side idle work (timers, observers, redraws) | None found worth changing: one 120 s lifecycle timer, the NTP clock once a minute while shown, agent timers only with sessions; progress events are ignored by both layouts' chromes; the throbber is a Core Animation rotation only while loading. |

### Notes

- WebKit logs every blocked request (`CachedResourceLoader::requestResource: Resource
  blocked by content blocker`, category Network) through the UI process (`LogStream`): a
  normal CNN load logs 130–3,300 of them. Harmless normally; it is what made the UI process
  burn 7 s in the runaway loop above.
- Hidden tabs cost 10–570 ms each per 30 s right after they were hidden (WebKit suspends a
  detached web view's process shortly after); together 0.5–1.0 s of the 9 s.
| **Loading predictor** (Chrome-style): learn the first 6 https origins each site's pages used (Resource Timing, isolated world; not while blocking is off, not in private windows, cleared with history, ignored after a filter-list update) and preconnect them with the next navigation (launch, address bar, hover, typed URL) | Launch into CNN / The Verge / BBC / NYTimes, base vs predictor vs the same build with it off, 8 runs each, interleaved: paired median Δ vs off: first paint 0 ms (faster in 16/32), commit −16 ms (19/32), `didFinish` +47 ms (14/32). No measurable gain: removed. |

### Bench tooling added

- `harness.py launch --launch-url <url>`: launch straight into a real site (website data kept
  across runs, so runs after the first are warm); `load` = the first `didFinish`.
- `--kite label=App::env:NAME=VALUE`: per-build environment (bench switches) next to launch arguments.
- `KITE_BENCH_WATERFALL=1`: every resource's phases, protocol and size in `sites` results, and
  the first page's timing in launch runs (`result` lines, metric `firstPage`).
- `sites` runs record all processes' memory at the end (`memory at end` row).
| Website data store configured as Safari's: `networkCacheSpeculativeValidationEnabled` (the HTTP cache records a page's subresources and revalidates them while the next visit's HTML is still loading) and `fastServerTrustEvaluationEnabled` (certificates the system accepts are accepted in the networking process; without it each new TLS connection asks the app's main thread). Both are off for WKWebView stores and can only be set when a store is created (`_WKWebsiteDataStoreConfiguration` + `+[WKWebsiteDataStore _storeWithConfiguration:]`; a configuration with WebKit's default folders shares cookies and storage with `.default()` both ways, and a self-signed certificate still reaches the navigation delegate, so certificate exceptions keep working). | Without fast trust, an off-screen WKWebView sent **~17 server-trust challenges per page** to the main thread (85 over 5 news sites; with it 0). But launch → real site (`launchsite`, 5 interleaved reps × CNN / The Verge / Yahoo, warm): base / plain store / Safari store **first commit 442 / 435 / 455 ms, first paint-ready layout 804 / 656 / 816, `didFinish` 3458 / 3422 / 3392 (CNN); The Verge 933 / 940 / 928; Yahoo 1127 / 1141 / 1076**: no difference. The off-screen probe on the user's six sites (no ad blocker, 2 rounds) was noise-dominated (CNN 4.5–13.5 s). Dropped: no measurable gain, and the default profile would run on a second WebKit session over the same folders. |
| Own process pool, process prewarming, `_warmInitialProcess` | See round 2: no gain. Unchanged. |

### Notes

- Background tabs opened with ⌘-click don't load until selected (lazy `Tab`): the
  navigation agent owns that change (load in background, sized to the page area).
- WKWebView apps with `-KiteDataDir` (tests) still use the bundle's default website data
  store folders (`com.arturberkovics.kite`), i.e. the same cookies and cache as the user's Kite.
- The bench slot was shared by ten agents; the iframe script-cost A/B (`local:frames`:
  base / new / `-KiteBenchNoPageScripts` / plain WebKit) is in place but did not get a slot.
| **Launch warm-up on another core.** From `main` to `didFinishLaunching` the main thread spends ~80 ms in AppKit, two thirds of it blocked (window-server connection with a TCC preflight 12 ms, display init 12 ms, LaunchServices check-in, launch-disclosure TCC 6 ms), while the other cores idle. A background queue started at `main` now draws the chrome's SF Symbol masks the last launch used (recorded at the end of each launch, `Caches/LaunchSymbols.plist`) and runs the LaunchServices query WebKit makes when the first data store is created. The main thread takes a warm mask if it is ready and draws it itself otherwise; a self-test checks a warm mask is the same bitmap. | `App/LaunchWarmup.swift`, `SymbolImages` in `UI/Shared/SharedViews.swift`, `App/main.swift` | Vertical: chrome install 31 → 18 ms, window on screen 218 → 201 ms, first visually non-empty layout 423 → 400 ms (20 of 20 masks warm from the second launch on); WebKit's LaunchServices query 9 → 3 ms (profile). Horizontal draws no masks at launch: unchanged |
| **Pages get the system's fonts only, as in Safari** (`_shouldAllowUserInstalledFonts` off; Safari has done this since Safari 12 against fingerprinting). WebKit otherwise lists every installed font on the main thread for the first web process of each process pool, and every `WKWebViewConfiguration` has its own pool: 25–35 ms in the first `load` of every tab's web view (launch, each new tab, each restored or slept tab when first shown). | `Features.configure` | First `load` call at launch ~25 ms sooner, first page ~14 ms sooner (below); standalone, every new web view's first load 26–36 → 2 ms of main thread |
| Bench: `--launch-url <url>` (launch into a real site, timed by Kite's own marks), `label=app::@ENV=value` per-build environment switches, quartiles in the launch report; `KITE_BENCH_WARMUP=0` turns the warm-up off | `scripts/bench/harness.py` | — |

### Before → after (release, interleaved launches, median [quartiles])

`main` = `c5c3724`; "warm-up" = this branch without the font change; "both" = this branch.
Local page (`--restore-tabs 20`: a restored window of 20 tabs, the first selected), and a real
site (`--launch-url https://edition.cnn.com/`, warm HTTP cache, network noise).

| Vertical, restored 20-tab window (n = 10 each) | `main` | warm-up | both |
|---|---|---|---|
| Window on screen | 214 [211–217] | 201 [197–203] | **199** [199–202] |
| Chrome built | 31 | 18 | 18 |
| First `load` call | 271 [268–273] | 253 [247–255] | **227** [224–230] |
| Main menu installed (shortcuts work) | 306 | 287 | **264** |
| First commit | 407 [405–408] | 388 [383–389] | **374** [370–377] |
| First visually non-empty layout | 416 [414–417] | 397 [392–398] | **383** [380–386] |
| `load` event | 428 [426–429] | 409 [404–411] | **395** [393–398] |

| Vertical, launch into cnn.com (n = 7 each) | `main` | warm-up | both |
|---|---|---|---|
| Window on screen | 202 [200–205] | 184 [183–191] | **185** [183–188] |
| First policy decision | 330 [325–336] | 305 [303–311] | **281** [277–283] |
| First commit | 452 [447–459] | 423 [422–430] | **398** [397–402] |
| First visually non-empty layout | 795 [726–805] | 770 [766–783] | **748** [743–761] |
| First meaningful paint | 1083 [863–1102] | 1064 [1057–1076] | **1036** [1032–1050] |
| `load` (CNN's own, network-bound) | 3230 [3177–3276] | 3209 [3118–3483] | 3188 [3040–3274] (same) |

| Horizontal, restored 20-tab window (n = 10 each) | `main` | both |
|---|---|---|
| Window on screen | 183 [181–185] | 185 [181–188] (same: no masks to warm) |
| First `load` call | 240 | **212** |
| First visually non-empty layout | 385 [382–387] | **358** [357–362] |
| `load` event | 397 [396–398] | **372** [370–375] |

The measured builds also started the ad blocker at the top of `didFinishLaunching` (see
below: no effect, dropped before merging); the attribution run (Vertical, n = 5–6) put
window 218 → 201 ms and first layout 423 → 400 ms on the warm-up alone.

### Where the time goes now (Time Profiler + System Trace, warm launch, Vertical, one page)

| Stage | Main thread |
|---|---|
| process start → `main` | ~10 ms (dyld; everything from the shared cache) |
| `main` → `willFinishLaunching` | ~80 ms, ~25 ms of it running (`NSApplication` init: Safe Aperture LaunchServices lookup 9 ms, class init); the rest blocked in the window-server, TCC and LaunchServices calls above. Any AppKit app pays this. |
| `didFinishLaunching` → window created | ~30 ms: `NSWindow` init 20 ms (theme frame, title buttons, full-screen behaviour), the window model |
| chrome (Vertical) | ~24–35 ms before, ~10–14 ms with warm masks: sidebar views, address pill, 20 tab rows |
| first display + commit | ~30 ms: layout, layer drawing, window-server commit, AppKit's window transform animation set-up |
| WebKit configuration + `WKWebView` | ~40 ms: data store (LaunchServices query), preferences, process pool, GPU process screen properties (synchronous IPC) |
| first `load` | ~33 ms before (20 ms of it the font list), ~15 ms now; the web content process is spawned here and needs ~100 ms before the first policy decision |
| policy → commit, local page | ~70 ms with the ad blocker, ~10 ms without (the first request waits for the rule lists in the network process); the first layout then follows sooner, so the blocker's net cost at launch is ~15 ms |
| menu bar (deferred) | ~22 ms, 10 ms of it AppKit loading the Writing Tools UI library |

### Measured, not changed

| Idea | Result |
|---|---|
| **One shared `WKProcessPool`** for every web view | Each new web view's first load 30–34 → 3–5 ms of main thread (6 tabs, in Kite), memory equal. Not changed: WebKit's back/forward cache capacity (2 suspended pages at the default cache model) is per pool, so one pool turns it from per tab into global; a cross-site Back would reload more often. A process-model decision (and the font change above already removes most of the per-pool cost). Note for prewarming: `WKWebViewConfiguration().processPool` is a new pool, not the one web views use, so `_warmInitialProcess` on it warms a process no tab takes. |
| `_warmInitialProcess` at `didFinishLaunching` (again) | 55 ms of main thread before the window (pool + WebKit setup + process), and no earlier process for the tab (another pool, above). Dropped. |
| Warm CoreText's font list in the background for WebKit's font scan | WebKit's scan is not cached by CoreText (standalone: 13.8 ms first, 5.7 ms each later call; in Kite still ~20 ms). Dropped (the system-fonts change removes the scan). |
| Load the Writing Tools UI library in the background before the menu is set | Not tried: running a private framework's initializers off the main thread is a risk for ~10 ms that is already after the first window and page load call. |
| Start the ad blocker at the top of `didFinishLaunching` instead of after the first window | Its lookups and engines still finish only when the main thread is free again: lists ready 293 vs 293 ms, window 200 vs 201, first layout 397 vs 400 (n = 5–6). Dropped. |
| Decode the session file once instead of three times | 0.2–0.4 ms per decode for 20–40 tabs with back lists. Not worth a change. (Done 2026-12-09 with the compressed session file, which adds a decompression.) |
| AppKit's window open animation (`_NSWindowTransformAnimation`, started when the first window is ordered in) | Removing it (`animationBehavior = .none`) would make the window look complete sooner in a real launch, but changes how it appears. Left as is. |

## Size, suggestions and launch stages, round 3 (2026-12-01)

Same M1 Pro / macOS 27.0.1, release builds. "Before" is `main` (`1e21db1` for size,
launch and memory; `d01c75b` for idle, page loads and input), "after" is this branch on
the same commit. Other agents were building the whole time (load average 6–35), so
every A/B is interleaved and reported with its spread; treat differences under ~10 %
as noise. All benchmark windows are fully off-screen (see Methodology).

### What changed

| Change | Where | Measured effect |
|---|---|---|
| **App target built with `-Osize`** (BlockerKit and the vendored filter engine stay `-O`). The earlier `-Osize` verdict (+30 ms window, 2 A/B pairs on a 430 KB binary) did not reproduce on today's 6 MB binary. | `Package.swift` | Binary 6.21 → 5.17 MB with the two rows below. Interleaved input A/B (160–1,440 events per cell): tab switch 4.67 → 4.68 ms (Brave), 4.99 → 4.92 ms (Safari), typing 5.77 → 5.57 ms, ⌘L 7.63 → 7.29 ms; new tab, new window, preset switch and kite:// pages within noise; launch below |
| **`ImportCrypto`: byte arrays instead of nested `Data.withUnsafeBytes`.** Each nesting level multiplies the inlined code by `Data`'s four storage forms: `cbc` alone was 59 KB of machine code, `pbkdf2` 15 KB. | `Features/Import/ImportCrypto.swift` | −70 KB at `-O`; import self-test 92/92 |
| **Benchmark scenarios only in debug and bench builds** (`-Xswiftc -DKITE_BENCH`, passed by `scripts/bench/common.sh`). Launch marks, memory and idle benchmarks work in every build. | `App/BenchScenario.swift` | −100 KB at `-O` (−60 KB at `-Osize`) |
| **Internal pages stored LZFSE-compressed in the bundle** (HTML, CSS, JS, SVG; licences stay readable), read through `BundledPages`. | `scripts/build-app.sh`, `Web/InternalPages.swift`, `Features/Features.swift` | `Pages/` 388 → 148 KB; kite:// pages load in 28–32 ms before and after |
| **Ad-block data recompressed** with a 16 MiB xz dictionary (Apple's encoder: level 6, 8 MiB). Same bytes after decompression (manifest hashes unchanged), same decode speed, +7 MB peak while a first launch decodes a list. | `scripts/blocker-recompress.sh` (run by `blocker-build-data.sh`), `Resources/Blocker/*.lzma` | 3,457 → 3,266 KB; blocker smoke: all pass |
| Identical licence texts ship once (four GPL-3.0 copies of 35 KB: the others point to the first). | `scripts/build-app.sh` | −105 KB |
| **History suggestions through a host index.** Suggestions rank sites whose host starts with the typed text first; those are now found alone through `visits_host` and, when they fill the list, are the whole answer (same rows as before, checked). Otherwise the full scan runs, with two `LIKE`s per row instead of four. A newer search supersedes queued and running ones (SQLite progress handler), and searches run at user-initiated priority instead of utility. | `Model/HistoryStore.swift` | 100,000-row history (standalone harness on the same file, old vs new code): per keystroke 32–37 → **1.5–7 ms** when a site matches, 33 → 29 ms otherwise; typing at 15 ms per key, last key → rows **246–615 → ~27 ms** (stale queries no longer queue) |
| **Favicons stored as raw pixels** (`<host>.rgba`, 32×32 premultiplied RGBA, one 4 KB disk block like the PNG before); older PNGs are still read and rewritten when first used. | `Web/FaviconStore.swift` | Standalone: 50 icons 8.6–10 ms to open + 4 ms first draw (+ ~30 ms once for ImageIO's PNG reader) → 1.4–1.6 ms + 0.7–0.9 ms. **In the app no gain was measurable**: a restored 30-tab session with 30 cached icons opens its window in 300 vs 292 ms (Safari) and 231 vs 239 ms (Arc), n=9, sd 13–26. Kept for its lower per-icon cost; see follow-ups |
| Launch stage marks (`windowCreated`, `chromeInstalled`, `windowDisplayed`, `windowFlushed`, `webConfiguration`, `webViewCreated`); `KITE_NO_STRIP=1` keeps symbols for `sample` (with `KITE_HARDENED=0`) | `UI/BrowserWindowController.swift`, `Model/Tab.swift`, `scripts/build-app.sh` | Stage table below |
| Harness: `--favicons` (pages have an icon; `--session` puts every tab on its own site), no access to the real profile, cleanup limited to what a run started, no window on any display | `scripts/bench/` | See Methodology |

### Before → after

| Metric | Before | After |
|---|---|---|
| Release app on disk | 11,144 KB | **9,612 KB** (−13.7 %) |
| Main binary | 6,208 KB | **5,171 KB** |
| `Resources/Blocker` / `Pages` / icons | 4,096 / 388 / 552 KB | 3,816 / 148 / 552 KB |
| Window on screen after launch (11 interleaved runs, median ± sd) | 181 ± 4 ms | 178 ± 6 ms (same) |
| First page `load` / first paint after launch | 395 ± 8 / 419 ± 9 ms | 392 ± 9 / 419 ± 8 ms (same) |
| Restored 30-tab session with icons: window, Safari / Arc (n=9) | 300 / 231 ms | 292 / 239 ms (same) |
| Tab switch ⌘1/⌘2, Brave / Safari (interleaved, n=320 each) | 4.6 / 5.0 ms | 4.6 / 4.9 ms (same) |
| Typing a character with suggestions (n=1,440) | 5.8 ms | 5.6 ms (same) |
| History suggestions per keystroke, 100k-row history, site match / other text | 32–37 / 33 ms | **1.5–7** / 29 ms |
| UI process, 1 tab, Safari / Brave / Arc | 36.5 / 31.5 / 34.9 MB | 36.4 / 32.0 / 34.9 MB (same) |
| Total memory, 5 / 20 tabs (all processes); 20 tabs after sleeping background tabs | 223.5 / 564.9 MB; 134.1 MB | 224.3 / 567.9 MB; 135.7 MB (same) |
| Total memory, 1 tab, warm profile: Safari / Brave / Arc | 136.9 / 131.6 / 125.4 MB | 136.9 / 136.8 / 125.7 MB (same) |
| Idle CPU / wakeups per 30 s, new tab page, UI process: Safari / Brave / Arc | 2.6 ms / 2, 3.0 / 4, 1.6 / 2 | 0.7 / 4, 1.1 / 4, 0.6 / 3 (all at the floor) |
| Idle CPU / wakeups per 30 s, 1 tab, all processes: Safari / Brave / Arc | 9 ms / 158, 9 / 135, 12 / 182 | 7 / 133, 9 / 131, 6 / 129 (same) |

Launch is unchanged: this round found nothing left of Kite's own on the launch path
worth moving (stage table below). Memory and idle cost are unchanged too: the UI process
is already within 1 MB of a bare WKWebView app.

Two things to know when comparing with earlier rounds (both from `main`, not this branch):

- **20 tabs now means 20 web content processes** (565 MB): tabs sleep only after the
  user's setting (3 h by default), and the 8-live-tab cap is gone. Earlier rounds measured
  289 MB with the cap.
- **Idle numbers with several tabs are inflated in test mode.** Test windows are fully
  off-screen and their web views ignore window occlusion, so pages keep running: the UI
  process woke ~1,000 times per 30 s with 5 tabs and ~4,200 with 20 (before and after
  alike), against 222 and 372 for all processes in the first round. A normal launch keeps
  occlusion detection, so this needs a check there before reading it as a regression.

Page loads on the harness's local pages (3 launches × 5 rounds, interleaved; ms to first
visually non-empty layout / `load`; machine load 18–37 during this run):

| Action | Before | After | Plain WebKit |
|---|---|---|---|
| Typed address, never-visited site | 49 / 54 | 58 / 64 | 55 / 59 |
| Typed address, same site | 19 / 20 | 20 / 22 | 16 / 17 |
| Typed address, other (visited) site | 29 / 31 | 22 / 25 | 21 / 22 |
| Link click | 19 / 19 | 17 / 19 | 15 / 16 |
| Back / forward | 15 / 19, 15 / 19 | 14 / 20, 14 / 18 | 18 / 23, 18 / 24 |
| Reload | 11 / 14 | 11 / 15 | 16 / 20 |
| New tab, typed address | 32 / 34 | 34 / 38 | 32 / 34 |

Nothing in this round touches page loading; the rows differ by noise. Real sites and the
per-site memory table (`bench-sites.sh`, `bench-pages.sh`) were not re-run this round.

### Where launch time goes now

Stage marks, median of 7 launches (`94f3a8c` + marks, one page, ms since process creation):

| Stage | Brave | Safari | Arc |
|---|---|---|---|
| `main` → `didFinishLaunching` (AppKit; a bare app: ~87) | 90 | 88 | 90 |
| First `NSWindow` created | +31 | +30 | +31 |
| Chrome built and installed | +9 | +39 | +25 |
| Window laid out and drawn | +21 | +49 | +24 |
| Committed to the window server | +9 | +11 | +10 |
| `WKWebViewConfiguration` (data store 6.6, preferences 5.6, Kite's scripts and handlers ~1.5) | +16 | +15 | +14 |
| `WKWebView` created | +18 | +18 | +16 |
| Observers, preconnect (4.6), first `load` call (32) | +38 | +38 | +43 |
| Window on screen (harness) | 176 | 233 | 196 |

- Kite's own share before the window is the chrome: 30 ms in Brave, 49 in Arc, 88 in
  Safari. Safari's is AppKit's `NSToolbar`: a profile of preset switches shows ~58 ms per
  install inside `-[NSToolbarView layout]` (Liquid Glass item layout) and ~11 ms in
  `-[NSWindow setToolbar:]`; Kite's own Safari views are ~20 ms.
- From the window to the first visually non-empty layout, Kite takes 235 ms, the same
  app with ad blocking off 228 ms and with plain WebKit 215 ms (9 interleaved runs). The
  ad blocker moves time rather than adding much: the first commit waits for the rule
  lists (policy → commit 73 ms vs 10 ms), then layout follows in 9 ms instead of 64.
- The UI process is 26 MB with a page (`footprint`; a bare WKWebView app: 25 MB): 15 MB
  malloc, of which ~7 MB live. Nothing of Kite's own stands out in `heap`.

### Measured, not changed

| Idea | Result |
|---|---|
| `-Osize` for BlockerKit and the filter engine too | Another ~0.3 MB (binary 4.8 MB). Not taken: list conversion and matching are the ad blocker's hot paths, and that performance belongs to the ad-blocking work |
| Icons (`AppIcon.icns` 304 KB + `Assets.car` 248 KB) | The `.icns` is the fallback before macOS 26; dropping its 256/512 pt non-Retina copies would save ~70 KB. Left to the logo scripts |
| Public suffix list (`psl/common.bin`, 479 KB) compressed | It is memory-mapped: compressing it would trade 330 KB of disk for 480 KB of dirty memory |
| Safari preset: avoid the forced titlebar layout before the toolbar is set (~10 ms per install) | The traffic-light placement depends on that layout; not worth the risk |
| Reflection metadata off (`-disable-reflection-metadata`, ~100 KB) | Enum case names in string interpolation depend on it |

### Follow-ups

- A launch A/B on `d01c75b` (11 pairs) once showed the branch ahead in every stage
  (window 199 → 184 ms, first page 502 → 409 ms). It did not reproduce on `94f3a8c`,
  `891dfd5` or `1e21db1` (181 vs 178 ms, sd 4–6): an artifact of that run (the "before"
  app had just been built), not a gain.
- **Favicons in the app**: find out why the standalone saving doesn't show in the
  restored-session launch (icons possibly not requested before the window, or the PNG
  reader already loaded), and whether Brave's tab strip should show cached icons for
  tabs that haven't loaded yet (it shows none today).
- `kite://history` and `kite://bookmarks` fetch `https://<host>/favicon.ico` from the
  network for every row; they could show the cached icons instead.
- Substring matches in history still scan every row (29 ms per 100,000); an FTS5
  trigram index would make them instant at the cost of a ~3× larger history file.

## Launch and page-load speed, round 2 (2026-11-30)

Same M1 Pro / macOS 27.0.1, release builds. "Before" is `cbbf304` plus the bench
tooling only (commits `7f358fb`, `59395e7`, `5d78d76`); "after" is this branch. Every
benchmark ran alone in the machine-wide bench slot, builds interleaved run by run.
The owner's display was asleep and the session locked during the whole round, so
`requestAnimationFrame` never ran: the rAF "paint" beacon of earlier rounds is missing
and **first paint is WebKit's own milestone** instead (first visually non-empty layout,
`_webView:renderingProgressDidChange:`, bench only). On real sites it is the page's
Paint Timing `first-contentful-paint`.

### What changed

| Change | Where | Measured effect |
|---|---|---|
| **Ad blocker: whole-site exceptions merged.** Every `@@\|\|site^$document` exception becomes a WebKit rule that matches any URL (`url-filter` `.*`) plus one `if-domain`; there were ~2,600 per ads shard, and WebKit weighs every any-URL rule against every request of every page. Inside an unbroken run of `ignore-previous-rules` their order doesn't matter (each one only clears the actions before the run), so each run's site exceptions are now one rule listing all their sites: the same decisions with ~2,600 fewer per-request rules. Done in `RuleBuilder` (updates) and before compiling (bundled and older downloaded lists); compiled lists get a new identifier (`….m1`), so a profile compiles its lists once after updating. | `BlockerKit/RuleBuilder.swift`, `NativeRuleLists.swift`, `Storage.swift` | Warm first paint (5 reps): BBC 179 → **135** ms, CNN 676 → **482**, Guardian 175 → **134**; `load` 299 → 247, 1408 → 1293, 669 → 500 |
| **Ad blocker: lists compile off the main thread.** WebKit parses a list's JSON synchronously inside `compileContentRuleList…`: 250–300 ms for one of the 95,000-rule shards. BlockerKit called it on the main thread, so a first launch (3 lists) and every filter update froze the UI for ~0.8 s. The call now runs on a background queue (WebKit still calls back on the main thread), with the JSON as an 8-bit `NSString` (a Swift `String` was copied to UTF-16 first: ~50 ms per list). | `BlockerKit/NativeRuleLists.swift` | Main thread blocked per compiled list: ~300 ms → 0 (longest main run-loop gap during a compile: 7.6 ms) |
| **Preconnect a tab's first URL when its web view is created.** The request only goes out once WebKit has started the tab's web content process (~70–100 ms after the load call); the connection now starts meanwhile, and at launch WebKit's networking process starts ~30 ms earlier. Covers the window at launch, restored tabs when selected, and new tabs. | `Model/Tab.swift` | Launch: first commit 313 → **296** ms (1 tab), 375 → **306** ms (restored 12-tab session); real sites also overlap DNS/TCP/TLS with the process launch |
| Bench tooling: `scripts/bench-loads.sh` (typed address to the same / another / a never-visited site, link click, back, forward, reload, new tab; Kite, the plain-WebKit reference and Brave), `--session N` (a real saved session with back lists, restored through the normal path), WebKit's helper-process start times and rendering milestones in launch runs, `-KiteBenchPlain YES` | `scripts/bench/`, `App/Bench*.swift` | Fixed two harness bugs: the warm-up launch didn't wait for the ad-block lists (they took longer than its fixed 12 s here, so measured launches recompiled them in the background), and the memory phase measured during that compile |

### Before → after (medians)

| Metric | Before | After |
|---|---|---|
| Window on screen after launch (11 interleaved runs) | 164 ms | 163 ms (same) |
| Launch: first commit / first visually non-empty layout / `load` | 313 / 371 / 384 ms | **296 / 359 / 371 ms** |
| Launch into a restored 12-tab session with back lists (9 runs): window / first commit / `load` | 167 / 375 / 397 ms | 173 / **306** / **388** ms |
| Main thread blocked while compiling one ad-block list (first launch, updates) | ~300 ms | **~0** |
| Memory, 1 / 5 tabs (all processes) | 120.9 / 206.2 MB | 121.8 / 202.8 MB (same) |
| UI process right after a first launch compiled the lists (3 runs each) | 169–172 MB | 171–174 MB (same) |

Page loads on the harness's local pages (`scripts/bench-loads.sh`, 3 launches × 5 rounds,
interleaved; ms from the action to first visually non-empty layout / to `load`; Brave:
`load` only, Chromium reports no paint while the display sleeps):

| Action | Kite before | Kite after | Plain WebKit (Safari reference) | Brave |
|---|---|---|---|---|
| Typed address, never-visited site | 71 / 78 | 72 / 79 | 60 / 64 | — / 40 |
| Typed address, same site | 39 / 39 | 37 / 38 | 31 / 31 | — / 46 |
| Typed address, other (visited) site | 41 / 43 | 35 / 38 | 35 / 35 | — / 44 |
| Link click | 35 / 36 | 35 / 36 | 28 / 29 | — / 45 |
| Back / forward (back/forward cache) | 33 / 39, 34 / 40 | 31 / 37, 31 / 37 | 29 / 34, 32 / 38 | — / 41, — / 42 |
| Reload | 30 / 35 | 28 / 32 | 17 / 21 | — / 39 |
| New tab, typed address | 43 / 48 | 42 / 48 | 39 / 40 | — / 47 |

Local pages have nothing to block, so before/after are the same there (the fixes act on
real sites and at launch). Kite's own cost over the plain reference is 0–12 ms per
navigation (rule lists set up in each new web content process, page scripts); against
Brave (`load`), Kite is faster or equal everywhere except a navigation to a never-visited
site, where Chromium's renderer is ready sooner.


### Kite vs Safari vs Brave

Safari itself can't be driven here without touching the owner's session (it was
running) or changing its settings (remote automation). The reference is Kite's
`-KiteBenchPlain YES` mode: a WKWebView with WebKit's defaults and Safari's user agent,
none of Kite's additions, in the same app, harness and window: the same engine Safari
uses, as Safari would configure it without extensions.

Real sites (`scripts/bench-sites.sh brave 3` with `--kite before=… --kite plain=…`; network,
3 interleaved repetitions, a cold pass with fresh website data then a warm pass in the same
tab; ms, medians). Paint is the page's `first-contentful-paint`. The machine was shared with
other agents, so cold loads swing by seconds; compare warm rows. The ad-blocker rows of the
"What changed" table come from a separate 5-repetition A/B on four of these sites.

| Site | Warm first paint: Kite after / before / plain WebKit / Brave | Warm `load`: after / before / plain / Brave |
|---|---|---|
| bbc.com/news | 243 / 285 / 95 / 144 | 312 / 353 / 236 / 380 |
| cnn.com | 541 / 703 / 298 / 244 | 1250 / 1247 / 1082 / 1699 |
| theguardian.com | 138 / 182 / 60 / 100 | 512 / 629 / 245 / 359 |
| en.wikipedia.org article | 285 / 305 / 268 / 176 | 2026 / 2171 / 6336 / 198 |
| apple.com | 412 / 256 / 254 / 384 | 400 / 374 / 531 / 638 |
| nytimes.com | 686 / 826 / 613 / 680 | n/a / n/a / 1457 / 1938 (Kite's Navigation Timing had no `loadEventEnd` yet) |
| stackoverflow.com/questions | 382 / 426 / 410 / 300 | 761 / 896 / 1637 / 637 |
| google.com search | 267 / 263 / 334 / 684 | 825 / 743 / 953 / 831 |
| Sum of cold loads (navigation → `load`, all 9 sites) | 15.9 s / 18.0 s / 23.5 s / 26.9 s | |

What the plain reference shows: on ad-heavy news sites Kite's remaining cost is the ad
blocker's rule lists (plain WebKit has none); on Wikipedia the late `load` is WebKit's own
(plain WebKit is even later); elsewhere Kite and plain WebKit are within noise. Brave paints
Wikipedia and CNN sooner (Chromium's scheduler and `requestIdleCallback`).


### Where Kite differs from Safari, and what was done

- **requestIdleCallback** is a "testable" WebKit feature, default off
  (`RequestIdleCallbackEnabled`, status 4): Safari has it off too. Wikipedia's late `load`
  (~2.2–6 s here, vs ~0.6 s in Brave) is the same in the plain-WebKit reference, while its
  first paint matches Brave's. Not changed: it is WebKit's, not Kite's.
- **Content blockers.** Safari without extensions loads no rule lists; Kite loads ~200,000
  rules. That is the remaining gap on ad-heavy sites (BBC warm paint 135 ms vs 128 ms with
  blocking off; CNN 482 vs 254). The merged exceptions removed the biggest part that could
  go without changing what is blocked; the rest is per-request WebKit work proportional to
  list size (removing the hiding rules or the blocking rules alone each recovered ~5–35 ms in
  experiments). Generic hiding, BlockerKit's per-page scripts, the frame bootstrap and Kite's
  own page scripts each made no measurable difference.
- **Cache model.** WKWebView apps run WebKit's "DocumentBrowser" cache model
  (`WKContextGetCacheModel` = 1); Safari uses "PrimaryWebBrowser". It sizes the HTTP disk
  cache and the in-memory resource caches (it is one of the conditions of WebKit's process cache, which also needs `usesWebProcessCache`; see "WebKit engine settings"). Not changed:
  the larger memory caches would raise web-process memory, and the disk-cache gain only shows
  over days of browsing, which these benchmarks can't measure. Worth a deliberate decision
  (`WKContextSetCacheModel` is exported C SPI).
- **Speculative revalidation** of subresources (network cache) is off in WKWebView
  data stores (`networkCacheSpeculativeValidationEnabled` = 0) and can't be enabled for
  `WKWebsiteDataStore.default()`. Not changed.
- **Process prewarming:** WebKit's default pool already prewarms a web content process
  (one was ready before 4 of 5 navigations to a new site). See "Tried and dropped".
- **User-installed fonts:** each new web content process makes the UI process list every
  user-installed font (`registerUserInstalledFonts`, on the main thread). Safari exposes
  only system fonts to pages (fingerprinting defence); Kite still allows user fonts. Left as is
  (a privacy/compatibility decision, and its cost is hidden in the profile by sampler overhead).

### Tried and dropped (measured)

| Idea | Result |
|---|---|
| Own process pool with `prewarmsProcessesAutomatically` (Safari's setting; `_WKProcessPoolConfiguration`) | A standalone test showed a cross-site commit 211 → 61 ms, but in Kite WebKit's default pool prewarms too. Over 15 navigations to never-visited sites the own pool was *slower* (59 vs 51 ms to first paint) and cost 7–12 MB (one more idle process). Dropped. |
| Start the first web content process at `didFinishLaunching` (`_warmInitialProcess`) | First page ~15 ms sooner, window ~40 ms later (WebKit's initialization moves before the window). Dropped. |
| Start the networking process at `didFinishLaunching` (a cookie-store call) | Window +20 ms, first page unchanged (the early preconnect already starts it). Dropped. |
| Remove generic hiding / per-page scripts / Kite's page scripts on BBC and CNN | No measurable change on BBC. CNN's warm paint was 588 → 428 ms without generic hiding in one 5-rep run, but CNN's warm loads vary by ±200 ms between runs; not followed up. |
| Find the cause of the blocker's first-paint cost by removing rule groups | Lists off: BBC warm paint 146 → 54 ms. Hiding rules off: ~138 → 133. Only hiding + exception rules: 102. All any-URL rules off: 92. Only any-URL hiding rules off: 140. Led to the exception merge. |

### Notes

- `sample` attaches as a debugger, which makes every `dlopen` slow (`notifyDebuggerLoad`):
  in a sampled launch, installing the main menu (AppKit loads the Writing Tools UI library)
  took 343 ms, unsampled it is ~23 ms. Judge launch work by unsampled A/B runs.
- Launch now: process start → `main` 12 ms → `didFinishLaunching` 88 ms (a bare AppKit app:
  ~87 ms) → window ~163 ms (bare app flushed its window at ~132 ms) → first web view and load
  call 216 ms → WebKit's WebContent process starts 185 ms, networking 180 ms, GPU 166 ms →
  first policy decision 281 ms → commit 296 ms → first visually non-empty layout 359 ms.
  What's left is mostly the web content process launch (~95 ms) and WebKit's own first-page
  work, which no tried reordering shortened without delaying the window.

## Load speed and snappiness (2026-11-30)

Measured on the same M1 Pro / macOS 27.0.1, release builds, start of this work
(`c646cd0` + the bench hooks only, "before") against the end ("after"), A/B in the
same session; other agents were building in parallel, so every number is a median
of interleaved runs. Final tables: see "Before → after" below.

### What changed

| Change | Where | Measured effect |
|---|---|---|
| **Spare web view.** WebKit starts a page's web content process only at its first load (60–230 ms). The first keystroke on a new tab page, or in a command bar that opens a tab, makes one web view with `about:blank` loaded; the next tab takes it and WebKit reuses its process for the real navigation (commit in ~5 ms). Never for private windows; at most one; dropped after 60 s, on memory pressure and when ad blocking is toggled. `about:blank` is removed from the back list at the first commit (`-[WKBackForwardList _clear]`), never after a restored session state. An idle new tab page still costs no web process. | `Web/WebEngine.swift`, `Model/Tab.swift`, `Model/Suggestions.swift` | Page load in a new tab 118 → 55 ms (one keystroke typed first; ~39 ms when the spare had time to start); kite:// pages from a new tab ~120 → 46–63 ms |
| **Preconnect.** While typing: the search engine and the top history hit; links to other sites after the pointer rests 80 ms on them. In the page's own session (`-[WKWebView _preconnectToServer:]`), on a new tab page through the spare; never across sessions; one per origin per 30 s. | `Web/Preconnect.swift`, hooks in `Suggestions.swift`, `TabWebDelegate.swift` | 18 real sites × 3 launches: time to first byte 99 → 55 ms (median; paired per-site saving 31 ms) |
| **Browser shortcuts skip the page.** WebKit sends every ⌘/⌃ shortcut to the page first and acts only after the page's main thread declines it. Chromium's reserved shortcuts (new/close tab and window, reopen, ⌘1–9, next/previous tab, recent tabs, quit) now go straight to the menu bar. ⌘K, ⌘L, ⌘F, ⌘[, editing keys still reach the page first. | `KiteWebView` in `Model/Tab.swift` | ⌃Tab in Brave/Safari with a page focused never switched tabs (the page moved focus into the address bar; 291/302 ms, p90 1.5 s) → 6/11 ms; ⌘T on a busy page (Arc) 89 → 13 ms |
| **Safari suggestions reuse their rows** instead of rebuilding every row, label and symbol image 2–3 times per keystroke | `UI/Safari/SafariSearchPopup.swift` | 20.7 → 8.5 ms per keystroke |
| **Main menu installed right after the first window is on screen.** Setting it in `applicationWillFinishLaunching` made AppKit's `finishLaunching` add the Edit menu's Writing Tools / AutoFill / Dictation / Emoji items, which loads the Writing Tools UI library before any window. Visible menu items are identical (checked); the first window is registered in the Window menu. | `App/AppDelegate.swift` | Window on screen 208 → 198 ms, didFinishLaunching 121 → 98 ms (11 interleaved runs) |
| PerfSelfTest (`-KitePerfSelfTest YES`) | `App/PerfSelfTest.swift` | 74 checks: reserved shortcuts per preset, lazy restore, tab sleep + transparent reload, memory pressure, preset switch keeps pages, spare web view rules, preconnect rules, Window menu |

### Before → after (release, A/B in one session, medians)

| Metric | Before | After |
|---|---|---|
| Window on screen after launch (11 interleaved runs) | 203 ms | **191 ms** |
| didFinishLaunching | 114 ms | **93 ms** |
| First page `load` after launch | 417 ms | 410 ms (same) |
| Window on screen, restored session of 30 tabs (7 runs) | 190 ms | 183 ms (only the selected tab loads) |
| Ad-block lists ready vs first navigation policy | — | 267 ms vs 310 ms: ready before the first page |
| Page load in a new tab (⌘T, a keystroke, URL) | 120 ms | **59 ms** |
| kite:// page from a new tab | 122–126 ms | **57–70 ms** |
| ⌘T (UI only, no page) Brave / Safari / Arc | 19 / 28 / 19 ms | 22 / 32 / 19 ms (same, noise) |
| New window | 39 ms | 40 ms |
| Preset switch to Safari / Brave / Arc | 92 / 33 / 35 ms | 83 / 31 / 67 ms (n=3, noisy; code path unchanged) |
| Memory, 0 / 1 / 10 tabs (all processes) | 53.6 / 123.5 / 316 MB | 54.2 / 123.2 / 284 MB |
| 10 tabs after sleeping background tabs | 125 MB | 121 MB |
| Idle CPU per 30 s, 0 / 1 / 10 tabs (all processes) | 1 / 9 / 3 ms | 2 / 9 / 1 ms |
| Main binary / app bundle | 5,344 KB / 8.4 MB | 5,409 KB / 8.4 MB |

Input → committed frame, median (p90), 3 launches × every event:

| Action | Brave before → after | Safari before → after | Arc before → after |
|---|---|---|---|
| ⌃Tab next tab (page focused) | 175 (1,425) → **6.6 (10)** | 319 (1,488) → **7.5 (14)** | 9.9 → 8.2 |
| ⌘1–9 | 16 → **7.6** | 17 → **9.9** | 8.2 → 6.7 |
| ⌘T | 41 → **24** | 70 (354) → **39 (67)** | 33 (3,142) → **27 (30)** |
| ⌘T on a busy page | 37 (87) → **29 (31)** | 95 (133) → **32 (37)** | 38 (127) → **30 (30)** |
| ⌘1 on a busy page | 8.3 (24) → 6.0 (10) | 11 (21) → 6.8 (12) | 17 (174) → **0.5 (1.7)** |
| ⌘W | 11 → 18 (p90 19 → 25) | 31 (879) → 26 (28) | — (Arc: command bar) |
| ⌘L | 20 → 20 | 32 (878) → **14 (22)** | 26 (90) → 21 (26) |
| Typing a character (suggestions) | 13 → 13 | 21 → **14** | 9.1 → 12 |
| ⌘K command bar | 30 → 23 | 86 (670) → **29 (34)** | 34 (1,099) → 27 (33) |
| Sidebar | — (no shortcut) | 27 → 23 | 76 (483) → **8.8 (12)** |
| ⌘[ back (back/forward cache) | 49 → 32 | 62 → 58 | 33 → 32 |
| ⌘] forward | 50 → 48 | 61 → 58 | 34 → 24 |

The large "before" tails (p90 0.3–3 s) are shortcuts waiting on a page's main thread
(WebKit sends them there first); reserved shortcuts no longer do. Some non-reserved
rows (⌘K, ⌘L, sidebar) also lost their tails in this run, which is partly luck: only
the reserved ones are fixed by construction.

### Real sites: Kite vs Brave (network, 3 repetitions, ms to `load`)

Cold = fresh profile, warm = second visit in the same session. Brave runs hidden with
a throwaway profile (`--disable-renderer-backgrounding` etc.), Kite off-screen. Both
block ads.

| Site | Kite cold | Brave cold | Kite warm | Brave warm | Kite / Brave first paint (cold) |
|---|---|---|---|---|---|
| wikipedia.org article | 2,611 | 597 | 2,008 | 234 | 416 / 424 |
| apple.com | 850 | 673 | 716 | 658 | 436 / 304 |
| github.com | 656 | 820 | 373 | 417 | 617 / 588 |
| bbc.com/news | 589 | 891 | 583 | 358 | 442 / 188 |
| youtube.com | 2,593 | 3,403 | 1,132 | 727 | — / 336 |
| cnn.com | 1,952 | 1,512 | 1,638 | 800 | 1,610 / 364 |
| amazon.com, reddit.com, stackoverflow.com | not comparable: Kite (Safari user agent, fresh profile) got a small interstitial page (`load` in 150–360 ms, nothing painted) | | | | |

Wikipedia's late `load` is WebKit's (no `requestIdleCallback`, see below) and would be
the same in Safari. First paint on BBC/CNN is the ad blocker (see the notes below).
Safari itself could not be measured without changing its settings (JavaScript from
Apple Events) or driving the owner's session; Kite runs the same WebKit.

### Tried and dropped (measured)

| Idea | Result |
|---|---|
| `-[WKProcessPool _warmInitialProcess]` before a new tab | WebKit makes a prewarmed process, but new web views never take it (checked with `_prewarmedProcessIdentifiersForTesting` vs `_webProcessIdentifier`, default and custom data stores). The spare web view does what it was meant to. |
| `-[WKPreferences _setDNSPrefetchingEnabled:]` (honor `rel=dns-prefetch`) | A no-op stub in this WebKit: reads back NO after setting YES. |
| DNS-only lookup from the app process (new tab page, no web view) | Paired per-site saving 8 ms with ±200 ms spread: no reliable gain. Hints go through the spare's session instead. |
| Ending a slept tab's process with `_killWebContentProcess` / `_close` | Killing makes WebKit reload the page into a new process (no delegate to say otherwise); `_close` changed nothing. See "WebKit facts" on lingering processes. (2026-12-10: `_close` is now used for closed and slept tabs, for the case where something still holds the web view: "WebKit engine settings".) |
| `malloc_zone_pressure_relief` in the memory-pressure handler | 0.5 MB back of a 48 MB UI process: not worth it. |
| Spare web view made when a new tab page appears | Cost ~35 MB at rest (WebContent + GPU + Networking processes) for a new tab page nobody typed into. Moved to the first keystroke. |
| `requestIdleCallback` (Wikipedia's ResourceLoader defers its modules without it: `load` at ~2.5 s vs 0.6 s in Brave) | WebKit feature `RequestIdleCallbackEnabled` is "testable", not shipped in Safari: left off. |

### Notes for the ad blocker (round 1; see "Launch and page-load speed, round 2" for the cause and the fix)

- Local test pages: the blocker costs ~4 ms per load. Real sites differ a lot: BBC
  warm load 80 → 417 ms and first paint 48 → 296 ms with blocking on; CNN first paint
  580 → 1,150–1,300 ms. Removing only the 987 unconditional `css-display-none` rules
  (14,658 selectors in one global stylesheet) didn't explain it in a 2-rep A/B, so
  look at the site-specific rules / scriptlets and pages waiting on blocked scripts.
- The blocker starts (lists, engine) even when ad blocking is off.

## Ad blocker: worker process and generic-hiding restyles (2026-12-02)

Branch `t3/blocker-performance`. Details in `Sources/BlockerKit/README.md`.

### What changed

| Change | Where | Measured |
|---|---|---|
| **List compiles, the daily update and cache builds run in a short-lived worker process** (`Kite --blockerkit-worker`). WebKit's compiler and the conversion free hundreds of MB that malloc keeps in the process (large-block cache; `malloc_zone_pressure_relief` returns none), so the UI process used to carry them for the rest of the session. The app now only looks up and maps what the worker wrote. Falls back to in-process work if the worker can't start or fails. | `BlockerKit/RuleWorker.swift`, `NativeRuleLists.swift`, `ContentBlocker.swift`, `App/main.swift`, `Web/BlockerBridge.swift` | Kite memory self-test on a fresh profile (first launch, debug, n=10 each, interleaved): UI footprint with the blocker ready **168.5 MB (165–171) → 28 MB (27–28)**. Daily update (smoke `--update`, n=3 each): app footprint after it **237 MB (218–253) → 53 MB (38–68)**, peak 383 → 72 MB, same duration (~20 s). Smoke first launch (release, n=10 each, interleaved): footprint added by BlockerKit 123.3 → 1.8 MB, peak 247.7 → 28.6 MB; first list ready 5062 → 5117 ms (spread 4889–5286 vs 4917–5628), all lists 12128 → 12275 ms: unchanged. Worker start + lookup in the hardened release binary: 10–20 ms |
| **Generic element hiding changes its stylesheet far less often.** Any change to the frame's generic-hiding sheet once the DOM is large makes WebKit restyle the whole document — measured ~70–80 ms per answer on CNN's front page even for a 1-rule answer, 5–7 such answers per load. The script now skips rules the frame already has, and `GenericCosmetics` remembers per site (in memory) the tokens with selectors that its documents used; a new document of the site gets their selectors in its first answer, at document start, when restyling costs ~0 ms. Same rules, applied earlier. A site's first page in a session is unchanged. | `BlockerKit/GenericCosmetics.swift`, `InjectionBuilder.swift` | Same-site pages, real network, full blocker, old vs new BlockerKit in alternating runs (n=12–14 per page): CNN front **1235 → 1002 ms** (−19%), CNN /world 934 → 888, /politics 675 → 610, index.hu 1323 → 1240, Guardian 513 → 485, BBC front/news/sport within noise (327 → 318, 181 → 193, 351 → 336); sum of medians 5539 → 5071 ms. Instrumented restyle time after answers, CNN revisit: 316 → 100 ms (51 ms of it is CNN's own pending work) |

### Where the blocker's page-load cost was (real sites, same tab, n=12, before the change)

`BlockerKitSmoke --bench-parts` loads each page in four tabs, interleaved: plain WebKit, the
WebKit rule lists only, lists + BlockerKit's frame scripts (subframe bootstrap + generic
hiding), everything (+ the per-site plan).

| ms (load / DOMContentLoaded) | plain | lists | + frame scripts | full |
|---|---|---|---|---|
| CNN front | 948 / 408 | 935 / 402 | 1162 / 518 | 1218 / 631 |
| BBC front | 149 / 82 | 253 / 148 | 414 / 255 | 323 / 166 |
| 3,000-element local page | 9.6 | 13.5 | 19.0 | 19.4 |

The generic-hiding script itself (MutationObserver, scanning) costs 4 ms on the 3,000-element
page and 8–20 ms on BBC/CNN; the rest was the restyles above. CNN's remaining DOMContentLoaded
cost is its per-site scriptlets (94 KB page script: json-prune / xml-prune / no-fetch-if /
prevent-xhr…), which are list content.

### Tried and dropped

| Tried | Result |
|---|---|
| Shipping precompiled WebKit lists in the app (no compile on first launch) | Compiled lists are 52 + 70 + 14.5 MB (WebKit stores the source JSON with the bytecode); the first one alone is 16 MB with xz. ~45 MB more app for a once-per-profile 13 s, and they only load on the exact WebKit build. Not done; the worker removes the memory cost of compiling instead |
| A new constructed stylesheet per generic answer instead of `insertRule` into one | Same restyle cost per answer on CNN (266–288 vs 256–326 ms total) |
| Also sending tokens that two or more sites used to every document's first answer (for first visits) | First visits to 8 sites in one session, n=2–3 runs: restyle time after answers 1174 (old) → 1094 (site memory) → 1120 ms (+ common tokens); loads within noise. Dropped |
| Merging site-specific `css-display-none` rules with the same trigger to shorten WebKit's per-request walk | 21,177 rules → 18,618 distinct triggers: too few merges to matter |

## Memory and CPU (2026-11-30, round 2)

The owner saw two "Kite Web Content" processes of 300+ MB each. Measured first: real
sites one per launch, Kite (`main`, "before") against this branch ("after") and a
plain WKWebView (`scripts/bench/plainweb.swift`: Safari's WebKit and user agent with
nothing added; the owner's own Safari was running, so opening pages in it would have
changed their session). `scripts/bench-pages.sh`, release builds, bench pool.

### What Kite added on top of WebKit (before)

| Where | Cost | Cause |
|---|---|---|
| UI process | **+30 MB** (55 vs 25 MB plain) | The ad blocker's tables decoded into the heap: filter engine 7 MB, generic hiding index 5 MB, popup rules 5 MB, plus ~10 MB of holes and freed buffers the decoding left behind. Without the blocker Kite's UI was 29.5 MB. |
| UI process, first launch and after a list update | **~155 MB** for the rest of the session | ~100 MB of freed compile buffers stay in malloc's large-block cache: on this macOS freed blocks over 64 KB are kept and `malloc_zone_pressure_relief` returns none of them (a C test: 410 MB freed, footprint unchanged; `MallocLargeCache=0`: back to 1 MB at once). |
| Web content, per page with frames | +5 to +20 MB (3,000-element page with 6 frames: 73 vs 53 MB) | Generic hiding script 10 MB (`classList` gives every element a permanent token list; a growing list of stylesheets; a subtree MutationObserver on class/id for the page's life), three isolated JS worlds per frame (blocker, passwords, fullscreen: ~0.35 MB per world per frame), content rule lists 3 MB. |
| Behind every tab that went to another site | the whole previous page's process (YouTube: 300–900 MB) | WebKit keeps the last 2 pages left for another site suspended for an instant Back (`_maximumSuspendedPageCount` = 2), indefinitely. Same in Safari. |
| Background tabs | the page's full memory for 20 min | A hidden page is suspended but keeps everything until it sleeps. |
| Safari preset | up to ~17 MB | Tab-overview thumbnails kept as 0.7 MB bitmaps (24), taken after every load. |

### What changed

| Change | Where | Effect |
|---|---|---|
| **Ad-block tables memory-mapped.** Generic hiding indexes and popup rules are written once per rule set as compact binary tables (`BlockerKit/Mapped/`, binary search over sorted bytes) and mapped; the filter engine's index file is mapped instead of copied (local patch `mapped-engine-index`). Mapped pages are clean, so they don't count as the app's memory, and a warm launch decodes nothing. | `BlockerKit/GenericCosmetics.swift`, `PopupMatcher.swift`, `ThirdParty/…/ByteArrayTrie.swift` | UI process with a page: **54 → 31.5 MB** (debug), 26 MB release; blocker smoke: memory added by a warm start 22 → 3.8 MB; 163/163 smoke checks pass |
| **`MallocLargeCache=0`** in `LSEnvironment` (Launch Services applies it: Dock, Finder, `open`, the agent bridge). | `Resources/Info.plist` | First launch after the list compile: **155 → 34 MB** (normal launch, checked with `ps eww`); warm launch −8 MB. Costs ~3 µs per allocation over 64 KB. |
| **Generic hiding script rewritten**: `getAttribute` instead of `classList`, a reported value costs one `Set` lookup, one constructed stylesheet, frames under 2×2 px wait until resized, and after `load` 2,000 fruitless class/id changes in a row stop the attribute watching (added elements are still seen). | `BlockerKit/InjectionBuilder.swift` | 3,000-element test page: generic hiding 10 → 6 MB |
| **One isolated world for Kite's scripts** (passwords, page fullscreen, reader/features) instead of three. | `Features/Features.swift` | −2.8 MB on the test page (7 frames) |
| Password script: no back-off timers in cross-origin frames (never filled; focus still activates it). | `Passwords/PasswordScript.swift` | 7 fewer wakeups per ad/widget frame |
| **Back/forward caches freed** 2 min after a tab is hidden and 5 min after the visible tab's last navigation (`-[WKWebView _clearBackForwardCache]`), on memory pressure at once. The suspended process of the site left exits; Back still works (it reloads). | `Web/TabLifecycle.swift`, `Model/Tab.swift` | A left YouTube page no longer holds its 300–900 MB process |
| **Removed (Dec 1):** heavy tabs sleeping after 5 min and the 8-live-tab cap. Users saw tabs reload every few minutes. Tabs now sleep only after the user's setting (default 3 h); a pressure warning only drops caches; critical pressure sleeps tabs unused for 5 min (never with "Never"). | `Web/TabLifecycle.swift` | Tabs don't reload unexpectedly |
| Safari tab-overview thumbnails kept as JPEG, decoded only while the overview shows them. | `UI/Safari/SafariTabOverview.swift` | 695 KB bitmap → 9–60 KB each |
| MemorySelfTest (`-KiteMemorySelfTest YES`, 22 checks then; 73 on 2026-12-09), `scripts/bench-pages.sh` (+ `plainweb.swift`) | `App/MemorySelfTest.swift`, `scripts/` | |

### Kite vs plain WKWebView on real sites

Release builds, one site per launch, 20 s after `load`, median of 2 launches each
(interleaved), MB of `phys_footprint`. "all" = the app and every helper process
(GPU, Networking, system helpers). The owner's display was asleep for most of this
run, so pages weren't painting: compare the columns with each other, not with what
Activity Monitor shows on a screen in use (Wikipedia with the display awake: Kite
107–114 MB, plain 110.6 MB, Kite with every one of its scripts and features off
104–108 MB; Kite's per-page additions are now within the noise).

| Site | Web content before → after (plain) | UI process before → after (plain) | All processes before → after (plain) |
|---|---|---|---|
| youtube.com watch page | 588 → 436 (565) | 57 → 32 (27) | 697 → 511 (637) |
| github.com repo | 115 → 110 (108) | 57 → 28 (26) | 208 → 174 (164) |
| en.wikipedia.org article | 73 → 71 (64) | 56 → 27 (25) | 161 → 129 (118) |
| bbc.com/news | 74 → 74 (94) | 55 → 27 (25) | 171 → 134 (169) |
| google.com search | 114 → 114 (105) | 56 → 27 (25) | 204 → 175 (167) |
| reddit.com/r/apple (logged out) | 364 → 376 (361) | 58 → 29 (26) | 484 → 451 (451) |
| x.com/NASA (logged out) | 294 → 282 (287) | 58 → 30 (26) | 412 → 364 (368) |

YouTube varies by ±200 MB between launches in every browser (recommendations, ads,
how much video is buffered): its row says little. Web content otherwise moves within
±5 MB, which is the launch-to-launch noise; the blocker makes ad-heavy pages lighter
than plain WebKit (BBC −20 MB). The UI process is where Kite added the most, and it is
now 2–4 MB over an app that is nothing but a WKWebView in a window.

Synthetic page, display asleep (3,000 elements, 6 frames, class churn; debug build):
web content 73 → 67 MB, plain 53 MB. Of the remaining 14 MB: generic hiding 6.4 MB,
the rest content rule lists (~3 MB), Kite's one world and the page-world scripts.
With the display awake the JS garbage gets collected and these gaps shrink (above).

### Idle CPU and wakeups

30 s at rest, 20 s after `load`, display awake (samples taken while the display slept
are flagged by `bench-pages.sh` and left out), release builds, median of the awake
launches (before: 1, after and plain: 2 of 3):

| | CPU ms / wakeups, all processes | UI process | Web content | Memory: web content / UI / all (MB) |
|---|---|---|---|---|
| Wikipedia, before | 71 / 653 | 40 / 263 | 27 / 365 | 128 / 51 / 211 |
| Wikipedia, after | **59 / 644** | **30 / 253** | 26 / 365 | 126 / **27** / 188 |
| Wikipedia, plain WKWebView | 77 / 657 | 33 / 258 | 39 / 374 | 122 / 24 / 176 |
| New tab page (no web process), after: Safari / Brave / Arc | 2.1 / 3, 1.3 / 5, 0.9 / 3 (UI only) | | | UI 33 / 29.5 / 26 MB |

With a page on screen almost all idle work is WebKit's own (the plain web view does
the same); Kite adds nothing measurable. With no page, the UI process wakes 3–5 times
in 30 s. Only Wikipedia had enough awake samples: the owner's display slept during
most of the session.

### Tried and dropped

| Idea | Result |
|---|---|
| `malloc_zone_pressure_relief` after the blocker loads | 0 bytes released on this macOS (also in a C test); `MallocLargeCache=0` does it. |
| Dropping the Brave NTP wallpaper when hidden | Not needed: the decoded 1440×900 image shows as 16 KB resident (Brave NTP UI 29 MB vs Safari's start page 33 MB). |
| Lazy popup matcher (load on first popup) | Superseded by the mapped table (0 MB, nothing to load). |

## Results

### Kite vs Chrome (same local test pages, phys_footprint of the app and all of its helper processes)

| | Kite | Chrome | Kite saves |
|---|---|---|---|
| 1 tab | **145 MB** | 291 MB | −50 % |
| 5 tabs | **223 MB** | 412 MB | −46 % |
| 20 tabs | **512 MB** | 846 MB | −39 % |
| 20 tabs, after Kite sleeps background tabs | **146 MB** | (Memory Saver not scriptable) | −83 % |
| Launch, empty new tab page | **43 MB** | — | |
| UI (browser) process, 1 / 20 tabs | **37 / 41 MB** | 97 / 132 MB | −62 / −69 % |
| Web content processes, 20 tabs | 427 MB in 20 | 559 MB in 22 | −24 % |
| GPU process, 20 tabs | **17 MB** | 81 MB | −79 % |
| Idle CPU per 30 s, 1 / 5 / 20 tabs | **9 / 25 / 45 ms** | 204 / 351 / 707 ms | 15–23× less |
| Idle wakeups per 30 s, 1 / 5 / 20 tabs | **86 / 222 / 372** | 142 / 439 / 1676 | 1.6–4.5× fewer |
| App bundle on disk | **4.2 MB** | 1466 MB | 350× smaller |
| Window on screen after launch | **183 ms** | not measurable hidden (see method) | |
| First page loaded after launch | **423 ms** | — | |

Brave (611 MB on disk): its one allowed hidden session did not expose a
DevTools port (Brave appears to block `--remote-debugging-port` in this setup),
so there are no Brave memory numbers. Brave is a Chromium build, so expect
figures close to Chrome's. Safari was not measured: driving it would change the
user's session, history and window state.

Idle numbers favour Chrome, if anything: its session was hidden (`open -j`), so
even its "visible" tab was backgrounded. Kite's window was ordered in (off-screen)
and its selected tab counted as visible. Energy (`ri_energy_nj`) readings were
too noisy over 30 s to rank (Chrome 57–268 mJ, Kite 10–86 mJ) and are only in
the raw JSON.

### Kite before → after this branch (merged `main`, same machine, same run)

| Metric | Before | After | Change |
|---|---|---|---|
| Window ordered in after process start (median of 7) | 285 ms | **183 ms** | **−102 ms (−36 %)** |
| First page `load` event (median of 7) | 412 ms | 423 ms | ±0 (noise) |
| First paint (median of 7) | 448 ms | 456 ms | ±0 (noise) |
| Main-thread time, didFinishLaunching → window flushed | 71–73 ms | 55–59 ms | −14 ms |
| Empty window (new tab page), UI process | 31.2 MB | 28.8 MB | −2.4 MB |
| 20 tabs, total | 525 MB | 512 MB | within noise |
| 20 tabs after sleeping background tabs | 140 MB | 146 MB | within noise (tab sleep already worked) |

For reference, a minimal AppKit app (one 1280×820 window, nothing else)
showed its window in 186 ms on the same machine. Kite is now within a few ms
of that floor.

Totals swing by ±11 MB between runs: `com.apple.SafariPlatformSupport.Helper`
(11 MB, started by WebKit) runs in some sessions and not in others. Compare
the per-process columns, not only totals.

### Where Kite's memory goes (1 tab)

| Process | MB | Notes |
|---|---|---|
| Kite (UI) | 26–34 | Heap ~10 MB live; the ad blocker's tables are memory-mapped (round 2); the rest is AppKit/WebKit framework state |
| WebContent (selected tab) | ~67 | Visible page: layers, tiles, decoded images |
| WebContent (each background tab) | 14–18 | WebKit already suspends hidden tabs (`inactiveSchedulingPolicy = .suspend`) |
| GPU | 13 | |
| Networking | 7 | |
| SafariPlatformSupport.Helper, audio.SandboxHelper, SetStoreUpdateService | 0–19 | System services WebKit starts; Safari has the same. Not controlled by any public flag (tested: Safe Browsing, HTTPS upgrade, AirPlay off: no change). |

## Methodology

All tools are in `scripts/` and need no root.

| Script | What it does |
|---|---|
| `scripts/bench-all.sh [brave,chrome]` | Everything below; table on stdout; raw JSON and Markdown in `build/bench/` |
| `scripts/bench-launch.sh [runs]` | Launch milestones, median of N runs (default 7) |
| `scripts/bench-memory.sh [tabs] [competitors]` | Memory and idle cost at 0/1/5/20 tabs, before/after tab sleep |
| `scripts/bench-build.sh [--launch]` | Build-flag variants: stripped binary size (and launch with `--launch`) |
| `scripts/bench-spi.sh` | Checks that the WebKit SPI Kite uses still exists (run after OS updates) |
| `scripts/bench-ui.sh [runs]` | In-process: preset switch, ⌘T, new window, kite:// pages, a page load in a new tab |
| `scripts/bench-interact.sh [runs]` | The owner's setup (20 tabs, 8 loaded, 4 groups, 2 spaces) in both layouts: tab clicks and shortcuts (first frame, page frame), tabs not loaded yet, ⌘T/⌘W/⌘L + typing, group collapse, menus, spaces, find, sidebar, resize, new window, kite:// pages, session records, work left behind; `--warmup 0 --offset N` for short interleaved chunks. `KITE_BENCH_INTERACT_ONLY=<preset>:<action>` repeats one action for `sample` |
| `scripts/bench-input.sh [runs]` | Input → committed frame for ⌘1–9/⌃Tab, ⌘T/⌘W, ⌘L + typing, ⌘K, sidebar, back/forward, in every preset, plus shortcuts on a busy page |
| `scripts/bench-sites.sh [brave] [reps]` | Real sites (network): cold then warm pass in one tab; Brave through the DevTools protocol (hidden, throwaway profile) |
| `scripts/bench-pages.sh [reps]` | Real sites (network), one per launch: web content / UI / GPU memory and idle CPU + wakeups after load, Kite against a plain WKWebView (`bench/plainweb.swift`) and other builds (`BENCH_ARGS`); adds the app's `LSEnvironment` as Launch Services would |
| `scripts/bench-preconnect.sh [launches]` | Real sites loaded after no hint / a preconnect / a DNS-only lookup (rotated per launch) |
| `scripts/bench-perceived.sh [launches] [rounds]` | What the user sees, from frames of Kite's off-screen window: typed address, link click, back/forward (with and without the cache), reload, switching to a ⌘-clicked / slept / hovered slept / live tab, new tab; first change, first content, visually complete, blank and white-flash time |
| `scripts/bench-loads.sh [brave] [launches]` | Local pages: typed address to the same / another / a never-visited site (`n<k>.localhost`), link click, back, forward, reload, new tab; first visually non-empty layout and `load`; Kite builds and Brave interleaved |
| `harness launch --session N` | Saves a real session of N tabs with back lists, then restores it through the normal restore path at every launch |
| `--kite plain=$APP::-KiteBenchPlain::YES` | Adds the plain-WebKit reference (WebKit's defaults + Safari's user agent, nothing of Kite's) to any phase |
| `BENCH_ARGS="--kite old=/path/Kite.app" …` | Adds another Kite build to the same run, for A/B comparisons; `label=/path/Kite.app::-adBlocking::NO` adds launch arguments |

Launch runs are interleaved across builds (build A run 1, build B run 1, …), so other
work on the machine hits all builds alike. `--restore-tabs N` launches into a restored
session of N tabs. Bench-only environment (all inert without `KITE_BENCH=1`):
`KITE_BENCH_SCENARIO=ui|input|sites|preconnect` (`App/BenchScenario.swift`),
`KITE_BENCH_PAUSE=<s>` (wait at `main` so `sample <pid>` can attach before launch
continues), `KITE_BENCH_INPUT_ONLY=<preset>:type|newtab|switch|sidebar|preset` (repeat
one action for `sample`), `KITE_BENCH_SPARE=0` (no spare web view).

The input scenario sends key events to Kite's own off-screen window only. That
window can't become key without activating the app (never done), so the scenario
routes events the way AppKit routes them for a key window: the window's key
equivalents, the web view (WebKit sends ⌘/⌃ shortcuts to the page first and
re-sends them with `-[NSApplication sendEvent:]`, which the scenario catches with a
bench-only hook), the menu bar, then the first responder. Times run from the event
to the frame committed (`displayIfNeeded` + `CATransaction.flush` after the next
main-queue turn).

Pieces:

- `scripts/bench/harness.py` (Python stdlib): serves the test pages on
  127.0.0.1, launches and quits the browsers, samples and prints the tables.
- `scripts/bench/benchtool.c`: `spawn` starts a process as its own *responsible*
  process (`responsibility_spawnattrs_setdisclaim`, as Launch Services does).
  Without that, WebKit's XPC helpers get attributed to the terminal. `procs`
  lists a process plus every process it is responsible for (WebKit's
  WebContent/Networking/GPU services have launchd as parent) or parents
  (Chromium helpers). It reads `proc_pid_rusage` v6: `phys_footprint` (the same
  number as `footprint`), CPU time, package-idle and interrupt wakeups,
  energy. `winwait` polls `CGWindowListCopyWindowInfo` every 2 ms until the
  app owns a ≥400×300 window (owner/bounds only, no Screen Recording permission).
- `Sources/Kite/App/Bench.swift`: inert unless `KITE_BENCH=1`. Logs
  milestones (`main`, `willFinishLaunching`, `menuBuilt`, `didFinishLaunching`,
  `windowOrdered`, `windowVisible`, `firstCommit`, `firstFinish`) in ms since
  *process creation* (`kinfo_proc.p_starttime`, so dyld time counts). Opens
  `KITE_BENCH_URLS` as tabs and skips session restore/save. SIGUSR1 sleeps all
  background tabs, SIGUSR2 runs the memory-pressure handler, SIGTERM quits.

Test pages: alternating hosts (`127.0.0.1` / `localhost`, so two sites).
Even tabs are an "article" (60 paragraphs, 120 styled cards with SVG, a
canvas). Odd tabs are an "app" (1500-row DOM plus two background timers, a 1 s
clock and a 2 s busy loop, like real sites' polling). Each page sends a beacon
on `load` and, two animation frames after start, a "paint" beacon (rAF only
runs for a visible page).

Protocol:

- **Never disturbs the user.** Kite runs with `-KiteBackground YES` (accessory
  app, window parked off-screen behind everything, never activated) and
  `-KiteDataDir <temp>`. Bench mode uses its own website data store, deleted
  after the run. Nothing under the real profile
  (`~/Library/Application Support/Kite`) is read or written: the harness refuses
  to start a Kite without its own temporary `-KiteDataDir` and
  `-KiteBackground YES` (`check_isolated`). (Until 2026-12-01 it kept a copy of
  the real `Session.plist` and could write it back, which could have undone a
  session the user's Kite saved while quitting during a run: removed.)
  Cleanup signals only what a run started: the launched process (checked by PID,
  start time and path) and, of the processes the kernel attributes to it while it
  is alive (children by parent PID, XPC services by responsible PID), its own
  engine helpers (WebKit's WebContent / Networking / GPU services, a Chromium's
  bundled helpers) if they outlive it by 5 s. System services a launch also starts
  (`SafariPlatformSupport.Helper`, `audio.SandboxHelper`, `SetStoreUpdateService`)
  are never signalled; anything unclear is left running and logged.
  Chromium browsers run hidden: `open -g -j -n -a … --args
  --user-data-dir=<temp> --window-position=10000,10000 --use-mock-keychain
  --no-first-run`, **one session per browser**. Tabs are added in that session
  through the DevTools HTTP endpoint (`PUT /json/new?url`). Everything launched
  is quit with SIGTERM (SIGKILL after 15 s; see cleanup above) and temp profiles
  are deleted. No AppleScript, no synthetic input, no
  appearance changes.
- **Launch:** warm file cache (a true cold start needs `purge`, which needs
  root). Run 0 is discarded and also lets the ad blocker compile its rule
  lists once into the fresh profile (~6 s, off the main thread). Times run
  from `posix_spawn` to the event. Medians of 7.
- **Memory:** load N tabs, wait until all N `load` beacons arrive, settle 10 s,
  sample. Idle: sample, wait 30 s, sample, diff (CPU ms, wakeups, energy) over
  processes alive at both points. Kite then gets SIGUSR1, settles 10 s and is
  sampled again.
- Hidden Chromium cannot paint or show a window, so it has no window or paint
  times. Its launch→load time was lost to a harness bug in its one allowed
  session (fixed since).

## What changed on this branch, and its measured effect

| Change | File(s) | Effect |
|---|---|---|
| **The window reaches the screen before the first web view exists.** `BrowserWindowController.init` no longer creates the selected tab's WKWebView when the window isn't on screen yet. `showWindow` (and the new `windowDidOrderIn()`, used by background mode) calls `displayIfNeeded()` + `CATransaction.flush()` and only then creates the web view. The first WKWebView in a process costs ~65 ms of main-thread time: config 7 ms, init 19 ms, first `load` 40 ms. | `UI/BrowserWindowController.swift`, `App/AppDelegate.swift` | Window **−85 to −102 ms** (300 → 213 visible-mode A/B; 285 → 183 final). First paint unchanged. |
| **Find bar created on first use.** `WebContainerView.findBar` is now a `lazy var` (still `findBar`, read-only). New `isFindBarVisible` never creates it. `layout()` no longer asks the hidden find bar and status bubble for `fittingSize`, which ran an Auto Layout pass on every layout. Callbacks are wired in `showFindBar`. | `UI/BrowserChrome.swift`, `UI/BrowserWindowController.swift` | **−14 ms** main thread before the window is flushed (A/B, 2×6 runs); UI process with an empty window 31.2 → 28.8 MB (single sample) |
| `BrowserModel.tab(id:)` searches the current space first, without building `allTabs`. `selectedTab` calls it several times per model event, and progress events come many times a second while loading. | `Model/BrowserModel.swift` | Removes an array allocation per lookup; too small to show in app-level numbers |
| Favicon `URLSession`: `urlCache = nil`. Icons are already cached as 32 px PNGs, so URLCache kept a second copy in RAM and in a disk DB. | `Web/FaviconStore.swift` | Less I/O and RAM; not visible in the benchmark (local pages have no icons) |
| `TabLifecycle.handleMemoryPressure(critical:)` extracted (also reachable through SIGUSR2 in bench mode) | `Web/TabLifecycle.swift` | Refactor, no behaviour change |
| `-KiteDataDir <dir>` / `KITE_PROFILE_DIR`: alternative support/cache folder | `Model/Session.swift` | For benchmarks/tests; real profile untouched |
| Bench hooks (inert without `KITE_BENCH=1`) | `App/Bench.swift`, one `Bench.mark` line each in `main.swift`, `AppDelegate.swift`, `TabWebDelegate.swift`, data-store selection in `WebEngine.swift` | None outside bench mode |
| `build-app.sh` honours `KITE_SCRATCH_PATH`, `KITE_BUILD_FLAGS`, `KITE_APP_OUT` | `scripts/build-app.sh` | Defaults unchanged |
| Background test mode, Kite part of `d8d5786` | `App/AppDelegate.swift`, `UI/BrowserWindowController.swift` | Taken via main |

### Tried and dropped (measured, no gain)

| Idea | Result |
|---|---|
| Prewarm a WebContent process at `willFinishLaunching` (`-[WKProcessPool _warmInitialProcess]`) | Creating a `WKWebViewConfiguration` that early costs ~40 ms of main thread (`menuBuilt` moved from 80 to 125 ms). Window +13–44 ms, paint unchanged. Dropped. |
| `-Osize` | Binary 430 → 400 KB (−7 %), but window time **+30 ms** in both A/B pairs (less inlining/specialization). Dropped; release stays `-O` + WMO. |
| `--experimental-lto-mode=full` | Binary *larger* (430 → 578 KB); with `-Osize`, same as `-Osize` alone. Dropped. |
| `malloc_zone_pressure_relief` after launch | UI process 27–28 MB either way. Dropped. |
| Turning off Safe Browsing / HTTPS upgrade / AirPlay to avoid the extra system helpers | No change in which helpers start or in totals. Kept on. |

Already right before this branch, and kept: `inactiveSchedulingPolicy =
.suspend`, so background tabs cost 14–18 MB and no CPU. Tab sleeping (verified:
every discarded tab's WebContent process exits within 2 s; 20 tabs 512 →
146 MB). Lazy web views for restored tabs. One 120 s timer with 60 s tolerance.
Session/bookmark/history writes coalesced and off the main thread.
Dead-strip + strip.

## WebKit facts (macOS 27 SDK, WebKit in 27.0.1)

- **No public API limits the number of web content processes.** `WKProcessPool`
  is deprecated ("creating multiple instances no longer has any effect").
  Every WKWebView gets its own process (measured: 20 tabs → 20 WebContent
  processes; `window.open` children share their opener's). The SPI
  `_WKProcessPoolConfiguration.setMaximumProcessCount:` still exists, but it
  belongs to a separate pool configuration that the default pool doesn't
  use. It was not tested, and relying on it would be fragile. Bounding memory
  therefore means discarding tabs (TabLifecycle).
- `inactiveSchedulingPolicy` (macOS 14+) applies only to web views that are
  *detached from all windows*. That is why `WebContainerView` keeps exactly
  one page view in the hierarchy. Never keep hidden tabs' web views in the
  window (e.g. `isHidden = true`): they would keep running.
- Public configuration options considered: `mediaTypesRequiringUserActionForPlayback`
  (macOS default: nothing requires a gesture, see recommendations),
  `suppressesIncrementalRendering` (keep `false`: it delays first paint),
  `allowsInlinePredictions`, `limitsNavigationsToAppBoundDomains` (not for a
  browser). New in 27: `WKUserContentController.addBuffer` (pass data to
  pages without copying through JS), and
  `webView(_:shouldGoToBackForwardListItem:willUseInstantBack:)`.
- SPI checked with the ObjC runtime (`scripts/bench-spi.sh`), all present:
  `-[WKWebView _isPlayingAudio]` (`B`), `-[WKWebView _setPageMuted:]` (takes
  `NSUInteger`, matching the `UInt` in `WebKitPrivate`), `_mediaMutedState`,
  `WKUIDelegatePrivate _webView:mouseDidMoveOverElement:withFlags:userInfo:`,
  `WKNavigationDelegatePrivate _webView:contentRuleListWithIdentifier:performedAction:forURL:`.
  Also present if needed later: `_webProcessIdentifier`, `_killWebContentProcess`,
  `_isSuspended`, `_setObservedRenderingProgressEvents:` +
  `_webView:renderingProgressDidChange:` (a real first-paint callback),
  `-[WKProcessPool _warmInitialProcess]`, `_webProcessCountIgnoringPrewarmed`.
  The default pool has `prewarmsProcessesAutomatically = NO` and
  `usesWebProcessCache = NO`.

### Added 2026-12-03 (round 4)

- A `WKWebViewConfiguration` whose `processPool` is never set gets a **pool of its own**
  (`API::PageConfiguration` creates a `WebProcessPool` lazily). The "default pool" in the
  notes below was in fact one pool per tab. Per pool, WebKit builds its default preferences
  and, at the first web content process, lists every user-installed font through a
  synchronous font-server call (`registerUserInstalledFonts`, then cached in the pool), and
  re-collects screen properties after display changes. Kite now sets one shared pool. It is
  probably also why a process prewarmed with `-[WKProcessPool _warmInitialProcess]` never
  reached a new tab (round 1): that tab had a pool of its own. Not retested.
- A web view that re-enters a window blocks the app until its web content process has
  committed a frame (`_waitsForPaintAfterViewDidMoveToWindow`, default YES, timeout 250 ms).
- AppKit matches a menu item with key equivalent ⇧⎋ on a plain ⎋ (`-[NSMenu performKeyEquivalent:]`,
  checked with a standalone app).
- For an `NSTextField` without a `contentType`, focusing it makes AppKit's AutoFill heuristic
  ask SafariPlatformSupport to prepare its one-time-code popup, which creates an `NSWindow`
  on the main thread each time. Any declared content type skips it.

### Added 2026-11-30 (round 2)

- `-[WKContentRuleListStore compileContentRuleListForIdentifier:…]` parses the JSON
  synchronously on the calling thread (250–300 ms for a 95,000-rule list) and compiles on its
  own queue; calling it from a background queue works (completion on the main thread).
- WKWebView apps get WebKit's "DocumentBrowser" cache model (Safari: "PrimaryWebBrowser") and
  data stores with `networkCacheSpeculativeValidationEnabled` = NO.
- The default process pool prewarms a web content process too (not right after the first
  load, but in time for most navigations); a pool of one's own with
  `prewarmsProcessesAutomatically` brought nothing measurable in Kite.
- WebKit's rendering milestones (`_setObservedRenderingProgressEvents:` +
  `_webView:renderingProgressDidChange:`) arrive even when the display sleeps, unlike
  `requestAnimationFrame`.
- Every new web content process makes the UI process enumerate user-installed fonts
  (`WebProcessPool::registerUserInstalledFonts`, main thread).

### Added 2026-11-30

- A new WKWebView gets its web content process only at its first load. Loading
  `about:blank` starts it, and WebKit keeps that process for the next navigation
  (any site): that is the spare web view. An explicit `about:blank` load leaves a
  back-list item; `-[WKBackForwardList _clear]` removes everything but the current item.
- With a web view as first responder, `-[WKWebView performKeyEquivalent:]` returns YES
  for every ⌘/⌃ key and sends it to the page; AppKit gets it back (through
  `-[NSApplication sendEvent:]`) only after the page's main thread declined it. A
  subclass returning NO for browser shortcuts makes them independent of the page.
- A slept (discarded) tab's WebContent process usually exits within 0.5 s, but in some
  runs WebKit keeps page-less processes 20–40 s (no pattern found: idle time, tab count
  and build didn't predict it). The memory bench samples again 30 s after sleeping tabs.
- `requestIdleCallback` is off (`RequestIdleCallbackEnabled`, status testable).
- (Round 2) Freed malloc blocks over 64 KB stay in the process's footprint
  (large-block cache), and `malloc_zone_pressure_relief` returns none of them;
  `MallocLargeCache=0` (environment, so `LSEnvironment`) frees them at once.
- (Round 2) A cross-site navigation keeps the previous page's web content process
  suspended for Back; `-[WKProcessPool _maximumSuspendedPageCount]` is 2 (app-wide).
  `-[WKWebView _clearBackForwardCache]` drops a page's entries and that process exits
  within ~1 s (MemorySelfTest checks it). `_WKProcessPoolConfiguration` has
  `setSuspendsWebProcessesAggressivelyOnMemoryPressure:` but the default pool can't
  take a configuration.
- (Round 2) Every isolated `WKContentWorld` a frame runs a script in costs that frame
  ~0.35 MB (its own global object and wrappers): keep Kite's scripts in one world.
- Idle CPU of a fresh profile is bimodal between runs (UI process ~1 ms or 80–100 ms
  per 30 s with 10 tabs, in both builds); compare medians of several runs.

## Recommendations

### For the UI engineers (Brave, Arc, internal pages)

1. **Nothing heavy before the window is on screen.** `didInstall()` and chrome
   `init` run on the launch path. Build menus, popovers, panels, settings and
   the omnibox dropdown on first use (`lazy var`), like the find bar now.
   Every 10 ms there shows directly in "window on screen".
2. **No `fittingSize` / Auto Layout on hidden views** in `layout()`. Check
   `isHidden` first. Prefer frame layout in the tab strip and sidebar rows,
   since constraint solving across 20–100 rows is the classic AppKit cost.
3. **React to `ModelEvent`s narrowly.** `.tab(tab, .progress)` fires many
   times a second while loading. Update one row, never reload the whole
   strip/sidebar, and do no work at all for tabs that aren't visible. Don't
   call `model.allTabs` in hot paths: it builds an array each time.
4. **No timers, no animations at rest.** No repeating `Timer`, no
   `CADisplayLink`, no "breathing" indicators, no polling. A spinner or
   progress bar must stop when loading ends, and hidden windows must stop
   everything. Prefer KVO/notifications. If a timer is truly needed, set
   `tolerance` ≥ 10 % of its interval. Idle wakeups are Kite's biggest lead
   over Chrome (86 vs 142 per 30 s at 1 tab); don't give it back.
5. **Never keep a second web view alive** for previews, thumbnails or
   hover cards. Each one is a 15–70 MB process. Use `takeSnapshot` once and
   cache a small bitmap, or show favicon + title. Never put hidden tabs' web
   views in the hierarchy (it defeats `.suspend`).
6. **Images:** SF Symbols and small PDFs/SVGs, no large bitmaps. Favicons are
   32 px. Don't load full-size images for theme gradients (draw them with
   `CAGradientLayer`).
7. **Visual effects cost GPU memory and power:** each `NSVisualEffectView` /
   blur adds a backdrop layer that recomposites whenever the page scrolls
   behind it. Use one per window region at most, and none over the web content.
8. **Internal pages (`kite://`):** no frameworks. Plain HTML/CSS/JS, no web
   fonts (`system-ui`), no `setInterval`. Fetch data through `kite.call` on
   demand. A new tab page that runs JavaScript at rest costs CPU in every
   window.
9. Off-main-thread I/O only. Favicons, history and session already are. Don't
   add synchronous file or `UserDefaults` dictionary rewrites in event handlers.

### Next optimizations worth doing (not done here)

- **Auto-sleep tuned for memory** (done in round 2: at most 8 live background tabs,
  heavy ones after 5 min). Next step if needed: a total budget (sleep the
  least-recently used background tabs while all web content exceeds, say, 2 GB).
- The daily list update converts the lists inside the app process (~380 MB peak);
  large buffers now go back (`MallocLargeCache=0`), small-object holes stay until
  quit (~15 MB). Running the conversion in a helper process would remove that.
- **Autoplay:** `mediaTypesRequiringUserActionForPlayback = .audio` matches
  Safari's default ("stop media with sound") and saves battery on media-heavy
  sites. Not measured here (it would play sound on the user's machine); a
  behaviour decision.
- **Sudden termination** (`NSSupportsSuddenTermination`, disabled while a
  session/bookmark write is pending) would make logout/restart instant. Not
  enabled: it is unverified whether WebKit's Networking process flushes
  cookies when the UI process is SIGKILLed.
- **`_webView:renderingProgressDidChange:`** for a true first-visual-paint
  milestone in bench mode, and to show the page as soon as it is visually
  non-empty during session restore.
- Startup still spends ~70 ms between `main` and `willFinishLaunching`
  (a bare AppKit app: ~50 ms) and ~20 ms in the first `NSWindow`. Profile with
  Instruments' App Launch template before changing anything there.
- The 1.6 MB binary is now mostly BlockerKit and its dependencies. Check that
  dead-stripping reaches SafariConverterLib/PunycodeSwift (e.g. no
  `-Onone` dependencies, no unused `@objc` exposure).
