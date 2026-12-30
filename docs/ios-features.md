# Kite for iPhone and iPad: features ported from the Mac

What was added so the iOS app has the Mac app's web features that make sense on an iPhone or
iPad, as built. Tests are in `iOS/KiteTests` (named per section); they use loopback pages and
temporary folders.

## Web Inspector

`iOS/Kite/Features/WebInspector.swift`. Off by default, like the Mac's developer tools
(`Sources/Kite/Features/DevTools.swift`): no tab is inspectable until Settings ▸ Advanced ▸
Web Inspector is on (order 460). The switch applies to every open tab at once and to new ones
(`Tab.install` asks `WebInspector.apply(to:)`). Private tabs follow the same switch, as on the
Mac. Debug builds are not forced on (the Mac forces them; here the default must be testable).
Tests: `WebInspectorTests`.

## Global Privacy Control

`iOS/Kite/Features/Privacy/GlobalPrivacyControl.swift`, ported from
`Sources/Kite/Web/NavigationPrivacy.swift`. On by default; "Send Global Privacy Control" at
order 215. iOS 27: `WKWebpagePreferences.globalPrivacyControlEnabled` on every main-frame
navigation (WebKit sends `Sec-GPC: 1` for the page and its subresources and frames, and sets
`navigator.globalPrivacyControl`). iOS 17 to 26 have no public property: a one-rule content
rule list (`modify-headers`, activated per navigation through the
`_activeContentRuleListActionPatterns` SPI, checked at runtime) and a document-start script in
every frame, the Mac's fallback. Turning it off applies to pages loaded afterwards (the
fallback script: to tabs opened afterwards). Tests: `GlobalPrivacyControlTests` (loopback
server: header on the page and its iframe, the property; nothing when off; both paths, the
fallback forced on iOS 27).

## Cookies and site data

`iOS/Kite/Features/Privacy/SiteData.swift`. The Mac's "Cookies and site data…" as a settings
screen (link at order 291): every site with data in the default store (`fetchDataRecords`;
private tabs' store is never listed), with what it stores (Cookies, Storage, Cache, Service
Workers, as the Mac labels them; WebKit has no public per-site size and the Mac shows none).
Searchable; swipe or Edit to remove one site; Remove All Website Data (Remove Matching Sites
while searching) with a confirmation. Before removing, login sync is told the clear is local
(`LoginSyncEngine.beginLocalClear(sites:)` for the sites, `LoginSync.willClearLocally()` for
all), as Clear History does. Tests: `SiteDataTests`.

## Reset All Permissions

`iOS/Kite/Web/Permissions.swift`. Settings ▸ Settings for Websites gets "Reset All
Permissions" (shown when any site has a saved answer) with a confirmation; camera, microphone,
location and motion answers are forgotten, private ones too. Test: `SiteDataTests`.

## Search keywords and Kagi

`Sources/Kite/Features/SearchKeywords.swift` is compiled unchanged into the app (project.yml);
`AddressInput.url(for:)` checks it first, so `:g cats`, `:w Ada Lovelace`, `:d`, `:k`, `:yt`…
open that engine's results. `CharacterSet.urlQueryValueAllowed` (the Mac defines it in its
Preferences.swift) is in `AddressInput.swift`. Kagi is a search engine choice with the Mac's
search and suggestion URLs. Tests: `SearchKeywordTests`.

## Page tools

