# Kite for iPhone and iPad: browser data, settings and passwords

Sources: `iOS/Kite/Model/{BrowserData,HistoryStore,BookmarkStore,ReadingList,FaviconStore,SuggestionEngine}.swift`,
`iOS/Kite/UI/Library/`, `iOS/Kite/UI/Settings/`, `iOS/Kite/Passwords/`, `iOS/Kite/Autofill/`. Tests: `iOS/KiteTests/*Tests.swift`
(stores in temp folders or memory), `iOS/KiteUITests/LibraryScreenshotTests.swift` (screenshots).

## Storage (nothing opens during launch)

| Data | Where | How |
|---|---|---|
| History | Application Support/History.sqlite | SQLite (system lib), WAL, one serial queue; `places` (frecency) + `visits` (one row per visit, so "last hour / today" deletes exactly those visits); visits older than a year pruned on open |
| Bookmarks | Application Support/Bookmarks.plist | tree, root "Bookmarks" with a fixed Favorites folder first; binary plist, preloaded off-main 0.6 s after launch, writes debounced and off-main, flushed on background |
| Reading List | Application Support/ReadingList.plist | same pattern |
| Favicons | Caches/Favicons/<host>.png | ≤ 120 px PNGs (ImageIO thumbnail, largest .ico frame), NSCache LRU (200 icons / 6 MB), dropped on memory warning; fetched after a page load (page's touch icon / icons via a script in WebKit's isolated client world, else /favicon.ico); requests carry no cookies |
| Passwords | keychain (internet passwords, `WhenUnlockedThisDeviceOnly`, not synchronizable: iCloud Keychain never gets them) + passwords.plist (hashed use counts, "never save" sites) | attributes read once on first use, secrets only when filled/shown, or read by password sync when a change must be sent (`Passwords/PasswordSync.swift`: Kite's own CloudKit zone `Passwords`, end-to-end encrypted, on whenever login sync is on; docs/login-sync.md, Passwords) |

Private tabs never record history, never fetch icons (an icon already cached is shown) and never save
passwords. `DataSources.didChange` is posted when favorites, frequently visited, the reading list or
bookmarks change (start page and lists refresh on it).

## Suggestions

Top Hit (inline-completable address match; typing a site's name completes to the site, not its
deepest page), the search row, the engine's suggestions (150 ms debounce, stale requests cancelled,
recent answers cached; sent whenever "Search Engine Suggestions" is on, private tabs included, as in
Safari), then open tabs ("Switch to Tab"), bookmarks, history, reading list. `SuggestionEngine.inlineCompletion(typed:url:)`
gives the completion text for the address field. "Preload Top Hit" is a setting only here; the
preloading itself belongs to the chrome/performance code.

