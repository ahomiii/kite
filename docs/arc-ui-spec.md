# Arc for macOS: UI spec for a native AppKit re-implementation

## Installed Arc 1.174.3 (91540)

The arm64 executable and compiled AppKit resources expose the following dimensions directly. Addresses identify routines in this build.

| Surface | Shipped evidence | Value used in Kite |
|---|---|---|
| Window controls | `ARCUI.DimmedOverlayButton.updateLayer` and the traffic-light accessory layout | Native controls spaced 23 pt center to center. Sidebar dots use the theme-specific dark or warm-white overlay until hover. |
| Split view | `Arc.SplitViewDraggerHandleView.layout` at `0x10009a774` | Grip 2 × 24 pt at the divider center, radius 1 pt. Its mouse target includes the surrounding gutter. |
| Sidebar close control | `ARCUI.SidebarCellButtonCloseContentView.intrinsicContentSize` | 14 × 14 pt content. |
| Theme picker | `ARCClients_BaseAssets.bundle` and `ARCUI_ARCUI.bundle` asset catalogs | Resolve swatches in their tagged color space before conversion to Kite’s sRGB theme storage. |
| Split command | `Base.lproj/MainMenu.nib` | “Add Split View” connects to `addSplitView`. |

The stripped Peek host dispatches from `0x10173484c` to the Swift layout body at `0x101734184`. The presentation curve and backdrop parameters remain unverified.


This document is a reference for rebuilding Arc's window chrome in AppKit + WKWebView.
All sizes are in points (pt) at 1x unless stated otherwise.

## How to read the numbers (source tags)

Each value carries a tag for where it came from:

| Tag | Source | Reliability |
|---|---|---|
| **[A]** | Named colors read with `assetutil --info` from the asset catalogs in the shipping app bundle, Arc 1.174.3 (91540), downloaded from `https://releases.arc.net/release/Arc-1.174.3-91540.dmg`. Only resources were inspected; the app was not run. | Exact. These are Arc's own color tokens. |
| **[M]** | My own pixel measurements of official Arc screenshots. The scale was calibrated from the macOS traffic-light pitch (20 pt). Screenshots used: help-center image `https://resources.arc.net/hc/article_attachments/20509285257111` (2.19 px/pt), help-center image `https://resources.arc.net/hc/article_attachments/25702189760151` (2.00 px/pt), and the old arc.net marketing images `https://arc.net/space-swiping.png` and `https://arc.net/zero-chrome.png` (via web.archive.org, about 0.975 px/pt). | About ±1 pt. |
| **[F]** | The Browser Company's own HTML/CSS mock of an Arc window on the arc.net farewell page (`https://arc.net/`, stylesheet `/_next/static/css/5d4eac8231d0447a.css`, classes `.window--arc`, `.arc-sidebar`, `.arc-tab`, and so on). Drawn at 1x on a 1337×887 window. | Good. It is a designer's trace of Arc, and it agrees with [M] within 1 to 2 pt in most places. |
| **[D]** | Official Arc Help Center articles and release notes on resources.arc.net. Most feature articles have been removed for the Arc sunset, so they were read through web.archive.org. | Exact for behavior. Gives no pixel values. |
| **[E]** | My estimate. Use it as a starting value and tune it by eye. | Approximate. |

