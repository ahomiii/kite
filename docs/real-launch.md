# Real-launch test

Self-tests run with `-KiteBackground YES`: an accessory app (no menu bar, no Dock
icon), windows parked past the screen edge, a stand-in key window. That once hid
that no shortcut worked at all in a normal launch (the main menu was never
installed). `scripts/real-launch-test.sh` checks Kite the way a user starts it.

```sh
scripts/build-app.sh debug
scripts/real-launch-test.sh                 # both layouts (brave, arc), ~2 min
scripts/real-launch-test.sh --compare       # + the same probe in background mode, and the differences
scripts/real-launch-test.sh --full          # every shortcut section (text fields, find bar, Peek, split…), ~8 min
scripts/real-launch-test.sh --presets arc --keep   # one preset, keep data folders and logs
```

Each run is a **normal launch** (`open -g -n`, regular activation policy) on a fresh
`-KiteDataDir`, with `KITE_REAL_LAUNCH_PROBE=<phase>`; `App/RealLaunchProbe.swift`
(debug builds only) checks from inside Kite and prints `ok` / `FAIL` / `skip` lines.
Logs: `build/real-launch/<preset>-<phase>-<mode>.log`.

| Phase | What it checks |
|---|---|
| first | Regular app; the real menu bar (Kite, File … Help), 80+ keyed items, Window / Services / Help menus registered; the browser window on screen and in the Window menu; the welcome (first launch): opens, paints, on screen, centered on the browser window, asks to come forward, ⌘W closes it for good; every key of the preset's map (`menuBindings`), no clashes, chrome menus, validation; the shortcut self-test's page keys as real NSEvents through `NSApp.sendEvent` (⌘T, ⌘W, ⇧⌘T, ⌘N, ⇧⌘N, ⌘L, ⌘R, force reload, ⌘[ ⌘] ⌘← ⌘→, ⌘1…⌘9, next/previous tab keys, ⌘+ ⌘= ⌘− ⌘0, ⌘D, ⌘F ⌘E ⌘G ⌘J, ⌘. Esc, ⌘K, ⇧⌘L, ⇧⌘B, ⌘Y ⌥⌘L ⌥⌘B, ⌥⌘U, copy URL, reading list, ⇧⌘\\, ⌃\` / ⌃Tab quick tap, split, spaces); modal commands up to their menu item (⌘P ⌘O ⌘M ⌃⌘F ⌥⌘I ⇧⎋ ⇧⌘⌫ ⌥⌘A ⇧⌘A ⇧⌘U ⇧⌘W ⌘S…); ⌘, opens Settings as a tab and reuses it; ⌥⌘I opens and closes the Web Inspector; the window title follows the page; a plain F never reaches Enter Full Screen (fn F) and types in the address field; ⌃⌘F and fn F take the window into full screen; ⌘L, ⌘, ⌘R in a page that failed to load; F on a video fills the window and asks for macOS full screen; shortcuts in a page that failed to load; the Dock menu; page fullscreen keys; ⌘Q with and without Warn Before Quitting (stubbed); a non-browser window in front; no window open; then leaves two windows + a private one and quits with a real ⌘Q |
| second | Same folder: no welcome; both windows restored with their tabs, selected tab, frame, on screen and in the Window menu; the private window is not; no duplicate windows from AppKit's restoration; a link from another app (a GURL Apple event through Kite's registered handler) opens in the frontmost window, selected, and asks to come forward; a file opened with Kite; ⌘, in a restored window; Warn Before Quitting (Brave, Arc): one ⌘Q only warns; then the real hold-to-quit (⌘Q twice) |
| url | A cold launch by `open -a Kite.app <url>` (LaunchServices): the page opens, in one window, with no extra empty tab, selected |

Every phase also checks that Kite never became active or frontmost (the script
watches the frontmost app's pid all along), that ⌘Q really ends the process, and that
the user's clipboard and find text were not touched.

### What the probe can't do (needs the owner)

Kite must not take the user's focus or screen, so during the probe:

- **Keystrokes use a stand-in key window** (`KiteApplication.testKeyWindow`): an app that
  isn't active has no key window. The menu bar, the window's `performKeyEquivalent`, the
  responders and the page are all real; AppKit's own routing with a real key window is not.
- **`NSApp.activate()` is counted, not done** (`KiteApplication.activate`), and so are
  **macOS full screen** (`BrowserWindow.toggleFullScreen`) and the **Hold ⌘Q notice**.
  The real full-screen transition (FastFullScreen) needs a person.
- **Kite's windows are behind the user's apps** (occluded): AppKit runs no window
  animations there and WebKit treats pages as hidden. Animation checks are skipped
  (`skip … (needs the owner)`, e.g. the welcome's fade-in); the welcome's web view
  ignores occlusion, as in background tests.
- Real mouse drags (tab drag, tear-off), the trackpad, the real ⌃ key held down for the
  switcher HUD, NSAlert / NSOpenPanel / print sheets, the default-browser prompt.
- Opening a URL into an **already running** Kite through LaunchServices
  (`open -a build/Kite.app <url>`): the debug build shares the installed Kite's bundle
  id, so the event could reach the user's Kite; the probe dispatches the same Apple
  event in-process instead.

## Background mode vs a normal launch (code)

Every place the code differs with `-KiteBackground YES` (`AppDelegate.isTestBackground`,
`isBackground` = background or headless, `KiteApplication.testKeyWindow`), and whether it
can hide a bug. "Covered" = the real-launch test now checks the normal path.

| Where | Background mode | Can hide | Real-launch test |
|---|---|---|---|
| `main.swift`, `applicationWillFinishLaunching` | accessory policy: no menu bar, no Dock icon | menu bar never installed (shipped once), app / Window / Dock menus | covered |
| `KiteApplication.testKeyWindow` (DEBUG) | keystrokes routed as if the window were key; `keyWindow` / `mainWindow` overridden for menu validation | AppKit's own key routing, `isKeyWindow` / `NSApp.isActive` logic; NSEvent.keyEvent letters match fn-only menu items (found: plain F reached fn F Enter Full Screen in tests only) | partly: no key window without activation (needs the owner); a plain F is checked through AppKit's own path |
| `AppDelegate.openWindow`, `BrowserWindow.constrainFrameRect` | windows 1 pt past the right screen edge, `orderBack`, no `showWindow`, frames not constrained | window placement, frame restore, the `showWindow` path (web view created on show), Window menu entries | covered (frames, on screen, Window menu) |
| `AppDelegate.openExternal`, `applicationShouldHandleReopen`, `Profiles`, `Onboarding.present`, `Settings.open`, `InternalPages.browserWindow`, `ShortcutCommands.browser` | no `NSApp.activate()`, no `makeKeyAndOrderFront` | which window gets a link while Kite is inactive (found: the newest, not the frontmost) | covered (activation counted, frontmost window) |
| `Onboarding` (`shouldShowAtLaunch`, `present`, `finish`, `ignoreOcclusion`) | not shown unless `-KiteOnboarding YES`; off-screen, no fade, no activation | fade-in, centering, first-run rule | covered except the fade (needs the owner) |
| `TabSwitcher` | a quick ⌃Tab / ⌃\` tap doesn't commit; resign-active / resign-key don't commit | the quick-tap path | covered (tap switches to the last tab) |
| `TabDrag`, `BraveTearOff`, `BraveTabGroups` | synthetic mouse loop, windows never ordered front | real drag loop (`NSEvent.mouseLocation`, pressed buttons) | needs the owner |
| `SharedFeatures` delete / rename space | NSAlert skipped (deletes at once / no prompt) | the alert flows | needs the owner |
| `PanelKit` (Brave panels), `HoverCard` | no clamping to the screen, never key, no global click-outside monitor | panels off-screen at edges, focus in panels, click outside to dismiss | needs the owner |
| `TaskManager` | parked off-screen, samples while occluded | nothing important | n/a |
| `QuitConfirmation.showNotice` | no Hold ⌘Q notice | the notice | counted |
| `PageFullscreen.enter` / `leave` | never takes the window into macOS full screen | FastFullScreen, Space switch, exit-after-enter races | request counted; transition needs the owner |
| `ShortcutCommands.clipboard` / find pasteboard | private pasteboards | (none: also private during the probe) | n/a |
| `PasswordManager` (test store, no Touch ID), `ImportReaders.keychainForbidden`, `FeatureBridge.isTestRun` | no Keychain, no LocalAuthentication, no default-browser change | system prompts | not run (system-changing) |
| `BraveDemo`, `ArcDesignShot` | only exist in background mode | nothing | n/a |
| `AgentHeadless` (`isHidden`, `actsAsKey`, `isHiddenWindow`) | headless agents only | covered by `scripts/agent-test.sh` | n/a |
| Session save / restore | self-tests run with `-restoreSession NO` and never quit-and-relaunch | quitting with several windows kept only one (found) | covered |