Within each kind, rows the user opened before after the same typed prefix come first, most picked
first (`Model/SuggestionPicks.swift`: the Mac's pick ranking, read from the typing predictor's
statistics: prefix → pick pairs, first ≤ 8 characters, salted hashes, 30-day half-life; fewer than
0.3 decayed picks move nothing). A page picked ≥ 1.5 times after the prefix whose address starts with
the text is the Top Hit itself, and the iPhone's field completes it to its full address (else the
site's root, as before). Performance mode only, never in private windows (Efficiency keeps no
statistics). Picks are counted and saved by the predictor (`AddressBarPrediction` →
`SearchPredictor`, `search.stats` in the predictor's folder), as on the Mac. Bookmark matching uses an
index of lowercased titles and addresses made on the first search after a change. When the address
field takes focus, the statistics load and (Performance, preloading allowed, not private) the search
engine is preconnected and its suggestion endpoint gets an empty-query HEAD (≤ 1 per 30 s); see
[ios-performance.md](ios-performance.md), "App side".

## Passwords

The Mac app's page script (docs/passwords.md) runs unchanged except that `hide` names its cause:
the keyboard scrolls and resizes the viewport on iOS, which must not close Kite's AutoFill bar.
Focusing a login field shows the bar above the keyboard (saved accounts of the site, related
subdomains, or "Use Strong Password", in Safari's format `xxxxxx-xxxxxx-xxxxxx`, on sign-up fields).
Filling a saved login into the site the user is on asks nothing (as on the Mac since its Touch ID
change); showing, copying and exporting passwords need Face ID / Touch ID / the passcode (60 s grace,
reset when the app goes to the background; a device without a passcode is not asked). Fill on page load is off by default
(Safari fills only after a tap). A login is offered for saving after a success signal (navigation, URL
change, the field disappearing) in a banner at the top of the page; a suggested strong password is
saved at once ("Password Saved", with Undo).

### iOS Password AutoFill (the system's)

* WebKit decides on its own whether a web form in WKWebView gets the system's QuickType AutoFill
  (it derives the field types from `autocomplete`); Apple documents Password AutoFill for an app's
  associated domains, and an app can't enable it for arbitrary websites. Kite therefore fills from
  its own keychain items with its own bar, whatever the system shows.
* Offering Kite's saved logins to *other* apps (and Safari) would need an AutoFill credential provider
  extension (`ASCredentialProviderViewController`, entitlement
  `com.apple.developer.authentication-services.autofill-credential-provider`) sharing the keychain
  through an app group, and `ASCredentialIdentityStore` to publish the identities. Not built (a second
  target and entitlements); the store's format (internet-password items) is what such an extension
  would read.

### CSV import and export

Settings ▸ Passwords ▸ ⋯ (`PasswordCSV.swift`, the Mac's `PasswordsPage` rules). Import opens a
document picker and reads the exports of Chrome/Brave/Edge/Arc, Safari / Passwords, 1Password,
Firefox and Bitwarden by their header names; a saved login is never overwritten (the same password:
skipped, another one: kept and counted as a conflict), rows without a password or with a non-web URL
are skipped, and the alert says how many of each. The picker's copy of the file is deleted once
read. Export asks for Face ID / Touch ID / the passcode, warns that the file isn't encrypted, then
opens the Files picker on a CSV in Chrome's format (mode 0600, complete file protection, in a
temporary folder deleted when the picker closes, or at the next launch if the app ended first:
`PasswordCSV.removeLeftoverExports`, 5 s after launch on a background queue); names and user names
starting with = + - @ get a leading ', passwords are written exactly as saved. An import file over
20 MB is refused before it is read.

## Addresses and payment cards

The Mac's `Sources/Kite/Autofill/AutofillStore.swift` and `AutofillScript.swift` are compiled into
the app unchanged (iOS/project.yml); `iOS/Kite/Autofill/` holds the rest. Rules are the Mac's
(docs/autofill.md):

* Nothing is filled until the user picks an address or card in the AutoFill bar above the keyboard
  (the password bar, with "N More" and a link to the list). A card number needs Face ID / Touch ID /
  the passcode every time; the security code is never saved or filled, its field gets the focus.
* Only visible fields next to the focused one are filled (shipping, not billing), and typed text is
  kept. No offers in sign-in forms, search boxes or lone email fields. Visible (docs/autofill.md):
  opacity of at least 0.1 through every ancestor, at least 12 px each way, not clipped away by an
  ancestor, not covered at its centre when on screen, and no more than 800 px from its neighbours
  in the form (a long form fills completely, a field 5000 px down a newsletter form does not).
* Cards need an encrypted page and frame (or loopback) without a skipped certificate warning. A
  payment provider's frame of another site is offered cards only for a card number field, with its
  site named in the bar, and every card fill there asks for Face ID / the passcode (name and expiry
  too); frames of other sites never get addresses.
* A sent form is offered for saving (a banner like "Save Password?", a password first) once the
  page's address changes; "Not Now" lasts until Kite quits. Private tabs fill and never save.
* The script runs in Kite's isolated world (`PasswordManager.world`); pages get one `focusin`
  listener, the rest loads at the first form field focused. iOS drops the Mac's close on scroll and
  resize: the keyboard does both.

| Data | Where |
|---|---|
| Addresses, card names / last four digits / expiry | Application Support/Autofill/autofill.json (0600), read on first use; the folder is excluded from backups (an earlier Application Support/autofill.json moves there) |
| Card numbers | keychain, internet-password items of creator 'KiCd' (`WhenUnlockedThisDeviceOnly`, not synced) |

Settings: "Addresses" (320) and "Payment Cards" (325): the list (add, edit, swipe or long-press to
delete; cards locked behind Face ID / the passcode like Passwords) and "Save and Fill" switches
(`autofill.addresses`, `autofill.cards`).

## Default browser

Settings ▸ Default Browser App opens the system settings (`openDefaultApplicationsSettingsURLString`,
iOS 18.3+, else the app's settings). iOS lists Kite as a browser choice only with Apple's
`com.apple.developer.web-browser` managed entitlement, which must be requested from Apple and is not
in `Kite.entitlements`. `UIApplication.isDefault(.webBrowser)` (iOS 18.2+, rate-limited) is asked once
per launch for the footer text.

## UI-test hooks (debug builds only)

`-KiteUITestData YES` (stores in a temporary folder with sample data, passwords, addresses and cards
in memory, no Face ID prompt), `-KiteOpenPanel library|readingList|history|bookmarkFolder|settings|passwords|about|clearHistory|savePrompt`
and `addresses|cards|addressPrompt|cardPrompt` (Autofill/AutofillUITestHooks.swift),
`-KiteAppearance dark|light`. They compile out of release builds.
