# Importing from other Mac browsers

Every Mac browser checked for Kite's importer (December 2026): where it keeps its data, what
Kite reads from it, and what it can't read and why. The tables in code are in
`Sources/Kite/Features/Import/BrowserImport.swift` (`chromiumBrowsers`, `firefoxBrowsers`,
`safariBrowsers`, `orionBrowsers`, `duckDuckGoBundleIDs`). A browser shows up in the import
window, Settings and File ▸ Import From only when its data folder exists (Safari also when
Safari.app is installed). All of them come from one list, `BrowserImport.locations`.

Folders are under `~/Library/Application Support/` unless they start with `~`.

What the columns mean:

- **Bookmarks, History**: read without any prompt (macOS 27 may require Full Disk Access to
  read Chrome's, Edge's, Brave's and Firefox's folders at all; Kite then points to it).
- **Passwords, Cookies**: Chromium browsers encrypt them with a key in the login keychain (the
  "Safe Storage" item); reading it makes macOS ask once. Firefox family: read from the profile
  (primary password asked for when set).
- **Settings**: search engine, restore session, bookmarks bar, suggestions, site zoom.
- **Spaces**: pinned tabs and favorites become Kite spaces and favorites.

## Chromium browsers

All read the same way: `Local State` (profile names), per profile `Bookmarks` /
`AccountBookmarks`, `History`, `Login Data` (+ `For Account`), `Cookies`, `Preferences`,
`Local Storage`. Profiles are `Default` and `Profile N`.

