# Net A, schema 2: the search ranker learns from every keystroke

> **Since 2026-12-11 (no waiting):** every wait, debounce, minimum batch and the 60-a-minute limit described below is gone; trainings start on each new sample and run back to back. The current values are in `docs/predictive-preload.md`, section "No waiting". Numbers below that differ are history.

Part of the predictive-preload spec (`docs/predictive-preload.md`, "Net A: search ranker");
this file replaces that section's sample, loss, gate, decision and schedule rules and adds
the pretraining. To be merged into it.

Why: on the user's Mac (Performance, Vertical, since Dec 3) 54 commits were logged in four
days (954 rows); the 300-commit gate kept the rules ranking, the last training's top-1 was
measured on ~15 holdout snapshots (net 33 %, rules 40 %: noise), and 21 of 144 hidden pages
were used (15 %). The net was data-starved and its evaluation meaningless at that size.

## Samples

- Every distinct typed text of a session is a snapshot (schema 1: the last 3). A session
  keeps at most 12: the first 4 (the short prefixes) and the latest 8. A text typed again
  counts once, as the newest.
- Each snapshot has a weight: 1 / (1 + 0.25 · (typed length − 1)), normalised so a session
  weighs min(snapshots, 3). One character 1, three 0.67, five 0.5, ten 0.31 before the
  normalisation: a right guess early saves the most time.
- An abandoned bar (Esc, blur, the bar reverted) after ≥ 2 typed characters is logged too:
  its snapshots with no label ("nothing gets opened"), at half weight. At most 5 + one per two
  logged commits (counted in the statistics). One character, a deleted text, or a command run
  logs nothing.
- Layout (`SearchNet`, `search-v2.samples`, 30,000 rows ≈ 600 commits, 4.2 MB): 29
  features, then label, group (snapshot id), ruleTop, commit id, weight. Synthetic rows
  (pretraining) have negative ids and are never stored.

## Features (schema version 2)

0–23 as in schema 1, plus:

| # | Feature |
|---|---|
| 24 | the rule scorer would load this candidate (its pick) |
| 25 | pick recency: 1 − log1p(minutes since this candidate was last picked from the bar) / log1p(90 days in minutes); never picked 0 (1 min 0.94, 1 h 0.65, 1 day 0.38, 30 days 0.09). From the statistics' day stamp (Float32: ~1.5 min resolution) |
| 26 | streak: how many of the session's earlier typed texts, back to back up to this one, had this candidate as the rules' top-1, / 4, clamped |
| 27 | site prior: `SearchPredictor.sitePrior(bare host)` clamped to [0, 1] (0 when nil, non-finite, or a search) |
| 28 | 1 when feature 27 came from a prior, else 0 |

Search-engine suggestion relevance: `Suggestion` carries none (the engine's parser keeps only
the strings), so there is no feature for it. Per-site learned biases (hashed host buckets)
were neither added nor benched: features 13–18 and 25 already carry each candidate's own
pick history, and 54 real commits are far too few to learn per-host weights.

Shape **29 → 32 → 16 → 1**, 1,505 parameters (6.0 KB).

## Loss and probabilities

Listwise: `Trainer.softmaxGroup(label:, none: true)` over each snapshot, weighted
(`Options.weightColumn`). P(candidate i opened) = e^zᵢ / (1 + Σ e^zⱼ); the 1 is "none of
them", so a list's probabilities sum to ≤ 1 and an abandoned snapshot teaches "nothing".

Calibration: p = σ(a · logit(P) + b) (Platt, `Trainer.platt`, prior worth 20 samples), fitted
at every training on the holdout's real rows plus the prequential score bins (below); a and b
are stored in the net file's extras. All decisions and `probability(for:)` use calibrated p.

## Decision

- Load #1 hidden when its calibrated p₁ ≥ θ (schema 1 also asked p₁ − p₂ ≥ 0.15 or p₁ ≥ 0.8:
  a guard for independent sigmoids; with listwise calibrated p, p₁ alone is the load's chance
  of being used). Still never an open tab, a typed URL, or a search under 3 characters.
- #2 and #3 get their connection at p ≥ 0.15 (`SearchNet.connect`, unchanged).
- θ, chosen at each training: from the prequential loads when there are ≥ 10 at some step:
  the lowest of 0.4, 0.5 … 0.9 at which the top picks with p ≥ θ were right ≥ 70 % of the time
  and those in [θ, θ + 0.1) at least half the time (when ≥ 5 of them); 0.9 when none
  qualifies. Too few prequential loads: the same rule on the holdout in steps of 0.01
  (≥ 3 loads), else 0.5.

## Gate (prequential)

