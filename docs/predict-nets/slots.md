# Slot allocator

> **Since 2026-12-11 (no waiting):** every wait, debounce, minimum batch and the 60-a-minute limit described below is gone; trainings start on each new sample and run back to back. The current values are in `docs/predictive-preload.md`, section "No waiting". Numbers below that differ are history.

Part of predictive preloading (docs/predictive-preload.md); the main session merges this
file into it. Files: `Sources/Kite/Predict/SlotAllocator.swift` (`SlotPolicy`: pure logic;
`SlotStats`: what it learned; `SlotAllocator`: main-actor service),
`SlotAllocatorSelfTest.swift` (`-KiteSlotAllocatorSelfTest YES`).

## What it decides

Whether the Preloader may start a preload, which held one goes when room is needed, and
from the outcomes how much each kind of preload is worth.

- Kinds: `bar`, `newTab`, `hover`, `press`, `result`, `next`, `predicted`, `woken`, `barSearch`
  (the bar's search results pages, apart from its other pages since Dec 18; appended last, as the
  raw values index `slots.stats`, and a file of the build before gets it as a copy of `bar`).
- Hard limits for all modes: **6 slots from 24 GB of RAM, 4 from 16 GB, 2 below**
  (`Limits.forMemory`, hidden pages and woken tabs together), **at most 2 woken tabs**;
  **20 search results pages a minute**, **12 a minute per site**
  (sliding 60 s window), of which guesses may use 6 and hovered links and tabs 10. A pressed link is neither refused by the rate nor counted in it.

### Ranked admission on macOS

Production uses one admission decision for hidden pages and woken tabs. See the confidence
tiers in [predictive preloading](../predictive-preload.md). A high-confidence request can
replace a weaker one. An incoming wake at the two-tab cap competes only with woken tabs.
The score multiplies confidence by the estimated head start. Confidence is the source's
probability through its kind's Platt fit (prior 2, from 30 outcomes; a negative slope becomes the
overall rate), or the kind's base rate when the source gives none. What the pointer is on or the
user picked in tab search (`isDirect`) always qualifies. `ownLink` requests of a site with at least
4 pressed links and under 25 % taken over are refused (`handlesClicks`). A click that opened its
link itself is censored, not a miss. Both refusals let 1 in 20
through, by id. A `lapsed` held load goes first. Held pages retain their
host load estimate and get credit for WebKit progress. A press takes priority.

### Replay policies

- **fixed** — exactly the Preloader's fixed rules: admit unless the rate says no; when full,
  the one needed longest ago (`lastNeeded`) goes; a third woken tab replaces the woken one
  needed longest ago. Checked against an independent copy of the rules on 3 × 3,000 random
  requests (6, 4, 2 slots): identical decisions.
- **learned** — value = P(used) × E[min(load time, lead)] − cost, in seconds:
  - P(used): the source's probability through that kind's Platt fit (`Trainer.platt`, prior
    2, refitted every 20 outcomes on the last 400) when the source gives one; else the kind's
    base rate, Beta prior (bar 0.5, newTab 0.3, hover 0.4, press 0.85, result 0.3, next 0.3,
    predicted 0.25, woken 0.5; strength 10) updated with used / not used.
  - A held preload's P(used) is conditioned on not having been used since it was last needed
    (the kind's lead-time histogram, bins 0.25 … 32 s and above).
  - Load time: EWMA (α 0.3) per hashed host of measured loads, else the kind's EWMA (default
    1 s, results 0.8 s, woken tabs 1.5 s).
  - Cost: 150 ms a hidden page, 200 ms a woken tab, + 150 ms × (1 + search pages started in
    the last minute / 10) for a search results page (CAPTCHA risk).
  - Value ≤ 0: rejected (`notWorthIt`), except 1 in 20 (by id) so the kind keeps being
    learned, and presses. Full: the least valuable held one goes, unless it is worth more
    than the request (`heldWorthMore`).
- Outcomes: `used` and not used (`replaced`, `unused`) teach; `evicted`, `memoryPressure`,
  `disallowed`, `failed` are censored (logged for the replay, no P(used) update).
- The fixed, learned and ranked policies are compared offline. The production switch is off.
- `SlotStats.rules` (1 since 2026-12-15): when the triggers change, the outcomes of hover, predicted,
  woken and next start over, because earlier ones say nothing about the new triggers.
