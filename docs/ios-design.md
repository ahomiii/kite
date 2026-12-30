# Kite for iPhone and iPad: design notes

Each part of the app has its own section here.

## Start page

The page a new tab shows. It follows Safari's start page in shape and behaviour, with Kite's
picture, colours and the Mac's Horizontal new tab tiles.

Code: `iOS/Kite/UI/Shared/StartPage*.swift` (controller, layout, cells, background and
settings, private page, preview). Tests: `iOS/KiteTests/StartPageTests.swift` (unit) and
`iOS/KiteUITests/StartPageUITests.swift` (interaction and screenshots).

### What is on it

- **Favorites**: the bookmarks in the Favorites folder (subfolders flattened, like the Mac).
- **Frequently Visited**: the most visited sites that are not favorites, up to 8 and never
  more than two rows, minus the ones removed from it.
- **Reading List**: the first items of the reading list, 3 in a compact page and 4 in a
  regular one, only when there are some.

Nothing else. A section with nothing to show is left out, its title too. No promo, no tips,
no counts. The Privacy Report is not on the start page in any layout; it stays reachable from
the page menu and Settings.

### The picture

`Resources/Pages/welcome-landscape.jpg` (786 x 1180), the picture behind the Mac's Horizontal
new tab, full bleed under the toolbar and the status bar.

