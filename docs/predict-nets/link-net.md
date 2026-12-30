# Net C: link net (which link the pointer is heading for)

> **Since 2026-12-11 (no waiting):** every wait, debounce, minimum batch and the 60-a-minute limit described below is gone; trainings start on each new sample and run back to back. The current values are in `docs/predictive-preload.md`, section "No waiting". Numbers below that differ are history.

Predicts, while the pointer is still on its way, which link of the page the user will click,
before the pointer hovers it, so the Preloader can load that page hidden early. It predicts;
the Preloader loads (`Preloader.predictedLink`: the hover's scope, on-screen watch and
grace). Since 2026-12-18 it also decides whether a hovered link loads (section "Hover").

Files: `Predict/LinkNet.swift` (API, gate, messages), `Predict/LinkNetScript.swift` (the page
script), `Predict/LinkNetLearning.swift` (samples, training, verdict), `Predict/LinkNetSelfTest.swift`
(`-KiteLinkNetSelfTest YES`).

## Wiring (main session)

| Call | From |
|---|---|
| `LinkNet.install(on: controller, isPrivate:)` | `WebEngine.configureFresh`, next to `LinkPreload.install` |
| `LinkNet.installInOpenTabs()` | where the mode becomes Performance, next to `LinkPreload.installInOpenTabs` (it also resumes pages that Efficiency stopped) |
| `LinkNet.onPredict = { url, p, webView in if let tab = Features.tab(for: webView) { Preloader.shared.predictedLink(url, probability: p, in: webView, of: tab) } }` | once, e.g. `Predict.start` |
| `LinkNet.start()` (optional) | `Predict.start`; otherwise the first `install` in Performance registers it |

`LinkNet.start()` registers `Predict.onModeChange` and `Predict.onForget`. In Efficiency mode
`install` returns before anything else (the mode read is the only cost), so nothing is
registered, loaded or injected.

## Gate (hard rules)

- Script and handler only in Performance mode (`mode.usesModels`), never for a private
  configuration. `installInOpenTabs` skips private windows, agents' windows, agents' tabs.
- The script does nothing until the pointer first moves over the page (a trusted
  `mousemove`). Then it posts `hello` once (a reply message); Swift lets it run only when
  `LinkNet.mayRun`: Performance, `Predict.allowed`, a tab's page (`Features.tab`), not
  private, not an agent's tab or window, not a hidden preload page, not agent-controlled.
  Otherwise it stops (listeners removed).
- `pred` and `learn` are accepted only from a page that was let in and still passes `mayRun`.
  Predictions are only posted for links the hover would load: same site without a query, or a
  result of a known search engine's results page (the Preloader checks again).
- Efficiency: running pages get `stop()` (no listener left), the net is dropped from memory;
  the files stay. Performance again: `installInOpenTabs` resumes them.
- `Predict.forget()`: the queue is drained, `links.net` and `links.samples` are deleted by
  `forget`, the in-memory net goes, pages drop their snapshots and get a config without net.
- No URL, link text or key is stored: rows are 26 numbers plus targets. The self-test checks
  the two files for the fixture's host, scheme and link text.

## Page script

In Kite's content world, main frame, at document end. Per trusted `mousemove` (passive,
capture): nothing when the pointer did not move; otherwise the kinematics (EMA velocity,
τ = 40 ms; a gap > 150 ms starts a new movement: peak speed, path length, start time). Every
≥ 15 ms while the net is live (every ≥ 100 ms before, for the samples only):

1. Visible links: an `IntersectionObserver` on `document.links` (rescanned at a movement start
   when the count changed or every 5 s, ≤ 5,000 links); their rectangles are read in one pass
   at most every 100 ms after a scroll/resize/visibility change, else every 500 ms; above 150
   only the 150 nearest the pointer are kept.
2. A geometric pass over those ≤ 150: cost = cross-track distance from the heading ray +
   0.1 · along-track distance (links behind: last; no heading below 30 px/s: distance). The 8
   cheapest are the candidates. The **baseline** ("nearest link along the heading") is the
   candidate with the smallest along-track distance within a cone (cross ≤ 0.15 · along + 8 px).