- **Switch:** starts fixed. From the first outcome, every 10 outcomes (since 2026-12-11; it was
  after 200, every 50, with a 2 % margin), the last 3,000 logged
  arrivals and outcomes are replayed through a fresh fixed and a fresh learned policy (the
  learned one learning online from what it holds) on a utility queue; learned is on when its
  value (time saved − cost) is positive and above fixed's, fixed again when not.
  Replay at any time (no idle rule) except in Low Power Mode, Performance only.
- Persistence: `Predict.directory/slots.stats`, binary property list (per-kind counts,
  histograms, Platt pairs, per-host load EWMAs keyed by salted host hash, the replay log; ~140
  KB), written 30 s after a change on a utility queue; nothing loaded or written in
  Efficiency; `Predict.forget()` removes it and resets to fixed.

## API (main session wires it into the Preloader)

```swift
let request = SlotRequest(id: page.id, kind: .bar, hostKey: SlotAllocator.shared.hostKey(url),
                          probability: p /* nil if the source gave none */, isSearch: Preloader.isSearchResults(url),
                          isPress: false, started: Date(), lastNeeded: Date())
switch SlotAllocator.shared.admit(request, held: heldRequests, now: Date()) {
case .admit: start
case .admitEvicting(let ids): drop those (report each `dropped(id, reason: .evicted)`), then start
case .reject(let reason): don't start
}
SlotAllocator.shared.used(id)                                     // didAdopt / the user took the woken tab
SlotAllocator.shared.dropped(id, reason: .replaced / .unused / .evicted / .memoryPressure / .disallowed / .failed)
SlotAllocator.shared.noteLoadTime(url:, seconds:, kind:)          // every finished load (hidden or not)
SlotAllocator.flushForQuit()                                      // Predict.flush
```

- `Preloader.startPage`'s guard → `admit` (it replaces the Preloader's own rate counters and
  slot cap; `admit` counts the start when it says yes).
- Evict the IDs from `.admitEvicting` only after admission succeeds.
- `dropPage` → `dropped(id, reason:)`; `didAdopt` → `used(id)`.
- `heldRequests`: every held page and woken tab with its current `lastNeeded`.
- `SlotAllocator.shared` is created at first use: call it only in Performance.

## Measured (self-test, simulated workload)

Simulated 180 minutes, ~43 requests a minute: bar #1 with a calibrated probability (6/min),
bar search pages (2/min, 45 % used), hover (10/min, 35 %), press (4/min, 90 %), first result
(2/min, 25 %, search), rel=next (3/min, 6 %, used 20 s later), the link net's guesses
(12/min, says 5–60 %, true rate half of that), new tab guesses (1/min), woken tabs (3/min,
45 %); 40 hosts with load times ≈ 0.4–2.8 s; unused pages dropped after 1–30 s.

| | loads | used | wasted | time saved | per load |
|---|---|---|---|---|---|
| 6 slots, fixed | 7,923 | 2,926 | 4,997 (63 %) | 1,844 s | 233 ms |
| 6 slots, learned | 6,220 | 2,727 | **3,493 (56 %)** | 1,732 s | **279 ms** |
| 2 slots, fixed | 7,923 | 2,419 | 5,504 (69 %) | 1,254 s | 158 ms |
| 2 slots, learned | 6,163 | 2,458 | **3,705 (60 %)** | **1,463 s** | **237 ms** |

- With 6 slots learned saves **6 % less time in total** (fewer loads, so some pages that would
  have been used are not loaded) for 30 % fewer wasted loads; with 2 slots it saves more in
  total too (it stops evicting pages that were about to be used: 266 against 543).
- Replay of the fixed run's last 3,000 events (the switch's check): 6 slots fixed 88.7 s vs
  learned 126.7 s; 2 slots −28.8 s vs 9.5 s → it switches on.
- Service end to end: 1,141 outcomes fed through `SlotAllocator.shared`; replay 6.9 s vs 10.4
  s → learned by itself; stats round-trip; no host or URL text in the file; forget resets.

## Known limits

- The costs (150 / 200 / 150 ms) are set, not learned: they decide how many low-value loads
  are refused.
- A request the learned policy refuses produces no outcome (only 1 in 20 explored), so a kind
  whose usefulness rises is noticed slowly.
- Replay treats a logged request evicted in reality as unused (censored), and counts what
  the replayed policy holds with the real outcome: it can't know whether a request fixed
  refused would have been used.
