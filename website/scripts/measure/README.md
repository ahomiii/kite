# Measuring Kite against other browsers

These scripts produced every comparison on the website: the ad blocking slider and its numbers,
the launch recordings, and the launch, page load, memory and CPU charts. The results and the
dates are in `website/SOURCES.md`.

They drive the real apps on screen, one at a time, so run them on a quiet Mac: other apps
closed, charger in, nothing else heavy running. They open windows, take the keyboard focus and
(for Safari) use the clipboard, so do not use the Mac while they run.

## What each browser runs with

| Browser | Profile | Settings | How scripts reach the page |
|---|---|---|---|
| Kite | a new, empty profile (`-KiteDataDir <dir>`) | defaults, Horizontal layout and Performance mode; `-restoreSession NO` so each launch opens one tab, `-agentNotice NO` so the agent bar does not change the page size, and "ask before a new agent connects" off for that profile | Kite's agent API (`evaluate_js`, page world) |
| Chrome | a new `--user-data-dir` | defaults; `--no-first-run --no-default-browser-check --disable-search-engine-choice-screen` only skip first-run dialogs | DevTools protocol (`--remote-debugging-port`) |
| Brave | a new `--user-data-dir` | defaults (Shields standard); same three flags | DevTools protocol |
| Safari | the Mac's own Safari profile, with every content blocker and extension turned off in Settings > Extensions | defaults | Safari's own Web Inspector console (below) |

Safari cannot be given a fresh profile from the command line. Scripts run through Apple events
(`do JavaScript`), which needs Safari ▸ Settings ▸ Developer ▸ "Allow JavaScript from Apple Events"
turned on for the run (and off again after). The Web Inspector console route used before fails on heavy
pages such as CNN: the console never evaluates. Turn off every Safari content blocker and extension for
the run (`pluginkit -e ignore -i <id>`, back with `-e default`), so Safari is measured as it ships.

On a fresh profile Brave needs about a minute to fetch its Shields lists and Kite about half a
minute to compile its lists. The scripts wait for that before the first page.

## The website's table since December 19, 2026: `suite.mjs`, `night.sh`, `table.mjs`

```sh
swiftc -O mouse.swift -o mouse; swiftc -O axpage.swift -o axpage
node suite.mjs <browser> out/ prep                 # each browser once: a test profile, cookies declined
./night.sh out/ rows memory ads speed              # every row for every browser, about 4 hours
node table.mjs out/ --write                        # the best of three: summary.json and RESULTS.md
```

`suite.mjs` measures one browser at a time: `kite`, `safari`, `chrome`, `brave`, `firefox`, `dia`, `helium`, `edge`, `ardia`,
`zen`. `night.sh` finishes one row in every browser before the next, waits until the Mac is quiet before each step, goes on where
it stopped (finished Speedometer rounds are kept) and stops if the owner's own Kite is open. `KITE_ENGINE` is Kite's engine
(`webkit` or `chromium`), `KITE_APP` the Kite to test.

- **Kite's links from outside.** A Kite with its own data folder hands links from other apps to the installed Kite, into the
  user's profile. For the memory row the Kite under test must therefore be the only one in `/Applications` (its path then is
  `/Applications/Kite.app`), so its tabs open as anybody's would.
- **Firefox and Zen** are read through WebDriver BiDi, which allows one session at a time: end it (`endBidi`) before connecting
  again. With the remote port open Fandom shows a robot check, so the memory row runs without it and Fandom's ads are counted
  by eye from the pictures of `adsplain.mjs`.
- **Zen** opens links from outside in small windows of its own and brings old tabs back. Its test profile opens them as tabs and
  starts without tabs.
