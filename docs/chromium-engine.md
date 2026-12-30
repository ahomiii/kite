# Chromium engine (optional, downloaded)

Kite ships as a WebKit browser. Settings ▸ Browser engine downloads a Chromium engine and lets the user pick:

| Mode | Pages open in |
|---|---|
| **WebKit** (default) | WebKit. Chromium is never loaded, even when installed. |
| **Automatic** | Chromium, except protected streaming (`EngineMode.streamingSites`: Netflix, Disney+, Prime Video, Apple TV+, Max, Spotify …) and sites the user put on WebKit. |
| **Chromium** | Chromium, except sites the user put on WebKit. |

Per-site choices (a tab's menu, Settings) override the mode (`EngineMode.siteRules`). Kite's own pages
(kite:, file:, data:) always stay on WebKit. Changing the mode takes effect at the next launch: Chromium owns
the app's run loop, so it has to start before anything else.

## The engine

The engine is **ArdiaCore**, Ardia's Chromium (github.com/ardia-browser/ardia: Chromium + Helium's patches +
Ardia's, GPL-3.0 as distributed; Ardia's own code Apache-2.0). Kite takes it from Ardia's **stable** macOS
release (`Ardia-<version>.zip`, not a nightly) and uses only two parts of it:

- `Contents/Frameworks/Chromium Framework.framework`: the engine, signed by Ardia (team `U5L5T3NGVV`),
- `Contents/Resources/Extensions/ublock`: Ardia's patched uBlock Origin, which runs Kite's filter lists in
  Chromium tabs.

Nothing of it is in Kite's DMG. Because Kite loads Ardia's GPL engine into its own process, Kite itself is
GPL-3.0 (LICENSE).

### Files

See `Engine/EngineStore.swift`. Each Kite profile has its own Chromium user-data directory
(`AppPaths.support/Chromium`). The engine itself is shared by all profiles.

### Install and updates (`EngineInstaller`, `EngineUpdater`)

1. Find the newest **stable** Ardia release (`EngineRelease`: GitHub `releases/latest`; a draft, a prerelease,
   a `…-nightly.N` or an `engine-*` tag is refused) with the Mac zip for this process's architecture
   (`Ardia-<version>.zip`, Intel `Ardia-<version>-x86_64.zip`), downloaded only from
   `github.com/ardia-browser/ardia/releases/download/…`.
2. Download it into `Engine/staging/<version>/` (URLSession, with progress; a cancelled or failed download keeps
   its resume data and continues there next time) and check its SHA-256 against GitHub's asset digest.
3. Unpack only the framework and uBlock Origin (`unzip` with path filters, without the AppleDouble `._*`
   entries a `ditto` zip carries), then verify the framework (`EngineVerifier.verifyFramework`:
   `SecStaticCodeCheckValidity`, strict, every nested helper app, requirement "Apple-issued Developer ID
   Application certificate of team `U5L5T3NGVV`"). A zip without the framework, or a framework re-signed by
   anyone else (ad hoc included), is refused. uBlock Origin isn't code-signed: the zip's SHA-256 covers it.
4. Probe it in a child process (`Kite --kite-engine-probe <framework>`, `EngineProbe`): dlopen,
   `ArdiaCore.missingRequirements()` must be empty (exit 0; 2: can't load; 3: methods missing). A failing engine
   is deleted, never activated.
5. Write `engine.json` (version, source URL, zip SHA-256, Chromium version from the framework's Info.plist,
   date), move the folder to `versions/<version>/`, write `active.json`. A running Chromium Kite keeps its
   engine; the new one is used from the next launch. The previous version is kept until the new one has
   started once (`EngineStore.confirmLaunched`), so `EngineStore.rollBack()` can go back to it.

The updater (`EngineUpdater`) runs only while an engine is installed and only in the default profile's
process: a check ~30 s after launch (if the last one was over an hour ago), then every 6 hours. It never
downloads in Low Power Mode or on a constrained or expensive network (Low Data Mode, a hotspot), the same rule
as preloading; its download also refuses such networks if the Mac switches mid-way. Failed checks back off
(30 min doubling to a day). "Check for updates" in Settings is the user's and runs on any network.

Settings ▸ Browser engine (its own category in settings.html; a typed `kite://engine` opens it) has the three
modes, the install with the installer's real progress (download percent and size from URLSession, then
Verifying with the bytes hashed, Unpacking with the files unzip wrote, then the signature check, the probe and
Installing as steps), Cancel, errors in place with Try again, the installed version, Check for updates, Remove,
the per-site list and the built-in streaming list, and Relaunch Kite when the chosen mode differs from the
running one. Every installer or mode change reaches open settings pages as a `kite:engine` event
(`EnginePage.broadcast`), so progress keeps moving in any settings tab, also one opened mid-download. Picking Automatic or
Chromium without the engine starts the install, and the mode switches when it succeeds. Removing the engine
deletes every version and `active.json`, switches to WebKit and takes the clone out of the bundle (at the next
launch when Chromium is running from it); the Chromium profile data stays. Every `engine.*` command is refused
in a tab an agent drove.

### Loading (`ChromiumRuntime`, `EngineBundle`, main.swift)

Chromium's helpers (GPU, renderer, network) are sandboxed to the app bundle: the framework must physically be
in `Kite.app/Contents/Frameworks` (a symlink fails the sandbox; measured). At launch `EngineBundle` clones the
active version there (APFS `clonefile`, ~0.1 s, no disk used) when it isn't already, and removes it before
Sparkle installs an update and when the engine is removed. Kite's own code signature stays valid (the main
executable is untouched); the bundle's resource seal no longer matches while the engine is in it.
Hardened runtime: Kite carries `com.apple.security.cs.disable-library-validation` to load Ardia's signed
framework. Because that would also let an ad hoc-signed library into Kite, `EngineBundle.prepareForLaunch()`
checks the copy it returns against Ardia's requirement before every load (`EngineVerifier.verifyForLaunch`:
the signed code directory only, ~5 ms; the kernel checks each page against it as it loads) and returns nil,
taking the copy out, when it fails. Load only what `prepareForLaunch()` returned.

