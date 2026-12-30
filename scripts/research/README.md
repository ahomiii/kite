# Research tooling: ad-blocking and page-load gap (December 2026)

Used for the research report on branch `research/fable-gap` (`docs/research/fable-adblock-and-load-gap.md`) and for the
A/B measurements of `feat/research-findings` (`docs/performance.md`, `Sources/BlockerKit/README.md`). Everything runs off-screen, with
throwaway profiles, and quits only the processes it started. Browser runs take the shared
bench slot: `KITE_SLOT_POOL=bench KITE_BUILD_SLOTS=1 scripts/build-slot.sh <command>`.

Every browser these scripts start is muted (Kite: `_setPageMuted:` on each bench web view; Chromium:
`--mute-audio`). With someone at the Mac, run Chromium headless only (`brave-headless`, `chrome-headless`, or
`XB_HEADLESS=1`): the windowed mode is for a locked screen.

Kite needs a bench build (`KITE_BUILD_FLAGS="-Xswiftc -DKITE_BENCH"`, as `scripts/bench/common.sh`
builds it) at `.build-perf/apps/bench/Kite.app`, or `KITE_APP=<bundle>`.

## `xb/`: Kite, Chrome and Brave side by side

| File | What it does |
|---|---|
| `lib.mjs` | Drivers. Kite: the bench-only `research` scenario (`Sources/Kite/App/BenchResearch.swift`), commands over a FIFO, navigation through the address bar's code path so the web view is in the window and the page is `visible`. Chrome / Brave: `open -g` (never frontmost, not hidden: a hidden app's pages are `hidden` and don't paint), window at 10000,10000, DevTools protocol. Every variant gets its own website data store. |
| `init.js`, `collect.js` | The same document-start script (Resource Timing buffer, visibility log, LCP) and the same collector in every browser. |
| `loads.mjs` | Interleaved loads: per round every browser is launched (data kept: warm disk cache, new processes), each site is loaded once per browser in rotating order, then all quit. `--cold` wipes cookies / cache first; `--decline` refuses cookies once in the cold round. |
| `report.py` | Medians, ranges and n per site and browser for any metric; sums of medians. |
| `tail.py` | What holds a page's `load`: last resources before it, request starts per 250 ms. |
| `ab.py` | Paired A/B of two variants: per site and metric the medians, ranges, n pairs, median ratio and how many pairs went which way (also `hidden` / `adVisible`, the ad-hiding outcome `collect.js` records). |
| `blockdiff.py` | Whether two Kite variants block the same requests: a request one blocked counts as a decision difference only if the other variant loaded it (else the page did not ask for it that time). |
| `phases.py`, `compact.py` | Per-phase medians (wait, DNS, connect, first byte, first paint, load; subresource latency, protocols); one table per metric with variants as rows and the change against a reference. |
| `profile.mjs`, `sampletree.py`, `samplewhy.py`, `samplestacks.py` | `sample` of the tab's web content, networking and UI processes during a load; the main thread's time by bucket (content rule lists, style, layout, JS, …), what triggered the style work, and the call paths behind a frame. |

Variants: `kite`, `kite-off` (`-adBlocking NO`), `kite-plain` (`-KiteBenchPlain YES`: WebKit's defaults + Safari's
user agent), `chrome`, `brave`, and `kite-<label>=<app or empty>::<arg>…::env:NAME=VALUE…`, e.g.
`kite-nowild=::env:KITE_BENCH_BLOCKER_DIR=/path/to/variant`.

```sh
KITE_SLOT_POOL=bench KITE_BUILD_SLOTS=1 scripts/build-slot.sh \
  node scripts/research/xb/loads.mjs --out /tmp/xb --rounds 3 --cold --decline
python3 -I scripts/research/xb/report.py /tmp/xb --metrics ttfb,fcp,dcl,load
```

## `dfa/`: what WebKit pays per request for the rule lists

| File | What it does |
|---|---|
| `dfabench.c` | A port of WebKit's `DFABytecodeInterpreter::interpret` that runs a compiled list (the file `WKContentRuleListStore` writes) over a file of URLs: state machines, instructions and microseconds per URL. |
| `decide.c` | Do two compiled lists decide the same? A port of what WebKit does with a list for one load (conditions, flags, `ignore-previous-rules`), over a file of cases. The rewritten list to compare comes from `BlockerKitData layout <rules.json> <out.json>`. |
| `compile.swift` | Compiles a rule-list JSON with `WKContentRuleListStore` into a folder. |
| `variants.py` | Other layouts of the bundled lists (`nowild`, `nocss`, `wildshard`, `wildshard-lean`, `wildshard-exact`, `wildshard-exact-deep`, `wildshard-prefix`) as a resource folder Kite loads with `KITE_BENCH_BLOCKER_DIR`. |

Blocker parts can be left out of a run with `BLOCKERKIT_RESEARCH_OFF=lists,generic,plan,bootstrap,cookielist,lazyframesize`
(environment of the Kite variant, e.g. `kite-nolists=::env:BLOCKERKIT_RESEARCH_OFF=lists`).

## `redirect-actions/`: rule actions an app is said not to get

`run.sh` shows WebKit's `redirect` and `modify-headers` content-rule actions working in an app's WKWebView once the
navigation's `WKWebpagePreferences` carries `_activeContentRuleListActionPatterns` (loopback server, no window);
`privacy.swift` checks Global Privacy Control and WebKit's own link-decoration filtering; `spi.swift` lists the
selectors of WebKit classes matching a pattern. What Kite ships from it: `Sources/BlockerKit/StandIns.swift` (redirect actions, stand-ins) and `QueryFilter.swift`.

## `adblock/`: Brave against Kite, request by request

| File | What it does |
|---|---|
| `diff.mjs` | Loads each page in Kite and Brave: every request each blocked or loaded (Kite: WebKit's rule-list callback; Brave: DevTools Network events in every frame), then `measure.js` after a scroll (consent notices, ad frames, scroll lock). Nothing is accepted or refused. |
| `analyze.mjs`, `oracle.mjs` | Explains each difference with the filter behind it, from Brave's own list files (copied out of a fresh Brave profile: `BRAVE_LISTS=<dir>`) and Kite's bundled sources. The matcher is Ghostery's adblocker library, installed outside the repo (`ORACLE_MODULES=<dir>`). |
| `cookie_rules.py` | What Brave's cookie-notice lists do rule by rule: which button-clicking rules reject and which accept. |