- View Page Source (`Features/PageSource.swift`, page menu order 25): the HTML as the server
  sends it. Like the Mac, the page is asked for again with the tab's own cookies (a private
  tab's stay private) in an ephemeral session that keeps nothing; if that fails (offline, a
  POST result) the live document is shown. (A web archive holds the live document too, so it
  can't give the original.) A sheet with a read-only,
  selectable, monospaced text view, light tag/attribute/value colouring (pages up to 600 KB),
  Find (the system find bar, ⌘F) and Share (as an .html file). At most 4 MB is shown.
- Reload Without Content Blockers and Reload From Origin (`Features/ReloadOptions.swift`): the
  reload button's long-press menu. Without content blockers takes the blocker off the tab's
  controller for that one reload; the next page the tab opens gets it back.
- Save as Web Archive (`Features/Share.swift`): next to Save as PDF in the page menu and the
  share sheet, saved in Downloads.
- Picture in Picture (`Features/PageTools.swift`, with View Page Source): the Mac's script;
  shown only when the page has a video (the menu entry is built when the menu opens).
- Copy Link as Markdown (`Features/Share.swift`): `[title](url)` as on the Mac.

## Downloads in the background

`iOS/Kite/Web/Downloads.swift`. While a download runs the app holds a background task, so a
trip to another app doesn't stop it. If iOS ends the background time first, each download is
stopped with its resume data and listed as Paused with a Resume button (and menu entry);
nothing resumes on its own. Resuming uses the tab's web view, another tab's, or (normal
downloads) a web view kept only while downloads run, and continues the same row and file.
Test: `DownloadsBackgroundTests`.

Measured (iPhone 17 Pro simulator, iOS 27.1, `WebPortUITests.testDownloadInBackground`): a
30 MB file served at 1 MB/s from loopback, the app sent to the Home Screen 3 s in. The server
kept handing over data for 15 to 20 s after that (7 MB at 5 s, 12 MB at 20 s) and nothing
after, up to 60 s. Part of that is socket buffering, so the download itself read for a little
less. The simulator logs WebKit failing to take its RunningBoard assertions for its processes,
so a device (where WebKit's network process gets them) needs its own measurement; not done.

## Opening files

`iOS/project.yml` declares HTML, web archives, PDF, plain text and images as document types
(Viewer, rank Alternate: never the default app). SceneDelegate hands a file to
`OpenFiles.openable`, which copies it into Caches/Opened (copies older than 30 days go when the
next file arrives) and opens the copy in a tab (`BrowserViewController.open(file:)`). Tests:
`OpenFilesTests`, `SecurityReviewTests`.

A file (an opened copy or a download) loads with `loadFileURL(_:allowingReadAccessTo:)` limited to
its own folder (the copy's folder holds only it; a download in Documents: the file alone), and its
scripts never run (`allowsContentJavaScript = false` for every main-frame file: navigation; a web
archive's page, shown under the address it was saved from, gets no policy decision of its own
and keeps them off). The address shows the file's name. Passwords, addresses and cards are never
offered in a file (its frames report the origin a web archive was saved from). Measured in the
iOS 27 simulator (`testWebArchiveFromAnotherApp`, facts printed as `WEBARCHIVE FACTS`): see
docs/ios-security.md.

Links from other apps (`kite://open?url=…`, `kites://`, `kite://`, Open URL in Kite, Spotlight,
Handoff) open only http and https pages (`BrowserViewController.externalWebURL`): never data:,
file:, blob: or javascript:.

## Quick actions, Shortcuts and Siri

Home Screen quick actions New Tab and New Private Tab (project.yml, handled by
`BrowserViewController.handle(shortcut:)`). App Intents in `Features/Intents.swift`: Open URL
in Kite, Search in Kite (search keywords work there too), New Private Tab, with Siri phrases.
Tests: `AppIntegrationTests`.

## Spotlight

`Features/SpotlightIndex.swift`. Bookmarks and the Reading List are indexed with CoreSpotlight
(never history or anything private). The first pass runs 30 seconds after launch, later passes
3 seconds after a change; a digest of the list skips unchanged lists, and the items are built
and sent off the main thread. A tapped result opens its page (SceneDelegate). Clear History
doesn't touch bookmarks or the Reading List, so it doesn't change the index. Tests:
`AppIntegrationTests`.

## Appearance

`Features/Appearance.swift`. System / Light / Dark (the Mac's `AppearanceMode`) at order 5.
Every window changes at once with a 0.3 s cross-fade (none with Reduce Motion); new windows
get it from SceneDelegate. Tests: `AppIntegrationTests`.

## Close tabs automatically

`Web/AutoCloseTabs.swift`. Safari's Close Tabs: Manually (default), After One Day, After One
Week, After One Month (order 105). A tab closes when its `lastActive` (stamped when it leaves
the screen and when the app goes to the background, saved with the session) is older than
that, in real time: a day means a day, as in Safari, unlike the sleep timer's foreground-only
clock, which would never reach a month. Checked 8 seconds after launch, on each return to the
foreground and when the setting changes. Never the tab a window shows, private tabs, or a tab
playing audio. Closed tabs go to Recently Closed. Tests: `AppIntegrationTests`.

## Pinned tabs, tab groups, locked private browsing, audio

Model: `Model/TabStore.swift`, `Model/Tab.swift`, `Model/SessionStore.swift`. Menus:
`UI/Shared/TabMenus.swift` (one tab menu for the overview's cards and tiles and the iPad tab
bar). Lock: `UI/Shared/PrivateLock.swift`. Tests: `TabGroupsTests` (model),
`TabFeaturesUITests` (overview, tab bar, sidebar, lock, speaker; both chromes).

- **Pinned tabs.** Pin Tab / Unpin Tab in every tab menu; dragging a card into the pinned row
  (or a tab bar tab among pinned ones) pins it. Pinned tabs come first in their list and stay
  among themselves when moved; the overview shows them as a row of compact tiles, the iPad tab
  bar as 48 pt icon-only tabs without ✕ (`PadTabGeometry`). Close All, Close Other Tabs, Close
  Tabs to the Right and Close Tabs automatically keep them. Saved with the session. Private
  tabs can be pinned too (not saved, as no private tab is).
- **Tab groups** (Safari's, per window). The window shows one list: Private, the ungrouped
  tabs ("N Tabs") or a group. iPhone: the Tabs side of the overview's switch names the list
  on screen and opens the group menu (switch, New Empty Tab Group, New Tab Group with N
  Tabs); "…" renames or deletes the group on screen. iPad chrome: the sidebar lists the
  groups (touch and hold: Rename, Delete; + in its header: new group). Move to Tab Group in
  the tab menus. Deleting a group closes its tabs (they go to Recently Closed). A private
  session never holds groups. Groups, the group on screen and each group's selected tab are
  saved with the session (older sessions still open: the new fields are optional).
  Memory: 1.5 s after a group leaves the screen its tabs drop their web views (records again,
  as `TabLifecycle` sleeps tabs), except a page playing audio or using the camera or
  microphone. Restoring a session makes records only: on the iPad simulator, 5 groups of 20
  tabs reach the window at the same time as the same 20 tabs ungrouped and the first frame
  within simulator noise of it (bench `testLaunchRestoredGroups`, flat run with
  `KITE_BENCH_GROUPS=0`); the 80 tabs off screen cost about 3 ms of decoding and restoring. The Mac app's nearest equivalent is a Space (its own tabs); its
  Chrome-style colored groups are runs of tabs inside one strip, which Safari does not have.
- **Locked private browsing.** Settings: "Require Face ID (Touch ID, Passcode) to Unlock
  Private Browsing" (in the Privacy group; on by default; dimmed on a device with
  neither biometrics nor a passcode, where nothing locks). Private tabs lock when a window
  goes to the background (the Duo's two displays keep the app itself in front) or the device
  locks; whatever was being typed in a private window goes with the lock. A window showing private tabs is covered by a window
  of its own (above sheets and the tab overview) as soon as its scene stops being active, so
  the app switcher's picture never shows private pages; once locked it offers Unlock
  (`LAContext`, `.deviceOwnerAuthentication`: biometrics, then the passcode) and Back to Tabs.
  The lock is app-wide model state, not a view: chrome switches don't touch it. Debug builds:
  `-KitePrivateLockAuth succeed|fail` answers instead of LocalAuthentication (UI tests).
- **Audio.** WebKit's `_isPlayingAudio` is KVO-compliant on iOS as on the Mac (the change
  notifications come from WebKit's shared Cocoa page client): a tab playing shows a speaker
  after its title in the overview, at the end of its iPad tab (a corner badge on a pinned
  tab), and on its list in the sidebar. Tapping it mutes or unmutes (`_setPageMuted:`, the
  page can't tell); Mute Tab / Unmute Tab / Mute Other Tabs in the tab menus. The mute
  belongs to the tab: a web view made later (wake from sleep, a page loaded ahead of time)
  starts muted, and it is saved with the session. Nothing is shown for a page WebKit doesn't
  report (e.g. before it plays).
- **All tabs.** The overview's "…": Reopen Last Closed Tab, Recently Closed Tabs (up to 15,
  this window and mode, back at their old place and pin when reopened in the same list), Add
  Bookmarks for N Tabs (a new folder, named like the group), Copy Links of N Tabs (one per
  line), Arrange By, the group's Rename / Delete, Close All (pinned tabs stay).
- **Tab search** covers every list of the mode: matches grouped under their group's name, the
  list on screen first; picking one from another group brings that group on screen.