`main.swift` calls `ChromiumBoot.runChildIfNeeded()` first (a Chromium helper started from Kite's executable
runs Chromium only) and `ChromiumBoot.runIfNeeded()` before AppKit starts. When the mode needs Chromium
(`-KiteEngineMode` for tests, else Settings) and `EngineBundle.prepareForLaunch()` returns a verified copy, it
loads the framework, checks `ArdiaCore.missingRequirements()`, and calls
`+[ArdiaCoreEngine runWithArgc:argv:delegate:]`, which runs Chromium's `ChromeMain` and with it the app: `NSApp`
is Chromium's `BrowserCrApplication`. Kite's `KiteApplication` behaviour (event routing, the activation gate,
quitting through Kite's delegate, then `engine.quit`) is installed on it (`KiteApplicationHooks`). At
`engineDidStart` Kite sets its `AppDelegate`, calls `applicationWillFinishLaunching` itself (AppKit sent it
before), and `applicationDidFinishLaunching` too when AppKit finished launching before the engine started (it
can, either order happens). AppKit's window restoration is off (`ApplePersistenceIgnoreState`): after a crash
it would ask with a modal prompt before the engine starts. `ChromiumBlocker` and `ChromiumBridge` start before
the first tab can load. A launch that never reaches `engineDidStart` counts as failed; after two in a row Kite
rolls back to the previous engine version (`EngineStore.rollBack`) or, with none, opens with WebKit and
Settings ▸ Browser engine says why. Chromium's switches are in `ChromiumBoot.arguments()` (Ardia's `launch.rs` set, a
512 MB disk cache, `--use-mock-keychain`: cookies are stored like WebKit's, not in an Ardia keychain item).

## Tabs

A Chromium tab is a `ChromiumWebView`: a `KiteWebView` (so a `WKWebView`) whose WebKit page never loads and
that shows the Chromium tab's page view instead. It answers the WKWebView API Kite uses (`url`, `title`,
`isLoading`, `estimatedProgress`, `canGoBack`, `load`, `goBack`, `reload`, `evaluateJavaScript`,
`callAsyncJavaScript` (overriding the `__`-prefixed Objective-C methods the Swift API calls), `takeSnapshot`
(the compositor's frame, else DevTools `Page.captureScreenshot`), `pageZoom`, `find`, `interactionState`, KVO
on all of them) from the Chromium tab, and calls `TabWebDelegate` as WebKit would (provisional start, commit,
finish, failures with Chromium's net errors mapped to NSURLError codes, `webViewDidClose`, renderer gone).
`devTools(_:_:)` makes any DevTools protocol call on the tab. So Tab, the window, split view, Peek, the little
window, sleeping tabs and most features work unchanged; code that must differ checks `webView.isChromium`.

`Tab.makeWebView` picks the engine (`Tab.preferredEngine`, `EngineMode.engine(for:)`); its configuration comes
from `WebEngine.makeChromiumConfiguration` (the same handlers, no WebKit content blocking). Every Chromium tab
belongs to one hidden engine window per profile (`ChromiumRuntime.tabsWindow(isPrivate:)`; Kite's own
`openTab` calls are wrapped in `openingOwnTab` so the window delegate doesn't treat them as page popups), plus
`ChromiumRuntime.hiddenWindow` for extension pages; its page view is moved into Kite's window. Popups and
target=_blank links a page opens arrive through `ChromiumWindowDelegate` and become Kite tabs next to their
opener. Private windows' tabs use the engine's off-the-record profile.

The tab the user sees is its engine window's **active tab** (`ChromiumWebView.activateInEngine`, called when its
view goes into a window and when it takes focus, and for the selected tab of a Kite window that becomes key).
Chromium only lets the active tab of its tab strip show a JavaScript dialog (alert/confirm/prompt from any other
tab are cancelled unseen: confirm returned false), open a file chooser or go fullscreen; before this was done
every Kite Chromium tab was a background tab and all three silently failed. Chromium anchors the active tab's own
dialogs, sheets and bubbles to the engine window, so that window follows the page (`ChromiumRuntime.noteFront`):
a transparent child window of the Kite window exactly over the page that never takes the mouse. It stays
attached across tab switches in one window (detaching and re-adding a child window costs a switch ~15 ms).

When a tab is shown, Kite reattaches and sizes the current native view, tells Chromium the page is visible
and resumes any pending restore. Keyboard focus goes to the renderer inside the page. For the page-colored
margins, snapshots use the requested strip of the page, converting view points to device pixels before scaling.

`RemoteCoreAnimationAPI` stays disabled: Chromium presents its GPU-backed IOSurface in Kite's layer tree. With the
default remote layer, 10 of 102 switches between newly opened tabs left the window white for good while Chromium's
own frame was right. With it disabled, 0 of 327 did (Dec 21, off-screen window captures, Horizontal layout). The
price is CPU during video: about 24 % instead of 17 % of a core for a 1080p60 clip on an M1 Pro. Switching among
tabs that were already shown doesn't reproduce it, so test with newly opened ones before enabling it again.

Other behavior shared with WebKit

- **Fullscreen.** A site's own F handler gets the first chance. For an unclaimed F outside a text field, the
  focused frame uses the key's activation to request fullscreen on the video, player with controls or eligible
  embedded player. `PageFullscreen.chromiumFullscreenChanged` moves the page into Kite's fullscreen window.
  F and Esc restore the page to the original browser window.
- **History menus.** Both toolbars use the tab's own engine and navigate by entry, including repeated URLs.
- **Link shortcuts.** Shift-click opens Peek, Command-Option-click opens a little window and Option-click
  opens a split. With the split setting off or all four panes occupied, Chromium handles Option-click as a
  download. Only a trusted link click that the site left unhandled can invoke these actions.
- **Reader mode.** The reader page replaces the article's document in place (`ReaderMode.enterInPlace`): a `data:`
  page would have another address and none of Kite's scripts. Its styles are a constructed sheet, which a site's
  CSP can't refuse, and the site's timers are stopped. Exit and Back reload the article.
- **Kite's "page crashed" page** is a `data:` document reported, saved and reloaded under the address it is for.
- **Find** (⌘F, ⌘G): Chromium's `find`/`stopFinding`, with the match count in Kite's find bar.
- **Print** (⌘P, Save as PDF): Chromium's `pdfData` printed through a `PDFDocument` (before: a blank WebKit page).
  A page's own `window.print()` opens Chromium's print preview.
- **Force dark mode**: the engine's own (`ac_adaptive_dark_set`, `WebsiteDarkMode.applyToChromium`), for every tab at
  once and without a reload. `AutoDarkModeSVGSizeThreshold` is off so that black SVG logos turn light at any size; large SVG
  drawings are recolored with them.
  `website-dark-chromium.js` mends what the engine leaves: pages and blocks that ask for `color-scheme: only light`
  are darkened too, gradients no bigger than an icon (white fades) get dark stops, and dark text on a strong light color
  or a light picture keeps out of it, since the engine would turn only the text light. Main frame only.
- **Favicons** from `<link rel=icon>`: isolated-world calls return their values as WebKit's do.
- **Context menus**: Chromium's menu (Open Link in New Tab/New Window/Split View land in Kite as tabs) plus
  Kite's page items (`tab:contextMenuItemsForPage:`: Reader Mode, Add Page to Reading List). Its Open Link in
  Incognito Window still opens a Chromium window of the engine's own (the engine never inserts that tab into a
  window Kite hosts; the item can only be removed in ArdiaCore).
- **Developer tools** (Inspect, ⌥⌘I, ⌥⌘C, ⌥⌘J): Chromium's DevTools in a window of their own
  (`ChromiumDevTools`); closing the window closes them.
- **Engine switching** loads the new site (the old page used to wake up instead: `ChromiumSleep.forget`).

Run `scripts/chromium-test.sh -KiteChromiumParitySelfTest auto -interface arc -arcSidebarColor page` to check
tab pixels after rapid switches, edge colors, dialogs, popups, file selection, fullscreen, find, zoom, favicon,
printing, menus, permissions, developer tools, renderer crashes, sleep and engine changes. The test uses Kite's
off-screen key-window support to exercise Chromium's fullscreen grant with AppKit key events. The script sets
`-KiteChromiumHostMenus YES` so Kite can exercise menus off screen. Use the same script with
`-KiteModifierClickSelfTest YES` and `-KiteSplitSelfTest YES -interface arc` in separate runs for link shortcuts.

Engine switching: when a tab goes to a site the other engine shows (Automatic's streaming sites, a site rule, a
link out of a kite:// page in Chromium mode), `Tab.switchEngine` replaces its web view with one on the right
engine and loads the site there; Back and Forward start over. WebKit tabs decide in the navigation policy;
Chromium has no policy hook, so a Chromium tab moves as soon as its new address is known.

Session state: a Chromium tab's history is saved in Kite's session file as `ChromiumTabState` ("KCS1" + JSON of
the entries and the current index) and restored with the engine's own format (a `base::Pickle` of
`SerializedNavigationEntry`s, `restoreTab:`), so Back and Forward survive a relaunch. A tab saved by the other
engine opens its current page without the history.

### Scripts and messages

Kite's page scripts (WKUserScript) and message handlers keep working on Chromium (`ChromiumScripts`,
`ChromiumBridge`):
- Page-world scripts are joined into the engine's page script (one for the whole engine, main world, document
  start, every web frame), each in a closure where `webkit.messageHandlers` is rewritten to a private proxy:
  pages can't reach Kite's message channel. Messages arrive as `tab:didReceivePageMessage:`; replies go back with
  `callFrame(…"kite.reply"…)`.
