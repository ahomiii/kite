# Net B: pointer landing, schema 2 (as built, Dec 7)

> **Since 2026-12-30:** schema 3, the next section. Below it is schema 2 as it was built.

## Schema 3 (2026-12-30): a correction to the baseline

On the owner's Mac the net never took over: error 0.175 against the baseline's 0.125. Causes and changes:

- The net had to find the whole landing position, although the baseline's guess is one of its inputs. Now μ is added to
  the baseline's μ, and the last layer starts at 0: an untrained net is the baseline. Same 36 inputs and shape; the
  weight file's schema is 3, so older ones are ignored and the net is trained again from the stored rows (~20 ms).
- About 95 % of the rows came from movements that ended elsewhere, and pushed the others out of the ring. One such
  movement in eight is stored now (8 in its position column); older ones are thinned the same way when read
  (`PointerLearning.samples`), nothing on disk is rewritten. 24,000 rows became 3,966 for a training.
- Laplace loss for the position: it grows with the distance the net is judged by. σ is still a standard deviation.
- The gate had to reach 0.6. With so few movements ending on a tab it never did, so a net that took over would have
  stopped waking tabs. Now it acts from the output that 90 % of the holdout's tab rows reach (`gateAt`, at most 0.6).
- The holdout is the newest fifth of the movements that ended on a tab and every row since (with fewer than 5, the
  newest 10 % of the rows as before, which held 7 movements).

Owner's rows, 123 movements that ended on a tab, five parts each judged by a net trained on the other four:

| | μ error | acts on rows that end on a tab | acts on rows that don't |
|---|---|---|---|
| baseline | 0.073 | 78 % | 43 % |
| schema 3 net | 0.067 | 93 % | 19 % |

The position is only a little better (within the noise of 123 movements, more early in a movement); the gate is
the gain. A net like schema 2's, trained the same way, had twice the baseline's error.

> **Since 2026-12-11 (no waiting):** every wait, debounce, minimum batch and the 60-a-minute limit described below is gone; trainings start on each new sample and run back to back. The current values are in `docs/predictive-preload.md`, section "No waiting". Numbers below that differ are history.

Replaces the "Net B: pointer landing" section of docs/predictive-preload.md where they
differ. Files: `Sources/Kite/Predict/PointerPredictor*.swift`, self-test
`-KitePointerPredictSelfTest YES` (`PointerPredictSelfTest.swift`).

## Why nothing was learned in Vertical (root cause, fixed)

On the user's Mac (Performance, Vertical, since Dec 3) `pointer.samples` held 6 rows and no
`pointer.net` was ever trained; every one of the 455 wakes came from the 80 ms tab-hover rule.

- `ArcChrome.pointerStripFrame` was `sidebar.visibleRect` converted to the window. The
  sidebar view does not clip to its bounds (the default since macOS 14), and for such a view
  AppKit's `visibleRect` is what its ancestors show, not limited to its own bounds. Measured
  in a real Vertical window: sidebar frame 0, 0, 228 × 820, `visibleRect` 0, 0, 1280 × 820.
  The "strip" was the whole window.
- So every pointer position in the window was "inside the strip", the hard pre-gate (outside
  the strip, heading at it) never passed, no point was kept and no row was logged. Nothing
  else in the pipeline (tracking area, labels, mode checks) was reached.
- Proof (self-test, real Vertical window off screen, 100 realistic page-to-tab movements and
  clicks handed to `PointerPredictor.handle` as NSEvents): 0 rows logged before the fix; the
  same in Horizontal: 351. After: 60 movements → 699 rows, 60 of 60 labelled "ended on a
  tab" (Horizontal 713, 60 of 60).
- The synthetic benches did not see it: they use fixed rectangles (`FakeStrip`), not the views.
- Fix: `PointerGeometry.visibleBounds(of:)` = `visibleRect ∩ bounds`, used for the sidebar,
  the Horizontal strip and every row / tile rectangle.
- Regression checks (`realWindows`): the Vertical strip equals the docked sidebar's frame and
  is narrower than half the window; realistic movements in both layouts log rows from ≥ 75 %
  of them with ≥ 90 % labelled "ended on a tab".
- Also behind the 6 rows: until the Dec 6 build (installed Dec 6 19:45, 0.1.2 build 3)
  "Balanced" collected nothing at all (only "Aggressive" ran the pointer net); a stored
  "balanced" reads as Performance since then.