3. 26 features per candidate (table below), then the net on the 8 rows (live only), a softmax
   over them plus "none" (logit 0), Platt-calibrated: p = σ(a · logit(p_top) + b).
4. On macOS the page posts a new eligible top link at 10% or above, and updates it at every 10%
   step. Below 10%, leaving the candidate set or leaving the page (`mouseout` without a related
   target) ends the prediction. Once the pointer is on the predicted link the prediction holds
   until it leaves again, so the hover and the press find the page (until 2026-12-15 arriving
   ended it, and the hover started the same load over).

5. Before the pass of a move overwrites the last one's rows: did this move take the pointer into a
   candidate that was outside the pointer then? If so the page posts `enter` (section "Hover").

The net runs in the page (26 → 32 → 16 → 1, same math as TinyNet: ReLU hidden, linear out,
weights in TinyNet's order), so nothing is posted per mouse event. Weights are sent only once
the net has earned its place (`live`); before that the page logs samples and predicts nothing.

Features (schema 1; D = viewport diagonal):

| # | Feature |
|---|---|
| 0 | distance to the link's nearest point / D |
| 1 | cos(velocity, direction to that point) (1 inside, 0 without heading) |
| 2 | along-track distance to the near edge / D (±1) |
| 3 | cross-track distance from the heading ray to the link / D |
| 4 | speed / 3000 px/s |
| 5 | speed / this movement's peak speed |
| 6 | time to reach the near edge at this speed / 1 s (1: behind or too slow) |
| 7 | pointer inside the link grown by 16 px |
| 8 | √(link area / viewport area) |
| 9 | link centre y / viewport height |
| 10 | (along-track distance to the centre − remaining travel of a symmetric speed profile) / D |
| 11 | time since the movement started / 1 s |
| 12 | next page (`rel=next`, `#pnnext`, `.sb_pagN`, inside a pager by class or aria-label) |
| 13 | inside nav/header/footer/aside (or their roles) |
| 14 | inside main/article |
| 15, 16 | a known engine's search result; its rank / 10 |
| 17 | image link without text |
| 18 | button-like (role button/menuitem/tab/switch/option, aria-haspopup/expanded) |
| 19 | same site as the page |
| 20 | has a query |
| 21 | time since the last scroll / 2 s |
| 22 | log1p(seconds on the page) / log 601 |
| 23 | log1p(visible links) / log 501 |
| 24 | rank in the geometric pass / 8 |
| 25 | the baseline's pick |

## Hover (2026-12-18)

The owner's counters of 18 December: 8 hover loads used, 153 unused. A hover loaded whatever the
pointer rested on for 50 ms. Where the net is live, it now decides.

- **Probability before entry.** When the pointer enters a candidate, the page posts
  `{k: 'enter', links: [{href, p}]}`. p is the link's share of the softmax in the last pass before the
  pointer was inside it, through the same Platt a, b as the top guess. It covers every candidate, not
  only those worth predicting. The message has every candidate under the pointer, so a link inside
  another one doesn't lose the outer one's p. A probability measured with the pointer already on the
  link is never used: the net is not trained on that.
- **Cost.** A move that enters nothing pays for up to 8 rectangle comparisons with numbers it already
  has. The probability is computed at the entry, from the last pass's z. If that pass stopped at
  the predicted link and ran no net, the net runs once on its rows then. No DOM reads are added.
- **Swift.** `LinkNet.hoverOpinion(of:in:)` answers from the last `enter` of that web view. The
  answer is gone when another document commits, and after `forget()`.

| Opinion | When | The hover (`Preloader.hoverLink`) |
|---|---|---|
| `.notLive` | Efficiency, no net or not taken over, the page has only the loader, `Predict.modelsAllowed` or `mayRun` is false | the old rule: the page loads |
| `.probability(p)`, p ≥ 0.2 | `PreloadTier(p) >= .available`, as in `predictedLink` | the page loads |
| `.probability(p)`, p < 0.2 | | connection warm-up only, counted as `skip.hover.linkNet` |
| `.unscored` | live, but the link was no candidate just before, or came under a resting pointer (a scroll) | connection warm-up only, counted as `skip.hover.linkNetUnscored` |

Unchanged: the links a hover may load at all (`hoverLoads`), the 50 ms rest, presses, predictions,
samples and training, every timing. A page that is already loaded for the link (a prediction, a
search result, the next page) is kept while the pointer is on it, whatever p says.

## Samples

- The page keeps a ring of 16 snapshots (the 8 candidates' rows, every ≥ 100 ms while moving).
- Mouse-down (button 0 or 1) on a link: up to 4 snapshots of the last 1.5 s that contain the
  clicked link before the pointer reached it, each a group labelled
  with the clicked row. Snapshots without the clicked link among the 8 are not sent (counted).
- Rest without a click (≥ 200 ms still after ≥ 80 px of movement): every 2nd one sends its last
  2 snapshots of the second before as "none" groups, 1.5 s later if no button went down (a new
  movement sends them at once). Each none group weighs 4 in training and calibration (half the
  rests, half the snapshots). Without that weight the holdout was 168 click groups to 6 none
  groups, θ fell to the floor and the net posted 1.06 wrong links per click.
- `links.samples`: SampleStore ring, 48,000 rows × 30 Float32 (5.8 MB full; ≈ 2,000 clicks):
  26 features, [clicked 0/1, group id (the group's first row's sequence number), 1 on a click's
  first group, weight]. Validated in Swift: ≤ 4 groups of 1–8 rows, finite values in [−2, 2],
  labels in range.

## Training

Rule of 2026-12-07 (a training takes ~50 ms): **no idle, daily or hot-Mac floor.** Rule of
2026-12-11: **no training in Low Power Mode** (a due one runs when it ends); clicks are still
logged there, and the page predicts nothing (`live` off).

- Starts on each new logged click, coalescing while busy, also once when Performance
  starts with ≥ 40 rows logged since the net was trained. Performance only, one at a time, on a
  utility-QoS queue (never the main thread); the net is written atomically on the files' queue
  (which `forget` drains); then the pages get the new config.
- Warm-start from the saved model. Before training, filter snapshots with the pointer
  already on the clicked link out of older stored samples. Recent groups carry up to
  twice the training weight of older groups. The newest 10% of rows, aligned to whole
  groups, decide which weights to keep. Recalibrate the winner without recency weighting.
- Calibration on the holdout groups (weighted): Platt a, b on logit(p_top) against "top is the
  clicked row". θ = the lowest of 0.30, 0.35 … 0.95 whose weighted holdout precision is ≥ 50 %
  with ≥ 10 groups above it. This value is diagnostic. The live tiers are shared.
- **Take-over** (`live`): holdout top-1 of the net (the user's newest clicks, never trained on)
  strictly above the baseline's. No minimum count since 2026-12-11 (it was ≥ 200 clicks, ≥ 10
  in the holdout and a θ found; without one θ is 0.95). Until then the page predicts nothing.
- `links.net`: TinyNet file, schema 1, 26-32-16-1 (1,409 parameters, ~5.7 KB); extras
  `takeover, a, b, theta, clicks, holdoutClicks, netTop1, baselineTop1, trainedAt`.

## As built (measured, `-KiteLinkNetSelfTest`, debug build, M-series Mac)

Synthetic user on a loopback fixture (285 links, 226 visible: nav, two sidebars, 60 cards of
image/title/comment links, a pager, a footer, external links). Minimum-jerk movements at
120 Hz, Fitts-law durations with ±15 % noise, curved paths, a corrective sub-movement in 35 %,
a 60–360 ms dwell and a mouse-down; preferences by kind (titles 4, next 3, images 2…, the
first 8 cards ×3); 30 % of the movements end without a click (on a random link or blank
space). It shows that learning works; it is not real-world accuracy.

- Cost per `mousemove` (3,000 events, minus dispatching an unheard event): cold 2.3 µs
  (120 Hz) / 4.7 µs (60 Hz); net live 6.3 µs / 12.3 µs (at 60 Hz every event runs the net
  on 8 rows); 0.0–0.3 µs when the pointer did not move. A rectangle refresh of 226 links:
  100 µs, at most 10 a second while scrolling, 2 a second otherwise. Well under the 0.3 ms
  target.
- With the hover decision (2026-12-18), same Mac, net live, five runs after and four before: 11.7 µs
  at 120 Hz / 11.3 µs at 60 Hz, up from 10.2 / 9.6 µs. 6.4 % of the bench's moves enter a link, and
  telling Swift costs the page 10 to 12 µs each time: about 0.7 µs of the difference. The rest was
  not broken down; runs differ by up to 1.7 µs.
- The net deciding the hover's loads (p ≥ 0.2 before entry) in the 400 evaluation sessions below,
  five runs: wrong links loaded by a 70 ms hover 300 → 29 to 35, clicked links that still load on
  hover 91 to 108 of 265. The others get the connection and load on the press.
  The synthetic net has a holdout top-1 of 43 %, the owner's 62 %, so this shows the direction, not the size.
- The optimized script uses about 31 KB of typed arrays with the weights loaded. Its
  sorting buffers add about 5 KB when more than 150 links are visible. A weak map
  retains metadata only while the link element exists.
- 900 training sessions (642 clicks): 15,336 rows. Training 1.4 s in the debug build (≈ 40 ms
  release, by Trainer's measured debug/release ratio; a full ring ≈ 3× that). Holdout top-1:
  **net 60.8 %, baseline 30.4 %**; Platt a 1.04, b 0.17; θ 0.30.
- 400 evaluation sessions (265 clicks on preloadable links, 121 without a click), same
  sessions for every line:

| Decision | Right link before the pointer entered it | Median lead over the 70 ms hover | Wrong links per click | per no-click movement |
|---|---|---|---|---|
| **net, θ calibrated (0.30), 3 updates ≥ 40 ms (default)** | **35.1 %** | **138 ms** | **0.47** | **0.85** |
| net, θ calibrated, 2 updates ≥ 20 ms | 44.9 % | 145 ms | 1.07 | 1.50 |
| net, θ calibrated, 4 updates ≥ 60 ms | 28.3 % | 128 ms | 0.21 | 0.51 |
| net, θ 0.35, 3 / 40 | 19.6 % | 136 ms | 0.15 | 0.42 |
| net, θ 0.45, 3 / 40 | 4.5 % | 128 ms | 0.01 | 0.07 |
| baseline (nearest along the heading, no θ), 3 / 40 | 14.7 % | 111 ms | 1.11 | 1.60 |
| the 70 ms hover alone (reference) | — | — | 0.58 | 1.13 |

  "Wrong links" = distinct other links posted in a movement (each would be a hidden load). The
  default posts fewer wrong links than the hover alone makes on the same movements; they come
  on top of the hover's. The lead is modest (~70 ms before the pointer enters the link): in
  the last ~150 ms the pointer decelerates and several links are plausible; earlier, the
  clicked link is often not among the 8 candidates (1,688 pre-click snapshots of 900 sessions
  had it outside; 12 candidates changed neither top-1 nor the lead, so it stays 8).
- θ moves results a lot between 0.30 and 0.45 (the calibrated θ sat on the grid's floor here);
  real data will put it elsewhere. Real numbers: `LinkNet.predictions` and the Preloader's
  used/unused counts.

## Known limits

- The synthetic user has no scrolling, no text reading, no search results page (the fixture
  is on 127.0.0.1, so the engine features stay 0 in the test).
- A link that is visible but covered (an overlay, a sticky header over it) still counts as
  visible.
- Snapshots of the first ~half of a long movement rarely contain the clicked link, so the net
  learns mostly from the last ~500 ms before the click.
- `Predict.mode` is read (one defaults read) at every `install`, like LinkPreload's.
