# Where the website's numbers come from

**"Kite vs the rest:" table, measured in the night of December 30 to 31, 2026** with `scripts/measure/suite.mjs`, one browser at
a time, on screen, best of 3. Every single run: `scripts/measure/results/2026-12-31/` (`RESULTS.md` to read, `summary.json` holds
the values behind the table, `invalid.json` the runs that don't count and why). MacBook Pro 14-inch, 2021 (M1 Pro, 32 GB),
macOS 27.2, on AC power; other apps closed except T3 Code.

- **Versions:** Kite 1.1.0 (the public download), Safari 27.2, Chrome 159.0.8154.113, Brave 159.1.101.68, Firefox 162.0.1, Dia 1.62.2,
  Helium 0.23.4.1, Edge 159.0.4402.72, Ardia 0.2.53, Zen 1.28b. New test profiles with the browsers' own settings, except Safari (its content
  blockers and extensions off) and Dia (it needs an account). Two settings differ in Ardia and Zen: no old tabs at the start, and links
  from other apps open as tabs instead of small windows.
- **Kite's settings, not the same in every row:** Performance mode on WebKit, website dark mode off. **Memory: Efficiency mode, WebKit.
  Speedometer (the suite's runs): the Chromium engine, ad blocker off.** The other browsers ran with one setup throughout. On the other
  engine: Speedometer 38.6 on WebKit, opening 646 ms on Chromium.
- **Opens in:** from `open` to the first window. Kite was a fresh copy of the download. macOS opens newly copied apps more slowly: the same files of Kite 1.0.1 took 310 ms as an app installed for a while and 450 ms as a new copy (`launch-extra.json`), so an older install may be faster than the table says.
- **Opens a link in:** click to the next page's `load`, best of 3 per page, averaged over Wikipedia and Hacker News.
  The pointer rests on the link for 0.7 s first; Kite (Performance mode) had the page loaded by then.
- **Memory with 8 sites open:** the app and all its helpers 75 s after the last tab opened, 1 GB = 1024 MB. Google's home page, YouTube,
  Wikipedia, Reddit, Amazon, BBC News, IMDb and ESPN. Kite 1,293 MB, Brave 1,481 MB, Ardia 1,518 MB, Chrome 1,542 MB.
  Kite's three runs lie far apart (1,449, 1,625, 1,293 MB). Runs where Amazon showed a robot check or an in-between
  page instead of its home page don't count and were repeated (3 valid runs for Firefox, 3 for Zen).
- **Ads on 5 big sites:** ads of 50 x 50 px or more on CNN, Yahoo, Fandom, Speedtest and IGN, cookies declined, lowest of 3 (one run where it was
  0). Fandom shows Firefox and Zen a robot check while they are remote controlled: there it was opened without remote control and counted once, from pictures. Firefox gets no ads in
  Yahoo's feed (4 instead of 17 to 19). Safari's were counted from outside (ad frames, "Ad" labels and pictures); up to 2 on Yahoo may be missing.
- **Speedometer 3.1:** run by the owner by hand on the morning of December 31, in the browsers as they use them (own profiles, tabs and
  extensions), one screenshot per browser (`speedo-owner.jsonl`): Kite 41.63, Brave 41.0, Edge 40.8, Dia 39.88, Safari 39.69, Ardia 39.6,
  Chrome 39.08, Helium 37.5, Firefox 36.3, Zen 32.7. The suite's own runs (new test profiles, a fresh start for every run, the browsers
  taking turns, nothing attached, best of 3) are not in the table: Chrome 42.8, Helium 42.6, Edge 42.2, Ardia 42.0, Kite 41.9, Brave 40.3,
  Dia 39.7, Safari 39.3, Firefox 34.6, Zen 34.0.
- **Safari** can't be scripted without the owner's password, so it was measured through macOS accessibility. Its "page loaded" mark came
  35 to 41 ms late in six clicks measured both ways; 38 ms are taken off its link times (raw value: `readMs`).
- **App size:** `du` of the app as it comes from its download, without Kite's optional Chromium engine.

# Earlier measurement (December 18 to 19, 2026)

The table until version 1.1.0. Raw results: `scripts/measure/results/2026-12-19/`. Same Mac and rules, a Google search instead of its home page.

- **Versions:** Kite 1.0.1 on the page; the build measured was the local one from `main` of December 18 (dea6ff87, numbered 1.0.0), before 1.0.1's fixes, Safari 27.2,
  Chrome 159, Brave 159.1, Firefox 162, Dia 1.62, Helium 0.23. Test profiles, except Safari (its ad blocker off) and Dia (it needs an account).
- **Opens in:** from `open` to the first window, best of 3.
- **Opens a link in:** click to the next page's `load`, best of 3 per page, averaged over Wikipedia and Hacker News.
  The pointer rests on the link for 0.7 s first; Kite (Performance mode) had the page loaded by then.
- **Memory with 8 sites open:** the app and all its helpers 75 s after the last tab opened, best of 3, 1 GB = 1024 MB.
  **Kite ran in Efficiency mode.** Kite 1,630 MB, Brave 1,637 MB, Chrome 1,663 MB: a tie. Runs where a site showed a robot
  check instead of its page don't count (Firefox was redone; Dia has 2 valid runs of 6, Amazon blocked the others).
- **Ads on 5 big sites:** ads of 50 x 50 px or more on CNN, Yahoo, Fandom, Speedtest and IGN, cookies declined, lowest of 3
  (one run where it was 0). Firefox on Fandom (6) was counted once, from screenshots.