- Ruled out: event clocks (NSEvent timestamps and `systemUptime` are the same clock, checked
  against `NSApp.currentEvent`); mode and `Predict.modelsAllowed` checks; labelling (the click
  path labels 60 of 60 in the real-window test); no predictor change since Dec 3 touches
  gating. Not provable in a background test: that AppKit routes window-server moves to the
  tracking area's owner (AppKit does not route synthesized moves to any tracking area,
  `.activeAlways` included). Hardening: the local monitor now also takes `.mouseMoved` (every
  move passes `NSApp.sendEvent`); `handle` drops the second copy of a move (same timestamp
  and point), so it is counted once whichever path delivers it.

## Changes in schema 2

- Shape **36 → 32 → 16 → 3**, 1,763 parameters. Outputs as before: μ, log σ, gate logit.
- Features 0–29 as schema 1, plus:

| # | Feature |
|---|---|
| 30 | kinematic endpoint: estimated landing along the strip − position along (strip lengths, ±1.5) |
| 31 | kinematic endpoint: path still to go / 1000 pt (≤ 2) |
| 32 | kinematic endpoint: how far inside the strip it lands / 400 pt (±1; negative: short of it) |
| 33 | kinematic endpoint confidence, 0…1 |
| 34 | cold-start baseline μ − position along (strip lengths, ±1.5) |
| 35 | strip length / 2000 pt |

  30–32 are 0 while the confidence is 0.
- Kinematic endpoint (after Lank, Cheng & Ruiz, CHI 2007): least-squares fit of
  v^1.5 = b·d + c·d² (d = path travelled in this movement, v = speed) through the start;
  its zero −b/c is the total length. Five running sums, constant work per event. On a
  minimum-jerk movement the zero is at 76 % of the true length at 40 % of the time, 89 % at
  half, 97 % at 60 %. Remaining = total − path, along the current heading. Confidence =
  min(1, 2·(1 − speed / peak)), 0 until the speed is 5 % below its peak.
- Cold-start baseline (until the net takes over; also the take-over reference): the ray along
  the heading to the strip's middle line (a third of its depth in, ≤ 60 pt) instead of its
  edge, σ = 0.18 · ray + 20 pt. Once the endpoint confidence is ≥ 0.5: landing > 15 pt short
  of the strip → gate 0 (no decision: the pointer is stopping on the page or the toolbar);
  landing in it → its point blended in by inverse variance (σ = 0.25 · remaining + 12 pt).
- Samples: every pre-gated point ≥ 16 ms after the last one kept (≤ 96 per movement, fixed
  buffer); at the movement's end up to 12 of them, spread evenly, are logged (schema 1: ≤ 4,
  at 30/45/60/75 %). Synthetic: ≈ 11.6 rows per movement to a tab in a real window. Ring
  still 24,000 rows, now 41 floats each (4.0 MB full); the schema-1 file (35 wide) is
  replaced by an empty one at the first append. A schema-1 `pointer.net` is ignored.
