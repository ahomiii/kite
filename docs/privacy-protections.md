# Privacy protections: HTTPS-First and advanced tracking and fingerprinting protection (macOS and iOS)

Two WebKit protections Safari ships and Kite didn't use (research: `docs/research/engine-survey/privacy.md`,
F1 and F2). Both are per-navigation `WKWebpagePreferences` switches set in
`TabWebDelegate.decidePolicyFor navigationAction`; neither adds a page script, a content rule list or a process.
Self-test: `-KitePrivacySelfTest YES` (`Sources/Kite/Web/PrivacySelfTest.swift`, 20 checks).

## HTTPS-First (Settings ▸ Privacy ▸ Use HTTPS when available, on by default)

`Sources/Kite/Web/HTTPSFirst.swift`. An `http://` page (a link, a redirect, a bookmark, history) is loaded over
HTTPS when the site supports it, and over http when it doesn't.

- **WebKit's part**: `preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP` (public, macOS 15.2+, main frame
  only). On older macOS nothing changes. WebKit itself never upgrades loopback addresses (measured).
- **Exceptions** (`HTTPSFirst.isExempt`): IP addresses, `localhost` / `*.localhost`, single-label names (`router`,
  `nas`), `.local`, `.lan`, `.home`, `.internal`, `.intranet`, `.corp`, `.localdomain`, `.home.arpa`, `.test`,
  `.example`, `.invalid`, and explicit ports other than 80 (WebKit keeps the port when it upgrades, so
  `http://host:8080` would be tried as `https://host:8080`, which a dev server never speaks).
- **Session memory**: WebKit tries again on every load (measured: textfiles.com paid its ~3.9 s on every load in
  the same data store). A host whose upgraded load commits on http is remembered until Kite quits, normal and
  private windows separately, in memory only; later loads get no policy and go straight to http.
- **The bound**: a host whose port 443 drops packets makes WebKit wait ~3.9 s before it falls back. Kite falls
  back itself after 1.5 s (`HTTPSFirst.bound`) when the server has shown no sign of TLS by then: no
  server-trust challenge for that host (WebKit asks the navigation delegate for every TLS handshake) and no
  response. A server that answers TLS, even slowly, is left to WebKit. Plain GET loads only, never back/forward
  (Kite loads the http URL again, which would add a history entry). Hosts that already answered TLS this session
  get no bound (a resumed TLS session may skip the challenge).
- **Typed addresses are unchanged**: `example.com` in the address bar already becomes `https://example.com`
  (`URLFixup`) with no http fallback, so it is not tried twice, and an attacker on the network can't turn a typed
  address into http by breaking TLS (an automatic fallback would allow that). A typed `http://…` is upgraded like
  a link.

### Measurements (M1 Pro, macOS 27.2; the machine ran ~8 parallel builds, load average 140 to 210)

Plain WKWebView (`hf.swift` harness, no window), WebKit's policy alone, ms to `didFinish`:

| Site | Policy off | Policy on | What happens |
|---|---|---|---|
| http://example.com (has HTTPS) | 482 / 482 | 445 / 172 | upgraded, ends on https |
| http://httpforever.com (443 refuses TLS) | 1002 / 764 | 1052 / 921 | fast fallback |
| http://info.cern.ch (certificate for another name) | 485 / 482 | 415 / 492 | fast fallback after the challenge |
| http://textfiles.com (443 drops packets) | 822 / 688 | **3922 / 3926** | WebKit waits ~3.9 s, every load |
| local server, TLS swallowed (`localtest.me`) | 358 / 450 | 3914 / 4193 | same ~3.9 s |
| local server, TLS closed | | 291 / 311 | CFNetwork retries 4 times, still fast |

Event timeline of a fast fallback (Kite bench build, info.cern.ch): first policy 9 ms, the server-trust challenge
and failure, second policy (WebKit's fallback) at 399 ms, then ~200 ms before the http load starts (WebKit's
fallback restarts the provisional load), commit 717 ms. The same host's next loads: one policy, commit at
146 to 172 ms, the same as with the setting off.