Context: Arc is being sunset on December 22, 2026. New accounts closed on Oct 22, 2026 [D] (https://resources.arc.net/hc/en-us/articles/44412972248471). So the app can no longer be run for new measurements, which is why the screenshots and the app bundle are the ground truth here.

---

## 1. Overall window layout

```
window (no toolbar, full-size content view, transparent titlebar)
├── theme background (Space theme: gradient + grain) fills the whole window
├── Sidebar column, x = 0 … ~228 pt (traffic lights live inside it)
└── Web content "card", inset from the window on the top, right and bottom edges
```

| Property | Value | Src |
|---|---|---|
| Default sidebar width (window edge to card edge) | **≈228 pt** (measured 228.3 and 228.6 in two official screenshots; BCo mock 226.5 px). A third party reports 228 pt from saved window state, with widths between 164 and 255 pt seen over time (https://supasidebar.com/blog/arc-sidebar-macbook-air). | [M][F] |
| Resizable | Yes. Hover the sidebar's right edge and drag. **Double-click the edge to reset to the default width** (2021–22 notes). Narrowing keeps back/forward visible (Mar 24 2022). **Dragging all the way to the left collapses (hides) the sidebar** (2024 notes). | [D] |
| Min / max width | Not published. 164 pt has been seen in use. Suggested: min 160, max 400, collapse when dragged below about 120. | [E] |
| Sidebar inner padding | Leading ≈8.5 pt, trailing ≈8.5 pt (sidebar items end about 8.5 pt before the card). The mock uses 8.4 / 7.8. | [M][F] |
| Content card inset | **Top ≈10 pt, right ≈10 pt, bottom ≈10 pt.** The left edge is the sidebar's trailing edge. The mock uses 9.7 px. | [M][F] |
| Content card corner radius | ≈6–7 pt measured (circular fit at 2x); the mock uses 8 px. **Use 7–8 pt.** | [M][F] |
| Content card border/shadow | Very subtle: a 0.5 pt hairline in a darker shade of the theme at about 12% opacity, plus a soft shadow (y 1, blur 4, about 10%). Mock: `0 0 0 .5px rgba(theme-dark,.12), 0 1px 4px rgba(theme-dark,.10)`. In dark mode, `Shadow`=clear [A]. | [F][A] |
| Card background | The web page itself (white until the page paints). Use `PreviewBackgroundColor` #FFFFFF / dark #212222 [A] as the placeholder. | [A] |
| Page-loading indicator | Loading progress shows **in the sidebar address bar** (2021 notes). Token `LoadingPageBorder` #0C50FF / dark #2AB6F6 [A] suggests a glowing border/progress (`GlowProgressLoadingIndicator` bundle). | [D][A] |
| Window corner radius | Standard macOS window radius (about 10 pt before Tahoe; the mock uses 10 px). Keep the system window shape. | [F] |
| Toolbar | **None by default.** An optional "Toolbar" (⌘⇧D, View ▸ Show Toolbar) adds a slim bar above the web content with the full URL, back/forward and pinned extensions, tinted with the page color, plus a subtle divider (Mar 2024). | [D] |

**Full screen.** Arc enters native full screen (⌃⌘F, or fn‑F). The layout keeps the sidebar and card. Esc defaults to "Prefer Websites" and does not exit full screen; you hold or double-press Esc to exit (Nov 2 2023; remappable). New windows opened in full screen also open in full screen [D]. I could not confirm whether the 10 pt insets collapse in full screen; my best guess is that they stay while the sidebar is shown, and the web view goes edge to edge with the sidebar hidden [E].

---

## 2. Sidebar contents (top to bottom)

Vertical positions below are measured from the window's top edge [M] at the default width (228 pt).

```
y=0   ┌──────────────────────────────┐
      │ ● ● ●   ▯   ←   →   ↻        │  row centre y≈24
y=46  │ ╭──────────────────────────╮ │
      │ │ example.com        🔗  ⚙ │ │  address pill, 36 pt tall
y=82  │ ╰──────────────────────────╯ │
y=90  │ ╭────╮╭────╮╭────╮╭────╮     │  Favorites tiles, ≈46 pt tall
      │ ╰────╯╰────╯╰────╯╰────╯     │
      │ ✱ Space Title                │  ≈24 pt row
      │ [pinned tabs / folders]      │
      │ ─────────────────── ↓ Clear  │  divider
      │ + New Tab                    │
      │ [today / unpinned tabs]      │
      │            …                 │
      │ ▤        • • ●         +     │  bottom bar ≈36 pt
      └──────────────────────────────┘
```

### 2.1 Traffic lights and nav row
| Item | Value | Src |
|---|---|---|
| Traffic lights | Standard 12 pt dots, **20 pt centre pitch**. Centres at **x = 20, 40, 60; y ≈ 24** from the window's top-left. That is lower and further right than the system default (about 14 pt), so reposition the standard buttons. Gap between dots 7.7–8 pt. | [M][F] |
| Row height | ≈36 pt (mock `.arc-toolbar{height:36px}`). | [F] |
| Sidebar-toggle icon | "Sidebar" glyph ≈19×14 pt, left edge at x≈78, centre x≈87. | [M][F] |
| Back / Forward / Reload | Centres at about x≈138, 172 and 206 (≈34 pt pitch; the mock uses a 17.5 px gap between 16 px icons). Right-aligned with ≈14 pt trailing space. Stroke icons 15–16 pt, line width 1.5. | [M][F] |
| Icon color | Enabled ≈ black 62% (theme ink); disabled ≈ black 22% (mock). `DimmedWindowControls` [A] for inactive windows. | [F][A] |
| Nav extras | Long-press Back shows the tab history; ⌘‑click or middle-click Back/Forward opens in a new tab (2023 notes). | [D] |

### 2.2 Address pill (the "URL bar")
| Property | Value | Src |
|---|---|---|
| Frame | x 8.5 → 219.5 (full content width), y ≈46 → 82, **height 36 pt** (mock 35). | [M][F] |
| Corner radius | ≈10 pt (mock 9 px). | [M][F] |
| Fill | Slightly darker than the sidebar: neutral theme #ECECEC sidebar with a #DCDCDC pill, which is about black 6–7%. In the mock: `--arc-well` (the theme color darkened about 5%). | [M][F] |
| Text | **Domain only** (e.g. `en.wikipedia.org`, `open.spotify.com`). 13.5 pt (mock), SF Pro, ≈72% ink, leading padding 12 pt. The address bar font was changed in Apr 2022 (now SF). | [M][F][D] |
| Trailing icons | "Copy link" (🔗) and the **Site Control Center** (sliders icon) at 14–16 pt, about 12 pt apart. Pinned extensions appear when you hover the pill. Share-Quote, translate, Boost and capture icons appear contextually. | [M][D] |
| Security | Secure sites show **no lock**; insecure sites show a red lock (`CommandBarPlaceholderIconLockInsecure` #F53714 / dark #F25E6B) [A] (Jun 15 2023). | [D][A] |
| Click | Opens the Command Bar for the **current tab** (same as ⌘L), with the URL editable (see §4). Right-click shows/hides the Toolbar or copies the URL. | [D] |

### 2.3 Favorites (global across all Spaces)
| Property | Value | Src |
|---|---|---|
| Max count | **12 favorites.** | [D] (https://resources.arc.net/hc/en-us/articles/19230755904151) |
| Placement | Directly under the address pill; gap ≈8 pt (measured; the mock uses 18.6). Sits **above the Space title**, so it does not slide when you swipe between Spaces. | [M][D] |
| Grid | Equal-width tiles that fill the row: 2 favorites give 2 columns of ≈101 pt each, 3 give 3 columns, 4 give 4 columns of ≈45 pt each. With more than 4, wrap to rows of 4 at default width [E]. | [M][F] |
| Tile height | **≈46 pt** (mock 45; a 4-up row gives nearly square ≈45×46 tiles). | [M][F] |
| Spacing | ≈8.5–9 pt between columns and rows (mock 8.4). | [M][F] |
| Tile radius | ≈10–12 pt (mock 10). | [F][E] |
| Tile fill | `SidebarItemBackground` = #0E0F10 @ 5% (light) / #FAFBFF @ 10% (dark). Hover: `SidebarItemHoveredBackground` #0E0F10 @ 10% / #FAFBFF @ 15%. | [A] |
| Icon | Favicon **16 pt** centred (mock 17; 18 for larger tiles). | [M][F] |
| Selected tile | Near-white fill (white ≈70–85% over the theme; matches `TabCellBackgroundCurrent` white @ 85%) and, in the official screenshot, a **≈2 pt ring in a saturated theme tint**. | [M][A] |
| Extras | Live "Previews" on hover for Gmail, Calendar, GitHub, Notion, etc.; a subtitle under the icon (e.g. "in 22m" for Calendar); an unread badge (red dot with count, top-right); a ♫ audio glyph above the tile while playing. Clicking a favorite or pinned tab that has navigated away resets it to its saved URL. | [D][M] |

### 2.4 Space title row
| Property | Value | Src |
|---|---|---|
| Height | ≈24 pt, about 10 pt below favorites. | [F] |
| Content | Optional Space icon (emoji or symbol) and the Space name, **semibold 11.5–13 pt** in a muted theme color (`SidebarForeground` black @ 30% / white @ 45%). | [F][M][A] |
| Hover | Shows the edit/paint-brush (theme) and ⋯ buttons only while the title is hovered (Jun 28 2023). Click the title to rename. A caret ( › ) beside it collapses the Pinned section. | [D] |

### 2.5 Pinned section, divider, Today section
| Property | Value | Src |
|---|---|---|
| Pinned tabs | Rows saved per Space; they never auto-archive. Can be grouped in **folders** (folder icon 16 pt, folder title semibold); nested children indent by **+15 pt** (mock 9.6 → 24.6 px). | [D][F] |
| Divider | Hairline 0.75–1 pt, `SidebarSeparator` black @ 15% / white @ 15% [A]; inset ≈2 pt each side; about 15 pt above and 13 pt below (mock). | [A][F] |
| "Clear" | Small muted label at the **right end of the divider** ("↓ Clear"; 11–12 pt). It archives all unpinned tabs with an animation (⌘⇧K). The Tidy-Tabs broom (Arc Max) can sit next to it. | [M][D] |
| "+ New Tab" row | First row of the Today section: a plus glyph (14 pt, stroke 1.6) and "New Tab" in regular weight, muted (≈55% ink). It opens the Command Bar. With ⌘ held and a URL on the clipboard it offers "Paste and Go". | [F][M][D] |
| Today / unpinned tabs | Newest at the top, under "+ New Tab". They auto-archive (§7). | [D] |

### 2.6 Tab row (pinned and unpinned use the same cell)
| Property | Value | Src |
|---|---|---|
| Row height | **≈38 pt.** The mock uses 38; the selected pill measures 38–40 pt in screenshots. | [F][M] |
| Row pitch | Measured 41 pt (real screenshots, 2023–24) to 45 pt (marketing renders, mock gap 7–8). **Use 38 pt rows with a 3–4 pt gap.** | [M][F] |
| Corner radius | ≈9–10 pt (mock 9). | [F] |
| Leading padding | ≈10 pt (mock 9.6). | [F] |
| Favicon | **16 pt** (measured; mock box 18). Gap to the title ≈10–12 pt. | [M][F] |
| Title font | SF Pro, **≈14 pt medium** (mock 14 px/500, line height 17; cap height measured 10 pt, which implies about 14 pt). The selected title is darker (about 86–90% ink); others about 68–75%. Truncation uses a **fade-out mask** (about the last 18 pt), not an ellipsis. | [F][M] |
| Subtitle | Some tabs show a second line (e.g. Gmail "Unread Emails") at about 11 pt in a muted color. | [M] |
| **Selected** | Elevated pill: `TabCellBackgroundCurrent` **white @ 85%** (light) / #FAFBFF @ 20% (dark), plus a shadow `TabCellShadowSelected` **black @ 20%** in light (none in dark). Shadow geometry from the mock: `0 1px 3px` plus a 0.5 pt ring at about 6%. | [A][F] |
| Hover | `SidebarItemHoveredBackground` #0E0F10 @ 10% / #FAFBFF @ 15%. | [A] |
| Pressed | `TabCellBackgroundPressed` #0E0F10 @ 6.5% / #FAFBFF @ 6.5%. | [A] |
| Previous tab | "Recent Tab Indicator": `TabCellBackgroundPrevious` white @ 32% (hover 50%) / #FAFBFF @ 8% (12%). | [A][D] |
| Visible in split / peek | `TabCellBackgroundContentVisible` white @ 70% / #FAFBFF @ 15%. | [A] |
| Multi-select (⌘‑click) | `TabCellBackgroundMutiselected` black @ 10% / #FAFBFF @ 10%. | [A] |
| Child rows | `TabCellChildBackground` black/white @ 7% (split and folder children). | [A] |
| Close on hover | A trailing ✕ button (≈20–24 pt hit area, ≈12 pt glyph) on unpinned tabs. On pinned tabs the hover button is "—" (closing unloads the tab back to its pinned state); a "⋯" button can also appear. Other hover actions: mute, and "Share this tab instead" for Meet. | [M][E] |
| Pinned tab moved away | A "/" between the favicon and title (`TabCellSlash` black/white @ 30%) means the tab has left its pinned URL; clicking the favicon resets it. | [D][A] |
| Split-view row | One pill with both tabs side by side and a 1 pt vertical divider, ✕ at the end (≈40 pt tall). | [M] |
| Overflow | The list scrolls; an overflow indicator shows while scrolling. Drag to reorder gives light **haptics** (can be turned off). | [D] |

### 2.7 Bottom bar
| Property | Value | Src |
|---|---|---|
| Height | ≈36 pt, pinned to the bottom (mock `margin-top:auto; height:36px`). | [F] |
| Left | **Library** button (archive-box/cabinet glyph, ≈15–18 pt, about 50% ink). Hover shows recent files you can drag out; right-click picks the file types. | [D][F] |
| Centre | **Space switcher.** Each Space shows its icon (emoji or symbol) if set, otherwise a **6 pt dot** (6 pt gap). The current dot is black @ 60%, others @ 18% (mock). Click to switch; right-click to Share Space. | [D][F][M] |
| Right | **"+"** button (≈15 pt). Menu: New Tab, New Folder, New Split, New Space, New Easel/Note. Tints: `AddSpacePlus…` tokens #2702C2 (light) / white (dark) [A]. | [D][A] |
| Above the bar | Contextual cards: a media **audio player** (title, prev/play/next, PiP, volume; ✕ to dismiss), **download progress** (size, time left, cancel; progress track `DownloadProgressBarBackground` #CED7E7 / #717782 [A]), update banner, and toasts. | [D][A] |

---

## 3. Spaces and themes

* Each Space has its own Pinned section, Today section, **theme** and **icon**, and can be tied to a Profile [D] (https://resources.arc.net/hc/en-us/articles/19228064149143).
* **Switching:** click an icon or dot in the bottom bar; **two-finger horizontal swipe in the sidebar**; ⌃1…⌃9; ⌘⌥←/→; or type the Space name in ⌘T [D].
* **Switching animation:** interactive, page-style horizontal slide of the Space-specific part of the sidebar (title, pinned, today). Favorites and the address pill stay fixed. The sidebar/window theme **cross-fades and interpolates** between the two Spaces' colors as you swipe, and the bottom-bar icon animates (Nov 17 2023 note: "horizontal Space swipe animation now includes an icon transition"). Swipe tracking follows the finger; on release, snap with a spring (my estimate: response 0.3 s, damping ≈0.85). The BCo mock uses a 0.26 s `cubic-bezier(0.16,1,0.3,1)` with a 10 px translateX plus fade for the content swap. [D][F][E]

### 3.1 Theme model
| Aspect | Value | Src |
|---|---|---|
| Picker UI | Popover: light / dark / auto (sun, moon, sparkle) at the top; a 2D color field with **1–3 draggable color dots** (−/+ to remove or add); a palette row of 9 swatches with ‹ › paging; a squiggle slider for **intensity**; a knurled knob for **grain/noise**. The (−) button deselects all colors, which restores the **default theme**. | [M] (https://arc.net/theme-picker.png) [D] |
| Data | `windowTheme` with `primaryColorPalette`, `semanticColorPalette`, `intensityFactor`, `noiseFactor`, `modifiers`, `translucent` (field names from the app binary). Up to 3 gradient colors plus overlay colors. Textures shipped: **grain, denim, sand, tweed** (`ARC_WindowThemeUI`). | [A] |
| Exposed CSS vars | `--arc-palette-foregroundPrimary/Secondary/Tertiary`, `--arc-palette-maxContrastColor`, `--arc-palette-minContrastColor`, `--arc-palette-backgroundExtra`, `--arc-palette-background`, `--arc-palette-focus`, `--arc-palette-hover`, `--arc-palette-cutoutColor`, `--arc-palette-title`, `--arc-palette-subtitle`, `--arc-background-simple-color`, `--arc-background-gradient-color0..2`, `--arc-background-gradient-overlay-color0..2`. A good guide to which derived colors you need. | [D] (https://arc.net/colors.html) |
| How the background looks | The theme fills the **entire window behind the card** (sidebar plus the 10 pt frame). It is a smooth multi-stop gradient, roughly top to bottom or diagonal (e.g. #EEBA35 at the top to #F06066 at the bottom in `space-swiping.png`). A fine **grain overlay** sits on top (the mock uses fractal noise at **6% opacity**). | [M][F] |
| Derived UI colors | Wells, hover and selected states are **translucent black/white overlays** on the theme (see the [A] tokens), so they tint automatically. Text is a dark or light ink derived from the theme (the mock uses ink `rgba(0,0,0,.86)` and a muted ink that is a darkened theme hue). | [A][F] |
| Default theme | No colors selected: neutral light grey **#ECECEC** sidebar, #DCDCDC address pill, #DFDFDF tiles (measured, light mode). Dark mode is near-black/graphite with white overlays. | [M] |
| Translucency | The binary has a `translucent` theme flag. Low-intensity or neutral themes look frosted. Implement as behind-window vibrancy plus a tint layer whose alpha = intensity [E]. | [A][E] |
| Light/Dark/Auto | Per app (applies to all Spaces), chosen in the theme picker. | [D] |

**Preset swatches** (from `ARCClients_BaseAssets`, Display‑P3 or sRGB as noted in the catalog) [A]:

| Row | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 |
|---|---|---|---|---|---|---|---|---|---|
| Brand | #F2EAE4 | #F29BBB | #A6729D | #F25E6B | #FF3C19 | #F2D66D | #73E59C | #7EB8D6 | #666786 |
| Pastel | #FDFBFA | #FBEAF3 | #ECD2EA | #F7CDD2 | #FAE1D5 | #FEF9E7 | #E4FCEC | #E0F2FB | #C5C6E2 |
| Drab | #4B3B58 | #623856 | #854444 | #A77048 | #D1B46A | #CDCCA8 | #84A885 | #34604B | #2D4468 |
| Grey | #FFFFFF | #E5E5E5 | #CCCCCC | #B2B2B2 | #808080 | #666666 | #333333 | #1A1A1A | #000000 |

Brand accents: BrandBlue **#3139FB** (Arc's primary/focus blue), FocusRing #458AFF, BrandRed #D74807, VibrantRed #F53714 [A].

---

## 4. Command Bar (⌘T / ⌘L)

| Aspect | Value | Src |
|---|---|---|
| ⌘T | "New tab": opens the Command Bar. **There is no new-tab page.** If you dismiss it without choosing anything, no tab is created. | [D] |
| ⌘L | Opens the Command Bar for the **current tab**, pre-filled with the current URL selected. ⌘L then Enter reloads. Clicking the sidebar address pill does the same. | [D] |
| Position | Floating panel, **horizontally centred over the window/content, upper third**. New windows always open it "in its center location" (Nov 2 2023), which implies a second, anchored position: when opened from the address pill/⌘L with the sidebar visible, it drops down from the pill and is wider than the sidebar [E]. | [D][E] |
| Size | ≈640 pt wide (clamped to window width minus about 80), top edge at about 20% of window height. Input row ≈52 pt; up to about 8–10 result rows. | [E] |
| Panel style | Rounded ≈12–14 pt; light near-white `PopoverBackground` #FAFBFF / dark #151C30, tinted with the Space theme (since 2022); border `FloatingScrimBorder` black @ 10% / white @ 20%; shadow `PopoverShadow` #151C32 @ 30% (light) / @ 80% (dark), large blur (≈24–40, y ≈8–12). | [A][D][E] |
| Input | Leading icon (search glass, or a lock/favicon for ⌘L), text ≈18 pt regular, `CommandBarTextPrimaryColor` black @ 80% / white @ 80%; placeholder `CommandBarPlaceholderPlaceholderText` black @ 30% / white @ 30% (e.g. "Search or Enter URL…"). Hairline under the input: `CommandBarHairlineDividerColor` @ 10%. | [A][E] |
| Rows | ≈36–40 pt; favicon 16 pt; title 13–14 pt primary (80%); secondary text (URL, "— Space name") `CommandBarTextSecondaryColor` @ 33%. Selected/hover row: `CommandBarRowHoverBackgroundColor` black @ 5% / white @ 5%, radius ≈8, inset ≈6–8 pt from the panel edges. | [A][E] |
| Hint pills | Trailing action hint (e.g. "Switch to Tab", "Search ChatGPT"): `CommandBarSuggestionHintPillBackground` white (dark: white @ 10%), text **#458AFF** (dark: #FAFBFF @ 33%). Accessory chips: `CommandBarAccessoryBackgroundColor` @ 5%, text @ 50%/66%. | [A] |
| Suggestion kinds | Open tabs (all Spaces) → "Switch to Tab"; history; search-engine suggestions; **commands** (Pin Tab, Copy URL, Theme, View Archive, Add Right Split, Collapse Pinned…); Spaces; Paste and Go; site search and "gpt" via **Tab**. Typing Tab immediately after ⌘T lists actions. Results update when you switch Spaces. | [D] |
| Keyboard | ↑/↓ move selection; Enter opens; Shift‑Enter = Instant Links (Arc Max); Tab = site-search/action mode; ⌘⌥⌫ deletes the selected suggestion; Esc closes. The sidebar stays clickable while the bar is open (Mar 2024). | [D] |

---

## 5. Sidebar hide, Split View, Little Arc, Peek

### 5.1 Hide sidebar (⌘S)
* ⌘S toggles the sidebar; dragging the edge fully left also hides it [D].
* With the sidebar hidden, the web card takes the whole window minus small theme-colored insets [E: keep about 6–10 pt; the Little Arc window uses only a ≈2–3 pt theme border].
* **Reveal on hover:** moving the pointer to the window's left edge slides the sidebar in as a **floating overlay** over the content. It is the same width, full height, inset ≈6–8 pt, with rounded corners ≈10 pt, a drop shadow and the theme background, and the traffic lights travel with it. It slides back when the pointer leaves [E for exact numbers]. Space swiping still works while hidden. A clickable "New Tab Created" toast appears when you create tabs with the sidebar hidden [D].
* Suggested motion: slide plus fade, about 0.22–0.28 s ease-out (or a spring with response 0.3, damping 0.9); trigger zone ≈6–8 pt; close after ≈0.3 s outside, with ≈20 pt hysteresis [E].

### 5.2 Split View
* Up to **4 panes**, side by side or stacked; flip orientation from the split-controls button above a panel. ⌃⇧= adds a split (the help article says ⌘⇧+), ⌃⇧− closes it, ⌃⇧1…4 focuses a pane. You can also drag a tab onto another tab in the sidebar, or drag a tab to the centre of the content [D] (https://resources.arc.net/hc/en-us/articles/19335393146775).
* Each pane is its own rounded card with a theme-colored gutter (≈8–10 pt) between panes [M: theme-picker.png]. The focused pane is the "current" one; there is a ✕ above each panel. The sidebar shows one combined split row (§2.6).

### 5.3 Peek
* Links opened from Pinned/Favorite tabs, or from other sites, open in **Peek**: a large rounded card floating over the current card, which dims/tints with the theme. A vertical stack of **white circular buttons (≈32–36 pt)** sits outside its top-right corner: ✕ close, ⤢ expand to a tab (⌘O), ◫ open as split. Click outside, press Esc, or ⌘W to close [D][M].

### 5.4 Little Arc (just a mention)
* ⌘⌥N or an external link opens a small separate window: minimal top strip (traffic lights, centred domain, copy/share icons, "Open in ‹Space› ⌘O" button), web content with a thin theme-colored frame. Auto-archives after 6 h [D][M].

---

## 6. Keyboard shortcuts (macOS)

Official list [D] (https://resources.arc.net/hc/en-us/articles/20595231349911-Keyboard-Shortcuts, archived 2025). All are remappable in Settings ▸ Shortcuts.

| Action | Shortcut |
|---|---|
| New tab (Command Bar) | ⌘T |
| Change current tab URL (Command Bar for current tab) | ⌘L |
| Show/Hide sidebar | ⌘S |
| Pin / Unpin tab | ⌘D |
| Toggle Toolbar | ⌘⇧D |
| Close tab / window | ⌘W |
| Reopen closed tab (also closed Peek) | ⌘⇧T (⌘Z also works) |
| New window / incognito | ⌘N / ⌘⇧N |
| New Little Arc | ⌘⌥N |
| Copy URL | ⌘⇧C ("Super Copy", copies all selected tabs) |
| Copy URL as Markdown | ⌘⇧⌥C |
| Clear unpinned (Today) tabs | ⌘⇧K |
| Go to tab N (favorites first, then sidebar order) | ⌘1 … ⌘9 |
| Focus Space N | ⌃1 … ⌃9 |
| Previous/next Space | ⌘⌥← / ⌘⌥→ |
| Previous/next tab in sidebar order | ⌘⌥↑ / ⌘⌥↓ |
| Recent-tab switcher (5 most recent) | ⌃Tab, back with ⌃⇧Tab or ⌃\`; ⌃+W closes a tab inside the switcher |
| Back / Forward | ⌘[ / ⌘] or ⌘← / ⌘→ |
| Add split / close split / focus split | ⌃⇧= / ⌃⇧− / ⌃⇧1… |
| History | ⌘Y |
| Find in page | ⌘F |
| Reload / hard reload | ⌘R / ⌘⇧R |
| Zoom in / out / reset | ⌘+ / ⌘− / ⌘0 |
| Open Peek as tab / Little Arc into Space | ⌘O (⌘⌥O picks the Space) |
| Paste clipboard as new tab | ⌘⌥V |
| Developer tools | ⌘⌥I or F12; ⌃D toggles Developer Mode |
| Capture | ⌘⇧2 |
| Toggle full screen | ⌃⌘F or fn‑F; Esc held or double-pressed exits |
| Join active meeting | ⌃⌘J |
| Settings | ⌘, |

Mouse: ⌘⌥‑click a tab opens it in Little Arc; ⌥‑drag a tab duplicates it; ⌥‑click a split row separates it [D].

---

## 7. Small details

* **New tab:** there is no new-tab page. ⌘T or "+ New Tab" opens the Command Bar; the tab appears at the top of Today once you pick a result [D]. When no tab is selected, the card shows an empty state with soft buttons (`NewTabPageButtonBackground` black @ 4% / white @ 3.75%, hover 6% / 7.5%) [A].
* **Auto-archive:** unpinned tabs idle for **12 h** (the default; options per Profile) move to the Archive. Pinned tabs, Favorites and folder tabs never archive. Viewing a tab resets its timer. Auto-archive cannot be disabled. Restore through ⌘T ▸ "View Archive". Little Arc windows archive after 6 h [D] (https://resources.arc.net/hc/en-us/articles/19228855311127).
* **Drag & drop:** drag above the Space title to make a Favorite; above the divider to pin; below it to unpin; onto another tab to make a split; onto a folder to file it; to the content centre to make a split. Drop hints use `DragHint` black/white @ 20% (highlighted @ 50%) [A][D]. Light haptics while reordering [D].
* **Find in page (⌘F):** small rounded floating bar at the **top-right inside the web card**: text field, "n of m", ▲/▼, ✕. The separator is `FindInPageSeparator` black @ 10%; the no-match color is `FindInPageError` **#C93333**; with no matches it offers the Arc Max "Ask" fallback [A][D][E for placement].
* **Downloads:** progress appears at the **bottom of the sidebar** (size, time left, cancel) [D]; finished files go to Library ▸ Downloads, and hovering the Library icon shows recent files [D]. Progress track #CED7E7 / #717782 [A].
* **Recent-tab switcher (⌃Tab):** centred horizontal HUD of the 5 most recent tabs, styled with their Space themes. The page is not dimmed (Aug 2023), and it shows recording indicators [D].
* **Toasts:** small theme-colored notifications ("New Tab Created", "Copied URL") with themed coloring and animation (2023) [D].
* **Media:** a mini player (PiP) appears bottom-right when you leave a playing video; an audio player card appears at the bottom of the sidebar [D].
* **Fonts:** UI uses **SF Pro (system)**. The bundle also ships ABC Favorit / Favorit Mono, Inter, Marlin Soft, Söhne Breit, GT Ultra, Space Mono and EB Garamond for marketing, onboarding, Easels and Boosts, not for the sidebar [A].

---

## 8. Implementation notes (AppKit)

| Element | AppKit approach |
|---|---|
| Window | `NSWindow` with `styleMask` `[.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`, `titlebarAppearsTransparent = true`, `titleVisibility = .hidden`, no `NSToolbar`. Set `isMovableByWindowBackground = true` (or a drag region over the sidebar header). |
| Traffic lights | Keep the system buttons (`standardWindowButton(.closeButton)` etc.) and reposition them on layout to centres (20,24),(40,24),(60,24). Re-apply in `windowDidResize`/`didEnterFullScreen`, because AppKit resets them. Hide them, or move them into the floating sidebar, when the sidebar is hidden. |
| Theme background | Root `NSView` with layer-backing: a `CAGradientLayer` (2–3 stops from the Space theme), a grain `CALayer` (tiled noise image, `opacity ≈ 0.06`, `compositingFilter` overlay), and an optional `NSVisualEffectView` (`.underWindowBackground` or `.sidebar`, `.behindWindow`) underneath when the theme is "translucent" or low intensity; the gradient alpha = intensity. Animate Space changes by interpolating gradient colors (`CABasicAnimation` on `colors`). |
| Sidebar | Plain `NSView` (no own background; it shows the window theme) with an `NSScrollView` + `NSStackView`/`NSTableView` (source list off, `selectionHighlightStyle = .none`, custom row views). Custom `NSSplitView` divider or a 6 pt resize handle view with `NSCursor.resizeLeftRight`; double-click resets to 228. |
| Address pill, tiles, rows | Layer-backed views: `cornerRadius` 10 (pill), 10–12 (tiles), 9–10 (rows), `cornerCurve = .continuous`. Fills are the black/white alpha tokens in §2. Selected row: white @ 85% plus `shadowOpacity 0.2, shadowRadius ≈1.5–2, shadowOffset (0,-1)`. Hover with `NSTrackingArea` (`.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect`). Title truncation with a `CAGradientLayer` mask (fade the last 18 pt). |
| Favorites grid | Custom layout: columns = min(count, 4) (fewer when the sidebar is narrow), tile height 46, spacing 8.5, equal widths. |
| Web content card | Container `NSView` (layer-backed, `cornerRadius 7–8`, `masksToBounds = true`) holding the `WKWebView`; a sibling shadow view behind it (masked views clip their own shadow). Frame = window bounds inset (top 10, right 10, bottom 10, left = sidebar width). WKWebView needs `underPageBackgroundColor` = white. |
| Sidebar hide + hover reveal | On ⌘S animate the sidebar width to 0 (`NSAnimationContext`, 0.25 s, `.easeOut`, `allowsImplicitAnimation`). Add an `NSTrackingArea` strip about 6–8 pt wide on the left edge of the content area. On enter, add the sidebar as an overlay subview above the web card (inset 6–8, cornerRadius 10, shadow, own theme background copy), slide it in (`frame.origin.x` from −width). On exit plus a 0.3 s delay, slide it out. |
| Space swipe | Override `scrollWheel(_:)` in the sidebar: track horizontal `phase`/`momentumPhase` deltas, translate the per-Space content (a horizontal pager of stack views) 1:1, interpolate theme colors by progress, and snap with a spring (`CASpringAnimation`, damping ≈ 0.85). `NSPageController` is an alternative. |
| Command Bar | Child `NSPanel` (`.nonactivatingPanel` off; it must become key), borderless, `hasShadow = true`, `backgroundColor = .clear`, content an `NSVisualEffectView` (`.popover` or `.menu`, `.withinWindow`) with a theme tint layer and cornerRadius ≈12–14. Centre it on the parent's content rect at about 20% from the top. Use `NSTextField` plus an `NSTableView` for results; handle ↑/↓/Enter/Tab/Esc in `control(_:textView:doCommandBy:)`. Appear: alpha 0→1 plus scale 0.98→1 over ≈0.15 s [E]. |
| Peek | Overlay `NSView` above the card: a dimming layer (theme color at about 40% with a blur via `NSVisualEffectView`), a centred rounded web card (inset ≈40–60 pt), and circular `NSButton`s (32–36 pt, white, shadow) to its right. |
| Find bar | Small layer-backed view pinned top-right inside the card (8–12 pt from the edges), cornerRadius ≈8–10, shadow; calls `WKWebView.find(_:configuration:)` (macOS 13+). |
| Haptics | `NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)` when a dragged tab crosses into a new slot. |
| Dark mode | Resolve all tokens through `NSColor(name:dynamicProvider:)` using the light/dark pairs in §2 and §4. |

### ASCII mockup (1280×800 window, default theme, light)

```
 0                                                                                         1280
 ┌───────────────────────────────────────────────────────────────────────────────────────────┐ 0
 │ ●  ●  ●    ▯     ←   →   ↻ │                                                              │
 │                              ┌────────────────────────────────────────────────────────────┐│ 10
 │ ╭──────────────────────────╮ │                                                            ││
 │ │ en.wikipedia.org   🔗  ⚙ │ │                                                            ││ 46–82
 │ ╰──────────────────────────╯ │                                                            ││
 │ ╭─────╮╭─────╮╭─────╮╭─────╮ │                                                            ││ 90–136
 │ │  ◉  ││  G  ││ 31  ││  ♫  │ │                                                            ││
 │ ╰─────╯╰─────╯╰─────╯╰─────╯ │                 WKWebView "card"                           ││
 │  ✱ Work            🖌  ⋯     │        corner radius ≈7–8 pt, inset 10 pt from the         ││
 │ ╭──────────────────────────╮ │        window on the top, right and bottom; the left      ││
 │ │ ◼  Linear            —   │ │        edge sits on the sidebar at x≈228                   ││
 │ ╰──────────────────────────╯ │                                                            ││
 │   📁 Projects                │                                                            ││
 │      ◼  Spec doc             │                                                            ││
 │  ───────────────── ↓ Clear   │                                                            ││
 │   +  New Tab                 │                                                            ││
 │ ╭──────────────────────────╮ │                                                            ││
 │ │ ◼  Lava lamp – Wiki   ✕  │◀── selected: white 85 %, shadow black 20 %, r≈9–10         ││
 │ ╰──────────────────────────╯ │                                                            ││
 │   ◼  GitHub                  │                                                            ││
 │   ◼  Figma                   │                                                            ││
 │                              │                                                            ││
 │ ┌─ ♫ Song – Artist      ✕ ─┐ │                                                            ││
 │ └─ ⏮   ⏯   ⏭        🔊  ───┘ │                                                            ││
 │ ▤          •  ●  •        +  │                                                            ││ 764–800
 │                              └────────────────────────────────────────────────────────────┘│ 790
 └───────────────────────────────────────────────────────────────────────────────────────────┘ 800
 |8.5|<------ 211 pt items ---->|8.5|                                                      |10|
 |<-------------- 228 pt sidebar ------------->|
```

### Quick token reference (light / dark) [A]
```
SidebarItemBackground          #0E0F10 @5%     / #FAFBFF @10%
SidebarItemHoveredBackground   #0E0F10 @10%    / #FAFBFF @15%
TabCellBackgroundCurrent       #FFFFFF @85%    / #FAFBFF @20%
TabCellShadowSelected          #000000 @20%    / clear
TabCellBackgroundPressed       #0E0F10 @6.5%   / #FAFBFF @6.5%
TabCellBackgroundPrevious      #FFFFFF @32%    / #FAFBFF @8%   (hover 50% / 12%)
TabCellBackgroundContentVisible#FFFFFF @70%    / #FAFBFF @15%
SidebarSeparator               #000000 @15%    / #FFFFFF @15%
SidebarForeground (muted text) #000000 @30%    / #FFFFFF @45%
ForegroundPrimary              #0E0F10 @90%    / #FFFFFF @80%
ForegroundSecondary            #000000 @50%    / #FFFFFF @50%
SidebarBorderColor             #FFFFFF @30%    (both)
TabListOverlapBorder           #000000 @5%     / #FFFFFF @5%
CommandBarTextPrimary          #000000 @80%    / #FFFFFF @80%
CommandBarTextSecondary        #000000 @33%    / #FFFFFF @33%
CommandBarRowHover             #000000 @5%     / #FFFFFF @5%
CommandBarHairlineDivider      #000000 @10%    / #FFFFFF @10%
PopoverBackground              #FAFBFF         / #151C30
PopoverShadow                  #151C32 @30%    / #151C32 @80%
FloatingScrimBorder            #000000 @10%    / #FFFFFF @20%
FocusRing                      #458AFF ; BrandBlue #3139FB
```

---

## Measured on a live Arc (Arc 1.174.3, macOS 27, Nov 2026)

These values supersede the [M]/[F]/[E] estimates above. They come from
`screencapture -l` captures of real Arc windows at 1280×800 (2 px/pt): a light
single-color space (#C9868A), an incognito window, and a light window with a
selected tab. Corner radii were fitted by rendering CALayers with every
radius/curve and matching the anti-aliased edge; fonts by matching glyph ink
widths. Kite's Arc chrome uses them (`ArcMetrics`, `ArcColor`, `CommandBarLook`);
`-KiteArcDesignShot` (debug) renders the same scenes for side-by-side checks.

| Element | Measured |
|---|---|
| Card | x = sidebar width (228), 10 pt top/right/bottom; **6 pt continuous** corners. Light: no outline, shadow black ≈25%, blur 3, y +1 (falloff 11% → 0 over ~5 pt, stronger below). No page: theme through **white 10%** (both appearances). |
| Theme | One color = **flat** fill (no gradient). Grain σ ≈ 0.5/255 (barely visible). |
| Traffic lights | centres x 20 / 43 / 66, y 24 (14 pt dots on Arc's SDK; Kite keeps the system's own dots and spacing). |
| Nav row | toggle centre x 93; back / forward / reload centres 138 / 172 / 206; icons black 57% (disabled 22%). |
| Nav row (Kite) | Kite adds a ☰ button (the Horizontal layout's app menu) 34 pt right of the toggle (centre x 127). Back / forward / reload stay right-aligned on a 34 pt pitch; when the row is too narrow reload goes first (< 247 pt), then the toggle (< 213 pt, ☰ takes its place), then ☰ (< 179 pt). |
| Colors (Kite) | Kite doesn't use space themes: the sidebar, the frame around the card and the bottom bar are one flat neutral (`ArcPalette`), no gradient, no grain, with exactly two looks: **white #F6F6F7** behind a light page and **black #0A0A0A** behind a dark one (`ArcPageTone`: the page's theme-color, else the luminance of its top 40 pt from one small snapshot, cached per tab and URL; 0.2 s cross-fade, none with Reduce Motion). Unknown pages, kite:// pages and empty tabs follow Settings ▸ Appearance ▸ Color mode. The ⌘T bar and the ⌘L / pill popup match: white / #1C1C1C, selected row graphite #4D4D4D (white look) or white 18% (black look) with white text. Space icons and folder glyphs use the neutral inks; tab group chips keep their group colors. Private windows keep the incognito look below. The space editor sets name and icon only. Older sessions' stored space colors are kept, unused. |
| Pill | x 8 → 220, y 46 → 82; **12 pt continuous**; fill = tile fill (#0E0F10 5%); SF 13 regular, text x 21.5; no page: magnifier + "Search or Enter URL..." at x 42.5 in black 40%. Copy/site-controls buttons only on hover. |
| Favorites | tiles y 90 → 137 (**47 pt**), 8 pt gaps, **12 pt continuous**; favicon ≈20 pt in wide tiles. |
| List | title row and tab rows on a **41 pt pitch**; rows **36 pt**, x 8 → 220, **12 pt continuous**; favicon 16 pt at x 18; title SF **14 regular** at x 44, ellipsis, to 12 pt from the end. |
| Inks | space title SF 13 semibold black 50% (white 45%); space icon = theme hue, s 0.8, b 0.65 (#A72128 on #C9868A); tab/folder titles = theme hue, s 0.92, b 0.19 (#31040B) (Kite: the neutral inks, space icon black 50% / white 45%); "New Tab" SF 14 regular black 31% (white 45%), plus glyph 50%. Folder: SF 14 semibold, glyph outlined in the icon tint. |
| Divider | 1 device pixel, black 15%, x 18 → 210; shown **whenever Today has tabs**; 14.5 pt under the last pinned row (or the title), "New Tab" 16 pt under it. No divider with an empty Today. |
| Selected tab (light) | white ≈80–85% (#F1E9E9 on #C9868A), shadow 1 pt down. Previous tab: no highlight. |
| Bottom bar | Library (filled archive box) centre x 24, "+" centre x 204, both 25 pt above the bottom edge, black 57%. |
| Command bar | **766 pt wide, centred on the window**, top = height/2 − 168; corners ≈11; 1 pt border (white 17% in dark); input row 63 pt, SF 18 medium, magnifier centre x 32, text x 52; hairline 0.5 pt inset 12; rows 50 pt pitch, selection 46 pt, inset 10, 6 pt continuous corners, **solid theme color (#4349D0 incognito) with white text** (Kite: graphite / white 18%, see Colors (Kite)); SF 13 medium title and "— subtitle"; "Switch to Tab" + arrow plate; **no page dimming**. The sidebar's "New Tab" row shows as current while it is open. |
| Incognito | flat #0E0F13, no grain, no favorites, title "Incognito Tabs" (no icon), pill white 15%, selected row white 10%, titles #DEDFFD, icons white 25–30%, command bar #1C1C1C. A new incognito window opens the command bar, no blank tab. |
