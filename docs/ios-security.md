# Security and privacy review fixes (iPhone and iPad)

What a review of `ios/integration` found and how each is closed. Tests:
`iOS/KiteTests/SecurityReviewTests.swift` (with `PreloadTracesTests`), `PredictLinkTests`,
`AutofillTests`; on the Mac `PreloadSelfTest` and `AutofillSelfTest`.

| # | Finding | Now |
|---|---|---|
| 1 | Performance mode: a page could make Kite load another site hidden, with its cookies (rel=next, a fake search page, a press that became a scroll) | Every link kind follows `Preloader.linkLoads` (docs/ios-preload.md, "Which links may load at all"): another site only without a query and only from a built-in engine's results page; `isSearchResults` knows only Kite's engines and search keywords; presses count toward the rate limit; every hidden load sends `Sec-Purpose: prefetch;prerender`. The Mac had the same three holes; fixed there too (its press keeps loading the page's own site with a query: a mouse-down is followed by the click, it doesn't turn into a scroll). |
| 2 | The iPhone pill showed the page's title for pages without a host | `Tab.addressText` for both chromes (through `AddressField.displayText`, which the Duo pass had turned to the title again) and the collapsed iPad bar: blob: shows its creator's host, data: "Data URL", file: the file's name, about: nothing. Titles stay titles (tab cards, tab bar), as in Safari. |
| 3 | Address autofill filled fields the user could not see | `visible` in the shared `AutofillScript` (docs/autofill.md): opacity, size, clipping, covering, and a gap rule for fields off screen. |
| 4 | Files from other apps | Loaded with `loadFileURL` limited to their own folder, scripts off, the address is the file, no password or address fill in them. See "Web archives" below. |
| 5 | `kite://open?url=` and the intents took any scheme | Only http and https (`BrowserViewController.externalWebURL`); files have their own entry (`open(file:)`). |
| 6 | Cards in frames of other sites | Offered only for a card number field; every card fill there asks first. Same on the Mac. |
| 7 | Password export left in tmp after a crash; import read any size | Leftover `tmp/KiteExport-*` removed 5 s after launch on a background queue (only folders older than the launch); imports over 20 MB refused unread. |
| 8 | Background tabs' dialogs showed over the tab on screen; alert loops | A dialog waits until its tab is shown (answered "no" if the tab closes or sleeps first; hidden preloaded pages never show one: `PreloaderGuard` drops them). From a page's third dialog on, "Don’t Allow More Dialogs". |
| 9 | Pages preloaded and never opened left their site's data | `PreloadTraces` (docs/ios-preload.md, "Traces"). |
| 10 | Test hooks in release builds | `UITestSupport` (`-KiteUIDemo`, `-KiteTestURLs`), the launch log (`-KiteLaunchLog`, `KITE_LAUNCH_LOG`) and the bench switches and log (`KITE_BENCH`, `KITE_BENCH_LOG`) are compiled only in Debug and the Bench configuration (`KITE_BENCH`, which the benchmarks build). Every other `-Kite…` hook was already inside `#if DEBUG`. Left in Release: `KITE_BLOCKER_LOG` (prints the blocker's memory log, nothing else). |
| 11 | Backups, card numbers, Clear History | Predict folder and `Autofill/` (autofill.json) excluded from backups; Clear History's "Download List" category (from the Settings pass, merged in) clears the list for its time range, and "All Time" history clears favicons and the privacy report (`BrowsingDataCleaner.clear`). Not done: the Predict salt in the keychain, `.userPresence` on card items (below). |

## Web archives

Measured in the iOS 27 simulator (`testWebArchiveFromAnotherApp`, printed as `WEBARCHIVE FACTS`),
with an archive made from a page at `https://victim.example/login` whose script appends " ran" to
the title (so the archive holds "static ran", and a script running again shows "static ran ran"):

- WebKit alone (`loadFileURL` with read access to the file's folder, scripts on): the archive's
  script runs again ("static ran ran") with `location.origin` `https://victim.example` and
  `location.href` the saved address. `document.cookie` was empty, although the data store held a
  cookie for victim.example: WebKit does not give an archive's page the site's cookies. Storage
  of that origin was not measured.
- `webView.url` and the back list item stay the file URL; WebKit asks for one navigation policy
  only (the file, type `.other`): the archive's page under its saved address gets no decision of
  its own.
- Scripts off for that one decision (`allowsContentJavaScript = false`) keep them off for the
  archive's page: the title stays "static ran". This is what Kite does for every main-frame
  file: navigation (`TabWebDelegate`).
- In Kite the tab's address is the file (`Victim.webarchive`), the title the archive's own, and
  no script of it runs.
- The page's frames still report the saved origin, which Kite's password and address fill go by
  (`frameInfo.securityOrigin`): an archive could have had victim.example's saved login offered
  and sent by its own form anywhere. Neither fills a page whose address is a file
  (`PasswordManager.fills(pageAt:)`, both message handlers).

## Measurements

`PreloadTraces` (finding 9), iOS 27 simulator, `testAnUnopenedPagesCookiesGoAndAVisitedSitesStay`
(printed as `PRELOAD TRACES`):

- Removal is decided when the hidden page drops (noted at once, hashed into the Predict folder)
  but done 10 s after the last such drop, in one batch: a burst of dropped guesses (typing a
  query, scrolling past links) costs one data-store request, not one per page. Every step is
  asynchronous in WebKit's processes; the main thread only matches record names.
- Fetching and matching the data records: 8 records, 1 matched, 4.5 s until WebKit answered.
  The page's cookies were gone within the test's 20 s wait; WebKit's completion for the removal
  itself came much later (once 148 s, once not within 5 s of the data going). The simulator logs
  WebKit's network process failing to take its RunningBoard assertions, which slows every data
  store request there; a device needs its own measurement (below).

## Not done, and why

- **The Predict salt in the keychain** (11a). The salt is made and read by the Mac's
  `SearchPredictorFiles` (compiled into both apps) and `Predict.forget()` relies on emptying the
  folder to start a new salt. With the folder out of backups, a backup no longer holds the salt
  or the hashes, which was the finding; the keychain would add protection only against someone
  who can already read the app's container on the device, where the keychain item is readable
  too after first unlock. Moving it means an iOS-only branch in a shared file plus a forget path
  for the item.
- **`.userPresence` on card numbers** (11c). Feasible: the list screen reads only
  `autofill.json`, never the keychain. It needs the `LAContext` of Kite's own Face ID prompt
  passed to the keychain read (today `PasswordAuth` answers with a Bool, so the system would ask a
  second time), the existing items rewritten with the access control, and it cannot be tested in
  the unit tests (they use the in-memory backend) or the simulator without enrolled Face ID. Left
  for a change with a device at hand.
- **Clear History for a time range** keeps favicons and the privacy report (as before; "all
  time" removes both, as it already did).

## Only a device or a signed build can confirm

- That `Sec-Purpose` reaches servers over HTTP/2 and HTTP/3 (checked over HTTP/1.1 on loopback).
- The cost of `PreloadTraces`' removal with a real profile's hundreds of data records.
- Web archives and HTML files handed over by Files, Mail and AirDrop (the tests open copies
  directly).
- The dialogs over a real app switch and Stage Manager windows.
