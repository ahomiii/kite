# Interface presets (layouts)

Kite has two UI presets, shown to the user as layouts: **Horizontal** (tabs across
the top) and **Vertical** (tabs in a sidebar) (`Interface` in `App/Preferences.swift`,
picked in View ▸ Interface, ⇧⌘U toggles, Settings ▸ Appearance or the welcome).
In the code they keep the names of the browsers they follow: Horizontal is `brave`
(`Interface.brave`, `UI/Brave`), Vertical is `arc` (`Interface.arc`, `UI/Arc`);
`Interface.title` is the shown name. The stored `interface` default and the agent
API use the raw values; `Interface(named:)` also accepts `horizontal` / `vertical`.
The Safari, Chrome and Firefox presets were removed; a stored, typed or
agent-supplied `safari` / `chrome` / `firefox` value maps to Brave, and a stored one
is rewritten to `brave` at launch (`Preferences.storedInterface`).

Rules every preset follows:

1. **Same features everywhere.** A preset changes the layout and look, never what
   the browser can do. Each feature below is reachable in every preset, in that
   browser's natural place (toolbar button, menu, context menu, shortcut), and every
   menu-bar command works in every preset.
2. **Same settings everywhere.** One settings implementation (`kite://settings`) with
   the same options in every preset, always shown in a browser tab; only its look
   follows the preset (Brave's settings, Arc's cards).
3. **No other browser's branding or services.** No Brave lion, Rewards, Wallet, VPN,
   Leo, Arc Max, Boosts, Google account, iCloud. Ad blocking works silently
   (no Shields button; a per-site switch in each preset's site menu); Kite's logo for other browsers' logos.
4. **Same data model.** All presets share `BrowserModel` (spaces, favorites, pinned,
   tabs, tab groups). Switching preset swaps only the `BrowserChrome` (see
   `UI/BrowserChrome.swift`), live, without touching tabs or web views.

## Feature checklist (each preset must expose all of these)

Tabs: new / close / reopen closed / duplicate / pin / mute / reorder by drag / drag
out into a new window / drag between windows / tab groups (create, name, color,
collapse, add/remove tabs, move group to new window, close group) / tab search /
hover preview. Tabs run across the top in Brave (Horizontal; there is no vertical
tabs option there) and down Arc's sidebar (Vertical).

Address bar: suggestions (history, bookmarks, open tabs, search), search keywords,
site info + permissions (incl. the per-site ad blocker switch, `SiteBlocking`; the
blocker has no toolbar button),
bookmark star, password key, reader mode, zoom indicator.

Pages and panels: bookmarks bar (favorites bar), side panel (bookmarks, reading list,
history), downloads, New Tab Page, find in page, private windows, profiles, split
view, Peek (link preview), command bar, spaces, ⌃Tab switcher, PiP, task manager,
reader mode, view source, Web Inspector, save page / PDF, passwords, import.

## Settings

`Resources/Pages/settings.html` is the only settings UI; `SettingsStore`
(`App/Settings.swift`) is the list of settings it reads and writes. Settings always
open as a **tab, in every preset** (there is no settings window, also not in Arc): one `kite://settings` tab per window, reused like Chrome's singleton tab.

- Menus and buttons (⌘, / app menu, Brave's ⋮ menu, the command bar,
  site-info links, Clear Browsing Data, Manage Profiles…)
  call `openSettings(section:)` →
  `Settings.open(section:from:)`: switch to the window's settings tab (showing the
  section, if one is given; without one it stays where it was), else open it in a
  new tab, or in the selected tab if that is a New Tab Page.
- kite://settings URLs (address bar, bookmarks, links in Kite's pages, the command
  line) go through `BrowserWindowController.open` / `AppDelegate.openExternal` →
  `Settings.open(_:newTab:from:)`: an open settings tab is reused, otherwise the URL
  loads where it was asked to. Sections: `kite://settings#privacy` or Chrome's
  sub-page form `kite://settings/privacy` (also typed as `chrome://` / `brave://`;
  settings.html maps Chrome's names such as `searchEngines`, `onStartup`,
  `importData`, `clearBrowserData`, case-insensitively).