| Browser | Bundle ID | Folder | Keychain item | Kite imports | Not imported, and why |
|---|---|---|---|---|---|
| Google Chrome (+ Beta, Dev, Canary) | `com.google.Chrome` (`.beta`, `.dev`, `.canary`) | `Google/Chrome` (`Chrome Beta`…) | Chrome Safe Storage | everything | Chrome 15x's "v11" encrypted-only bookmark copies (export an HTML file) |
| Brave (+ Beta, Nightly) | `com.brave.Browser` (…) | `BraveSoftware/Brave-Browser` (…) | Brave Safe Storage | everything | |
| Microsoft Edge (+ Beta, Dev, Canary) | `com.microsoft.edgemac` (…) | `Microsoft Edge` (…) | Microsoft Edge Safe Storage | everything | |
| Arc | `company.thebrowser.Browser` | `Arc/User Data`, sidebar in `Arc/StorableSidebar.json` | Arc Safe Storage | everything, spaces, pinned tabs, favorites | |
| **Dia** | `company.thebrowser.dia` | `Dia/User Data` | Dia Safe Storage | everything, all profiles; **spaces, pinned tabs (groups become folders, split views both pages) and favorites** from each profile's `tabs.db` | Open (unpinned) tabs, archived tabs (`Dia/StorableAutoArchive.json`), assistant/skills data. `tabs.db` is an encrypted SQLite database (SQLCipher-style pages, key derived from Dia Safe Storage); format as read by Ardia's open-source importer, so a Dia update may change it |
| Helium | `net.imput.helium` | `net.imput.helium` | Helium Storage Key | everything | |
| Vivaldi (+ Snapshot) | `com.vivaldi.Vivaldi` (`.snapshot`) | `Vivaldi` (`Vivaldi Snapshot`) | Vivaldi Safe Storage | everything | Vivaldi's notes, mail, workspaces |
| Opera, Opera GX | `com.operasoftware.Opera` (`OperaGX`) | `com.operasoftware.Opera` (`OperaGX`); first profile in the folder itself before Opera 103, in `Default` since | Opera Safe Storage | everything | Opera's workspaces, Speed Dial |
| Opera Air | `com.operasoftware.OperaAir` | `com.operasoftware.OperaAir` | Opera Safe Storage (assumed: Opera's framework has only this name) | everything | |
| Opera Neon | `com.operasoftware.OperaNeon` (assumed, Opera's naming) | `com.operasoftware.OperaNeon` | Opera Safe Storage | everything | Neon's tasks and cards |
| Perplexity Comet | `ai.perplexity.comet` | `Comet` | Comet Safe Storage | everything | assistant history |
| Chromium, ungoogled-chromium | `org.chromium.Chromium` | `Chromium` | Chromium Safe Storage | everything | |
| Thorium | `org.chromium.Thorium` | `Thorium` | Thorium Safe Storage | everything | |
| Ardia | `com.ardia.browser` | `com.ardia.browser/Chromium` | Ardia Safe Storage | history, passwords, cookies, settings, site data | Bookmarks and sidebar: Ardia keeps them in its own versioned store (`bookmarks-cache.json`, `session.json`, `sync/`), not in Chromium's `Bookmarks` |
| Yandex Browser | `ru.yandex.desktop.yandex-browser` | `Yandex/YandexBrowser` | Yandex Safe Storage | bookmarks, history, cookies, settings | Passwords: Yandex keeps them in `Ya Passman Data` with an extra encryption layer, not in `Login Data` |
| Naver Whale | `com.naver.Whale` | `Naver/Whale` | Whale Safe Storage | everything | |
| Island | `io.island.Island` | `Island` | Island Safe Storage | everything | |
| Aside | `at.studio.AsideBrowser` | `Aside` | Aside Safe Storage | everything | |
| Wavebox | `com.bookry.wavebox` | `WaveboxApp` | Wavebox Safe Storage (assumed) | everything | Wavebox's spaces and app groups |
| Epic Privacy Browser | `com.hiddenreflex.Epic` | `HiddenReflex/Epic` | Epic Safe Storage (assumed) | everything | |
| Sidekick | `com.pushplaylabs.sidekick` | `Sidekick` | Sidekick Safe Storage | everything | (Sidekick has shut down; its data may remain) |
| ChatGPT Atlas | `com.openai.atlas` | `com.openai.atlas/browser-data/host`, profiles `user-<id>` (an empty `Default` is skipped) | none readable | bookmarks, history, settings | Passwords and cookies: Atlas keeps its key in OpenAI's own keychain access group, which only OpenAI-signed apps can read. Atlas shut down in August 2026 |

"Assumed" keychain names follow Chromium's "<product> Safe Storage" rule but couldn't be
confirmed from a binary or source. If one is wrong, only passwords and cookies fail, with
"has no encryption key in your keychain"; bookmarks and history still come over.

## Firefox family

`profiles.ini` in the folder; per profile `places.sqlite` (bookmarks, history), `logins.json` +
`key4.db` (passwords), `cookies.sqlite`, `prefs.js`, `storage/default`.

| Browser | Bundle ID | Folder | Kite imports | Not imported, and why |
|---|---|---|---|---|
| Firefox, Developer Edition, Nightly, Beta, ESR | `org.mozilla.firefox`, `org.mozilla.firefoxdeveloperedition`, `org.mozilla.nightly` | `Firefox` (one folder; each edition has its own profile, named by it) | everything | container-tab cookies |
| Zen | `app.zen-browser.zen` | `zen` | everything | Zen's workspaces and essentials (Kite reads Arc's and Dia's sidebars only) |
| LibreWolf | `org.librewolf.librewolf` | `librewolf` | everything | |
| Floorp | `one.ablaze.floorp` | `Floorp` | everything | Floorp's workspaces |
| Waterfox | `net.waterfox.waterfox` | `Waterfox` | everything | |
| Mullvad Browser | `net.mullvad.mullvadbrowser` | `MullvadBrowser` | bookmarks; history and cookies only if private browsing was turned off | It keeps no history by default |
| Tor Browser | `org.torproject.torbrowser` | `TorBrowser-Data/Browser` | nothing (left out on purpose) | Its bookmarks are mostly onion sites Kite can't open, it keeps no history or cookies, and once in Kite those sites would be loaded (pages, icons) outside Tor, from the user's real address, tying them to sites they chose to visit anonymously. Users who want them can export bookmarks as HTML from Tor Browser and import the file |

## WebKit browsers

| Browser | Bundle ID | Where | Kite imports | Not imported, and why |
|---|---|---|---|---|
| Safari | `com.apple.Safari` | `~/Library/Safari` (Bookmarks.plist, History.db), container `com.apple.Safari` (cookies, settings) | bookmarks, reading list, history, cookies, settings (Full Disk Access) | Passwords: other apps can't read them; File ▸ Export ▸ Passwords, then import the CSV |
| Safari Technology Preview | `com.apple.SafariTechnologyPreview` | `~/Library/SafariTechnologyPreview`, container `com.apple.SafariTechnologyPreview` | same as Safari | same as Safari |
| **Orion** (+ RC) | `com.kagi.kagimacOS` (`.RC`) | `Orion` (`Orion RC`): profile `Defaults`, others listed in `profiles`; per profile `favourites.plist`, `history` (SQLite), `reading_list.plist`; cookies in `~/Library/HTTPStorages/com.kagi.kagimacOS.binarycookies` | bookmarks (Favorites bar becomes the bookmarks bar, folders kept), history, reading list, cookies of the first profile | Passwords: in Orion's own keychain items, which would prompt per item; export them from Orion as CSV. Pinned tabs and settings: in Orion's preferences plist, format not documented. Cookies of other profiles (each is a separate app) |
| DuckDuckGo | `com.duckduckgo.macos.browser`, App Store `com.duckduckgo.mobile.ios` | sandbox container, `Data/Library/Application Support/Bookmarks.sqlite` | bookmarks (needs Full Disk Access; without it Kite doesn't touch the container, so macOS never asks) | History and passwords are encrypted with keys in DuckDuckGo's keychain items; cookies are mostly cleared by its Fire button. Export passwords as CSV from DuckDuckGo |
| SigmaOS | `com.sigmaos.sigmaos.macos` | sandbox container | nothing | Undocumented private format inside its container; export bookmarks as HTML if offered |
| Nook | (open source, WebKit) | SwiftData store | nothing | SwiftData store whose schema changes between builds; tiny user base |
| Ora | `com.orabrowser.app` | sandbox container, `Ora/OraData.sqlite` (SwiftData) | nothing | Same as Nook: pre-release SwiftData schema inside a sandbox container |

## Sources

Paths, bundle IDs and keychain names were checked against: the app bundles installed on the
development Mac (Dia, Helium, Ardia, Opera, Zen, Tor Browser: Info.plist and the "Safe Storage"
strings in their frameworks; data folders by file name only), Chromium's and Brave's importer
sources (`chrome_importer_utils_mac.mm`, `keychain_password_mac.mm`), Mullvad Browser's build
config, DuckDuckGo's `apple-browsers` repository, Kagi's Orion documentation, Ardia's open-source
importer (browser table, Dia sidebar reader), the Raycast browser-bookmarks extension,
Bookmacster's browser clients, SweetCookieKit, agentcookie (Atlas), and the Mole uninstaller's
per-app folder records.

Tests: `-KiteImportSelfTest YES` builds a profile for every entry in a temporary home and
checks each resolves its folder, name, keychain item and app; it reads Orion, DuckDuckGo and an
encrypted Dia `tabs.db` (with a WAL) built by the test.