- Isolated-world scripts become content scripts of a generated MV2 component extension, `kite-bridge` (fixed
  key, `<support>/Chromium Extensions/kite-bridge`), with a `window.webkit.messageHandlers` shim in the
  extension's isolated world. Its hidden extension page (`bridge.html`) relays messages to Kite (a long-polled
  `kiteNext()`) and runs Kite's isolated-world calls with `chrome.tabs.executeScript` in the right frame.
- Kite → page calls: the page world through DevTools `Runtime.evaluate` (not subject to the page's CSP),
  isolated worlds through the bridge. Scripts added to a tab's controller after the engine-wide set was built
  run at each commit (`ChromiumWebView.runLateScripts`). The two link scripts run at document end according
  to the tab's mode and privacy. Each frame gets its current link actions and F shortcut setting, including
  frames added later or restored from cache. Switching Performance or the F shortcut updates open tabs in place.
  Reloading the component extension for those changes would disconnect listeners in open pages.
- A handler receives Chromium messages only if it also conforms to `PageMessageReceiver` (WKScriptMessage and
  WKFrameInfo can't be made outside WebKit): `PageMessage` carries the name, body, world, main-frame flag,
  origin and frame (`PageFrame.chromium`). The set is rebuilt when settings change (preferencesDidChange).

Self-test: `scripts/chromium-test.sh -KiteChromiumSelfTest auto` (loads, titles, both worlds, messages,
history, session restore, snapshots, engine switching, private tabs).

### Engine services (`ArdiaServices`)

Besides its Objective-C classes the engine exports C service calls, `ac_<name>(profile_dir, args_json, reply, context)`
(Ardia's `chrome/browser/ardia/public/ac_engine.h`): `profile_dir` is `ACProfile.path`, arguments and answer are JSON,
the answer comes once on the main thread (`{"error": …}` throws). The framework is loaded `RTLD_LOCAL`, so
`ArdiaServices` finds them with `dlsym` on the framework's own handle. Events of every service (`downloads.changed`,
history, bookmarks …) go to one global sink, `ac_engine_set_event_sink`: Kite owns it in `ArdiaServices` and hands
each topic to `ArdiaServices.subscribe(prefix, handler)`. Never set the sink anywhere else (it would take every other
feature's events away).

## Downloads

Chromium downloads every file a Chromium tab asks for itself (links, Content-Disposition answers, `<a download>`,
blob: and data: URLs, ⌥-click, its context menu), with the tab's own cookies and network stack, and Kite lists and
controls it like a WebKit download (`ChromiumDownloads`, `Engine/ChromiumDownloads.swift`):

- **Settings.** At start (`ChromiumBoot.engineDidStart` → `ChromiumDownloads.start`) Kite sets the profile's download
  settings (`ac_downloads_set_settings`): never ask, and write into a hidden staging folder
  (`AppPaths.support/Chromium Downloads`), so a half-written file never shows in the user's folder. The first
  `ac_downloads_list` starts the engine's download watch; downloads an earlier run left in Chromium's list are
  cancelled or removed (Kite's list isn't kept between launches), and the staging folder is emptied.
- **The list.** Each `downloads.changed` event (id, url, filename, staged path, state, paused, received/total, error,
  dangerous, offTheRecord) updates a `DownloadManager.Item` whose `chromium` handle holds Chromium's id. The download
  bubble, the Arc card, kite://downloads, agents' `list_downloads`/`manage_download` read it as any other item.
  `DownloadManager.pause/resume/cancel/remove/canResume/willTerminate` call `ac_downloads_command` (pause, resume,
  cancel; a private download is found through the normal profile). An interrupted download Chromium can continue
  (network, server) shows Resume (`resumeData` is a marker for it). A file Chromium calls dangerous is kept
  (`keep`): WebKit tabs never hold one, and the file is quarantined either way.
- **The end.** When Chromium reports it finished, Kite moves the file to Kite's download folder of when it started
  (Kite's numbering, "name 2.ext") or where the user chose, quarantines it as Kite's (`DownloadManager.finishFile`),
  posts the Dock bounce, and takes it off Chromium's list (`remove`, also its history).
- **Ask where to save.** Kite's own save panel, on the starting window, once Chromium knows the file's name; the
  transfer goes on meanwhile and the move waits for the answer. Cancel cancels the download.
- **Who started it.** `tab:navigationBecameDownload:` tells which tab a navigation download came from (its window
  for sheets, a preloaded page's download is dropped, a blank popup tab that only downloaded closes). Others (blob,
  `<a download>`) belong to the front window of their kind. An agent's `download` tool on a Chromium tab asks the
  bridge extension (`downloads` permission) for `chrome.downloads.download` (a private tab: a link click in its page),
  so the file comes with the profile's cookies and never asks where to save.
- **Chromium's own UI never shows**: the engine has no download bubble or shelf. Its "download multiple files" limit
  (a page's second download without a click) asks through Kite's permission sheet.

## Video downloads

The video downloader works the same in Chromium tabs. Its page-world capture (`VideoSniffer`) runs in every frame
through the engine's page script, its isolated-world scripts are the bridge extension's content scripts, and its
handler (`kiteVideoReady`) takes Chromium messages (`PageMessageReceiver`). Subframes (cross-site players included)
come from the bridge (`ChromiumBridge.subframes`, `chrome.webNavigation.getAllFrames`); Kite's isolated world in such a
frame asks the frame's capture with a reply event whose detail is a string (an object detail doesn't cross worlds).
yt-dlp and Kite's native downloader get the tab's cookies from the Chromium profile through DevTools
(`Network.getAllCookies`, `VideoTransfer.pageCookies`, HttpOnly ones included) and send Chromium's User-Agent for
pages of Chromium tabs. A blob player inside a subframe isn't offered on Chromium (Kite's blob reader runs in the main
frame). YouTube stays refused in the public app (`VideoPolicy`).

## Sound and picture in picture

`tabDidChangeAudio:` → `ChromiumWebView.onAudioChanged` → `Tab.isAudible` (the tab's speaker, sleeping protection;
`WebKitPrivate.isPlayingAudio` answers `isAudible` for Chromium tabs). Muting uses the tab's `muted`. Chromium reports a
muted tab as silent. `tab:didChangePictureInPicture:` → `Tab.isInPictureInPicture`. Picture in picture (menu, context
menu, agents' `picture_in_picture`) uses the engine's `enterPictureInPictureForClickAt:` / `exitPictureInPicture`
(Chromium has no `webkitSetPresentationMode`).

## Ad blocking

Chromium tabs are blocked by uBlock Origin (Ardia's build, a component extension) running **Kite's** filter
lists, Kite's own rules (`local-rules.txt`) and Kite's per-site shields, driven from `ChromiumBlocker`.

`ChromiumBlocker` (`Engine/ChromiumBlocker.swift`, the JavaScript in `Engine/ChromiumBlockerScript.swift`, ported
from Ardia's `content_blocker/scripts.rs`, Apache-2.0):

- **Start.** At engine start it holds the profile's page loads (`holdNavigationsUntilRulesetsOf:`, the engine
  lets them go after 10 s at most; with everything off only when uBlock Origin wasn't left off,
  `ChromiumBlocker.appliedOff`, since it keeps its own state across launches), loads `Extensions/ublock` of the
  active engine as a component extension (id `blockjmkbacgjkknlgpkjjiijinjdanf`, from the manifest's key) and,
  once BlockerKit has started, configures it in uBlock Origin's own page (`chrome-extension://<id>/blank.html` in
  a hidden tab, closed after 30 s idle), then releases the hold. Measured: fresh profile 3.4–4.1 s (uBlock Origin's first start plus downloading the
  lists it doesn't ship), later launches 1.2 s with nothing to change (the call itself takes ~7 ms).
- **Lists** = BlockerKit's (`ExternalBlocking.filterLists`): uBlock Origin's own copies where it ships one
  (`ChromiumBlocker.stockLists`: AdGuard Base = `easylist` + `adguard-generic`, EasyPrivacy, the uBlock filters,
  Peter Lowe's, Hufilter `HUN-0`, EasyList Cookie `fanboy-cookiemonster`), the rest imported by URL (Brave First
  Party; AdGuard's CNAME list with its setting). uBlock Origin's other defaults (URLhaus, Helium's) are off.
- **User filters** (trusted, so the cookie refusals can click; Kite owns them and rewrites them): Kite's
  `local-rules.txt` in uBlock Origin's syntax, uBlock Origin's cookie list filtered to refusals only
  (`CookieRejectFilter`, from BlockerKit's download or Kite's own), and with "Remove tracking from links"
  `$doc,removeparam=` for QueryFilter's parameters (every page load, not only cross-site ones) and Brave's
  debounce rules as `$doc,urlskip=` (178 filters; templates and de-AMP rules left out).
- **Per-site switch** = uBlock Origin's trusted sites (the sites off in normal windows, "Visit anyway" ones
  included). Both ways: a site trusted or untrusted in uBlock Origin itself since the last sync is copied to
  Kite's switch. `SiteBlocking.set` waits for the sync before reloading the tab. Private windows' session-only
  choices can't be mapped (one uBlock Origin serves both profiles, `incognito: spanning`): private Chromium tabs
  follow the normal windows' switch.
- **Ad blocking off**: the trusted-site directive `/^(?:kite-blocking-off|)/` (matches every page) and no
  auto-update; lists are kept for turning it on again. Off with "Remove tracking from links" on: only the
  user filters (the tracking rules) stay selected.
- **Updates**: uBlock Origin updates its own lists (auto-update on, checked hourly: `autoUpdatePeriod` 1 h, the
  first check 10 min after launch in Ardia's build); a BlockerKit update (`onRulesChanged`) refreshes the cookie
  refusals. Settings that matter (`adBlocking`, `blockCookieBanners`, `stripTrackingParameters`,
  `blockCloakedTrackers`) apply at once.
- **Counter**: the tab layer forwards `tab:didBlockRequests:lastURL:` to
  `ChromiumBlocker.shared.noteBlocked(tabCount:url:for:)` → `ContentBlocker.noteBlockedRequests(_:in:)` (the tab's
  badge through `onBlockedCountChanged`, the session and lifetime totals).
- **Tests**: `ChromiumBlockerSelfTest` (`scripts/chromium-test.sh -KiteChromiumBlockerSelfTest YES`: lists, the
  test page blocked, site switch, ad blocking and link tracking off and on again; a profile left off starts off;
  `-KiteChromiumBlockerStopWhileOff YES` kills Kite while off, for a second `--keep` run on the same folder;
  `-KiteChromiumBlockerDump <file>` writes what uBlock Origin gets, in any mode), and
  `scripts/chromium-blocker-check/run.sh [engine dir | Ardia.app]`: the real engine and uBlock Origin in a tiny
  headless host, fed Kite's dump (hold, lists, user filters parse, ads blocked, parameters removed, redirector
  skipped, site switch, ad blocking off, a change made in uBlock Origin reported back).

## Agents

Every agent tool works on Chromium tabs (`Agent/ChromiumAgent.swift`). An agent's tab gets a persistent DevTools
session through `chrome.debugger` in Kite's bridge extension (`ChromiumBridge`, the "debugger" permission,
`kiteDebug` in bridge.js): the engine's own DevTools caller detaches when idle and can't attach to a busy page.
`AgentHooks.markControlled` attaches it; it is detached from the user's tabs when every agent session has ended
(the agent's own tabs keep it until they close). Events the agent needs (dialogs, frame navigations, child
targets, the log binding, crashes) come back through the bridge's event queue; others are never forwarded.

- **Page library** runs in a DevTools isolated world named `KiteAgent` (`Page.createIsolatedWorld`), apart from
  the bridge world that holds Kite's password manager and feature marks, so `evaluate_js` and page scripts can't
  touch them. `evaluate_js` runs in the page world and refuses DOM nodes, windows and promises it can't copy.
- **Cross-origin iframes** are out-of-process frames: child sessions through `Target.setAutoAttach` (flatten);
  their offset comes from `DOM.getFrameOwner` + `DOM.getBoxModel`. Refs look like `f2e5` as in WebKit.
- **Input** is real browser input (`Input.dispatchMouseEvent`, `dispatchKeyEvent` with editing `commands` for
  ⌘ shortcuts, `insertText`), sent in order without waiting for each ack, because a dialog opened by a handler
  holds it.
- **Dialogs**: the engine has no JavaScript-dialog delegate, so `Page.javascriptDialogOpening` goes to
  `AgentHooks.runDialog` and is answered with `Page.handleJavaScriptDialog`. `beforeunload` prompts are asked
  like a `confirm` (WebKit leaves the page without asking).
- **Console and network logs**: the logs script is added with `Page.addScriptToEvaluateOnNewDocument` and
  reports through a `Runtime.addBinding` channel (main frame only).
- **Screenshots** use `Page.captureScreenshot` (`captureBeyondViewport` for `full_page`, at most 2.5× the width),
  falling back to the tab's picture.
- **Cookies, storage, emulation**: `Network.getAllCookies` / `setCookie` / `deleteCookies`,
  `Storage.clearDataForOrigin`, `Emulation.*` and `Network.emulateNetworkConditions`. Emulation lasts as long as
  the DevTools session: for the user's tabs, until the agents leave.
- **Stuck pages**: `chrome.debugger` is an untrusted client, so `Runtime.terminateExecution` is refused;
  `reload`/`navigate` crash the renderer with `Page.crash` and load again.
- **Uploads**: the engine refuses file choosers in background tabs (only Ardia's CLI tabs are exempt) and the
  DevTools file APIs (`DOM.setFileInputFiles`, `Page.setInterceptFileChooserDialog`) are not allowed for
  extensions, so `upload_file` sets the files with a script (`DataTransfer`, up to 50 MB). The delegate method
  `tab:answerFileChooser:` is wired (queued uploads, `ChromiumWebView.onFileChooser`) for when the engine asks.
- **Downloads** by `download(url)` are Chromium's own, in the tab's profile (ChromiumDownloads lists them).
- **Test**: `scripts/chromium-test.sh -KiteChromiumAgentSelfTest auto` (`ChromiumAgentSelfTest`, local pages,
  about 100 checks), prints `CHROMIUM AGENT SELFTEST: n passed, m failed`.

## Preloading and performance

The prediction side (Predict/, docs/predictive-preload.md) is engine-neutral and decides *what* loads ahead of time;
`Engine/ChromiumPreload.swift` is what it needs from the engine. Same settings and modes as WebKit
(`PerformanceMode`, `Predict.mode`, `Predict.allowed`).

- **Which engine.** A page loaded ahead of time uses the engine a tab opening it would use:
  `ChromiumPreload.engine(for:)` = `EngineMode.engine(for:isPrivate:)` of the target (Automatic keeps streaming sites
  on WebKit; per-site rules apply). Kite's preloads never go to private windows, so only the normal profile is used.
- **Hidden pages** (`ChromiumPreload.makeHiddenPage`, called from `Preloader.startPage`): a Chromium tab of the
  normal profile's tabs window (not `ChromiumRuntime.hiddenWindow`, which is internal and hidden from extensions:
  uBlock Origin and Kite's bridge must see preloads as ordinary tabs), marked `temporary` (never a "recently closed"
  tab of the engine; `setTemporarySource` names the tab it was loaded from), muted. The hidden page's `Tab` is made
  with `Tab(chromiumWebView:)`, so the Preloader's own rules (`PreloaderGuard`, `isSafeNavigation`, drops) apply. A
  page the hidden page opens (`window.open`) drops it (ChromiumWindowDelegate), as PreloaderGuard does in WebKit.
- **Adoption without a reload.** `Tab.adoptPreloadedPage` moves that same `ChromiumWebView` into the tab (in both
  engines now: `Tab.makeWebView` tries adoption whatever engine the tab prefers, `Tab.load` always did).
  `Tab.observe` rebinds the callbacks and `ChromiumPreload.didAdopt` makes it an ordinary engine tab. The page
  it replaced is closed once the window took it away (`closeWhenOffScreen`: it covers the new page until that one is
  on screen).
- **Back after adoption (case 2).** For a link or typed address, `duplicateTab` clones the live navigation
  controller, including page state. Loading the destination drops the forward list. Adoption checks the source
  view, document, URL and entry index. It copies the scroll offset again in case the user scrolled after hover.
  A tab holds up to 50 offsets under Navigation API entry keys. On Back or Forward, a short resize observer
  lets delayed results finish laying out. It stops on user input and leaves cached pages and sites using manual
  scroll restoration alone. These offsets stay in memory. A preload across engines serves only new tabs, and a
  preload adopted by a new tab clears its inherited history.
- **Hover and press.** Chromium reports the hovered link (`tab:didChangeStatusText:`, the engine's `UpdateTargetURL`):
  `ChromiumPreload.statusText` does what TabWebDelegate's `mouseDidMoveOverElement` does (status bubble, the link a
  press may preload, `Preconnect.hover` → hover preloading). A local event monitor sees the mouse go down on a
  Chromium page (left or middle, the modifiers `KiteWebView.pressedLink` takes) and calls `Preloader.pressLink`.
- **The click.** Chromium has no navigation policy callback. For links with a hidden page, `LinkPreload.chromiumScript`
  hands the trusted click to Kite after the site's handlers. The current tab takes the page over, or a new tab does
  for Command-click, middle-click or `target=_blank`. Chromium keeps links that require a named window or opener.
  Its native tab copy includes session storage from the start, so even a quick click can take the page over without
  waiting for a script to copy the data. WebKit keeps its one-time storage script until the first navigation commits
  or fails, including when a click takes over an unfinished preload.
- **Messages.** `LinkPreload` and `LinkNetHandler` conform to `PageMessageReceiver` (one code path with their
  WebKit handlers). Kite's isolated-world evaluations that need a value go
  through `ChromiumPreload.evaluate` (Chromium runs isolated scripts as function bodies).
- **Typed into.** `edited` from a Chromium page marks its current document (`ChromiumPreload.isEdited`), like WebKit's
  edited back/forward items: nothing replaces it.
- **Spare tab.** `WebEngine.prepareSpareWebView` (typing, a sleeping tab hovered …) makes a Chromium spare in
  Chromium modes: a blank tab made ahead (`openTab("")`, the engine's "ahead" tab) plus a warm renderer
  (`ACProfile.warmSpareRenderer`); the next new Chromium tab (`ChromiumWebView.make`) takes it. Performance mode only,
  never private, dropped after 60 s and on memory pressure. Chromium mode makes no WebKit spare; Automatic makes both.
- **Preconnect.** `Preconnect.hint` on a Chromium tab reaches `ChromiumWebView`'s `_preconnectToServer:` (it would
  otherwise go to WebKit's network process): a `<link rel=preconnect>` in Kite's bridge page, never in the user's page
  (it would see what they type). Private tabs get none.
- **The engine's own preloading** (`ACProfile.preloadPages`: speculation rules, its link preconnects, DNS prefetch) is on
  when `Predict.allowed` permits it, including changes in mode, network cost, temperature, power and memory pressure.
- **Sleeping tabs** (`ChromiumSleep`, Tab.discard): the page is discarded in place (`ACTab.discard`: its renderer goes,
  the engine keeps the tab's history and page state) and the view is kept; waking the tab (`Tab.makeWebView`) takes the
  same view back and reloads it (`loadIfNeeded`), with scroll position and form state. A tab slept before its first
  commit reloads its address. If an adopted link was still loading, it resumes on the carried history. A refused discard (a page that
  asks before leaving) closes the page as before. The session record keeps the history either way
  (`WKWebView.kiteCommittedNothing`: a Chromium tab has no WebKit back/forward item; before, its history was dropped at
  sleep and from the session file).
- **Hidden tabs** freeze like WebKit's suspended ones through Chromium's own freezing policy (`InfiniteTabsFreezing`
  with Ardia's `CPUMeasurementInFreezingPolicy:freezing_visible_protection_time/0s`): it freezes a background page's
  browsing instance once eligible and never a page that plays sound, captures, or holds a WebSocket, WebRTC or other live
  connection (Ardia's engine patch). Kite doesn't freeze pages itself: freezing single pages with `ACTab.frozen`
  stalled other tabs' loads (measured) and drops WebSockets. A call from an agent into a hidden page thaws it first.
  `setAllMediaPlaybackSuspended` (woken tabs, hidden pages) does nothing on Chromium: those pages are muted.
- **Presentation.** A Chromium commit counts as WebKit's first visually non-empty layout (Chromium keeps the old document
  up until the new one paints), and `WebKitPrivate.doAfterNextPresentationUpdate` waits for two animation frames of the
  page (at most `ChromiumWebView.presentationWait`, 0.5 s), so the window's cover over a
  newly shown Chromium page comes off at once instead of after its 4 s timeout.
- **Memory pressure**: the spare goes (the engine hears macOS's pressure and gives memory back by itself); critical
  pressure sleeps tabs through Tab.discard (above).

### Engine switches (`ChromiumBoot.arguments`)

Compared with Ardia's launch.rs: Kite takes Ardia's disabled and enabled feature sets, plus on macOS `AlignWakeUps`,
`TimerSlackMac`, `Canvas2dDeferredFlush` and no `PwaNavigationCapturing`, `--disable-stack-profiler`, V8's memory
reducer flags (`--js-flags=--no-memory-reducer-limit-based --gc-memory-reducer-start-delay-ms=4000
--memory-reducer-delay-ms=4000`), the freezing features above, and `--disable-modal-animations` in background runs.
`-KiteChromiumFeatures "A B:param/value"` (debug builds) adds features to the list; a second `--enable-features` in
`-KiteChromiumSwitches` would replace it.
No renderer process limit: Chromium's own (by memory) applies, and site isolation would override a lower one anyway.
The performance modes change at run time, so they map to run-time switches (`preloadPages`, the spare, Kite's
preloading), not to launch switches.

### Testing and numbers

    scripts/chromium-test.sh -KiteChromiumPreloadSelfTest auto [-KiteChromiumLegacySwitches YES]

runs `Engine/ChromiumPreloadSelfTest.swift` against a loopback server. The test sends trusted pointer input,
counts requests, verifies view reuse for complete and in-flight loads, and checks the window pixels separately
from page load completion. It covers late results, history state, preference changes, preconnect and sleep.
The visible timing includes the cost of capturing Kite's window.

Earlier measurements from Dec 21 (M-series Mac, debug build, loopback, median of 3)

| | before (`-KiteChromiumLegacySwitches`, no Chromium preloading) | after |
|---|---|---|
| link click → page loaded, 300 ms server | 325–330 ms (cold) | 23–24 ms (hover preload adopted) |
| renderer memory, a busy background tab | 123 MB | 113 MB |
| renderer CPU, 6 busy hidden tabs over 60 s | 0.8 s | 0.2 s |
| launch → first page loaded (fresh profile) | 9.0 s | 8.3 s |
| tab switch → page answers a script | 4 ms | 4 ms |

## Logins

The user only ever sees Kite's password manager, autofill and passkey relay, in either engine
(`Engine/ChromiumLogins.swift`, `Engine/EngineLoginMigration.swift`).

- **The engine's own are off.** At engine start, and for the off-the-record profile when it is made,
  `ChromiumLogins.configure` sets `passwordsOffered`, `addressesAutofilled` and `cardsAutofilled` to false (Chromium's
  `credentials_enable_service`, `autofill.profile_enabled`, `autofill.credit_card_enabled`): no save bubbles, no
  fill, no `navigator.credentials` passwords from Chromium's store (`get({password: true})` resolves to null). A
  prompt of theirs that still comes (`window:passwordPrompt:forTab:`, `window:autofillPrompt:forTab:`) is dismissed
  unseen. Saved logins, addresses and cards stay in Kite's own stores (Keychain items) for both engines; Chromium's
  login and autofill databases stay empty.
- **Kite's password manager, autofill, LoginSync** (`PasswordManager`, `AutofillManager`, `LoginSync`) take Chromium
  messages through `PageMessageReceiver`, sharing one `handle(PageMessage, reply:)` with the WebKit
  `WKScriptMessageHandler(WithReply)` path (`PageMessage.awaitReply` turns the reply callback into the returned
  value). Their scripts run in the bridge extension's isolated world. The frame's origin is the browser's
  (`sender.origin`), never the page's; calls back into a frame go through `kiteCallAsync(…, frame: PageFrame, world:)`.
  So filling on load, the list of saved logins under a field, generated passwords, the key icon, the save and update
  bubbles, address and card autofill and LoginSync's storage reports behave as in WebKit. A field in another site's
  frame (a payment provider's card number) is placed with DevTools (`ChromiumWebView.frameOriginInPage`: the page's
  frame tree, `Target.getTargets` for frames in their own renderer, `DOM.getFrameOwner`, `DOM.getBoxModel`); a
  frame whose address isn't unique on the page gets no dropdown. A private window's tab is in the off-the-record
  profile (`ChromiumWebView.isPrivatePage`): it may fill (Settings, as in WebKit), never saves.
- **Passkeys.** WebKit has no WebAuthn without Apple's entitlement, and neither has Chromium in Kite's bundle: its
  platform authenticator and iCloud Keychain need entitlements Kite lacks, and its WebAuthn dialog would belong
  to the hidden engine window (nobody would see it; the request would hang until the site's timeout). So publicKey
  requests never reach Chromium's WebAuthn: with "Passkeys through Google Chrome" on, PasskeyScript (page world)
  hands them to `PasskeyRelay` (a `PageMessageReceiver`; origin from the engine's page channel) as in WebKit; with it
  off, Chromium tabs get `PasskeyScript.refusingSource`, which refuses them at once with NotAllowedError and reports
  no platform authenticator, as WebKit does. Chromium creates the secure-context interfaces (`CredentialsContainer`)
  only after document-start scripts ran, so both scripts wait there for the first DOM change, which comes before any
  page script can run. Page-world scripts' `window.webkit` feature tests are rewritten to the closure's own
  `__kiteWebkit` (`ChromiumScripts.rewriteHandlers`).
- **Cookies both ways** (`EngineLoginMigration`). The first time Chromium runs for a Kite profile, the profile's
  WebKit cookies (`Profiles.dataStore`) are copied into its Chromium profile, so nobody is signed out by switching
  the mode; Chromium tabs that opened such a site meanwhile reload once. After that the jars are brought together only
  where a sign-in crosses: Chromium starts, a tab moves to the other engine (that site first, everything 3 s later),
  the mode or a per-site choice changes, LoginSync reads or writes, the user clears cookies. Each run compares both jars
  with what they last agreed on (`Chromium/Kite Logins.json`: hashes of names, sites and values, and times) and copies
  or deletes only what changed on one side.
  - *Missing is not signed out.* A cookie gone from one jar is deleted in the other only when the user was on that site
    in that engine in the last 24 hours (`visited`, at each commit), or it was cleared or synced away
    (`changedOnPurpose`). Otherwise the engine lost it by itself (WebKit's tracking prevention, a session cookie at
    the last quit) and it is put back. A copy the other engine refused is never recorded as agreed.
  - *Both changed:* the engine the tab leaves wins, else the one the site was last used in. The same value with another
    end keeps the later end (WebKit cuts cookies set by scripts to 7 days).
  - *localStorage* of the page's origin goes along with a switching tab (`PageStorage`), sign-outs too. Not IndexedDB.
  - A switch waits at most 2 s; what arrives later reloads the page once, unless something was typed.
  - Partitioned (CHIPS) Chromium cookies and ones `HTTPCookie` can't hold stay in Chromium. Host-only cookies go to
    Chromium by `url`, domain cookies by `domain`; WebKit's unset SameSite becomes `None` for secure cookies. All through
    DevTools on a hidden blank tab of the normal profile, closed after 30 s idle. Cookie values are never logged, and
    private windows' cookies never read, kept or copied.
- **LoginSync while Chromium runs** uses `EngineAwareLocalStore`: cookies are the WebKit jar's (kept equal to
  Chromium's as above; a write waits for the copy), site storage is read from the engine the site opens in
  (`EngineMode.engine(for:)`) and written to both. Chromium's localStorage is reached with DevTools' DOMStorage, which
  needs a frame of the origin: a Chromium tab showing the site if one is open, otherwise the hidden tab, sent to the
  site's /robots.txt first (one small request, as the passkey relay's preparation makes). Chromium pages report their
  storage to LoginSync from the isolated world like WebKit pages.
- **Not moved over:** the localStorage and other site storage WebKit already had when Chromium first runs (only
  LoginSync's synced sites get theirs, through LoginSync). A site that keeps its sign-in only there signs in again
  in Chromium once.
- **Tests**: `ChromiumLoginSelfTest` (debug): `scripts/chromium-test.sh -KitePasswordTest YES
  -KiteChromiumLoginSelfTest YES [-KiteChromiumLoginSelfTestOnly engine,passwords,autofill,frames,loginsync,passkeys,cookies,private]`
  — 44 checks on the real engine, its own loopback pages, under a minute. `-KiteNoEngineLoginMigration YES` turns the
  cookie copy off for a run.

## Testing downloads, video and sound

    scripts/chromium-test.sh -KiteChromiumMediaSelfTest auto

`ChromiumMediaSelfTest` (debug builds) against a loopback server (127.0.0.1, localhost as a second site), with a clip
the script makes with ffmpeg: Content-Disposition, blob: and data: downloads into Kite's folder (names, numbering,
quarantine, the tab stays), progress, pause and resume, cancel, an agent's download (and a missing file), nothing
left in the staging folder; the video handler, the page's and a cross-site frame's videos, the profile's cookies,
the picker's download with the tab's cookies and Chromium's User-Agent; sound state, mute, picture in picture (the
engine's report fed in: entering it would open a window). Prints `CHROMIUM MEDIA SELFTEST: n passed, m failed`.

## Testing the installer

`EngineInstallSelfTest` (debug builds) installs from local zips, no network: release parsing (stable only,
GitHub only), install, `engine.json`, the probe, the bundle clone (time, stamp, replace, unwritable bundle), a
tampered framework refused at install and at launch, a wrong checksum, cancel, rollback and `confirmLaunched`,
the updater against a local release feed, Settings ▸ Browser engine and its commands, and uninstall.
`SettingsSelfTest` checks the install progress end to end without the fixture: a fake engine zip served by a
loopback HTTP server through a test release feed, the page's progress text and bar, a reload mid-download,
Cancel, and the signature failure shown in place with Try again.

    scripts/build-app.sh debug
    FIX="$(mktemp -d)"; scripts/engine-fixture.sh "$FIX"       # zips made from /Applications/Ardia.app (read only)
    D="$(mktemp -d)"
    build/Kite.app/Contents/MacOS/Kite -KiteBackground YES -KiteDataDir "$D" -restoreSession NO -agentAPIEnabled NO \
      -KiteMuteAll YES -KitePasswordStore memory -KiteEngineInstallSelfTest YES \
      -KiteEngineFixture "$FIX/ardia-fixture.zip" -KiteEngineTamperedFixture "$FIX/ardia-tampered.zip" \
      [-KiteEngineShotDir <dir>]                                # also screenshots of Settings ▸ Browser engine
    rm -rf "$D" "$FIX"

It prints `ENGINE INSTALL SELFTEST: n passed, m failed` and takes about 40 s. The probe needs
`EngineProbe.runIfRequested()` as the first line of main.swift. Debug builds also take
`-KiteEngineReleaseFeed <file>` (a GitHub release object whose zip may be a file: URL or on http://127.0.0.1)
in place of GitHub.