- **Speedometer 3.1:** run by the owner, best of 3.

# First measurement (December 7, 2026)

The table's first version was measured on December 7, 2026 with the scripts in
`scripts/measure` (`run-all.sh`, see its README). Raw results: `scripts/measure/results/`,
the table's values: `results/summary.json` (`node summarize.mjs <run folder>`).

**Machine:** MacBook Pro 14-inch, 2021 (MacBookPro18,3, Apple M1 Pro), macOS 27.2.1, on AC power, other
apps idle. **Browsers:** Kite 0.1.7 (Horizontal layout, Performance mode, a new profile), Safari as
installed (its content blockers and extensions off for the run), Chrome and Brave as installed, each
with a new profile. One browser at a time, never two at once.

| Row | What was measured | Kite | Safari | Chrome | Brave |
|---|---|---|---|---|---|
| Opens in | From `open` to the first window on screen (`wintool wait`), best of rounds 2 to 4 | 287 ms | 811 ms | 643 ms | 565 ms |
| Opens a link in | The real pointer moves to a link (0.45 s), rests on it (0.7 s), clicks; time from the click to the next page's `load` event. Best of 3 per page, averaged over Wikipedia (Kite → Bridle) and Hacker News (front page → new) | 0 ms (loaded while the pointer rested) | 317 ms | 470 ms | 483 ms |
| Memory with 6 sites open | CNN, Yahoo, Fandom, Speedtest, The Verge, Forbes as tabs; `phys_footprint` of the app and all its helpers, best of 3 | 2,032 MB | 2,902 MB | 2,387 MB | 3,023 MB |
| App size | `du` of the app on disk. Safari's engine is part of macOS (the app itself is 35 MB) | 114 MB | built in | 1,513 MB | 642 MB |
| Ads on 4 big sites | Ads at least 50 × 50 px seen on CNN, Yahoo, Fandom (Harry Potter) and Speedtest after scrolling each page once, cookies declined (`ads.mjs`, one run) | 0 | 39 | 20 | 0 |

Notes
- Kite's 114 MB include 98 MB of video-download tools (yt-dlp, ffmpeg); the browser itself is 16 MB.
- apple.com (→ Mac) was the third link page. Kite opened it instantly every time, Safari in about 1 s,
  Chrome in 0.6 to 1.2 s, but Brave's window never showed the link on its first screen, so the row is
  averaged over the two pages every browser opened. Two Brave runs where the page never painted were left out.
- Safari was first measured with the owner's ClamBlock content blocker still on (results in
  `ads-safari-clamblock-on-not-used.jsonl`); its memory and ad runs were redone with it off.
- Ads differ by visitor, country (Hungary) and minute; four pages, one run each.

# The hero's painting and the headings' font

- `assets/valley.webp` is painted by code (`~/kite-valley-art/code`): `./render.sh 5250 3060 wide.png --site`, then
  `cwebp -q 87 -m 6`. Its middle 3840 px are the same picture as before; the wider sides show in wide, low windows.
  Kite's new tab page has its own render (`Resources/Pages/valley.heic`).
- `assets/fonts/kite-rounded.woff2` is Open Runde Bold (github.com/lauridskern/open-runde, SIL OFL 1.1) made a little
  heavier and tighter by `scripts/kite-rounded.py OpenRunde-Bold.otf kite-rounded.woff2 0.007 -0.007 -0.016 0.984`,
  to match Apple's rounded system font, which only Safari and Kite can show and which may not be served.

# The hero's window

Each window is an inline SVG in `index.html` (styles: `.window` in `styles.css`), so it is sharp at any size.
The first one shows a page about the Moon that belongs to no real site, with its own words and a plain moon
(Feather Icons, MIT). `assets/window/moon.webp` is NASA's photo art002e009287 (Artemis II crew, April 6, 2026),
cropped and darkened on the left. The page's fonts (Inter, Public Sans; both SIL OFL 1.1) are cut down to the
letters used: changing the text inside the window needs new font files.

NASA's rules, checked on December 16, 2026 ([advertising](https://www.nasa.gov/nasa-brand-center/advertising-guidelines/),
[images](https://www.nasa.gov/nasa-brand-center/images-and-media/)): many NASA photos may be used in advertising if
nothing suggests that NASA endorses the product, and NASA should be named as the source (`terms.html#images`).
NASA's insignia and other identifiers may not be used in promotional material. Keep them, and NASA's web pages, out of the previews.

## Additional browser previews

Each of the four views is an inline SVG in `index.html` (the first holds the shared parts) and shows its own tab set and color-coded groups. The user interfaces are code-rendered illustrations with high-resolution local assets.

- The first slide shows the Moon page in vertical tabs with the green `Work` and blue `Reading` groups.
- The Google Earth illustration uses NASA’s [Apollo 17 photograph](https://commons.wikimedia.org/wiki/File:The_Earth_seen_from_Apollo_17.jpg) for the globe, with horizontal `Atlas` and `Trip` groups.
- The Wikipedia media viewer shows Vincent van Gogh’s [The Starry Night](https://commons.wikimedia.org/wiki/File:Van_Gogh_-_Starry_Night_-_Google_Art_Project.jpg) from the Google Art Project, with `Art History` and `Playlists` groups in the `Studio` space.
- Appearance follows `Resources/Pages/settings.html` with `Daily` and `Kite` groups.
- The windows follow the design of December 30, 2026: group containers with the folder icon of `ArcFolderIcon.swift`, the Horizontal bars, and `settings.html` with its own icons.
- The tab icons are crisp inline vectors or local assets from the sites shown.