- **Crop.** Aspect fill around a focus point (`StartPageCrop.kite`).
  - Wide pages (landscape, iPad, the Duo's inner display in landscape) crop it vertically and
    keep 62 % of the cut above, like the Mac's `Wallpaper.focusY`: the lit peaks, the sea and
    the river stay, the empty top of the sky goes.
  - Tall pages (a phone in portrait, the Duo's 7:10 displays, narrow splits) crop it sideways.
    The crop leans left, a quarter of the cut on the left side, because the peaks are on the
    left. The moon (80 % to 94 % of the width) is never cut by the edge: the crop moves the
    shorter way to show it whole or to leave it out.
    - On an iPhone in portrait that drops the moon and keeps the peaks and the whole river bend.
    - On the Duo the moon is shown whole, at the top right.
  - The user's own photo stays centered.
- **Loading.**
  - The page is night sky (`0x2C3768`, the picture's own sky) until the picture is ready, then
    the picture fades in over 0.25 s. A page that opens after the first one gets the decoded
    picture at once.
  - Decoded off the main thread with an ImageIO thumbnail (no full-size decode), once per
    process, at the largest native screen size (the longest side of the connected screens,
    2880 to 4096 px; the Duo's inner display is 2853 px). Folding, unfolding, rotating and
    resizing reuse the same image.
  - On a memory warning the image is released when no start page is on screen; the next page
    decodes it again.
- **Scrim.** A soft black gradient at the top (light 0.28 to 0.04 to 0, dark 0.42 to 0.16 to
  0.16) so the status bar and titles stay readable. The status bar is light on the picture.
- **Setting.** Background: Kite, Your Photo or None.
  - Your Photo comes from the system photo picker (no library permission). It is downsampled
    to the screen size and saved as a JPEG in Application Support.
  - None is the plain page: system background, tiles with a hairline border, normal text.

### Tiles

The Mac's `TopSiteTile` (a 56 pt glass square, radius 16, 32 pt icon, title 8 pt below)
scaled for touch.

| Page | Square | Radius | Icon | Title | Column (min to max) | Margin |
| --- | --- | --- | --- | --- | --- | --- |
| Compact | 64 | 18 | 36 | 12 pt semibold | 84 to 105 | 16 |
| Regular | 72 | 21 | 42 | 13 pt semibold | 100 to 125 | 24 |

- **Regular** means the page (minus the side safe areas) is at least 640 pt wide and 600 pt
  tall. It comes from the page's own size, never from the device idiom, so a landscape phone
  stays compact while an iPad, a wide split and the Duo's inner display are regular.
- **Columns:** as many as fit, at least 4 and at most 8. The grid is centered between the
  side safe areas and rows are left aligned.
  - iPhone portrait: 4.
  - iPhone landscape: 7 or 8.
  - Duo outer (466 pt): 4 between the side safe areas the simulator reports (5 when the
    whole width is free); the rounded corners stay outside the grid.
  - Duo inner: 6 in portrait, 8 in landscape.
  - iPad: 6 to 8.
- **Glass.** On the picture, an ultra thin light material with a `0xD9D9DE` fill at 32 %
  (44 % on pointer hover), like the Mac's tile.
- **Icons and titles.**
  - Site icons come from the shared icon store, clipped to 22 % of their side; a soft globe
    until the icon arrives, then a short fade.
  - Titles are white with the Mac's text shadow (black 40 %, 1 pt down, 4 pt blur), drawn
    into the text rather than as a layer shadow, so there are no offscreen passes. They
    follow Dynamic Type up to 5 pt larger, one line, truncated at the end.
- **Alignment.** Section titles (20 pt bold) and reading list rows line up with the squares,
  not with the column edges.
- **Reading list rows.**
  - A 44 pt glass square with the site icon, the title (15 pt semibold) and the host (13 pt).
  - One per line, or two across in pages at least 700 pt wide.

### Touch

- **Tap** opens the site in the current tab.
- **Press:** the square shrinks to 92 % and dims a little with a quick spring, and springs
  back on release. With Reduce Motion it only dims.
- **Touch and hold** shows a live preview of the page with a menu:
  - always: Open, Open in New Tab, Open in Private Tab, Copy, Share;
  - Favorites: Edit, Delete;
  - Frequently Visited: Remove (the site stays hidden; the last 200 are kept);
  - Reading List: Delete.
  
  Tapping the preview opens the site. The preview lifts from the glass square, not the whole
  cell.
- **Drag** reorders favorites (within Favorites only). The new order is saved in the
  bookmarks, folders included.
- **Pointer (iPad):** the square lifts under the pointer and the glass brightens.

### Motion

All with property animators so they can be interrupted.

| What | How |
| --- | --- |
| New start page appears | fade in, 0.22 s (not the first page of a launch) |
| Start page leaves for a site | its snapshot fades out, 0.25 s |
| Private and normal swap | cross fade, 0.3 s |
| Picture ready | fade in, 0.25 s |
| Background setting changed | cross fade, 0.25 s |
| Fold, unfold, window resize | the picture glides to its new crop (spring, 0.4 s, no bounce); the grid moves its tiles to their new places |
| Content changed | diffable updates, animated only while on screen |

- **Scroll position.** On a re-flow the tile that was at the top of the visible area stays
  at the top.
- **Reduce Motion.** The glide and the press scale are skipped.

### Private

The private page is Kite's private look:

- a dark gradient (`0x24222F` to `0x111218`) with the Mac's faint wave lines;
- the Kite mark, "Private Browsing" and a short note about what is not kept, centered a little
  above the middle.

No picture, no favorites, no lists. It scrolls when text is very large.

### Settings

Settings, Start Page:

- Background (Kite, Your Photo, None);
- Favorites, Frequently Visited and Reading List switches, the same as the Mac's show and hide
  choices. Frequently Visited shares the Mac's preference key.

### Performance

- One collection view with a diffable data source.
- Changes in bookmarks, history and the reading list update only the changed items; size
  changes reconfigure cells instead of rebuilding them.
- No layer shadows, no blur behind text, one shared picture.
- The page touches nothing at launch beyond its own view: the picture decode starts on a
  background queue when the first page loads.

## iPad

The iPad chrome (`iOS/Kite/UI/Pad`) follows Safari on iPadOS 26 and uses Kite's colours. It
runs in any window that is wide enough, whatever the device: iPad windows, the iPhone Duo's
inner display, and an iPhone on its side. `BrowserViewController` picks the chrome; nothing in
`Pad/` checks the device idiom. Only the menu bar (`KeyCommands.hasMenuBar`), multiple
windows and pointer features check for capabilities.

### Layout

- **Toolbar row** under the status bar: 8 pt above 44 pt controls, 10 below (62 pt).
  - Left, as glass capsules: the sidebar button, then back and forward. Forward only
    appears when the page can go forward, and the capsule springs wider for it.
  - The address field is centred: `min(620, max(320, 44% of the width))` wide, and never
    closer than 12 pt to the groups. Inside it: the page menu and Reader on the left,
    reload on the right, all 36 pt buttons.
  - Right, in one capsule: share, new tab, all tabs.
- **Tab bar** under the toolbar when there is more than one tab. A 36 pt track
  (`Design.padTabTrack`, fully rounded) takes 45 pt. The selected tab is a raised pill
  (`tabSelectedFill`, 0.5 pt stroke, soft shadow) with its close button. Other tabs show
  their close button on hover. Tabs share the width equally, then scroll at their minimum
  width.
- **Short windows** (under 500 pt tall, e.g. an iPhone on its side): 4 pt above 36 pt
  controls, 6 below (46 pt). The tab track is 30 pt and takes 36 pt. While the page scrolls
  down, the bars slide up and only the page's host stays at the top; scrolling back up,
  reaching the top or the end, or tapping the host brings them back. The page's insets do
  not change, so collapsing never relays out the page.
- **The page** scrolls under the bars. On iOS 26 that uses the system's soft scroll edge.
  Before iOS 26 the bars sit on a blur. Private mode uses deep slate.
- **Sidebar** (320 pt): a floating glass panel 8 pt from the edges. In windows where 760 pt
  is left beside it, the page moves aside; in narrower ones the sidebar floats over a light
  dim. The header holds only the hide button, and every row's icon sits in one 28 pt
  column. The open state belongs to the window's tab store, so it survives the chrome being
  rebuilt.
- **Suggestions**: while editing, the field grows into a panel at least 680 pt wide (at most
  the window minus 24). The field sits 8 pt inside it, with the list below.
  `Design.padPanel` sits under the list so results stay readable over any page.

### What gives way in narrow windows

Share goes first: it is hidden once the field would drop under 300 pt (below about 620 pt
of width). Share stays available in the page menu and the tab menus. At 669 pt (the Duo's
inner display, upright) everything fits. Below that, the field shrinks down to 160 pt
before anything else hides. Under 600 pt the window is compact, and the iPhone chrome
takes over.

### Motion

All motion goes through `PadMotion`: critically damped springs (`bounce: 0`) that start
from the current state and allow interaction. They animate frames, transforms and
opacity, and nothing keeps running when idle. With Reduce Motion, each one becomes a
0.18 s ease-in-out fade or move with no scaling. To check them slowed down, use
`-KiteSlowAnimations 0.1` (debug builds).

| What | Duration | Notes |
| --- | --- | --- |
| Tab opens or closes | 0.32 s | The new tab grows from 0.6 scale and transparent; a closing one shrinks away at its old place; the others slide and settle their widths in the same spring |
| Selection change, tab bar shown or hidden | 0.32 s | The tab bar fades in and drops 8 pt into place |
| Forward appearing | 0.32 s | The capsule widens |
| Field grows into the panel and back | 0.34 s | The field buttons fade out and the list fades in |
| Panel follows new results | 0.2 s | |
| Sidebar in and out | 0.42 s | Slides from the left edge (fades with Reduce Motion), and the page moves with it |
| Bars collapse and return (short windows) | 0.42 s | |
| Private mode | 0.25 s | Crossfade |
| Close button on hover | 0.15 s | |

- **Reordering** follows the finger, and the neighbours make way at once.
- **Live window resizing** runs the same layout inside UIKit's own resize animation.

### Colours (Design.swift, "iPad chrome")

- `padTabTrack`: grey at 11% (light) or 22% (dark).
- `padTabHover`: white at 55% (light) or 7% (dark).
- `padPanel`: white at 86%, or `#24262E` at 88% in dark.
- The selected tab and its shadow are `tabSelectedFill` and `tabShadow` in `PadTabBar.swift`.
- The accent comes from `Design.accent`, or `privateAccent` in private mode.

### Keyboard

When there is no menu bar (iPhone, iPhone Duo), the browser handles every shortcut
itself. On iPadOS the same commands appear in the menu bar and the ⌘-hold overlay.

- Added: ⌥⌘W Close Other Tabs and ⌘P Print.
- Dropping a link on the address field opens it.

## Settings

Code: `iOS/Kite/UI/Settings/` (the list, General, About, Clear History), sections registered by features through
`SettingsRegistry` (`iOS/Kite/App/Extensions.swift`).

**Structure.** One list in Safari's order, in Kite's look: no app header on top (the Kite mark, name and version
are on About), each setting in one place only, symbol badges tinted by area (indigo: general and search; grey:
AutoFill and sync; slate: tabs and start page; green: privacy; dark slate: websites, bookmarks, advanced; amber:
performance). The numbers are `SettingsRegistry.Order` (`iOS/Kite/App/Extensions.swift`); a section with
`joinsPrevious` adds its rows to the box above it, so features registered in different files still read as one
group.

| Order | Heading | Rows | Registered in |
|---|---|---|---|
| 0, 5 | (none) | Default Browser App, Appearance | GeneralSettings, Appearance |
| 10 | Search | Search Engine (pushed list), Search Engine Suggestions | GeneralSettings |
| 100, 105 | AutoFill | Passwords ▸, Addresses ▸, Payment Cards ▸ | PasswordManager, AutofillManager |
| 110, 115 | (none) | Offer to Save Passwords, Fill on Page Load, Fill in Private Tabs; Save and Fill Addresses, Save and Fill Payment Cards | PasswordManager, AutofillManager |
| 150 | (none) | iCloud Sync ▸ (its own page, with the Passwords switch) | LoginSync |
| 200, 205, 210 | Tabs | Address Bar (iPhone: Bottom / Top), Show Full Website Address, Close Tabs, Sleep Inactive Tabs, Restore Tabs on Launch | GeneralSettings, AutoCloseTabs |
| 250 | Start Page | Background ▸, Favorites, Frequently Visited, Reading List | StartPageBackground |
| 300, 305, 307 | Privacy | Block Ads & Trackers, Hide Cookie Notices, Block Disguised Trackers, Block Pop-ups, Link Tracking Protection, Send Global Privacy Control, Require Face ID to Unlock Private Browsing | ShieldsSettings, GlobalPrivacyControl, PrivateLock |
| 340, 345 | (none) | Privacy Report ▸, Ad Blocker Exceptions ▸, Filter Lists ▸, Cookies and Site Data ▸ | ShieldsSettings, SiteData |
| 390 | (none) | Clear History and Website Data ▸ | GeneralSettings |
| 400 | Settings for Websites | Page Zoom, Request Desktop Website, iPad: Desktop Websites by Default, Reader, Camera, Microphone, Location, Motion & Orientation, Reset All Permissions | Permissions |
| 500, 501 | Performance | Efficiency / Performance; Loaded Ahead of Time, Forget What Kite Learned | GeneralSettings |
| 600 | Bookmarks | Import Bookmarks…, Export Bookmarks… | GeneralSettings |
| 800 | Advanced | Web Inspector | GeneralSettings |
| 900 | (none) | About Kite ▸ | GeneralSettings, AboutKite |

About Kite (its own page, with the Kite mark, name and version on top): WebKit; Help Improve Kite (Share Anonymous Telemetry,
Delete Shared Data while something was shared); Terms of Use and Privacy Notice, Support Kite, Acknowledgements.
Clear History: the Mac's time ranges (Last Hour, Last 24 Hours, Last 7 Days, Last 4 Weeks, All Time) and categories
(Browsing History, Cookies and Site Data, Cached Images and Files, Download List, Site Settings, What Kite
Learned), plus Close All Tabs.

There is no first-run carousel and nothing asks to be set up: Default Browser App is the first row, importing
passwords is in the Passwords page's ··· menu, bookmarks import and export under Bookmarks, and search finds them
all ("import", "default").

**Rows.** `toggle` (applies at once), `choice` (up to 4 options: a pop-up menu in the row; more: a pushed list with
a checkmark), `option` (a choice spelled out with its explanation, checkmark), `action` (red when destructive, with
a confirmation alert where it can't be undone), `link` (pushes a page), `info`, `disabled(row)` (dimmed, inert).
`page` (pushes a sub-page made of more sections; search looks inside it). Footers only where they tell something
the row can't: Performance (what preloading lets sites see), Help Improve Kite (what is sent), iCloud Sync (what
syncs and how), Remove Synced Data (what it removes where), Block Disguised Trackers (memory), Clear History (what
ignores the time range). Titles use no dashes; "…" only on actions that ask for more input.

**Behaviour.** The list is a diffable table: a refresh (any `Preferences` change, `SettingsRegistry.didChange`,
the page appearing) reconfigures rows in place and animates rows and sections that
come or go; a switch is never rebuilt under the finger. Search (under the large title) matches row titles, section
titles and a section's `keywords`, and also the rows of `page` sub-pages (iCloud Sync, About and theirs), shown
under the sub-page's name, so every row in Settings can be found. Sub-pages with switches (iCloud Sync, About) are
the same controller over their own sections; only sub-pages refresh every 30 s (relative times), the main list
never runs a timer.

**Where it opens.** The page menu (on iPhone the group right after its quick row, nearest the button however long the menu; the last row of the address field's menu on iPad and
an unfolded iPhone Duo), the last row of the tab overview's "…" menu, Settings in the iPad sidebar, and ⌘, with a
keyboard. Every preference the app has is in it; nothing lives in the system Settings app.

**Presentation.** A form sheet in a regular-width window (iPad, an unfolded iPhone Duo), a full-height sheet in a
compact one; UIKit adapts it when the window changes size, so folding, unfolding or resizing keeps the sheet, its
pushed pages and its scroll position. Rows keep to the readable width in wide windows. Each window keeps its
Settings while it lives: reopening returns to the same page and position.

**Tabs (why it holds tab sleeping).** As in Safari, everything about what happens to tabs is under Tabs: how the
address bar sits, when tabs close, when inactive ones sleep, whether they come back on launch. Performance keeps
the speed / battery mode and what Kite learns for it.

**Checking states.** Debug builds: `-KiteSyncPreview off|noAccount|notSetUp|synced|syncing|error|rejected|removed|unsupported`
shows the iCloud Sync page in that state without iCloud (simulator builds have no entitlement); the engine never
starts.

Layout follows Safari; colour, type and shape are Kite's (`iOS/Kite/Design/Design.swift`).

## iPhone

Measured against Safari on the iPhone 17 Pro simulator (iOS 27), element frames read from
both apps through XCUITest, so the numbers are Safari's own.

### Which chrome a window gets

Chosen from the window's size, never the device (`BrowserViewController.usesPadChrome(_:size:)`):

| Window | Chrome |
|---|---|
| Portrait iPhone, the iPhone Duo's outer display (466 × 678), narrow iPad windows | `PhoneChrome`: the bottom bar |
| Any window on its side at least 600 pt wide (every iPhone in landscape), the Duo's inner display, regular width at least 600 pt (iPad) | `PadChrome`: toolbar and tab bar at the top, as Safari does in landscape |

The Duo's inner display hosts a 951 × 669 window however the device is held, and Safari
shows its top toolbar there, so Kite gives it the tab bar layout too. On the outer display
Safari keeps the bottom bar, and so does Kite.

On the inner display the status indicators sit in an 84 pt column on the right with no
status bar above the page. As in Safari, the page and the start page picture run under that
column to the window's edge; the toolbar's buttons, the tab bar and the field stay clear of
it. Kite reads the column from the window's occlusion regions (iOS 27.1) and falls back to a
one-sided safe area inset; a phone in landscape, where the inset is the sensor housing, keeps
the page clear of it.

The Save Password / Address / Card banner sits under the top safe area (or under the
toolbar in the tab bar layout), clear of the column and the 59 pt corners, at most 440 pt
wide, and carries an opaque surface so it reads over a light page in dark mode.

The AutoFill bar above the keyboard (saved logins, addresses, cards) keeps between the side
safe areas: on the outer display it ends before the sensor column, where the keyboard's own
round buttons sit. With a hardware keyboard it sits above the form bar.

The outer display stays upright: turning the device doesn't rotate it (no landscape there),
so the bottom bar is the only chrome it shows. In sheets on the outer display UIKit moves the
navigation bar's round buttons (back, Done, Search, +) into the sensor column; text buttons
(Save, Clear) stay in the bar.

The switch happens live (rotation, folding, resizing a window) as a 0.22 s cross-fade of
the two chromes; tabs, the page, its scroll position, sheets and the tab overview are
untouched (they don't belong to the chrome), and a focused address field moves to the
new chrome with what was typed. A fold moves the window to the other display and the
keyboard goes with it: a text field in a sheet or an alert (History search, the sign-in
prompt, an editor's field) that loses the focus within a second of the fold, before or
after it, takes it back once the window has settled (`FoldFocus`), with its text. Find on
Page comes back the same way.

### Bottom bar

| | Safari | Kite |
|---|---|---|
| Back, tabs (round glass) | 48 pt | 48 pt |
| Pill | 48 pt high, 8 pt from the buttons | same |
| Distance from the sides and the bottom | the home indicator's safe area (34 pt), on all three sides | same (10 pt without a home indicator); at most 560 pt wide, centered (wide iPad windows) |
| Collapsed | 32 pt capsule of the host, 14 pt above the bottom edge | same, host at 78 % |
| Editing | field and a round Close, 8 pt from the sides, 8 pt above the keyboard | same; at most 640 pt wide |
| The Duo's outer display (sensor column down the right side) | pill 24 pt inside the main area, back and tabs in the column | same: pill 24 to 358, tabs at 394, back above it; collapsed host centered over the main area |
| Pill content | page menu (three left-aligned lines), host, reload | same; Reader is in the page menu (as in Safari), the lock is gone (Safari shows none), plain http pages get a small `lock.slash` |

Inline completion is drawn as a highlighted suffix after the typed text (no selection
handles); Delete removes the completion first, Return opens it, moving the caret accepts it.
The suggestions are plain rows on the backdrop (no cards), the row Return opens is
highlighted, and "On This Page" finds the typed text with the find navigator.

### Tab overview

Safari 26's: round search and "…" buttons at the top (cards scroll under them; search opens
into the field; "…" has Reopen Last Closed Tab, Arrange Tabs By Title / Website, Close All),
two columns 16 pt apart on a phone (more as the window widens: four on the Duo's inner display),
the top buttons 16 pt from the edge where no status bar sits above them (the Duo keeps it in a
side column), the current card kept in view and its picture retaken after a fold or rotation,
and at the bottom +, the Private / Tabs switch and Done as an accent check. Cards close
with their ✕ or a sideways swipe that follows the finger.

### Motion

Every transition is a critically damped spring (`UIView.animate(springDuration:bounce: 0)`
or `UISpringTimingParameters`), starts from what is on screen, and carries the finger's
speed when a finger ends it.

| Transition | Spring | Driven by |
|---|---|---|
| Bar collapses / expands, editing starts / ends | 0.36 s | scroll direction, tap |
| Bar rises with the keyboard | the keyboard's own curve and duration | keyboard |
| Bar goes down under a page's keyboard (a form field, Find on Page) and back; not with a hardware keyboard, whose form bar posts no keyboard notification | the keyboard's own curve and duration | keyboard |
| Swipe on the bar between tabs | follows the finger; settles in 0.34 s with its speed; a new swipe finishes a settling one at once | finger |
| Page into its card (overview) | follows the finger (the page's bottom edge stays under it), 0.44 s from where it is, with the finger's speed; or on its own from the tabs button | finger or tap |
| Card back into the page | 0.44 s | tap |
| Card swiped away / back | 0.26 s / 0.3 s with the finger's speed | finger |
| The other cards close ranks (a tab closed or added) | 0.3 s (the batch update inherits it) | store |
| Tabs button when a link opens a background tab | 0.4 s, bounce 0.3 (layer only) | store |

Only a snapshot moves in the zoom (frames of a clip view, no layout of the web view); the
live bars ride above it and fade out on the way in (gone by a third) and back in on the
way out, so neither end jumps. The page leaves the edges with the display's own corner
radius (`Design.pageCornerRadius`: UIScreen's `_displayCornerRadius`, 55 pt on an iPhone 15
Pro Max, 62 on a 17 Pro) and shrinks to the card's 18 pt, so it starts and lands exactly on
the screen's shape; the tab swipe rounds the page the same way. Reduce Motion: the overview cross-fades, the tabs button
doesn't pop. Haptics only where Safari has them: a tab closed, the overview snapping open
after a swipe.