- From a **private window** settings open in the most recent normal window (a new
  one if none), like Chrome: settings belong to the profile, not the private session.
  With **no window** open, ⌘, opens a window with the settings tab. Peek, popovers and
  panels belong to their browser window, so settings open there (Peek is closed).
- AI agents can't open or drive `kite://` pages; they read and change settings with
  `settings_get` / `settings_set` (same `SettingsStore`).

`InternalPages` serves every kite:// page with `<html data-ui="<preset>">` and updates
it live on `.interfaceDidChange` (an open settings tab restyles and re-lays out its
navigation without reloading); `kite.css` maps each preset to its colors and shapes,
and settings.html lays out its navigation per preset (`CATS`: Brave's left list,
Arc's icon tabs across the top). The interface picker (Appearance) shows two
drawn windows, Horizontal and Vertical. In a narrow tab Brave's list becomes a
drawer behind a menu button (Chromium below 980 px) and the top tabs scroll. A new
setting: add it to `SettingsStore.entries` and a control with `data-key` to
settings.html (`-KiteSettingsSelfTest YES` checks every control, the routing and the
narrow layout in every preset; add `-KiteSettingsShots <folder>` for screenshots).

## Where things live

`UI/Brave` Brave (Horizontal) · `UI/Arc` Arc (Vertical) · `UI/Shared` components both presets use ·
`BrowserWindowController.chromeType(for:)` maps a preset to its chrome.

## Shared features (UI/Shared)

The window controller runs these for every preset; a chrome needs no code for
them. They are created on first use (nothing is allocated until a split, Peek,
command bar or switcher opens) and use no timers.

| Feature | Where | How a chrome takes part (all optional, `BrowserChrome` defaults) |
|---|---|---|
| Split view (two panes) | `SplitView.swift`: `controller.splits` (`SplitManager`), shown in `WebContainerView` instead of the tab's web view | `sharedFeaturesDidChange(.split)` to redraw tab rows; `takeTabsForSplit()` for multi-selected tabs |
| Peek (link preview) | `Peek.swift`: links leaving a pinned tab's / favorite's site; `webContainer.overlay` | `sharedFeaturesDidChange(.peek)` |
| Command bar (⌘K) | `CommandBar.swift`: search, URLs, open tabs, history and Kite's commands | `commandBarAnchor(for:)` (Arc: its address pill), `willActivateTab(_:)` |
| Recent-tab switcher | `TabSwitcher.swift`: the five most recent tabs (MRU) | `willActivateTab(_:)` |
| Spaces | Menu bar + command bar (switch, new, rename, delete, move tab); tab strips show the current space's tabs | `presentSpaceEditor(for:) -> Bool` (Arc: its name and icon popover) |
| Look | `SharedStyle.neutral` follows light/dark | `var sharedStyle: SharedStyle` (Arc: white / graphite popovers on its neutral palette) |

## Motion

Every transition uses `UI/Shared/Motion.swift` (one vocabulary for all presets):
durations `micro` 0.08 s, `short` 0.12 s (exits), `medium` 0.18 s (overlays in),
`long` 0.2 s (page zooms, preset crossfade); ease-out in, ease-in out, critically
damped springs (no overshoot). Snappy first: the state changes at once and the
animation starts in the same frame; nothing waits for an animation. Only layer
properties animate (opacity, transform, background), never a web view's frame,
and nothing repeats when idle. Reduce Motion turns movement into fades. Debug:
`-KiteSlowAnimations 10` slows every Kite animation; `-KiteMotionSelfTest YES`
measures each transition (display-link frame probe, input → screen latency).

| Transition | How |
|---|---|
| Command bar, ⌃Tab switcher | scale 0.96 → 1 + fade in (switcher after 80 ms, so a quick tap never flashes it); fade out, gone from the controller at once |
| Peek | card rises 14 pt with a spring, buttons follow; sinks and fades out; Open as Tab zooms the card into the page over the dimmed opener |
| Split view | the new pane scales in; closing crossfades the page area |
| Find bar, link bubble | find bar drops 6 pt + fade; link bubble fades in 120 ms / out 200 ms (Chromium) |
| Side panel | fades in/out; the page takes its new width at once (sliding it would uncover the background) |
| Loading bar | Arc: fills, then fades |
| Preset switch | whole-window crossfade |
| Page fullscreen | instant: the live video goes straight to its final place on the whole screen (and back), no transition; the page catches up underneath. F toggles it on any site with a video (`Web/PageFullscreen.swift`, setting `videoFullscreenKey`) |
| Internal pages | `kite.css`: menus, dialogs, toasts pop in; button hovers ease 120 ms |

Auto-archive of idle unpinned tabs (`arcArchiveAfterHours`) runs in Arc only
(`Interface.autoArchivesTabs`): there unpinned tabs are the ephemeral "Today"
section by design, while tab-strip browsers never close tabs by themselves. It
runs on selection / window activation at most every 10 minutes, not on a timer.

The other differences between Arc and the tab-strip preset (Brave) are named in
`Interface` (UI/Shared/SharedStyle.swift: `insertsNewTabsFirst`,
`closingPinnedTabUnloads`, `closesWindowWithLastTab`, `newTabOpensCommandBar`,
`hasTabStrip`, `showsTabGroups`…).
Arc shows favorites instead of a bookmarks bar and is always vertical. Its
pinned tabs go in folders; its Today tabs take the same tab groups as Brave
(UI/Arc/ArcTabGroups.swift): a chip in the group color (caret, name, "+",
"⋯") over the group's tabs, indented along a rail in that color; collapse
animates like Brave's (200 ms ease-out, fades only with Reduce Motion), the
group menu both layouts share (`TabGroupMenu`; renaming happens in the header itself) and drags (into / out of a group, the
chip moves the whole group) work as in Brave. A group belongs to the space its
tabs are in: a tab moved to another space leaves its group. The side panel
opens in every preset (in Arc inside the page card).

## Tab dragging (UI/Shared/TabDrag.swift)

- **Tabs never drag the window.** The window server moves a window by its
  titlebar band on its own, and with `.fullSizeContentView` AppKit leaves
  content views under the titlebar out of that drag region (only `NSControl`s
  block it). `TitlebarDragRegion` makes Kite views that return
  `mouseDownCanMoveWindow == false`, and web views, block it in browser windows
  (AppKit's private `_opaqueRectForWindowMoveWhenInTitlebar`, as Chromium does).
  Empty strip / sidebar space calls `TitlebarDragRegion.dragWindow(with:in:)`
  (drag; double-click = the system's titlebar action).
- **Inside a list** each preset drags tabs itself (neighbors slide, the tab
  settles on drop): Brave's strips (pinned ↔ normal, tab groups by position,
  whole groups by the chip), Arc's sidebar (`NSDraggingSession`: favorites, pinned, folders,
  Today, spaces, split view). A tab let go over the middle half of another tab opens beside it in a
  split, or joins that tab's split (`SplitManager.show(_:with:)`); the outer quarters reorder.
- **Out of a list** `TabDragSession` takes over (its own mouse loop, so windows
  may move, hide or close meanwhile): Brave's tab or group becomes a window that
  follows the mouse and attaches to any other window's strip it enters (and can
  leave it again); a window's only tab (or
  whole-window group) drags the window and merges into another strip; emptied
  windows close when the mouse is released. Lists take part via `TabDragHost`.
  Arc: a sidebar tab released outside every window opens a new one there;
  dropped on another window's sidebar it moves there.