Each commit is scored when it is logged, before any training sees it, by the net that is
live then (whether or not it ranks) and by the rules; the record lives in `search.stats`
(`SearchPredictorStats.Prequential`, 62 floats):

- top-1 of net and rules over the commit's snapshots (weighted like the samples, only
  snapshots where the opened candidate is in the list count as right), decayed × 0.98 per
  scored commit (≈ 50 commits), and the commits scored (not decayed);
- the net's raw listwise score (logit P) of every candidate in 12 bins over [−6, 6] with count,
  opened and score sum (× 0.995 per commit): Platt's data besides the holdout;
- the calibrated p of each snapshot's top-1 that would load, in 10 bins, with count and
  right (× 0.995): θ's data. Abandoned sessions count here (a load there is wasted) but not
  for top-1.

**The net ranks as soon as its decayed top-1 beats the rules'** on the same real commits (each
scored before any training saw it; no minimum count since 2026-12-11, it was ≥ 30 and a tie counted); before that the rules rank (and #2, #3 still get their connection). It
closes again if the rules pull ahead. The 10 % holdout is only used for never-regress,
Platt's fit and θ when the prequential loads are too few.

## Training

- Performance only (`AgentHeadless` runs never), on the predictor's utility queue, one at a
  time, never regressing (the old net stays unless the new one's holdout loss is no worse).
- The first training (no net, or schema 1's file) starts once the files are read.
- Then 3 s after the 5th new commit (abandoned sessions don't count; a burst of commits joins
  the pending one), or with ≥ 200 rows from an earlier run not trained on, or once on a switch
  to Performance with anything new. No idle, Low Power, heat or daily condition.
- Each training warm-starts from the live net, trains on every stored row plus the synthetic
  sessions while there are fewer than 300 real commits, then fits Platt and θ.

Measured: release (-Osize, standalone build of TinyNet + Trainer at this shape, groups of
3–10 rows, 8 epochs, M-series Mac shared with other builds): 3,913 rows (pretraining alone)
11 ms, 4,867 rows (the user's 954 migrated rows + synthetic) 15 ms, 10,000 rows 26 ms, a full
ring of 30,000 rows 75 ms. Debug build, the whole training on the I/O queue (read, generate
synthetic, train, calibrate, write): cold start 0.3 s, 3,400 real rows 0.3 s.

## Pretraining (cold start)

`SearchPretrain` builds 240 synthetic typing sessions from the user's own history: the 40 most
visited hosts (`HistoryStore.topSites`, without "www.", merged) with their visit counts and
last visits; fewer than 12 hosts are topped up with made-up ones. Sessions: 55 % a site picked
by visits and typed until it is the first history hit (sometimes 1–2 characters more, 10 % in
full); 27 % a search typed out (Return) or completed from a suggestion (a click); 8 % a new
site's URL typed in full; 10 % abandoned after 2–4 characters. Candidate lists are built like
the bar's (typed row, up to 3 suggestions, up to 4 history hits on hosts the text prefixes,
a typed URL that is in history merged into the hit), and rows go through the same
`SearchFeatures.fill`, rules, streaks and an in-memory statistics object updated by the
synthetic picks. Weight 0.3, falling linearly to 0 at 300 real commits; the rows are older than
every real row, so the holdout is real rows once there are enough.

The hosts never leave memory: rows are numbers, the synthetic rows are not stored, only the
trained net is (checked: no host appears in any file). Cost (debug): 3,913 rows generated in
66 ms, trained in 240 ms; synthetic holdout top-1 83 % (rules 42 %). On the bench's sites the
pretrained net gives "gi" → github 0.40, gitlab 0.13, the search 0.02; "goo" → google 0.56.

## Migration of schema 1 samples

The first time the store opens, `search.samples` (schema 1, 28 wide) is copied into
`search-v2.samples` (only while that is empty) and deleted: features 0–23 as they were; 24
from the rule top-1 column and the features the rules read (a history hit with ≥ 3 visits
prefixed by ≥ 2 characters, or the typed search from 3 characters); 25–28 = 0 (what a
candidate without them reads); group and commit ids renumbered from the new store's rows;
weights from the typed length (feature 0) like new samples. The user's 954 rows / 54 commits
are kept. A schema 1 `search.net` is ignored (schema version) and replaced by the first
training. `search.stats` version 1 still reads (with an empty prequential record) and is
written as version 2.

## API for the other parts (main session wires these)

- `SearchPredictor.sitePrior: (@MainActor (String) -> Float?)?`: set it to the next-site
  net's prior for a bare host (lowercased, no "www."), 0…1, nil when it has none. Asked once
  per host per typing session on the main thread. Unset: features 27, 28 are 0. Set it once
  at launch (e.g. where `PointerPredictor`/the next-site net starts), and to nil in
  Efficiency if the prior is not available there.
- `SearchPredictor.probability(for url: URL) -> Float?` (main actor): the calibrated
  probability that the user opens `url` from the bar's newest candidate list, by the live net
  whether or not it ranks. Nil: not Performance, no typing session, no net, or not a
  candidate. Matches the exact URL first, then the same page (`SearchFeatures.urlKey`). The
  first ask after a keystroke scores the list (one inference per candidate, ~1 µs each in
  release), later asks read the cache (3.9 µs per call in a debug build). For the slot
  allocator: call it from the Preloader when deciding which of `preloadPages`' URLs to load.
- `SearchPredictor.historySites`: where the pretraining gets its hosts (default:
  `HistoryStore.shared.topSites(limit: 40)`). Self-tests replace it.
- `SearchPredictor.Learning` (`predictor.learning`): the cadence above. `Timings`'
  `trainingInterval`, `minNewRows`, `idleBeforeTraining`, `minCommits` and the environment's
  `idleSeconds`/`lowPower` are no longer read by Net A (left in place, the owner of
  `Timings`/`Environment` may remove them).

## As built

- Inside `decide`, one change: the per-candidate `TinyNet.sigmoid` loop became
  `let probabilities = netProbabilities(features, count:, net:, workspace:)` (listwise and
  calibrated; it reuses the scores of the snapshot `remember` just stored). `update`, `act`,
  `Timings` and `Environment` are untouched; features 24–28 come in through
  `SearchFeatures.candidates` (which annotates the candidates using the session's `URLParts`)
  and `remember` (which notes each text's rule top-1 for the streak).
- Cost per candidate update (debug build, 10 candidates, `-KiteSearchPredictSelfTest`):
  features + scores 67.7 → 70.0 µs; the whole hook with the net 148.8 → 168.6 µs; with the
  rules 123.6 → 139.2 µs. **Worse by ~15–20 µs (+12 %)**: the rules run twice per stage (once
  for feature 24 inside `candidates`, once in `update`), the streak and prior lookups, and the
  candidate URLs kept for `probability(for:)`. A commit scores every snapshot of the session
  with the live net on the main thread (≤ 12 × ~10 inferences, well under a millisecond).
- Simulated user (`-KiteSearchPredictSelfTest`, 400 commits; schema 1 at the same point: rules
  17 %, net 78 %): holdout top-1 rules 17 %, net 80 %, calibration error 0.033, Platt a 1.08,
  b 0.04; prequential over the next 60 commits: net 74 %, rules 15 %: the gate opens.
- Bench, schema 1's way against schema 2's (`-KiteSearchNetSelfTest`): a simulated user with
  habits the rules can't see ("ne" → news A mornings / news B evenings, "gi" → GitLab at work,
  three searches always finished from a suggestion, sites by visits, one-off searches, 12 %
  abandoned). 400 training sessions (354 commits, replayed in order: each commit scored by the
  live net, retrained every 25 commits; v1-style from nothing with per-row BCE on the last 3
  snapshots and features 24–28 left out, its margin rule and θ; v2 from the pretrained net,
  listwise, weighted, all snapshots and abandoned ones), then 200 test sessions (176 commits),
  typing replay with page pause 50 ms, search 300 ms, keys every 160 ms (median), Return 300 ms
  after the last key, a 600 ms page:

  | | top-1 | 1–2 chars | 3–4 | 5+ | calibration error | hidden loads / commit | used | saved / commit | net ranks after |
  |---|---|---|---|---|---|---|---|---|---|
  | rules | 26 % | 24 % | 22 % | 39 % | – | 1.08 | 58 % | 178 ms | – |
  | v1-style | 86 % | 78 % | 95 % | 100 % | 0.040 | 1.06 | 72 % | 276 ms | 300 commits by its gate (its prequential top-1 passed the rules' after 54) |
  | v2 | 85 % | 76 % | 96 % | 100 % | 0.046 | 1.11 | 71 % | 295 ms | **29 commits** |

  Honest reading: on this user both nets rank about equally well once trained (v2 is 1 point
  lower overall and 2 points lower at 1–2 characters; v1-style is slightly better calibrated);
  v2 saves 19 ms more per commit for 5 % more hidden loads, and ranks after 29 commits instead
  of 300. The win is the gate and the cold start, not the ranking. The v2 would-be loads by
  calibrated p in the training stream: p ≈ 0.45: 30 % right, 0.55: 61 %, 0.65: 77 %, 0.75: 83 %,
  0.85: 92 %, 0.95: 94 % (over-confident below 0.5, which is why θ also checks its band).
- The typing bench of `-KiteSearchPredictSelfTest` (rules) is unchanged: 81 % hit, 239 ms saved.
