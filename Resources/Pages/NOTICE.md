# Third-party notices — Kite internal pages

## Leo design system (Brave)

The icon paths embedded in `kite.js` (search, more-vertical, close, folder,
download, carat-right, carat-down, link-normal, launch, rocket, appearance,
shield-done, lock, speed, info-outline, file, file-image,
file-video, file-audio) and the color, radius and typography values in
`kite.css` are taken from Brave's Leo design system:

- Source: https://github.com/brave/leo (`icons/`, `src/tokens/universal.variables.json`)
- Copyright (c) Brave Software, Inc.
- License: Mozilla Public License 2.0 — https://mozilla.org/MPL/2.0/

The icons are used unmodified except for having their fill replaced with
`currentColor`; a few file-type glyphs were simplified. The source form of the
originals is available at the URL above.

The page layouts follow Chromium's WebUI pages (BSD-style license,
https://chromium.googlesource.com/chromium/src/+/main/LICENSE) as restyled by
brave-core (MPL-2.0). No Chromium or brave-core code is included.

The Kite logo, the globe fallback icon and all scripts are original to Kite.

## Mozilla Readability (reader mode)

`reader/Readability.js` and `reader/Readability-readerable.js` are Mozilla's
Readability library, version 0.6.0, unmodified
(https://github.com/mozilla/readability, npm `@mozilla/readability`).

- Copyright (c) 2010 Arc90 Inc
- License: Apache License 2.0 — full text in `reader/LICENSE-Apache-2.0.txt`

Kite runs them in an isolated JavaScript world: the small "readerable" check
after a page loads, and Readability itself only when reader mode is opened.
The view-source page (`source.html`) and the reader page styles are original
to Kite.