- Take-over: μ error on the holdout (the user's newest movements, never trained on) below the
  cold start's. No minimum count since 2026-12-11, the owner's rule (it was ≥ 150 movements
  ended on a tab and ≥ 15 in the holdout; before that 400). Learning curve (nets
  trained on the first N movements of a 3,000-gesture synthetic run, judged on its last
  quarter, μ error in strip lengths, cold start 0.0884):

| movements on a tab | rows | net on fresh movements | own holdout says take over |
|---|---|---|---|
| 50 | 881 | 0.1419 | no |
| 100 | 1,845 | 0.0986 | no |
| 150 | 2,797 | 0.0800 | no (0.0909 vs 0.0861) |
| 200 | 3,829 | 0.0762 | yes |
| 400 | 7,522 | 0.0705 | yes |
| 800 | 14,908 | 0.0667 | yes |

  The net beats the cold start from ≈ 150 movements; the holdout check opens at ≈ 200.
- Training (user's rule, Dec 7): whenever ≥ 50 rows were logged since the last training,
  3 s after the last of them (`PointerLearning.debounce`), at any time while Kite is open in
  Performance: no idle wait, no daily floor, also when the Mac is hot. Not in Low Power Mode
  (since 2026-12-11; a due training runs when it ends): movements are still logged there,
  nothing is woken.
  Kept: Performance only, a utility-QoS queue (never the main thread), never regress
  (`Trainer.shouldAdopt`), one training at a time (rows that came in meanwhile start the
  next one 3 s after it ends). Also once at activation (launch or switch to Performance) when ≥ 50 rows are new.
  Measured: 24,000 rows in 2.5–3.9 s in a debug build (≈ 50 ms release, ML core figure).
- Two-component mixture output (`PointerMixture`: μ₁, log σ₁, μ₂, log σ₂, mix logit, gate
  logit; loss BCE(gate) + ended · −log(π·N₁ + (1 − π)·N₂), gradient checked against finite
  differences; tab probabilities integrate both components). **Not shipped**: on the bench
  its holdout μ error is a little lower (0.0653 vs 0.0687) but its decisions are not better
  (table below). `PointerMath.sizes` = the one-Gaussian layout; the predictor still runs a
  mixture net if one is installed (bench only).

## Bench (PointerPredictSelfTest, synthetic, debug build)

300 movements to a tab (clicked) and 200 that end elsewhere per layout, the same seeds as
before; nets trained on the same 3,000 synthetic gestures. "Right": the right tab woken
before the click. "Wrong": wrong-tab wakes (movements). "Elsewhere": wakes in movements that
ended elsewhere. Lead: median ms before the click. Shipped wake rules (Horizontal 4 decisions
over 60 ms, Vertical 3 over 40 ms).

| Layout | Predictor | Right | Wrong | Elsewhere | Lead |
|---|---|---|---|---|---|
| Horizontal | schema 1 net (before) | 207 | 72 (70) | 99 | 408 |
| Horizontal | schema 2 net (shipped) | 254 | 97 (94) | 98 | 422 |
| Horizontal | schema 2 net without features 30–33 | 224 | 107 (106) | 106 | 429 |
| Horizontal | schema 2 mixture net | 246 | 101 (101) | 102 | 426 |
| Horizontal | cold start, schema 1 ray | 223 | 121 (111) | 136 | 421 |
| Horizontal | cold start, schema 2 | 258 | 91 (85) | 110 | 409 |
| Vertical | schema 1 net (before) | 84 | 41 (40) | 28 | 405 |
| Vertical | schema 2 net (shipped) | 125 | 16 (16) | 21 | 421 |
| Vertical | schema 2 net without features 30–33 | 86 | 43 (43) | 21 | 462 |
| Vertical | schema 2 mixture net | 115 | 34 (34) | 8 | 430 |
| Vertical | cold start, schema 1 ray | 56 | 185 (185) | 37 | 388 |
| Vertical | cold start, schema 2 | 34 | 0 (0) | 43 | 311 |

- Right / all wakes, shipped net: Horizontal 55 % → 57 %, Vertical 55 % → 77 %.
- Cold start in Vertical: the schema-1 ray woke a wrong tab in 185 of 300 movements (a
  slanted heading reaches the sidebar's edge rows away from where the pointer then clicks);
  the schema-2 one wakes rarely but almost never wrong (right / all 44 % vs 20 %).
- True tab in the net's top 3 at 50 % of the movement: Horizontal 94 %, Vertical 72 %.
- Movements whose speed peaks early (time warped, skew 0.7–0.9; the nets never saw such
  movements): Horizontal net 125 right / 64 wrong (without 30–33: 153 / 63), Vertical 77 / 29
  (57 / 22). A net trained on the user's own movements does not have this mismatch.
- The tab-hover rule (80 ms rest) on the same movements: right tab woken in 300 of 300,
  median 205 ms (Horizontal) / 220 ms (Vertical) before the click; it stays.
- Per mouse event (debug build): 1.06 µs when the pre-gate fails (1.63 µs with the strip read
  from a real window's views), heap +0 blocks over 20,000 events; 15.1 µs when it passes
  (36 features + inference); 87 µs when the gate also says act. Schema 1: 1.55 / 2.49 /
  14.6 / 85.5 µs.

## Caveats

- Every number above is from synthetic minimum-jerk movements; the endpoint features help
  most on exactly that profile. Real numbers come once the user's own movements are logged.
- `docs/nets/index.html` (the 3-D drawing) reads `pointer.net` with 30 inputs; a schema-2
  file has 36.