Kite bench build, textfiles.com: fallback policy at 1585 ms (the bound), not ~3.9 s; next load commits at
460 ms with no TLS attempt. Self-test against a local server that swallows TLS: http page after 1576 to 1580 ms.

Kite bench build, 4 interleaved launches per variant, median ms to commit (real network, very noisy here: single
first loads ranged from 0.6 to 23 s in both variants):

| Site | First load on / off | Later load on / off |
|---|---|---|
| http://httpforever.com | 3210 / 5364 | 845 / 695 |
| http://info.cern.ch | 4131 / 6567 | 903 / 155 (event check above: 146 to 172 both) |
| http://textfiles.com | 4064 / 4636 | 855 / 335 |
| http://example.com | 3636 / 1267 | 108 / 190 (on: https) |
| https://example.com | 243 / 587 | 40 / 65 |
| https://en.wikipedia.org/wiki/Web_browser | 245 / 2943 | 548 / 228 |
| https://www.apple.com | 1509 / 2230 | 183 / 125 |

https pages never reach the policy (`isCandidate` returns at the scheme check), so their loads are unchanged by
construction; the differences above are network noise. Local page loads (`scripts/bench-loads.sh`, loopback, 3
launches): no difference between HTTPS-First on and off beyond launch-to-launch noise.

**Cost summary.** An https page: none. An http page of a site with HTTPS: one TLS handshake instead of an http
round trip, often faster (no http to https redirect). An http-only site, first load per session: its TLS
attempt plus ~200 ms (refused or bad certificate), at most 1.5 s plus ~0.1 s if port 443 drops packets
(WebKit alone: ~3.9 s on every load). Later loads in the session: none. Hence on by default.

## Advanced tracking and fingerprinting protection (Settings ▸ Privacy, private windows by default)

`NavigationPrivacy.prepareAdvanced` (`Sources/Kite/Web/NavigationPrivacy.swift`). Safari's "Advanced Tracking
and Fingerprinting Protection": `-[WKWebpagePreferences _setNetworkConnectionIntegrityPolicy:]` (SPI, macOS 13.3+)
with the bits Safari and WebKit's MiniBrowser use (`1 | 1<<6 | 1<<7 | 1<<8`: cloaked-tracker blocking in the
network process, cross-site referrer and link-decoration hiding, fingerprinting noise for canvas and audio,
`screen` reporting the available size, Apple's link-decoration list). The setter replaces the whole option set,
so Kite reads the current value and adds its bits. Every frame's navigation; the decision uses the top-level
page's host.

