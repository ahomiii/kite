# Navigation journal and Net D ("next site")

> **Since 2026-12-11 (no waiting):** every wait, debounce, minimum batch and the 60-a-minute limit described below is gone; trainings start on each new sample and run back to back. The current values are in `docs/predictive-preload.md`, section "No waiting". Numbers below that differ are history.

Part of predictive preloading (docs/predictive-preload.md); the main session merges this
file into it. Files: `Sources/Kite/Predict/NavJournal.swift`, `NavJournalImport.swift`,
`NextSiteModel.swift` (pure), `NextSiteNet.swift` (service), `NextSiteSelfTest.swift`
(`-KiteNextSiteSelfTest YES`).

## Why a journal

History.sqlite keeps one row per URL (url, host, title, count, last) and, for five weeks, each
visit's bare time (`visit_log`, so that clearing the last hour removes only that hour): no
"how was it opened". Net D learns habits ("mail at 9 from a new tab page, calendar right
after"), which needs one record per navigation with its time and context.

## Navigation journal

- One record per committed top-level navigation of a normal tab (not private, not an
  agent's), plus one per switch to a tab on another site. Performance only
  (`NavJournal.enabled`: Performance, not an agent's headless run, not a benchmark);
  Efficiency records nothing and opens no file.
- Record: time (whole seconds), local UTC offset (15-minute steps), salted 64-bit keys of
  the bare host (lowercased, no `www.`) and of the URL (no fragment), how it was opened
  (`typed`, `link`, `newTab`, `bookmark`, `backForward`, `reload`, `tabSwitch`, `other`),
  the key of the host the tab showed before (0: none), the opener's host key (0: none),
  imported flag. No text.
- File `Predict.directory/nav.journal`: a `SampleStore` ring of **20,000 records × 17
  Float32** (a key is three exact 22/22/20-bit chunks, the time two 16-bit halves):
  1.4 MB when full, crash-safe like every SampleStore. Written on one utility queue;
  `Predict.forget()` drops it with everything else (a write queued before the forget is not
  written after it). Salt: the shared `Predict.directory/salt`.
- Main-thread cost of `record`: a few string operations and four FNV hashes; the write is a
  `pwrite` pair on the queue.
- Memory only (never written): the last two hosts' keys (Net D's context) and this run's
  URLs per host key (a fallback to turn a guess back into a URL).

### Hooks (main session wires these)

| Where | Call |
|---|---|
| Address bar / command bar opens a typed URL or search (incl. an adopted hidden page) | `NavJournal.shared.expect(.typed, tabID: tab.id)` before the load |
| A bookmark opens | `expect(.bookmark, tabID:)` |
| A new tab page tile opens | `expect(.newTab, tabID:)` |
| Navigation-policy allow branch, main frame | `noteNavigationAction(action.navigationType, tabID: tab.id)` (link / form → link, Back/Forward, reload; a programmatic load keeps what `expect` said, 30 s) |
| `Tab.didCommit`, when `NavJournal.mayRecord(tab:in:)` | `record(url: webView.url, previousURL: <committedURL before this commit>, opener: <opener tab's URL, if any>, tabID: id)` |
| `Preloader.didAdopt` (no new commit) | `record(url:, how: nil, previousURL:, tabID:)` — `how: nil` takes what `expect` stashed |
| Selecting another tab, when `mayRecord` | `noteTabSwitch(to: tab.url)` (recorded only when the site changes) |
| `Predict.flush()` | `NavJournal.shared.flush()`, `SlotAllocator.flushForQuit()` |

A typed navigation from an empty tab or a new tab page (previous host 0) is "new tab"
context for Net D.

### Seeding from an import

Kite's import (`BrowserImport.streamHistory`) reads per-URL totals only. Every engine
keeps a per-visit table, so seeding is simple and built:
`NavJournal.importVisits(from: source) throws -> [NavImportedVisit]` (on the import's
background queue) then `NavJournal.shared.seed(visits)` (main actor, Performance only).
Chromium `visits` (transition type, Back/Forward qualifier; redirect-chain ends only,
subframes left out), Firefox `moz_historyvisits` (visit type; embeds, redirect targets,
downloads, framed links left out), Safari `history_visits` (no transition: `other`;
redirect sources and failed loads left out). Newest 8,000 visits; only those older than
the journal's first record are written, marked imported. Wiring: after the history import
of each source in `BrowserImport.run` / `ImportEngine` (`.history`). Not wired yet.

## Net D

Which of the user's sites the next navigation they start themselves goes to.

- Shape **114 → 32 → 49** (ReLU, softmax): **5,297 parameters**, 21 KB. Classes: the top
  **48 hosts** + "other". Loss `Trainer.softmaxClass(width: 49)`, rows weighted by recency
  (half-life 30 days, at least 0.1; `Options.weightColumn`).
- Rows: journal records opened as typed, new tab, or bookmark (targets). Every record
  (links, tab switches too) moves the "last two hosts" context.
- Features (schema version 1):

| # | Feature |
|---|---|
| 0–3 | sin, cos of 2π·hour/24 and of 4π·hour/24 (local time) |
| 4 | weekend |
| 5–11 | weekday one-hot (Monday first) |
| 12–14 | context: new tab page, typed on a page, other (bookmark) |
| 15 | log1p(minutes since the last navigation) / log1p(1440), clamped |
| 16–64 | the last host's class, one-hot (49) |
| 65–113 | the host before it, one-hot (49) |

- Vocabulary: hosts by recency-weighted frequency (target navigation 1, other records
  0.25, half-life 30 days). Stable: a host keeps its slot while it is in the top 96; freed
  slots take the best new hosts. Stored in `nextsite.vocab` (48 keys + checksum); the net
  file carries the vocabulary's checksum and is ignored if they don't match.
- Training (`Trainer` with lr 3e-3, batch 32, up to 40 epochs, patience 4): warm start from
  the net in use; **never regress** (`Trainer.shouldAdopt` on the holdout).
  Temperature calibrated on the holdout (golden-section search, T 0.3–5). θ for a new tab
  guess: lowest threshold (0.20…0.90, steps of 0.05) whose holdout top-1 precision is ≥ 60 %
  with ≥ 10 guesses, else 0.95.
- **Schedule (rule from the user, overrides the "ML core" schedule for this part):**
  training runs at any time while Kite is open — no idle requirement, no daily floor, no
  hot-Mac ban, but never in Low Power Mode (since 2026-12-11; the journal still records) (it takes ~10 ms in release, 0.3 s in a debug build). It starts 5 s
  (debounced) after **20 new target navigations** (the first one: as soon as the journal
  holds **200**), Performance only, on the journal's utility queue (after queued writes,
  never the main thread), one at a time, never regressing.
- Baselines, both online over the last 400 target navigations: **time of day**
  (NewTabPredictor's scorer as described: Σ exp(−d²/2·1.5²) over the clock distance d in
  hours, + 0.05 per opening; re-implemented here, the main session should keep it in step
  with NewTabPredictor) and **plain frequency**.
- Prequential evaluation: at each training the net in use is scored on the navigations that
  arrived since its own training (it never saw them); at the first training, the candidate
  on its holdout. Scores accumulate in the net file's extras. **Gate:** acts only when, on
  any scored navigations (no minimum since Dec 11; was 100), its top-1 beats both baselines', or
  (since 2026-12-18) equals the better one while its log loss is below time of day's, and its
  top-3 is within 2 points of theirs (`NextSiteModel.Score.netEarned`), and
  `Predict.modelsAllowed`. Worked out at each training and again when the file is read, so a
  changed rule counts from the next launch.
- **Selective use (2026-12-18).** The open gate says the net is better overall, not at every
  confidence. Each scored navigation also goes into one of five bins by the net's calibrated
  top-1 probability: **0–0.2, 0.2–0.35, 0.35–0.5, 0.5–0.75, 0.75–1** (0.2 and 0.5 are
  `PreloadTier`'s steps). A bin keeps a count, the net's right first picks and the rule's; each new
  navigation in it first multiplies all three by **0.98** (half the weight is on its last 34).
  The rule is the time-of-day baseline, the stand-in for NewTabPredictor, which Kite falls back
  to. `newTabGuess` gives the net's site only when its bin has net hits ≥ rule hits
  (`Score.netLeads`); an empty bin follows the gate. Otherwise it answers nil and NewTabPredictor
  picks (or picks nothing, below its own minimums). `prior` is a probability, not a pick: it needs
  the gate only.
- The bins are 15 extras of `nextsite.net` (`binN0`…`binN4`, `binNet…`, `binRule…`; at most 49 of
  the 64 allowed keys are used), scored before the net learns from the navigation, like the other
  counters. They go with the file on `Predict.forget()`. No timer, no extra file; Efficiency
  scores nothing.

### APIs

- `NextSiteNet.shared.prior(forHost: bareHost, fromNewTab: Bool = false) -> Float?` — main
  actor, sync. P(next navigation → this host) in the current context (time, last two hosts;
  `fromNewTab`: the bar belongs to a new tab page). A host outside the vocabulary gets
  P(other) / (distinct other hosts). Cached per 10-minute slot and context. Nil until earned.
  For the search ranker as a feature.
- `NextSiteNet.shared.newTabGuess { url, p in }` — the best host for a new tab page now; below
  θ: `(nil, p)`; where the rule did better at this confidence: `(nil, 0)`. The host key is turned back into a URL from history: `HistoryStore.topSites(64)`
  (its best URL per host), else the most visited of the newest 1,500 rows, else this run's
  URL. Never stored in clear. NewTabPredictor.predict calls it first and falls back to its own
  scorer on nil.
- `NextSiteNet.shared.attach()` / `load()` run from the journal's first use; the main session
  may also call `attach()` from `Predict.start`.

## Measured (self-test, synthetic user)

Synthetic user, 56 days: weekdays mail at 9 from a new tab (85 %), then calendar typed (70 %),
docs/chat late morning, news at 12 (80 %, else weather), video at 21 (75 %); Fridays cinema at
17 and games at 21 (70 %); weekends news, shop at 15, video/games at 21; plus 3–5 typed
navigations a day to 40 noise sites (Zipf) and link clicks. Retrained weekly from day 14 on
everything before, scored on the next week (347 navigations):

| | top-1 | top-3 | log loss |
|---|---|---|---|
| Net D | **35.2 %** | **53.3 %** | **2.94** |
| time of day | 23.9 % | 49.0 % | 3.11 |
| frequency | 10.1 % | 25.4 % | — |

- Net D beats time of day in every week on top-1; its top-3 is within 1.5 points or better;
  in the first scored week (day 21, 210 rows) its log loss was slightly worse (3.02 vs 3.01).
- Gate: earned after the second end-to-end training (183 scored navigations: 33.9 % vs
  20.2 % / 9.3 %).
- Priors from a new tab page: Tuesday 9:05 mail 0.60 (video 0.01, an unseen host 0.0002);
  Tuesday 21:00 video 0.26 vs games 0.07; Sunday 15:00 shop 0.40; typed on a page right after
  mail: calendar 0.63. **Not learned:** Friday 21:00 still prefers video (0.25) to games
  (0.11) — 8 Fridays of data; reported, not required.
- New tab guess Tuesday 9:05: `https://mail.example/inbox` (the most visited mail URL) at 0.60,
  θ 0.25; 3 am: none.
- Debug build: features + forward + softmax 17.5 µs, `prior` 27 µs in a new context, 7 µs
  cached; six weekly retrains with scoring 1.7 s. The same code compiled with -O: the six
  trainings take 45–60 ms together; inference is ~1 µs (TinyNet hot path 0.17 µs for Net A).
- Vocabulary slots kept across the weekly retrains: 100 %.
- Privacy: the journal, salt, net and vocabulary files contain none of the hosts' or URLs'
  text (bytes searched, UTF-8 and UTF-16).

## Measured (the owner's journal, 2026-12-18)

A copy of the journal (501 target navigations, most of them imported), learned one navigation at a
time as the app does and scored before each step, from the 200th on:

| First pick right | all 301 | new tab context (172) | last 181 |
|---|---|---|---|
| the rule alone | 150 | 79 | **91** |
| the net alone | 153 | 78 | 81 |
| gate and bins | **158** | **86** | 89 |

- The gate was open for 288 of the 301; the bins then used the net for 154 (85 right, the rule 77)
  and kept the rule for 134 (69 right, the net 64).
- Net against rule per bin, from the least sure: 9–12, 42–43, 31–38, 35–33, 36–24. The net is
  worth using mostly when it is sure. These are a few hits each way on one person's data.
- With the saved scores of that day (92 right each, log loss 508.8 against 542.8) the gate was
  closed before the tie rule and opens with it.

## Known limits

- The rule in the bins always has a pick; NewTabPredictor often has none (it needs about two
  openings from a new tab page around this hour). Where the bins hand over to it, nothing may load.
- `newTabGuess` is asked only when a new tab page shows. A tab opened from the command bar never
  shows one, so there Net D only works through `prior`.

- The time-of-day baseline is a re-implementation from NewTabPredictor's description (that
  file is another session's); compare with the real one once merged.
- Calibration: temperature fitted on a ~10 % holdout (tens of rows early on); probabilities
  on the synthetic routines are under-confident (mail at 9: 0.35–0.6 for an 85 % habit).
- "Empty bar focus" is not a separate context: the bar of a page is `typed`, of a new tab
  page `newTab`.
- Records of a tab opened by another (opener) need the caller to pass the opener's URL.