- Links dropped on a tab bar open there (on a tab: in that tab).
- `-KiteTabDragSelfTest YES` checks all of it with mouse events posted to Kite's
  own queue; `-KiteTabDragDiag YES` prints which views the window server would
  drag the window by; `-KiteTabDragDemo brave -KiteTabDragShots <dir>`
  renders the windows at each drag stage.

## Menu bar (every preset)

- **Kite**: Settings ⌘,, Passwords ⌥⌘A, Services, Hide ⌘H / ⌥⌘H, Warn Before
  Quitting (⌘Q) (hold ⌘Q to quit, or press it twice), Quit ⌘Q.
- **File**: New Tab ⌘T (Arc: command bar), New Window ⌘N, New Private Window ⇧⌘N,
  Reopen Closed Tab ⇧⌘T (with no tab to reopen: the last closed window), Open
  Location ⌘L (Arc: command bar), Open File… ⌘O, Command Bar ⌘K, Close Tab ⌘W,
  Close Other Tabs, Close Window ⇧⌘W, Save Page As, Export as PDF, Add Page to
  Reading List, Print ⌘P, Import.
- **Edit**: Undo ⌘Z / Redo ⇧⌘Z, then the standard items, Copy URL, Copy URL as Markdown,
  Find ⌘F, Find Next ⌘G, Find Previous ⇧⌘G, Use Selection for Find ⌘E, Jump to Selection ⌘J.
  Undo is the focused text field's or page input's when one has the focus; otherwise it
  undoes the window's last browser action, named in the menu ("Undo Close Tab", "Redo Move
  Tab"…): closing tabs (also Close Other Tabs, Clear, Close Group, auto-archive), moving,
  pinning, favorites, moving to a space or another window, groups (new, add, remove,
  rename, recolour, move, ungroup), Arc folders, mute, duplicate, ⇧⌘T, split view, spaces
  (new, edit, move, delete), bookmarks (add, edit, move, delete), reading list removal,
  closing a window. Closed tabs come back from their record (URL, title, back/forward
  list), never from a kept web view. 50 actions per window; private windows have their
  own; agents' actions are never on it (Model/BrowserUndo.swift).