- Setting `advancedPrivacy`: `private` (default, Safari's default), `all`, `off`.
- Never on a site whose Shields are off (`ContentBlocker.isEnabled(for:isPrivate:)`), so the switch people use for
  a broken site fixes this too.
- Without the SPI (a WebKit that drops it) nothing is set (`NavigationPrivacy.advancedAvailable`).

Self-test observable: `screen.height === screen.availHeight` (and width). The referrer part does not show between
loopback names (private windows hide a cross-site referrer anyway, and WebKit leaves localhost out of its tracker
logic), and the list-based parts need Apple's lists for real domains, so they are not tested locally.

### Measurements

Kite bench build, normal window, `-advancedPrivacy all` (all bits) against the default (normal windows unprotected):

| Measure | Without | With | Note |
|---|---|---|---|
| Speedometer 3.1, quiet machine (3 interleaved rounds) | 32.5 (33.2, 32.5, 32.1) | 32.4 (32.2, 32.4, 33.1) | no difference |
| Speedometer 3.1, loaded machine (load average ~170) | 30.9 (30.9, 31.7, 29.9) | 28.1 (28.1, 31.6, 26.4) | noisy run; not seen on the quiet machine |
| Speedometer, baseline bit only / fingerprinting bit only (quiet) | 32.5 | 32.0 / 31.5 | within run-to-run noise; per-suite times go both ways |
| Local page loads (`bench-loads.sh`, 3 launches, quiet), first paint ms | 80.6 / 33.0 / 38.0 / 34.7 | 83.8 / 32.3 / 34.4 / 35.6 | typed new site / same site / other site / link: noise |
| Web content memory, 3 real sites × 3 (`bench-pages.sh`) | 127 / 198 / 187 MB | 126 / 200 / 186 MB | Wikipedia / BBC / GitHub |
| Network process memory | 11.2 / 11.0 / 10.9 MB | 11.2 / 11.7 / 11.1 MB | **+0 to +0.7 MB** (Apple's tracker lookup; most on BBC) |
| Idle CPU after load (30 s) | 0 | 0 | |

Speedometer per suite (median ms of the quiet run, lower is better): Perf-Dashboard 44.9 → 39.8, Charts-chartjs
36.5 → 34.9, React-Stockcharts-SVG 67.8 → 62.5, TodoMVC-jQuery 75.9 → 80.0, TodoMVC-React-Redux 28.0 → 30.2, the rest
within ±1 ms. Bench builds take `-KiteBenchAdvancedBits <n>` to try single bits.

**Default.** Private windows only, as Safari. Speed is unchanged; memory is up to ~0.7 MB more in the network
process (also in private windows, where it is on by default, as in Safari), so normal windows stay opt-in under the
"no higher memory" rule too. In normal windows the referrer and query-parameter hiding can break
analytics-dependent flows and third-party SDKs that read parameters after a cross-site return (OAuth), which is
why Safari keeps it opt-in there; the setting is one click away and Shields-off sites are excluded.

## Unverified

- macOS 15.0 to 15.1 and older: HTTPS-First does nothing (no fallback to the SPI's `HTTPSFirst` bit, whose
  fallback timing could not be measured here).
- Whether `RequestValidation` (`1 << 7`) has any effect for a non-Safari app (iCloud Private Relay is Safari-only).
- The cloaked-tracker and link-decoration parts depend on Apple's WebPrivacy lists reaching Kite (research F13).

## iOS (2026-12-10)

The same two protections in the iPhone and iPad app, same defaults, same rules.

- **HTTPS-First**: the Mac's `Sources/Kite/Web/HTTPSFirst.swift` is compiled into the iOS app unchanged
  (`iOS/project.yml`; its only change is `#available(macOS 15.2, iOS 18.2, *)`). Call sites in
  `iOS/Kite/Web/TabWebDelegate.swift` (policy, response, commit, failures, the server-trust challenge). Setting:
  Settings ▸ Privacy ▸ Use HTTPS When Available (`httpsFirst`, on). iOS 17.0 to 18.1: nothing happens. Typed
  addresses already become `https://` (`AddressInput`), so they are never tried twice. https pages return at the
  scheme check (no cost).
- **Advanced tracking protection**: `AdvancedTrackingProtection` (`iOS/Kite/Features/Privacy/NavigationProtections.swift`),
  a port of `NavigationPrivacy.prepareAdvanced` with the same bits, every frame's navigation, decided by the top
  page's site, never where the ad blocker is off for that site. Setting: Settings ▸ Privacy ▸ Advanced Tracking
  Protection, Off / Private Browsing (default) / All Browsing, the same choices as Link Tracking Protection.

Tests (`iOS/KiteTests/NavigationProtectionsTests.swift`, 8): defaults, settings rows, the exempt hosts and
candidates, the advanced protection per mode / Shields-off site / bits kept, and HTTPS-First end to end against a
loopback server (`localtest.me`, skipped without DNS), iOS 27.2 simulator on a loaded Mac:

| Load | ms to the page on screen (two runs) |
|---|---|
| First http load of a host whose port refuses TLS (fresh tab: includes its process launch) | 1797, 1321 |
| The same host again (remembered: no TLS attempt) | 1205, 1217 |
| A host whose port swallows the handshake (Kite's bound; WebKit alone ~3.9 s) | 1635, 1637 |
| HTTPS-First off, same server | 570 |

The remembered and off rows above came from single loads in sequence; an interleaved run (12 loads each, the
host remembered, setting switched between loads, same tab) gave **median 527 ms remembered vs 526 ms off**
(p25 to p75: 518 to 546 vs 509 to 530), no TLS attempt after the first fallback: a remembered host costs nothing.
These are loopback loads on a simulator shared with other builds; only the structure transfers (one TLS attempt
per host per session, a bound of 1.5 s). Not measured on a device or with real sites.
