# Brave for macOS: UI spec for a native AppKit re-implementation

This is a reference for rebuilding Brave's desktop window chrome in AppKit + WKWebView.
All sizes are in points (pt, 1x). Colors are sRGB hex.

Original screenshot baseline: **Brave 1.100.58, Chromium 158.0.8127.42** (`/Applications/Brave Browser.app`,
`CFBundleShortVersionString` = `158.1.100.58`), on macOS 27 (Darwin 27).

## Shipped Brave 1.100.59

The installed build identifies itself as Brave 1.100.59. The release pins Chromium 158.0.8127.92. All point values below use desktop density. Screenshot measurements farther down are from the preceding build. [Release manifest](https://github.com/brave/brave-core/blob/v1.100.59/package.json#L82).

- New tab. The shipped DataPack v5 contains gzip member 58788. Its compiled WebUI and Leo CSS variables give the unfocused search field a maximum width of 416, the focused field 540, a top offset of 27% of viewport height and a black scrim at 20%. The narrow-header breakpoint is 1075. [Search styles](https://github.com/brave/brave-core/blob/v1.100.59/browser/resources/brave_new_tab_page_refresh/components/search/search_box.style.ts#L28), [Focused field](https://github.com/brave/brave-core/blob/v1.100.59/browser/resources/brave_new_tab_page_refresh/components/search/search_box.style.ts#L41), [Header breakpoint](https://github.com/brave/brave-core/blob/v1.100.59/browser/resources/brave_new_tab_page_refresh/components/app.style.ts#L13).

- Packaged colors. In `brave_resources.pak`, the new-tab HTML (member 53049, lines 10–13) loads `nala.css` and the page bundle. The actual generated Leo stylesheet is gzip-compressed member 37107 of the framework’s `resources.pak`. In its decompressed UTF-8 text, neutral 10, 25, 90 and 95 are `#1c1c1d`, `#39393b`, `#e4e4e5` and `#f2f2f3` (lines 70, 77, 90 and 93). Private-window 10, 20, 70 and 80 are `#1f1629`, `#322443`, `#b098fa` and `#cbc0f8` (lines 170, 173, 181 and 182).

- Toolbar. Button height 28, icon inset 4, side inset 6, address box height 32, corner radius 8, trailing decoration inset 0. Horizontal tab pills leave zero overlap with the toolbar and use 16-point separators. Address box margins are 0%, 3%, 5% or 7% at the 700, 850 and 1000 breakpoints. The width cap is 1080. Centering uses whole points and the toolbar’s midpoint. [Insets](https://github.com/brave/brave-core/blob/v1.100.59/chromium_src/chrome/browser/ui/layout_constants.cc#L29), [Tab and omnibox metrics](https://github.com/brave/brave-core/blob/v1.100.59/chromium_src/chrome/browser/ui/layout_constants.cc#L73), [Address box placement](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/views/toolbar/brave_toolbar_view.cc#L97).

- Address suggestions. The floating results frame requests high emphasis, which Brave resolves to a 4-point radius. Selected and hovered results use different overlays (16% and 10%). [Results border](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/views/omnibox/brave_rounded_omnibox_results_frame.cc#L40), [Radius table](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/views/brave_layout_provider.cc#L20), [Result overlays](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/color/brave_color_mixer.cc#L49).

- Horizontal tabs. The pinned tab gives its single icon slot to the alert indicator while audible or muted. Pinned tabs hide the close button. The inactive, hovered tab needs 68 points of content width before its close button appears. Middle-click closes on release over the pressed tab. Chromium also handles a pressed tab already animating out. [Pinned indicator and close rules](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/tabs/tab.cc#1341), [Minimum contents width](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/tabs/tab.h#79), [Middle release](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/tabs/tab.cc#802).

- Hover cards. Use the largest tab in the strip. The delay starts at 300 ms, increases logarithmically to 800 ms and adds 500 ms at standard width. These are upstream feature defaults. [Default full-width delay](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/tabs/hovercard/tab_hover_card_controller.cc#73), [Width scaling](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/tabs/hovercard/tab_hover_card_controller.cc#115).

- Groups and palette. The chip blends its group color onto the tab frame at 15% in light mode and 25% in dark mode. The selected tab takes the toolbar color, and both window activation states use the same divider. Private windows assign the private-frame token to the frame and address results. [Chip fill](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/views/tabs/brave_tab_group_header.cc#L149), [Light alpha](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/color/brave_color_mixer.cc#L448), [Dark alpha](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/color/brave_color_mixer.cc#L514), [Private palette](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/color/brave_color_mixer.cc#L653), [Private results](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/color/brave_color_mixer.cc#L698), [Selected tab and divider](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/color/brave_color_mixer.cc#L844).

- App menu. The browser section orders History, Bookmarks, Downloads. The bookmarks bar has a 28-point button in 34 points of vertical space before the separator, with 6 points between the image and label. [Menu ordering](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/toolbar/brave_app_menu_model.cc#L257), [Bookmarks metrics](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/layout_constants.cc#29).

- Split-view context menu. Brave moves the split command to the end of the first section, immediately before the first separator. The shipped English locale DataPack uses “Add Tab to New Split View” for the selected tab (12035), “New Split View with Current Tab” for another tab (12036), “Arrange Split View” for an existing split (12037), and “Move Tab into Split View” when the current tab is already in a split (12038). Kite routes these entries to its existing two-pane view. [Brave menu placement](https://github.com/brave/brave-core/blob/v1.100.59/browser/ui/tabs/brave_tab_menu_model.cc#L165).

- Downloads. The primary list uses the preferred bubble width of 320. The 20-point file glyph begins 24 points from the leading edge, from the 20-point row inset and 4-point icon inset. [Primary list](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/download/bubble/download_dialog_view.cc#185), [Preferred width](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/download/bubble/download_bubble_primary_view.cc#125), [Width lookup](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/ui/views/layout/layout_provider.cc#88), [Width constant](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/ui/views/layout/layout_provider.h#260), [Glyph size](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/layout_constants.cc#156), [Row and icon insets](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/layout_constants.cc#201).

- Find. The find bubble uses an 8-point small-shape corner, a 16-point horizontal toast inset and 8-point vertical control margins. Kite requests the match index and count from WebKit and displays them as current/total. With only the public Find API available, it can report whether a match exists. [Bubble border](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/find_bar_view.cc#341), [Shape token](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/chrome_layout_provider.cc#331), [Small shape](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/ui/views/layout/layout_provider.cc#251), [Toast inset](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/chrome_layout_provider.cc#72), [Control margin](https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.92/chrome/browser/ui/views/chrome_layout_provider.cc#158).

## How to read the numbers (source tags)

| Tag | Source | Reliability |
|---|---|---|
| **[C]** | brave-core source at the matching tag `v1.100.58` (`https://github.com/brave/brave-core/blob/v1.100.58/<path>`), plus upstream Chromium at `158.0.8127.42` (`https://chromium.googlesource.com/chromium/src/+/refs/tags/158.0.8127.42/<path>`). Paths below are relative to those roots. Chromium paths are prefixed `cr:`. | Exact |
| **[L]** | Leo / "Nala" design tokens at the commit brave-core pins (`@brave/leo` `c5f9c8f7…`): `https://github.com/brave/leo/blob/c5f9c8f78f3df5b767a83ad67babd8b29323266a/src/tokens/universal.variables.json` (resolved light/dark values). | Exact |
| **[M]** | My pixel measurements of the installed Brave 1.100.58, run with a throwaway `--user-data-dir` (the real profile was not touched), captured at 2x with `screencapture -l`. Reference PNGs are in `docs/brave-ui-screens/`. | ±0.5 pt, colors exact (sRGB) |
| **[E]** | My estimate. Tune by eye. | Approximate |

**Every color in sections 1, 2 and 7 was cross-checked: the code-derived value matched the pixel in the screenshot** (light: frame `#e4e4e5`, active tab `#ffffff`, omnibox `#f2f2f3`, tab separator `#d0d0d1`; dark: frame `#1f1f23`, active tab/toolbar `#39393b`, omnibox `#1c1c1d`).

Theme note: by default Brave uses Chromium's color pipeline in **grayscale** mode (`BraveThemeService::GetIsGrayscale()` returns true whenever the theme is baseline; `browser/themes/brave_theme_service.cc`). So all "sys" colors resolve to the Brave neutral ramp, not the blue Material palette [C]. Frame color does **not** change when the window is inactive (`kColorFrameInactive = kColorFrameActive`, `browser/ui/color/brave_color_mixer.cc`) [C].

## Kite's Brave preset: 2026-11 measurements and deliberate differences

Re-measured side by side with Brave 1.100.58 (throwaway profile, same 1280 × 800
window, light/dark, active/inactive, private; screenshots in `build/design/brave/`,
not committed). Where this section disagrees with the tables below, it wins.

- **Colors are not color-managed in Chromium.** Hex values reach a Display P3 screen
  unchanged, so Kite tags its Brave colors as Display P3 (`NSColor(kiteHex:)`);
  grays are identical either way, saturated colors (accent, group colors, private
  purples) would otherwise come out desaturated.
- **Inactive window** (window not main or app inactive): toolbar icons at 40 %,
  "+" / tab-search icons at 32 % (dark 38 %), tab titles and close buttons ×0.75;
  favicons, omnibox and group chips unchanged.
- **Tab groups (horizontal):** the chip is shaped like a tab pill (32 tall, radius 8,
  3 pt inset in a slot that overlaps its neighbors by 2 like a tab), filled with the
  group color at 15 % (dark 25 %) over the frame, name in the group color, 13 pt
  medium, 10 pt padding; an unnamed group is an empty 32 × 32 chip; collapsed groups
  show no count. Underline: y 38–40, the color at 60 %, from 2 pt inside the chip to
  2 pt inside the last pill; a collapsed group keeps it under the chip.
  Brave's colors (light / dark): grey `#606367`/`#dadce0`, blue `#3871e0`/`#93b3f2`,
  red `#c84031`/`#e49086`, yellow `#eeae3c`/`#f7d775`, green `#3c7e40`/`#91c799`,
  pink `#bf3082`/`#f091c8`, purple `#9648eb`/`#bc8cf2`, cyan `#357981`/`#90d7e9`,
  orange `#ec9550`/`#f0b07a`.
- **Tab strip width:** tabs stop 68 pt before tab search (Chromium's frame grab area);
  the width remainder goes 1 pt at a time to the leftmost tabs, the active one included.
- **Toolbar:** the 1 pt separator is below the 40 pt row (page from y 81). Brave's
  sidebar button sits left of the downloads / private badge / menu. Private badge
  32 × 22, 1 pt `#4f3486` outline, 16 pt glyph.
- **Omnibox:** URL text spaced like Chromium (no system tracking: kern 0.28 at 14 pt),
  ink at y 10–23.5 of the 32 pt box; the port is dimmed with the path; focus ring 2 pt
  straddling the edge.
- **Private window (measured):** frame `#1e1628`, toolbar / active tab `#302541`,
  toolbar icons `#ac99f4`, titles `#f5f0fc`, inactive titles `#958db6`, URL path
  `#848089`, tab separators `#302541`, toolbar separator `#4c3f6a`.
- **NTP:** search box 64 pt below the top without top sites (tiles 32 pt below the
  top, box 146). Kite omits the ad statistics widget.
- **Removed on purpose (Kite is de-branded and un-cluttered):** Brave lion / Shields
  button and its popover (the ad blocker works silently; its per-site switch lives in
  site info and Settings), BAT, Wallet, Leo, VPN, Brave News / VPN NTP cards, photo
  credits, the bookmarks bar's "place your bookmarks here" nag and Apps shortcut (the
  bar is hidden on the NTP while empty), Brave's product-analytics infobar.

---

## 0. Window overview (default horizontal-tabs layout)

| Region | y range | Height | Src |
|---|---|---|---|
| Tab strip (in the title bar, traffic lights inside it) | 0 – 40 | **40** = tab 32 + 4 top + 4 bottom | [C][M] |
| Toolbar (nav buttons + omnibox) | 40 – 80 | **40** = omnibox 32 + 4 + 4 | [C][M] |
| Toolbar / content separator | 80 – 81 | **1**, `#e4e4e5` light | [C][M] |
| Bookmarks bar (only on the New Tab Page by default) | 81 – 115 | 34 + 1 separator | [C][M] |
| Web content | from 81 (or 116 on NTP) | rest | [M] |

There is no gap between the tab strip and the toolbar (`kTabstripToolbarOverlap = 0` when the "horizontal tabs update" feature is on, which is default) [C] `chromium_src/chrome/browser/ui/layout_constants.cc`.

Web content is flush with the window (no inset card) by default. Brave has an optional "rounded corners" mode (4 pt margin, radius 6, 1 px outline) that is **off by default** (`kBraveRoundedCornersByDefault` disabled, `browser/brave_browser_features.cc`) but turns on automatically in split view / side panel [C].

---

## 1. Tab strip (title bar)

### 1.1 Geometry

| Property | Value | Src |
|---|---|---|
| Tab strip height | **40** (`GetHorizontalTabStripHeight()` = 32 + 2×4) | [C] `chromium_src/chrome/browser/ui/layout_constants.cc` |
| Tab height (visible pill) | **32** | [C][M] |
| Tab vertical spacing (above and below the pill) | **4** | [C][M] |
| "Compact tabs" setting (off by default) | tab 26, spacing 2, strip 30 | [C] |
| Traffic lights, macOS 26+ | cluster rect x 12, y 10, w 62, h 18; side margins 12 → **leading exclusion = 86** | [C] `cr:chrome/browser/ui/views/frame/browser_frame_view_mac.mm` `GetCaptionButtonBounds()` |
| Traffic lights, macOS ≤ 15 | rect x 20, y 11, w 54, h 16; margins 20 → exclusion 94 | [C] |
| Traffic light measured | close button 13.0–26.5 pt, centered at (20, 20); pitch 23 pt | [M] |
| NSWindow titlebar height override | = tab strip height (40), so AppKit centers the traffic lights in the strip | [C] `cr:…/browser_native_widget_mac.mm`, `browser/ui/views/frame/brave_browser_native_widget_mac.mm` |
| Extra left margin of tab strip | **3** (`kHorizontalTabStripLeftMargin`; 0 in fullscreen) | [C] |
| First tab visible left edge | **92** (= 86 + 3 + 3 inset) | [M] (measured 92.0) |
| Tab view width (standard / max) | **248** (= 232 + 2 × 8 bottom-extension) | [C] `cr:chrome/browser/ui/tabs/tab_style.cc` + Brave radius 8 |
| Tab visible width (standard / max) | **242** (view minus 3 pt inset each side) | [C][M] (measured 92 → 334) |
| Adjacent tab overlap (view) | **2** (`kHorizontalTabOverlap`) → visible gap between pills **4** (`kHorizontalTabGap`) | [C] |
| Tab corner radius | **8** all four corners (simple rounded rect, no Chrome "flare") | [C] `kTabBorderRadius = 8`, `horizontal_tab_style_views.cc` |
| Pinned tab | view 38, visible **32 × 32**, icon only, **1 pt stroke** | [C] `GetPinnedWidth()` = 32 + 2×3 |
| Min width, inactive tab | 17 (view) — tabs shrink to favicon-only | [C] `GetMinimumInactiveWidth()` = 16 − 1 + 2 |
| Min width, active tab | close button + contents insets (≈ 16 + 26 + 4 = ~46) | [C] `GetMinimumActiveWidth()` |
| Tab min-width modes (Settings) | default/min = as above, medium = 76, large = 124, full = 248 | [C] `browser/ui/views/tabs/brave_tab.cc` |
| Tab contents insets (horizontal) | left **15** (8 padding + 3 inset + 4 extra), right **11** | [C] `GetContentsInsets()` + `BraveTab::kExtraLeftPadding = 4` |
| Favicon | **16 × 16**, vertically centered; measured at view x+15 | [C][M] |
| Favicon → title gap | 8 (`kTabPreTitlePadding`) | [C] |
| Title font | **system font 12 pt, regular** (views default label: `kDefaultSize = 12`), measured x-height 6.25 pt ≈ SF 12 | [C] `cr:chrome/browser/ui/views/chrome_typography_provider.cc`, [M] |
| Title truncation | **fade-out at the tail** (gradient), not "…" | [C] `cr:…/tabs/tab/tab_title.cc` `FADE_TAIL` |
| Close button | icon **16**, button **28 × 28** (16 + 12 padding), right-aligned in contents | [C] `cr:…/tabs/tab/tab_close_button.cc`, `kTabCloseButtonSize = 16` |
| Close button visibility | **only on the active tab and the hovered tab** (hidden on other inactive tabs) | [C] `chromium_src/chrome/browser/ui/views/tabs/tab.cc` `ControllableCloseButtonState` |
| Close button hover | circular ink drop behind the X, ~20 pt | [E] |
| Audio indicator | 16 pt wide, between title and close button; Leo `volume-on` / `volume-off`; clickable to mute by default | [C] `kTabAlertIndicatorIconWidth = 16` |
| Loading throbber color | `#d75526` (Brave orange) | [C] `kColorTabThrobber` in `brave_color_mixer.cc` |
| Separator between tabs | **1 × 16**, vertically centered, at the tab's right edge, radius 0 | [C] `chromium_src/chrome/browser/ui/tabs/tab_style.cc` |
| Separator visibility | hidden on pinned tabs, next to active/selected/hovered tabs, and next to split-view tiles; shown after the last tab (before "+") | [C] `GetSeparatorOpacity()` |
| New-tab "+" button | **28 × 28**, radius **8**, transparent background, Leo `plus-add` icon (glyph ~11 pt wide); placed right after the last tab | [C] `brave_new_tab_button.cc`, `chromium_src/…/tab_strip_control_button.cc`; [M] glyph 595.5–606.5 |
| Tab search / tab-list button | "⌄" chevron, pinned to the right end of the strip | [M] glyph at 1251–1261 in a 1280 window |
| Hover card | card with title + domain (no preview image by default) | [C] `kTabHoverMode` default `CARD` |

### 1.2 Tab strip colors

| Element | Light | Dark | Src |
|---|---|---|---|
| Tab strip / frame background | **`#e4e4e5`** (neutral 90) | **`#1f1f23`** (neutral 12) | [C] `kColorSysHeader` grayscale, [L] `desktopbrowser.tabbar.background`, [M] |
| Active tab background | **`#ffffff`** (= toolbar) | **`#39393b`** (= toolbar) | [C] `kColorTabBackgroundActiveFrameActive = kColorToolbar`, [M] |
| Inactive tab background | transparent (frame shows) | transparent | [C][M] |
| Inactive tab, hovered | **`#f2f2f3`** | **`#39393b`** | [C] → [L] `tabbar.hover-tab-horizontal` |
| Selected (multi-select) tab | ≈ `#f4f4f5` (white @ 60% over frame) | ≈ `#2f2f31` | [C] `kColorSysStateHeaderSelect` (computed) |
| Active tab title | **`#1c1c1d`** | **`#e4e4e5`** | [C] `kColorSysOnSurface` |
| Inactive tab title | `#464649` **at 70% alpha** (≈ `#757578` on frame) | `#c9c9ca` at 70% (≈ `#969698`) | [C] `brave_tab_color_mixer.cc` (`0xFF * 0.7`), [M] `#6f7174` (text AA) |
| Tab separator | **`#d0d0d1`** | ≈ `#3c3c3f` | [C] 75 % blend of `divider.strong` over frame; [M] light exact |
| Pinned tab stroke (1 pt) | `#c9c9ca` | `#39393b` | [C] `kColorTabStrokeFrameActive` |
| "+" and chevron icon | `#464649` | `#c9c9ca` | [C] `kColorNewTabButtonCRForegroundFrameActive` → `kColorSysOnSurfaceSubtle` |
| "+" hover fill | `#c9c9ca` ink-drop (low opacity) | `#464649` ink-drop | [C] `kColorSysStateHeaderHover`, opacity [E] ~0.4 |
| Focus ring (keyboard) | `#434fcf` | `#bcc6f3` | [C] `kColorFocusableBorderFocused = nala primary40` |

---

## 2. Toolbar row

### 2.1 Geometry (default "narrow" address bar)

| Property | Value | Src |
|---|---|---|
| Toolbar height | **40** (omnibox 32 + interior margin 4 top/bottom) | [C] `TOOLBAR_INTERIOR_MARGIN = VH(4, 6)`, [M] |
| Left / right interior margin | **6** | [C][M] |
| Toolbar button | **28 × 28**, icon **20**, insets 4 | [C] `kToolbarButtonHeight = 28`, `TOOLBAR_BUTTON` inset 4 |
| Gap between buttons | **2** (collapsed 2 pt margins) | [C] `kToolbarIconDefaultMargin = 2`, [M] pitch 30 |
| Button hover/pressed shape | rounded rect, **radius 8** (not a circle) | [C] `ToolbarButton::GetRoundedCornerRadius()` → Brave `Emphasis::kMaximum = 8` (`browser/ui/views/brave_layout_provider.cc`) |
| Button hover fill | black **5%** on light toolbar (→ `#f2f2f2`); black **25%** on dark (→ ≈`#2b2b2c`) | [C] `kColorToolbarInkDropHover` in `brave_color_mixer.cc` |
| Button pressed (ripple) | black 10% light / 40% dark | [C] |
| Icon color | **`#464649`** light / **`#c9c9ca`** dark | [C] `kColorToolbarButtonIcon = kColorSysOnSurfaceSecondary`, [L] `icon.default` |
| Icon color when activated (e.g. panel open) | `#434fcf` / `#bcc6f3` | [C] `kColorToolbarButtonActivated = nala icon.interactive` |
| Disabled icon | icon color at 40% alpha (`0x66`) | [C] `kBraveDisabledControlAlpha` |
| Omnibox margin left/right | **9** (`kLocationBarMargin`) | [C][M] |
| Measured x positions (1280 pt window) | back 6–34, forward 36–64, reload 66–94, bookmark 200–228, omnibox **237–1042.5**, then sidebar 1126–1154, wallet 1156–1184, Leo 1186–1214, VPN 1216–1244, menu 1246–1274 | [M] |

**Omnibox width rule (narrow mode, default; "wide address bar" pref is off):**
`margin_h = toolbar_width × p`, where p = 0 (< 700 pt), 0.03 (< 850), 0.05 (< 1000), else 0.07. The omnibox is limited to **max 1080 pt**; any extra becomes margin. It is then shifted toward the window center (moving left by up to `margin_h`, moving right by at most 25% of `margin_h`). The bookmark button is re-positioned to sit `9 pt` left of the omnibox. [C] `browser/ui/views/toolbar/brave_toolbar_view.cc` `CalcLocationBarMargin()`

### 2.2 Buttons, left to right (default visibility)

| Item | Default | Icon (Leo name) | Notes / Src |
|---|---|---|---|
| Back | **visible** | `browser-back` | [C] `components/vector_icons/leo_overrides.json` |
| Forward | **visible** | `browser-forward` | |
| Reload / Stop | **visible** | `browser-refresh` / `close` | |
| Home | hidden | `browser-home` | [M] not shown in fresh profile |
| Bookmark (star) | **visible, as a toolbar button left of the omnibox** (not inside it) | `browser-bookmark-normal` / `bookmark-added` | [C] `kShowBookmarksButton = true` |
| *Omnibox* | | | see 2.3 |
| Extensions (puzzle) | hidden when no extensions are installed | `browser-extensions` | [M] |
| Sidebar toggle | **visible** | `browser-sidebar` style panel icon | [C] `kShowSidePanelButton = true` |
| Wallet | **visible** | `product-brave-wallet` | [C] `kShowWalletIconOnToolbar = true` |
| Leo AI | **visible** | sparkle (`product-brave-leo`) | [C] `kBraveAIChatShowToolbarButton = true` |
| VPN | **visible** (shield with Wi-Fi arcs) | `product-vpn` | [C] `kBraveVPNShowButton = true`, [M] |
| Screenshot | hidden | | [C] `kShowScreenshotButton = false` |
| Profile avatar | only with multiple profiles | | [C] |
| App menu | **visible**, hamburger | `hamburger-menu` (`browser-menu`) | [C] `brave_browser_app_menu_button.cc` |

### 2.3 Omnibox (location bar)

| Property | Value | Src |
|---|---|---|
| Height | **32** (compact mode 28) | [C] `kLocationBarHeight`, [M] y 44–76 |
| Corner radius | **8** | [C] `BraveLocationBarView::GetBorderRadius()` → `Emphasis::kMaximum` |
| Background, idle | **`#f2f2f3`** light / **`#1c1c1d`** dark | [C] → [L] `desktopbrowser.omnibar.background-desktop`, [M] both |
| Background, hovered | same as idle **plus a shadow**: y-offset 1, blur 8, black 7% (light) / 40% (dark); not shown while the caret is visible | [C] `SetupShadow()`, `RefreshBackground()`, `kColorLocationBarHoveredShadow` |
| Background, focused | **`#ffffff`** light / `#303032` dark | [M] light; [L] `omnibar.background-active` |
| Focus ring | **2 pt**, color **`#5b67e8`** (primary 50), drawn half outside (1 pt) the 32 pt box, radius 8 | [C] `kColorLocationBarFocusRing`, [M] ring at 43–45 and 75–77 pt |
| Border, idle | none | [C][M] |
| Leading site-info chip | **28 × 28** at x+2, radius 6, icon **16**; hover fill = text color @ 10% | [C] `LOCATION_BAR_PAGE_INFO_ICON_PADDING = VH(6,6)`, `kLocationBarChildCornerRadius = 6`, `kColorOmniboxIconHover` |
| Site-info icon | HTTPS: a "sliders" icon (Chromium's page-info icon; Leo `tune.svg` is the closest match) [M]; HTTP: `info-filled`; not secure: `warning-triangle-filled`; Chromium's `https_valid` lock is mapped to `lock-plain` | [C] `components/vector_icons/leo_overrides.json`, [M] |
| Text start | ≈ **38.5 pt** from the omnibox left edge (measured 275.5 for omnibox at 237) | [M] |
| URL font | **system 14 pt regular**, color `#1c1c1d` / `#e4e4e5` | [C] `CONTEXT_OMNIBOX_PRIMARY` desired 14 (`cr:…/chrome_typography.cc`), [M] ascender 10.5 pt |
| URL display | host + path, scheme and `www.` hidden (e.g. `en.wikipedia.org/wiki/Brave_(web_browser)`); full URL when editing | [M] |
| Placeholder (focused, empty) | search-engine favicon (16) at the left instead of the site-info icon | [M] NTP shot |
| Trailing page-action icons | 20 pt icons in 28 pt hit boxes (`VH(4,4)` padding), flush to the right edge | [C] `LOCATION_BAR_PAGE_ACTION_ICON_PADDING` |
| Brave actions group (right end, inside the omnibox) | `[ separator | Shields lion | BAT rewards ]` | [C] `browser/ui/views/brave_actions/brave_actions_container.cc` |
| Separator before the group | **1 × 16**, color `divider.subtle` (`#e4e4e5` / `#303032`), 3 pt left margin, 3 pt gap after | [C] `kSeparatorMargin = 3`, [M] at 976–977 |
| Action button size | **30 × 28** each (width 30, height 32 − 2×2) | [C] `GetActionSize()` |
| Shields icon | full-color Brave lion (orange gradient) PNG, **20 pt**; gray lion when Shields are down for the site | [C] `brave_shields_action_controller.cc` (`IDR_BRAVE_SHIELDS_ICON_64`, `…_DISABLED`); [M] glyph 985–1003 |
| Shields hover | rounded rect radius 6, text color @ 10% | [C] `BraveShieldsActionView::GetHighlightPath()` |
| Blocked-count badge | height **12**, max width **16** (min width 12), radius **6**, top offset 2, anchored to the top-right of the icon area; **background `#5e5e62` (neutral 40), text white**, auto-sized font (≈ 9–10 pt, fit to 10 pt height); shows `99+` above 99; on by default | [C] `brave_icon_with_badge_image_source.cc`, `brave_shields_action_controller.cc`, `kShieldsStatsBadgeVisible = true`; [M] "39" badge is gray |
| Rewards (BAT) button | full-color BAT triangle (`bat-color`), 20 pt; **visible by default** | [C] `kShowLocationBarButton = true`, [M] 1017–1037 |
| Right edge padding after BAT | ≈ 5.5 pt | [M] |

---

## 3. Shields panel (popover from the lion)

A WebUI bubble (`components/brave_shields/resources/panel/`), anchored below the lion, with the standard Chromium bubble shadow. Fonts are **Poppins** (`brave-ui` theme `fontFamily.heading = 'Poppins, sans-serif'`); use SF Pro if you don't bundle Poppins. CSS px = pt.

| Part | Spec | Src |
|---|---|---|
| Panel | width **388**, min height **290**, background `container.background` (`#ffffff` / `#1c1c1d`) | [C] `panel/style.ts`, `main-panel/style.ts` |
| Header block | background `neutral[10]` (`#f2f2f3` / `#252527`), padding **22 × 17** | [C] |
| Site row | grid `24px 1fr 10px`, gap 10: favicon **22 × 22**, then host name **20 pt, weight 500, letter-spacing 0.02em**, single line, ellipsized at the *start* (RTL trick keeps the end of long hosts visible) | [C] |
| Count row (margin-top 10) | grid `24px 2fr 80px`: note "Trackers, ads, and more blocked **Learn more**" 14/18 regular, then the count right-aligned **38 pt, line-height 1**; `99+` cap; "—" when Shields are down | [C] |
| Status block | padding **22 × 17**; grid `24px 2fr 0.5fr`, gap 10, margin-bottom 13 | [C] |
| Shield icon | 24 × 28 outline shield with a check; fill `icon.interactive` (`#434fcf` / `#bcc6f3`) when up, `icon.disabled` when down | [C] |
| Status text | "**Shields are UP** for this site" / "**Shields are DOWN** for this site", 14/20, bold part weight 600, up to 4 lines | [C] `stories/locale.ts` |
| Toggle | Leo toggle, right-aligned. Track on `#434fcf` (dark `#bcc6f3`), track off `#c9c9ca` (dark `#464649`), thumb white (on-primary in dark) | [C] `brave_color_mixer.cc` toggle colors, [L] |
| Footnote (Shields up) | 12/18: "If this site seems broken, try Shields down." + tertiary-colored "Note: this may reduce Brave's privacy protections." | [C] |
| Footnote (Shields down) | warning-colored line + "Report site" Leo button (filled) | [C] |
| "Advanced controls" row | full-width button, bg `neutral[10]`, padding 10 × 17, grid `24px 1fr 18px`: list icon 16, label 14 pt weight 500 in `text.interactive`, chevron 16 rotating 180° when open; hover color `primary[60]` | [C] |
| Shields down | that row becomes "Global defaults" (globe icon), opens `brave://settings/shields` | [C] |
| Advanced list | padding 17; each row grid `24px 1fr 40px`, gap 10, margin-bottom 8, label 12 pt `text.primary`; right column is a per-category blocked count, 18 pt weight 500 `text.interactive`, hover bg `neutral[10]`, radius 4 | [C] `advanced-controls-content/style.ts` |
| Advanced rows | 1) Trackers & ads: dropdown *Aggressively block / Block trackers & ads (default) / Allow all* + count. 2) HTTPS: *Only use HTTPS / Upgrade to HTTPS (default) / Don't upgrade*. 3) "Block scripts" toggle (off) + count. 4) Fingerprinting: toggle "Block fingerprinting" (on) + count. 5) Cookies: *Block all / Block third-party (default) / Allow all*. 6) "Forget first-party storage" toggle | [C] `advanced-controls-content/index.tsx` |
| Footer links | 13 pt weight 500 `text.interactive`, 17 pt icons, padding 0 22 17: "Filter lists", "Global defaults" | [C] |

Simplified native recreation: an `NSPopover` (or borderless panel) 388 pt wide with: header (favicon + host 20 pt + big count 38 pt), one row with shield icon + status sentence + `NSSwitch`, a footnote, and a disclosure row that expands a 4–6 row list of `NSPopUpButton`/`NSSwitch` + count.

---

## 4. Omnibox dropdown (suggestions)

| Property | Value | Src |
|---|---|---|
| Container | rounded frame, corner radius **4** (Brave patches upstream to `Emphasis::kHigh` = 4), shadow elevation **16** | [C] `browser/ui/views/omnibox/brave_rounded_omnibox_results_frame.cc`, patch `patches/chrome-browser-ui-views-omnibox-rounded_omnibox_results_frame.cc.patch` |
| Background | **`#ffffff`** / **`#303032`** | [C] `kColorOmniboxResultsBackground` → [L] `omnibar.background-active` |
| Row hover / selected | **`#f2f2f3`** / **`#464649`** | [L] `omnibar.background-hover-item`, `…selected-item` |
| Row highlight shape | full-width rectangle (Brave forces the rounded-rect radius to 0) | [C] `chromium_src/…/omnibox_result_view.cc` |
| Row height | **40** (single line); left margin 4, right 7, icon box 28 with 16 pt icon, image column 40 | [C] `cr:…/omnibox_match_cell_view.h` |
| Text | 14 pt, primary `#1c1c1d` / `#e4e4e5`; secondary (description) `#464649` / `#c9c9ca`; URL in matches `#434fcf` / `#bcc6f3` | [C] `kColorOmniboxResultsUrl = nala text.interactive` |
| Icons | `#464649` / `#c9c9ca` (`kColorOmniboxResultsIcon`) | [C] |
| Separators | 1 pt `divider.subtle` above special rows (e.g. the "Ask Leo" row, which also gets 4 pt top padding and a right-aligned hint label with 24 pt side padding) | [C] `brave_omnibox_result_view.cc` |
| Placement | popup is the omnibox width, attached directly under it; the focused omnibox turns white with the 2 pt blurple ring | [C][M] |

---

## 5. Vertical tabs mode

Not in Kite: it keeps Brave's default, the horizontal tab strip (section 1). Only
the Arc preset shows tabs vertically, in its sidebar.

---

## 6. Bookmarks bar and New Tab Page

### 6.1 Bookmarks bar
- Default: **shown only on the New Tab Page** (`kAlwaysShowBookmarkBarOnNTP = true`, `kShowBookmarkBar` false) [C] `browser/brave_profile_prefs.cc`.
- Height **34** (button 28 + 6) + 1 pt bottom separator `#e4e4e5` [C] `cr:layout_constants.cc`, [M].
- Background = toolbar (`#ffffff` / `#39393b`); text `#1c1c1d` / `#e4e4e5`, 12 pt. Left: an "apps" grid icon. Empty state: "For quick access, place your bookmarks here on the bookmarks bar. **Import bookmarks now…**" (link in `#434fcf`) [M][C].

### 6.2 New Tab Page (WebUI, `browser/resources/brave_new_tab_page_refresh/`)
| Element | Spec | Src |
|---|---|---|
| Background | full-bleed photo, `background-size: cover`, centered; photographer credit pill bottom-left ("Photo by …"). Fallback solid color before load: `#6b7084` light / `#333639` dark | [C] `background.style.ts`, `color_palette.h`; [M] |
| Search box | centered near the top, **max width 416** (540 when expanded), min height 48, radius **12**, padding 8, white container, elevation shadow; Brave logo + "Ask anything, find anything…" | [C] `search/search_box.style.ts`, [M] |
| Settings gear | top-right, 18 pt icon, 24 pt margin, white @ 90%, hover circle white @ 30% | [C] `app.style.ts` |
| Clock | **off by default**; top-left, white, 56 pt weight 500 (16 pt on narrow windows) | [C] |
| Top sites | tiles **72 × 82**, icon box **56 × 56**, radius **16**, bg `rgba(217,217,222,0.56)` + 50 px backdrop blur (hover 0.66), favicon 32; title 12 pt semibold white with shadow `0 1 4 rgba(0,0,0,.4)`; 1 row of up to 7 collapsed, max 2 rows; gap 16 | [C] `top_sites/top_sites.style.ts` |
| Widgets (bottom) | cards **128 tall, 380–512 wide**, gap 16, radius **16**, bg Leo `material.thin` (`rgba(255,255,255,.55)` / `rgba(0,0,0,.36)`) + blur 50 | [C] `ntp_widget.style.ts`, `app.style.ts` |
| Stats widget | title "STATS" (small caps button font); three values: **trackers & ads blocked** in orange 70 `#ff8258`, **bandwidth saved** in primary 70 `#96a5f1`, **time saved** in white; value font h3 (20/26), label x-small | [C] `widgets/stats_widget.style.ts`, [L] |
| Other default widgets | Brave News promo card, Brave VPN card (tabbed stack with a 16 pt-icon tab column) | [M] |

---

## 7. Color tokens (what to use where)

Leo primitive ramp used by Brave's grayscale theme (exact, [C] `ui/color/brave_ref_color_mixer.cc` = [L] `static.primitive.neutral`):
`0 #000000 · 5 #141415 · 10 #1c1c1d · 12 #1f1f23 · 15 #252527 · 20 #303032 · 25 #39393b · 30 #464649 · 35 #525256 · 40 #5e5e62 · 50 #78787c · 60 #909093 · 70 #aaaaad · 80 #c9c9ca · 90 #e4e4e5 · 92 #e8e8eb · 95 #f2f2f3 · 98 #fafafb · 100 #ffffff`

| Role | Light | Dark | Token / source |
|---|---|---|---|
| Frame / tab strip bg | `#e4e4e5` | `#1f1f23` | `kColorSysHeader` (grayscale) = [L] `desktopbrowser.tabbar.background` |
| Active tab bg | `#ffffff` | `#39393b` | `kColorToolbar` |
| Toolbar bg (also bookmarks bar) | `#ffffff` | `#39393b` | `kColorSysBase` = [L] `desktopbrowser.chrome-background-desktop` |
| Hovered tab (horizontal) | `#f2f2f3` | `#39393b` | [L] `tabbar.hover-tab-horizontal` |
| Omnibox bg | `#f2f2f3` | `#1c1c1d` | [L] `omnibar.background-desktop` |
| Omnibox focused / popup bg | `#ffffff` | `#303032` | [L] `omnibar.background-active` |
| Popup row hover/selected | `#f2f2f3` | `#464649` | [L] `omnibar.background-hover-item` |
| Text primary | `#1c1c1d` | `#e4e4e5` | [L] `text.primary` (`schemes.on-surface`) |
| Text secondary | `#464649` | `#c9c9ca` | [L] `text.secondary` |
| Text tertiary | `#78787c` | `#909093` | [L] `text.tertiary` |
| Text interactive / links | `#434fcf` | `#bcc6f3` | [L] `text.interactive` |
| Icon default (toolbar icons) | `#464649` | `#c9c9ca` | [L] `icon.default`, `kColorToolbarButtonIcon` |
| Icon secondary | `#909093` | `#5e5e62` | [L] `icon.secondary` |
| Icon interactive / activated | `#434fcf` | `#bcc6f3` | [L] `icon.interactive` |
| Divider subtle (toolbar/content line, actions separator) | `#e4e4e5` | `#303032` | [L] `divider.subtle` |
| Divider strong | `#c9c9ca` | `#464649` | [L] `divider.strong` |
| Tab separator | `#d0d0d1` | ≈`#3c3c3f` | derived (see 1.2) |
| Container bg (panels, menus) | `#ffffff` | `#1c1c1d` | [L] `container.background` |
| Menu bg / hover / divider | `#ffffff` / `#f2f2f3` / `#e4e4e5` | `#252527` / `#39393b` / `#303032` | [L] `desktopbrowser.menu.*` |
| Page bg (WebUI pages) | `#fafafb` | `#141415` | [L] `page.background` |
| **Accent (primary, "blurple")** | `#434fcf` | `#bcc6f3` | [L] `schemes.primary`; focus ring uses primary 50 `#5b67e8` |
| Brand orange | `#ff5601` → `#ff4000` → `#ff1f01` (lion gradient, `brands.rorange-1..3`); UI orange `#f45202` (orange 60), throbber `#d75526` | same | [L] `static.primitive.brands`, [C] |

On the orange: **`#FB542B` is legacy.** It only appears in Leo's `universal.legacy-colors.json` (`interactive2`). The current Brave UI does not use orange as the accent. The accent is blurple `#434fcf`, and orange is only used for the brand lion, the throbber and the NTP "trackers blocked" stat (`#ff8258`). [L]

Private window: frame `#1f1629`, toolbar/active tab = private-window primitive 20 (purple-tinted), focus ring private 80 [C] `brave_color_mixer.cc` `AddPrivateThemeColorMixer`. Tor: frame `#221527`.

---

## 8. Implementation notes (AppKit)

### 8.1 Mapping

| Element | AppKit approach |
|---|---|
| Window | `NSWindow` with `.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView`; `titlebarAppearsTransparent = true`, `titleVisibility = .hidden`. Draw the frame color yourself. To center the traffic lights in a 40 pt strip, add an empty `NSToolbar` with `toolbarStyle = .unified` (which gives a taller titlebar), or reposition `standardWindowButton(.closeButton)` and its siblings in `windowDidResize`/`layout` so their center is y = 20 from the top and the close-button center is x = 20 (macOS 26+). Reserve **86 pt** on the left (94 pt before macOS 26). |
| Tab strip | A custom `NSView` (layer-backed) over the titlebar area, height 40, `mouseDownCanMoveWindow` true in empty areas. Lay tabs out manually: view width 248, overlap 2, visible pill = bounds inset (3, 4), `CALayer.cornerRadius = 8`. Shrink tabs evenly when they don't fit, down to the minimums in 1.1. Animate with `NSAnimationContext` / implicit layer animations (≈ 200 ms). |
| Tab | `NSView` with: `NSImageView` favicon 16 at x 15; `NSTextField` label 12 pt with a **gradient mask at the trailing edge** (`CAGradientLayer` as the mask) instead of truncation; close `NSButton` 28×28 with a 16 pt X, visible only when active or hovered (`NSTrackingArea`); a 1×16 separator `CALayer` at the right edge, hidden by the visibility rules in 1.1. Hover: animate the background to `#f2f2f3`/`#39393b`. |
| New-tab button | Borderless `NSButton` 28×28, `layer.cornerRadius = 8`, SF Symbol `plus` or Leo `plus-add` SVG at 16 pt, tint `#464649`. |
| Toolbar | `NSStackView` (horizontal, spacing 2, edge insets 6) or manual layout, height 40, background `#ffffff`/`#39393b`, 1 pt bottom border `#e4e4e5`. Toolbar buttons: subclass `NSButton`, 28×28, 20 pt template image tinted `#464649`; on hover, fill a rounded rect (radius 8) with black @ 5% (light) / 25% (dark). |
| Omnibox | Container `NSView` 32 pt high, radius 8, fill `#f2f2f3`/`#1c1c1d`; inside: site-info `NSButton` 28×28 (radius 6) at x 2; `NSTextField` (borderless, no focus ring, 14 pt system) starting at x ≈ 38; trailing `NSStackView` [page actions][1×16 separator][lion 30×28][BAT 30×28]. Focus: draw your own 2 pt `#5b67e8` ring outset by 1 pt (`CAShapeLayer`), switch the fill to white. Hover: `NSShadow`/`layer.shadow*` with y 1, radius 8, black 0.07. Center it with the width rule in 2.1 (max 1080). |
| URL text | Show `host + path` without scheme or `www.`; show the full URL on focus (select all on first click). |
| Shields badge | Draw in the lion button's `draw(_:)`: rounded rect 12 high, min 12 / max 16 wide, radius 6, `#5e5e62` fill, white digits, bold system ~9 pt (shrink the font to fit 16 pt), top-right aligned with a 2 pt top offset. |
| Shields panel | `NSPopover` (`.transient`, arrow hidden or default) with an `NSHostingView`/AppKit view 388 pt wide; or render a local HTML page in a `WKWebView` with the CSS values from section 3. |
| Omnibox dropdown | Borderless child `NSPanel` (non-activating), positioned under the omnibox, same width, radius 4, `NSVisualEffectView` off (solid `#ffffff`/`#303032`), shadow on. Rows: `NSTableView` with 40 pt rows, full-width selection highlight `#f2f2f3`/`#464649`, no rounded selection. |
| Bookmarks bar | 34 pt `NSView` under the toolbar, visible only when the active tab is the NTP. |
| NTP | Bundle a local HTML page in the app and load it in the `WKWebView` (cover-fit background image, search box, 72×82 tiles, glass widgets using `backdrop-filter: blur(50px)`). |
| Colors | Define every token in section 7 as an `NSColor(name:dynamicProvider:)` that switches on `NSAppearance.bestMatch(from: [.aqua, .darkAqua])`. |
| Icons | Leo SVGs from `https://github.com/brave/leo/tree/c5f9c8f78f3df5b767a83ad67babd8b29323266a/icons` (`browser-back.svg`, `browser-forward.svg`, `browser-refresh.svg`, `browser-bookmark-normal.svg`, `plus-add.svg`, `browser-extensions.svg`, `product-brave-wallet.svg`, `hamburger-menu.svg`, `brave-icon-release-color.svg`, `bat-color.svg`, `lock-plain.svg`, `info-filled.svg`, `volume-on.svg`). Mark them as template images (except the color ones). Leo icons are MPL-2.0; check the license before shipping. |
| Fonts | Native chrome uses the system font (SF Pro): tabs 12 pt, omnibox and popup 14 pt. The Shields panel and WebUI use Poppins / Inter-like Leo fonts; SF Pro is an acceptable stand-in. |

### 8.2 ASCII mockup (1280 × 800 pt window, light theme, measured)

```
x: 0      20  86 92                    334 338                    583 587 615                                1242 1270 1280
   ┌───────────────────────────────────────────────────────────────────────────────────────────────────────────────────┐ y=0
   │ (●)(●)(●)     ╭────────────────────────╮ 🌐 Example Domain      │  +                                        ⌄     │ tab strip 40
   │               │ W Brave (web bro…   ✕  │                                                                            │ bg #e4e4e5
   │               ╰────────────────────────╯  (inactive: no bg, title #464649@70%, 1×16 separator #d0d0d1 at right)  │ active #fff r8
   ├───────────────────────────────────────────────────────────────────────────────────────────────────────────────────┤ y=40
   │  ‹    ›    ⟳              ☆ ╭───────────────────────────────────────────────────────────────╮  ▣   ◫   ✦   ⛨   ≡ │ toolbar 40
   │ 6..34 36..64 66..94 200..228│ ⚟  en.wikipedia.org/wiki/Brave_(web_browser)      │ 🦁⁽³⁹⁾  ▲  │ 1126 … 1274      │ bg #fff
   │                             ╰───────────────────────────────────────────────────────────────╯                   │ omnibox 237–1042.5
   │                             237      (32 tall, r8, #f2f2f3, text 14pt #1c1c1d)       976 985  1017              │ y 44–76
   ├───────────────────────────────────────────────────────────────────────────────────────────────────────────────────┤ y=80 (1pt #e4e4e5)
   │                                                                                                                   │ y=81
   │                                           WKWebView (flush to window edges)                                       │
   │                                                                                                                   │
   └───────────────────────────────────────────────────────────────────────────────────────────────────────────────────┘ y=800
```

### 8.3 Reference screenshots (2x, from the installed app, throwaway profile)

- `docs/brave-ui-screens/light-horizontal-2x.png`: light, two tabs, Wikipedia
- `docs/brave-ui-screens/dark-horizontal-2x.png`: dark, one tab
- `docs/brave-ui-screens/dark-shields-badge-2x.png`: dark, three tabs (separators), Shields badge "39"
- `docs/brave-ui-screens/light-ntp-focused-omnibox-2x.png`: NTP with bookmarks bar, focused omnibox ring, widgets

### 8.4 Gaps and uncertainties

- Close-button hover shape/size, "+" hover opacity and toolbar hover in dark mode come from code without a screenshot check ([E] where marked).
- The omnibox dropdown was not opened in a screenshot. Its radius (4) and row metrics come from code only. Note that Chromium 158 may render the popup as WebUI on some configs.
- The Shields panel was not opened (no UI automation was used). Its values come from its CSS.
- The default toolbar set depends on region and features: Rewards/BAT, VPN, Leo and Wallet can be hidden by policy or region.