- **View**: Interface ▸ Horizontal / Vertical (⇧⌘U), Toggle Sidebar (Arc), Show All Tabs ⇧⌘\
  (tab search), Show Side Panel ⇧⌘L, Show Reading List, Always
  Show Bookmarks Bar ⇧⌘B, Reload ⌘R, Force Reload, Stop ⌘.,
  Actual Size ⌘0, Zoom In ⌘+ (and ⌘=), Zoom Out ⌘−, Reader Mode, Picture in
  Picture, Developer ▸ (View Source ⌥⌘U, Developer Tools ⌥⌘I, Inspect Elements,
  JavaScript Console), Full Screen ⌃⌘F (macOS shows it as fn F; both work).
- **History**: Back ⌘[, Forward ⌘], Show Full History ⌘Y, Recently Closed ▸,
  Clear Browsing History, Clear Browsing Data ⇧⌘⌫.
- **Bookmarks**: Bookmark This Page, Bookmark All Tabs…, Bookmark Manager ⌥⌘B,
  Show Bookmarks, All Bookmarks ▸.
- **Profiles** ▸.
- **Tab**: Search Tabs ⇧⌘A, Show Recent Tabs, Pin Tab, Duplicate, Mute, Tab Group ▸,
  Next/Previous Tab (also ⇧⌘] / ⇧⌘[ and ⌃Page Down / ⌃Page Up everywhere), Add Split
  View ⌃⇧=, Close Split View ⌃⇧−, Open Peek as Tab (⌘O while a Peek is open), Close
  Peek, Next/Previous Space, Switch to Space ▸ ⌃1…⌃9, Move Tab to Space ▸,
  New/Rename/Delete Space, Clear Unpinned Tabs, Select Tab ⌘1…⌘8, last tab ⌘9 (Arc:
  favorites first).
- **Window**: Minimize ⌘M, Zoom, Downloads ⌥⌘L, Task Manager ⇧⎋, Bring All to Front.
- **Dock menu**: New Window, New Private Window (macOS adds the window list).

### Shortcuts that follow the preset's browser (`Shortcuts` in App/Shortcuts.swift)

