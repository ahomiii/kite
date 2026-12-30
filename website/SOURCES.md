# Where the website's numbers come from

**"Kite vs the rest:" table, measured in the night of December 18 to 19, 2026** with `scripts/measure/suite.mjs`, one browser
at a time, on screen. Raw results: `scripts/measure/results/2026-12-19/` (`summary.json` holds the values behind the table).
MacBook Pro 14-inch, 2021 (M1 Pro, 32 GB), macOS 27.2, on AC power; other apps closed except T3 Code and an idle Terminal.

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

# Earlier measurement (December 7, 2026)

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
- Appearance follows `Resources/Pages/settings.html` with `Daily` and `Kite` groups. Search, appearance, speed, download and info use the Leo icon paths from `Resources/Pages/kite.js`. Copyright Brave Software, Inc. [Leo source](https://github.com/brave/leo), [Mozilla Public License 2.0](https://mozilla.org/MPL/2.0/).
- The tab icons are crisp inline vectors or local assets from the sites shown.