- **Safari** is measured from outside when "Allow JavaScript from Apple Events" is off (it needs the owner's password):
  `axpage.swift` reads the window through macOS accessibility. Its "page loaded" mark came 35 to 41 ms late in six clicks
  measured both ways, so 38 ms are taken off; the raw time is kept as `readMs`.
- **Robot checks** are never solved. A run in which a site showed one instead of its page is listed in `invalid.json` with the
  reason and repeated.
- **Speedometer** gets a fresh start of the browser for every run, a real click on Start, and nothing attached while it runs.

## Ad blocking: `ads.mjs`

```sh
node ads.mjs kite   out/ https://edition.cnn.com/ https://www.yahoo.com/ ...
node ads.mjs safari out/ ...     # then chrome, brave
```

For each page, in each browser, with a viewport of 1280 x 760:

1. Load the page and wait 7 s.
2. Decline non-essential cookies with `decline.js` (the consent tool's own reject call or button,
   never "accept"). If something was declined, load the page again and wait 10 s, so every
   browser shows the page as it opens once that choice is stored. Where the browser's blocker has
   already removed the consent tool there is nothing to decline, and the page is not reloaded.
3. Close Google's "Sign in with Google" prompt if the site shows one (`popups.js`).
4. Screenshot the first screen (`screencapture` of the page area, no browser chrome).
5. Scroll through the page and back to the top (`scroll.js`), wait 6 s.
6. Count with `adcount.js`:
   - **visibleAds**: ad frames and ad widgets on the whole page with a visible size of at least
     50 x 50 px. Empty slots do not count.
   - **adRequests**: requests of the top frame to hosts on the ad and tracker list in
     `adcount.js` that loaded. In Kite and Safari this is read from Resource Timing, which in
     WebKit lists only requests that were made. Chromium also lists requests its blocker
     refused, so for Chrome and Brave the count comes from the DevTools protocol instead:
     top-frame requests that received a response, matched against the same list. The Resource
     Timing number is kept next to it as `adRequestsResourceTiming`.

## Launch, page load, memory, CPU: `bench.mjs`

```sh
node bench.mjs prep   out/      # per browser: one profile, visit each site, decline cookies
node bench.mjs launch out/ 8    # round 1 = first launch, rounds 2 to 8 = warm
node bench.mjs sites  out/ 3
```

The six sites are in `SITES` at the top of `bench.mjs`. Browsers take turns inside each round
(kite, safari, chrome, brave), so drifting machine load hits all four alike. Each run records the
load average.

- **Launch to window**: from running `open` to the app's first normal window being on screen
  (`wintool wait`, polling the window list every 2 ms).
- **Launch to page loaded**: from running `open` to the first page's `load` event, read from the
  page afterwards (`performance.timeOrigin + loadEventEnd`).
- **First launch** is round 1: the first start of that browser after `prep`, at least a few
  minutes after it last ran. It is a single sample. It is not a cold boot: the app's files are
  still in the system's file cache, and there is no way to empty that without restarting the Mac.
- **Warm** is the median of the following rounds: same profile, the page's files in the
  browser's cache, cookies already declined.
- **Six sites**: launch with the first site, open the other five as tabs 10 s apart
  (`open -a <app> <url>`), wait 10 s. Then:
  - memory = `phys_footprint` of the app and every helper process it owns (`wintool procs`),
  - CPU to get there = CPU time of those processes since launch,
  - CPU at rest = CPU time they use in the next 30 s with the six pages open,
  - page load = each tab's own `loadEventEnd`, read only after all of the above so nothing is
    attached to the browser while it loads.

## Opening a link: `bench.mjs links`

```sh
swiftc -O mouse.swift -o mouse
node bench.mjs links out/ 3
```

Three start pages and one link on each (`LINKS` in `bench.mjs`): Wikipedia's Kite article to Bridle,
Hacker News' front page to "new", apple.com to Mac. For each: load the page, scroll the link to the middle of the
window, then move the real pointer to it (`mouse glide`, 0.45 s), rest on it for 0.7 s and click
(`mouse click`, which prints the press time). Measured: from the press to the next page's `load` event,
0 when it had already loaded (Kite in Performance mode loads a link while the pointer rests on it).
The site's row on the website is each browser's best of 3, per page, averaged over the three pages.

## Everything at once: `run-all.sh`

`./run-all.sh <out dir>` quits the four browsers, records app sizes, then runs prep, launch (4 rounds:
the first is the first launch, the best of the other 3 counts), links (3), sites (3) and the ad pages.
About an hour, on a charged Mac on AC power, nothing else running.

## Launch recordings: `record.mjs`

```sh
swiftc -O marker.swift -o marker
node record.mjs out/ <bench out dir> 3 kite,safari
```

A 60 fps full-screen recording (ffmpeg, avfoundation). `marker` shows a small square in the
bottom-left corner that turns white in the same instant it runs `open`; the clip is cut on that
frame, and the timer drawn into the video starts there and stops at the page's own `load` event
of that take. The steps to cut, label and join the clips are in `website/SOURCES.md`.

## Kite's own screenshots: `kite-shots.mjs`

A clean Kite profile, well-known pages, tab groups made through the agent API, then
`screencapture -l <window>` in each layout. The agents shots connect a client named
"Claude Code" with "Show agents' tabs" on.

## Helpers

- `wintool.c`: window watcher and process accounting. `clang -O2 -framework CoreGraphics -framework CoreFoundation wintool.c -o wintool`
- `marker.swift`: the sync marker for recordings.
- `explore.mjs`: a quick headless look at candidate pages. Many sites refuse headless browsers,
  so use it only as a first filter.