Every key lives in one registry, `Shortcuts.all` in App/Shortcuts.swift (Kite's keys per layout).
Settings ▸ Keyboard shortcuts changes them; the user's keys are stored in the
`keyboardShortcuts` default and applied live to the menus and the window's own handlers.
The table below is Kite's own keys.

| Command | Horizontal (Brave) | Vertical (Arc) |
|---|---|---|
| Save Page As | ⌘S | — |
| Toggle Sidebar | — | ⌘S |
| Bookmark This Page / Pin Tab | ⌘D bookmark | ⌘D pin |
| Bookmark All Tabs | ⇧⌘D | — |
| Add to Reading List | ⌥⇧⌘D | ⌥⇧⌘D |
| Copy URL / as Markdown | ⇧⌘C / — | ⇧⌘C / ⌥⇧⌘C |
| Force Reload | ⇧⌘R | ⇧⌘R |
| Reader | ⌥⌘R | ⌥⌘R |
| Inspect Elements | ⌥⌘C | ⌥⌘C |
| JavaScript Console | ⌥⌘J | ⌥⌘J |
| Next / Previous Tab | ⌃⇥ / ⌃⇧⇥, ⌥⌘→ / ⌥⌘← | ⌥⌘↓ / ⌥⌘↑ |
| Recent-tab switcher | ⌃` | ⌃⇥ |
| Next / Previous Space | ⌃⌘→ / ⌃⌘← | ⌥⌘→ / ⌥⌘← (also ⌃⌘→/←) |
| Clear Unpinned Tabs | — | ⇧⌘K |
| Warn Before Quitting (hold ⌘Q) | option | option |

### How keystrokes reach the commands

- **The page first.** A focused page gets ⌘-shortcuts before the menu bar (like Safari
  and Chrome); WebKit hands back the ones it doesn't use. A page that handles one
  keeps it (Google Docs' ⌘K). **Reserved** commands never go to the page, so no page
  or editor can block them (Chromium's list): New Tab, New Window, New Private
  Window, Reopen Closed Tab, Close Tab, Close Window, Next/Previous Tab, Quit, and
  Stop while loading (`MenuKeys.reservedActions`, `BrowserWindow.performKeyEquivalent`).
- **Delayed keys** (after the page and text fields): Esc stops loading, ⌘← / ⌘→ go
  back / forward (in a text field they move the caret). Backspace never navigates.
  Space / ⇧Space / ⌘↑ / ⌘↓ scroll (WebKit).
- **Window-level keys** (`handleSharedKeyEquivalent`): ⌃⇧= / ⌃⇧−, ⌃` / ⌃⇧`, ⌃Tab in
  Arc, ⌃1…⌃9, ⌘O with a Peek open.
- **Non-US keyboard layouts** (`KeyLayoutFallback`, App/KeyboardShortcuts.swift):
  a keystroke that matches nothing is retried as the US key in the same place
  (Hungarian ⌘ő = ⌘[, ⌘ú = ⌘], ⇧⌘ű = ⇧⌘\, ⌃í = ⌃`; French ⌘& = ⌘1) and as the
  character ⌥ types (Hungarian ⌘⌥8 = ⌘[, German ⌘⌥5 = ⌘[); characters the layout
  types directly also work (Hungarian ⌘⇧3 = ⌘+, ⌘- = ⌘−). macOS's own key-equivalent
  remapping is turned off so the menus show and match the same keys on every layout.
- **No browser window in front** (nothing open, or Settings / Task Manager / Web
  Inspector key): ⌘T, ⌘L, ⌘K, ⌘O, ⌘Y, ⌥⌘L, ⌥⌘B run in the frontmost browser window
  or open one; ⇧⌘T reopens the last closed window; ⌘W closes the window in front.
- **Mouse**: buttons 4 / 5 go back / forward (on the page under the pointer);
  trackpad swipe back/forward and pinch zoom; ⌘-click and middle-click open a
  background tab, ⇧⌘-click a foreground tab, ⌥-click downloads.
- **Page fullscreen**: ⌘L, ⌘F, ⌘K leave it first (the browser's UI is under it).

Items that cannot apply are disabled (validated), never silently ignored.
`-KiteParitySelfTest YES` checks every preset (README ▸ Tests);
`-KiteShortcutSelfTest YES` presses every shortcut in every preset with the focus in
the page, a text field, an editor, a PDF, the address field, the find bar, the
command bar, a split pane, the Peek, page fullscreen, a private window, another
window and with no window, on Hungarian / German / French layouts, and checks that no
two commands share a key and that the chromes' own menus show only real shortcuts.
