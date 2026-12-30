# Passkeys through Google Chrome (passkey relay)

Off by default. Settings, Passwords, Password settings: **Passkeys through Google Chrome** (`passkeyRelay`).
Code: `Sources/Kite/Passkeys/`. Ported from Thunder, a WKWebView browser of a friend, where it was built and
measured on 2026-12-07 and 2026-12-08 and confirmed with Touch ID on a real MacBook.

| File | What |
|---|---|
| `PasskeyScript.swift` | the page script: replaces `navigator.credentials.create` and `get` for publicKey requests |
| `PasskeyRelay.swift` | the native side: every check, preparing ahead, running a request, the failure message |
| `PasskeyHelper.swift` | the helper Chrome: start, DevTools protocol over pipes, tabs, documents, lifetime |
| `PasskeyCover.swift` | the cover over Chrome, and `OverlaySpace` for full screen |
| `PasskeyLog.swift` | the always-on log |
| `PasskeySelfTest.swift` | `-KitePasskeySelfTest YES` (debug builds) |

Hooks in existing files, one or a few lines each: `Preferences.passkeyRelay`, its `SettingsStore` entry and row in
`settings.html`, `WebEngine.configureFresh` (installs the script when the setting is on), `AppDelegate`
(self-test, Clear History forgets the remembered sites), `AgentTools.agentMayChange` (agents may not turn it on).

## The problem

WebKit runs WebAuthn (`navigator.credentials.create` and `get` with `publicKey`) only in Safari and in apps that
hold Apple's managed entitlement `com.apple.developer.web-browser.public-key-credential` ("Web Browser Public Key
Credential Requests"). Kite does not have it yet (requested on 2026-12-07, see docs/passwords.md, "Later:
passkeys"), so every passkey request fails with `NotAllowedError` and sites fall back to passwords or codes.
Thunder asked Apple for the same entitlement on 2026-11-29; that request is still pending.

**With the entitlement, this whole relay is unnecessary**: WebKit then shows the system passkey sheet itself.
"Removing it" below says how to take it out.

## The idea

Google Chrome has the entitlement. Kite starts the user's installed Google Chrome as a separate, hidden instance
with its own profile, loads the requesting site's own document into a tab there (same origin, real certificate),
runs `navigator.credentials.create` or `get` in that tab with the page's options, and hands the result back to the
page as a `PublicKeyCredential`. The system passkey sheet that macOS shows for Chrome appears over Kite's window;
everything else of Chrome stays hidden behind a cover that shows Kite's window as it was.

The passkey itself lives where the system keeps it (iCloud Keychain / Passwords app, a phone, a security key).
Chrome's own profile is only the frame around the call; nothing is saved there.

## The flow, step by step

1. **Page script** (`PasskeyScript`, document start, every frame, the page's own world). It keeps references to
   everything it uses before page scripts run, replaces `create` and `get` for `publicKey` requests, turns the
   options into their JSON form (buffers as base64url) and posts them to the `kitePasskey` handler. Other requests
   (`password`, `federated`) go to WebKit unchanged. `isUserVerifyingPlatformAuthenticatorAvailable` answers true,
   `isConditionalMediationAvailable` false (passkey autofill is not offered; a conditional `get` waits until its
   signal aborts, as a browser does while nothing is picked), `getClientCapabilities` a fixed set. Every page
   gets the same answers, so a page learns nothing about how Kite runs the request.
2. **Checks** (`PasskeyRelay.check`, before anything else happens). See "Security model".
3. **Chrome starts** if it is not running (`PasskeyHelper.start`): `posix_spawn` of Google Chrome's executable
   with `--remote-debugging-pipe --user-data-dir=<Kite support>/PasskeyHelper --no-startup-window
   --no-first-run --no-default-browser-check --disable-default-apps --hide-crash-restore-bubble
   --disable-background-networking --disable-component-update`, stdin/out/err on `/dev/null`, the two pipe ends on
   fds 3 and 4, its own process group, and "responsibility disclaimed" so Chrome answers for its own privacy prompts.
4. **One window, behind Kite** (`makeWindow`): `Target.createTarget` with `newWindow: true, background: true` at
   500x400 points centred on Kite's window (on the display in full screen), plus two more background tabs, then
   Chrome is hidden. All tabs exist from the start, because opening a tab later unhides Chrome.
5. **The site's document** (`load`): in a tab with scripts off (`Emulation.setScriptExecutionDisabled`) and every
   request blocked except the document itself (`Fetch.enable`, `Fetch.failRequest` for the rest), navigate to
   `https://<site>/robots.txt`; if that gives no document of the site, `https://<site>/`, then the path of the
   user's page without its query. The page is then emptied, its origin checked, and the site's cookies and storage
   cleared (`Storage.clearDataForOrigin`).
6. **Cover up** (`PasskeyCover.show`): the window server's exact picture of Kite's window goes into a borderless
   window over all of Kite's window (in full screen over the display, in a Space of its own). `show` returns only
   when the window server lists the cover on screen, plus one frame.
7. **Chrome forward** (`present`): Chrome's window moved to its spot, Chrome unhidden and activated
   (`yieldActivation` and `activate` on macOS 14+), the tab selected (`Target.activateTarget`), then a wait until
   `document.hasFocus()` is true in that tab (a few ms).
8. **The call**: `Runtime.evaluate` with `userGesture: true` runs `navigator.credentials.<kind>` with
   `PublicKeyCredential.parseCreationOptionsFromJSON` / `parseRequestOptionsFromJSON` and an `AbortController`.
   macOS shows its sheet ("Save a passkey?", "Sign in") as a child window of Chrome's window; the cover cuts a hole
   wherever a new window of the request appears (Chrome's sheet or dialogs, the system's "Allow Google Chrome to
   access your accounts with saved passkeys?" alert, password prompts). If nothing has appeared after 2 s the cover
   opens over Chrome's whole window, so whatever Chrome shows there can be seen.
9. **Result**: `credential.toJSON()` comes back as JSON, the page script rebuilds a `PublicKeyCredential`-shaped
   object over the real prototypes (so `instanceof` holds), and the page's promise resolves. A page that navigated
   away meanwhile gets nothing. Errors keep their DOMException name; Chrome's message goes to the log only.
10. **Afterwards** (`finish`): Kite takes the front back, the keyboard goes where it was, Chrome is hidden, the
    cover fades, the site's cookies in the helper profile are cleared, and the tab stays ready for the next request.
    A failure that the user could not see gets a short message at the top of Kite's window (`PasskeyMessage`).
11. **Between requests**: Chrome is stopped with `SIGSTOP` on its whole process group 3 s after the last use and
    resumed with `SIGCONT` when needed; see "Lifetime".

Ending a request: the page's `AbortSignal`, a click on the cover outside the sheet, the site's timeout (Chrome
ends the call), and Kite's own ceiling of the site's timeout clamped to 30 to 300 s plus 10 s (Chrome is killed).

## What was found, and the evidence

All measurements below are from Thunder's investigation on test Macs with Google Chrome 157 and webauthn.io,
recorded with a window list sampler (about 110 to 300 samples a second), screen recordings and VNC stills, unless
they say Kite.

**Chrome refuses a synthetic document.** The first relay served an empty document of the right origin through the
DevTools protocol (`Fetch.fulfillRequest`). With a real profile Chrome answered at once, in 0.1 s:
`NotAllowedError: WebAuthn is not supported on sites with TLS certificate errors`, also when the document was
fulfilled at the response stage. A fulfilled document has no certificate. Earlier tests had passed only because
they used Chrome's virtual authenticator (`WebAuthn.addVirtualAuthenticator`), which skips that check, so a test
with it proves the round trip, not the real path. The fix is the site's own document over the network: a small one
(`/robots.txt`) with the site's scripts off and every other request blocked, so none of the site's code runs.
login.microsoftonline.com answers `/robots.txt` with an empty 404 and `/` with a redirect to office.com, hence the
two fallbacks (home page, then the user's page path).

**A refresh tag survives "scripts off"** (found in Kite on 2026-12-09, Chrome 158). Every request on
idmsa.apple.com (Apple ID sign-in) failed with "unreachable the document changed": its `/robots.txt` (a 404 page)
and its home page both carry `<meta http-equiv="refresh" content="0;URL=...">` to another Apple host, which Chrome
follows with scripts disabled. The relay blocked that navigation with `BlockedByClient`, and Chrome then commits
its error page (origin `null`) in the tab, so the document was gone just before the call. Reproduced in Chrome 158
over the protocol: blocked, the tab ends on `chrome-error://chromewebdata/`; failed with `Aborted`, Chrome commits
nothing and the site's document stays; `window.stop()` at the check is too late for a 0-second refresh. Now every
other document request of a helper tab is aborted, and once the document is loaded and checked not even one of the
same origin replaces it (`PasskeyHelper.decide`). A redirect of the first load to another origin then reports
`net::ERR_ABORTED`, and the next path is tried. Should the document change anyway, the request loads it once more.

**Slow starts on the owner's Mac** (2026-12-09, Chrome 158, macOS 27): "Chrome started" came 5.6, 12 and 23 s after
the click, against about 1 s in Thunder's measurements; a headless Chrome 158 with the same switches answered the
protocol after 0.4 to 0.8 s. The log now has each step: "Chrome answered after", "Chrome's window and tabs ready
after", and per document path its outcome and time.

**Chrome must be the active app with a focused page.** With Chrome not active, `create` worked only while the page
still had focus; after a sheet had closed while Chrome was behind, or for a window created in the background,
Chrome refused with "The operation is not allowed at this time because the page does not have focus." Restoring
focus without activating Chrome was tried with DevTools input events, `window.focus()` and focus emulation; none
was reliable. `Page.bringToFront` and `Target.activateTarget` activate Chrome. So a request makes Chrome the active
app, and waits for `document.hasFocus()`: a call 12 ms after activation, without that wait, failed with the focus
error. The consequence the user sees: **Chrome's menu bar** while the sheet is up.

**No fully off-screen window.** Chrome clamps `Browser.setWindowBounds` so that 40 points stay on screen (asked
for x = -3000, got -460). The window therefore sits behind Kite's window, at the spot where the sheet should appear,
and the cover hides it. Headless Chrome, a minimised window and `--app` windows were not tried in this work; with
the focus rule above they would need an active, focused, visible page all the same.

**Chrome launched normally takes the front.** Started by `posix_spawn` it became the active app about 1.1 s after
start (AppKit's launch activation). With `--no-startup-window` it does not; `Target.createTarget` with
`background: true` makes a window behind the active app without activating it.

**Chrome cannot be another app.** `_LSSetApplicationInformationItem` (ApplicationType UIElement) on Chrome's
process returns 0 and changes nothing: the Dock tile stays. A copy of Chrome's bundle with its own Info.plist is
killed at launch (the signature binds the Info.plist); without an Info.plist its GPU and network processes quit.
LaunchServices ignores identity or type changes to a running app from another process. So **a second Chrome Dock
tile** (and app switcher and Force Quit entry) shows while the helper runs.

**LaunchServices sends Chrome clicks and links to the first-started instance.** With the helper running alone and
stopped: `open -a "Google Chrome"` brought the stopped helper forward (Chrome's menu bar, no window) and started no
Chrome; Force Quit listed "Google Chrome (not responding)"; a link went into the helper's profile and, once it
resumed, showed its window. With the helper started before the user's Chrome, `open -a` and links still went to
the helper. With the user's Chrome started first, both went to the user's, also right after a passkey request.
Hence the lifetime rules below.

**Picture in picture is no way into a full screen Space.** Chrome's document picture-in-picture window floats over
other apps' full screen Spaces, and its document had focus after Chrome was activated, but `get` from it failed
with the same TLS error (the PiP document is `about:blank`), and activating Chrome brought its main window on
screen too. No other window of another app can enter Kite's full screen Space. So in full screen macOS slides to
the desktop Space for the request and back, and the cover has to hide that.

**The two private Space calls return garbage on macOS 27.** A window stays put during the slide only in a Space of
its own above all others (SkyLight: `SLSSpaceCreate`, `SLSSpaceSetAbsoluteLevel`, `SLSShowSpaces`,
`SLSAddWindowsToSpaces`; undone with `SLSRemoveWindowsFromSpaces`, `SLSHideSpaces`, `SLSSpaceDestroy`). A window on
every Space, or a full screen auxiliary window, slides with one of the Spaces (0 moved samples of 384 for the own
Space, about 25 moved samples each way for the others). On macOS 27, `SLSSpaceSetAbsoluteLevel` and
`SLSShowSpaces` hand the work to the window server asynchronously and return whatever was left in the return
register (SkyLight disassembled with lldb; a test program got -1342177280 on one Mac and 44761088 on another, with
the Space working on both). Thunder first treated a non-zero answer as failure, which on one MacBook sent every full
screen request to the sliding fallback without a word in the log. Now the answers are ignored and success is asked
of the window server: `SLSCopyWindowsWithOptionsAndTags(connection, 0, [space], 0x2, ...)` must list the cover in
its Space (2 to 24 ms after the add call); otherwise, or when the cover is not on screen 0.2 s later, the cover
falls back to every Space (it slides, but shows) and the log says why. `SLSCopySpacesForWindows` does not list the
overlay Space, so it cannot be used for the check. All these symbols are looked up at run time with `dlsym`;
missing ones mean the fallback.

**The cover must be on screen before Chrome is.** Without waiting, Chrome's window came on screen 19 ms before the
cover. `show()` now waits for the window server to list the cover as on screen, plus one frame.

**The cover must not be opaque to the window server.** If Chrome's window counts as fully covered, Chrome treats
itself as hidden and drops the request. The cover window is `isOpaque = false`; everything it draws is opaque.

**The sheet is a child of Chrome's window.** Ordering Kite's window just below the sheet puts it below the whole
group, so the sheet cannot be shown "inside" Kite; the cover with a hole is the way.

**macOS refuses to hide the active app.** `hide()` returns false while Chrome is active; after Kite takes the front
back, Chrome hides 0.3 to 0.56 s later (the sheet's closing animation), so `park()` retries every 20 ms for a second.

**A stopped Chrome is not a problem.** Stopped with `SIGSTOP`, the helper uses 0.00 CPU seconds a minute (hidden but
running: 0.06) and answers the first protocol message 1 to 2 ms after `SIGCONT`. When the app is killed while Chrome
is stopped, the kernel sends the orphaned stopped process group `SIGHUP` and `SIGCONT` and Chrome quits. A helper
left from a crash that still holds the profile is ended at the next start (its pid is in `SingletonLock`).

**Pipe descriptors.** Pipe ends that already sit at fds 3 or 4 keep close-on-exec after `dup2` to the same number,
and Chrome then exits with "Remote debugging pipe file descriptors are not open". The pipes are first moved above 4.

**First run on a Mac.** macOS asks once "Allow Google Chrome to access your accounts with saved passkeys?". The
cover opens a hole over it.

**Cancel in the system sheet.** Chrome then offers its own "Choose where to save your passkey" (Apple Passwords, a
phone or tablet, the Chrome profile, a security key); it shows through the cover and its Cancel ends the request.

**Which pages show they will use passkeys.** Of 25 common sites opened signed out, the capability checks ran at load
on 6 sign-in pages (accounts.google.com, github.com/login, login.microsoftonline.com, facebook.com,
dropbox.com/login, instagram.com) and x.com focused a passkey field; none of the home and content pages (Google,
Amazon, Apple, YouTube, Wikipedia, Reddit, news) did. Hence the strong and weak signs in "Preparing ahead".

### Timings (Thunder, Chrome 157, 2560x1440 display)

| | |
|---|---|
| Before preparing ahead, Chrome starting for each request | 2.2 to 3.0 s from the call to the sheet |
| Chrome start (hidden, no window on screen, front app unchanged) | 0.96 to 1.02 s |
| Preparing the site's document | 0.7 to 1.0 s |
| Prepared, windowed: cover up / Chrome in front | 0.05 to 0.09 s / 0.10 to 0.15 s after the call |
| Prepared, windowed: first frame of the sheet | `get` 0.19 s, `create` 0.69 s (the system's create sheet takes 0.4 to 0.6 s after Chrome is active, also in Chrome alone) |
| Prepared, full screen: sheet visible | 0.36 to 0.41 s |
| Cold request (helper not running) | 2.92 s |
| Helper memory (footprint) | about 200 MB with one site ready, 260 to 276 MB with three |
| Dock click on the helper's tile, to the user's Chrome in front | helper ended in 22 to 30 ms, user's Chrome about 0.1 s later |

## Preparing ahead

A page that shows it will use passkeys has its site's document loaded in the helper before the click, so the click
only brings Chrome forward. Strong signs start the helper (beside the user's own Chrome, or while Chrome is not
the default browser, see below): focus in
a field with `autocomplete="... webauthn"`, a conditional (`mediation: 'conditional'`) request, or a site where a
passkey request started before (the last 50 origins, in Kite's defaults under `passkeyRelaySites`; Clear History
empties it). Weak signs (the three capability questions) prepare only in a helper that already runs. Once per
site in 30 s, top page or a frame of its own origin only, never a private tab, three sites ready at a time. The
site sees one request for its `/robots.txt`.

## Lifetime beside the user's own Chrome

Because LaunchServices routes to the first-started Chrome:

* The helper stays between requests while a Google Chrome of the user's runs that started before it, or while
  Google Chrome is not the default browser (`PasskeyHelper.mayRunAlone`): then no link from another app goes to
  Chrome, and the Dock, Spotlight and `open -a` are answered by the hand-off below. Only when Chrome is the default
  browser and none of the user's runs does it start for the request and quit right after it, and preparing ahead does
  not start it (a link would be lost in a stopped helper).
* It quits when another Chrome starts after it, when the user's Chrome quits while Chrome is the default browser,
  after 5 minutes unused, at logout, restart and shutdown (`NSWorkspace.willPowerOffNotification`; stopped, it
  could not answer the quit), and when the setting is turned off.
* When anything outside Kite brings it forward between requests (Dock, app switcher, `open`, a link), Kite ends it
  at once (stopped, it has done nothing with what it was sent) and, once macOS has let it go, opens Google Chrome,
  which brings the user's own forward or starts it.

## Full screen

Kite uses macOS full screen, so a request from a full screen window makes macOS slide to the desktop Space (where
Chrome's window is) and back. The cover fills the display at a level above the menu bar and the Dock, in its own
Space (above), so the display keeps showing Kite's picture with the sheet in the middle during both slides. A
page's element full screen (Kite's own borderless window, docs/page-fullscreen.md) is treated the same way when the
window covers its display. Thunder's custom "holder window" full screen does not exist in Kite and was left out.

## What the user still sees

* The system sheet in the middle of Kite's window, which keeps its active look (the cover is its exact picture).
* Chrome's menu bar while the sheet is up.
* A second Google Chrome tile in the Dock (and in the app switcher and Force Quit) while the helper runs.
* In full screen: no slide, Kite's picture and the sheet. On macOS versions where the Space calls fail, the
  fallback cover slides with the desktop (the log says so).
* While Chrome starts or the site's document loads (the helper was not ready): "Opening Google Chrome for the
  passkey…" at the top of Kite's window, until the cover goes up.
* A failure that showed nothing: a short message at the top of Kite's window for six seconds.
* A request Kite refused while the user looks at the page, at most once a minute per site: a page asking without a
  click ("To use a passkey here, click the site's passkey button"), and a sign-in frame of another site after a
  click ("Passkeys in another site's sign-in frame don't work through Chrome yet").

## Security model

What the relay trusts:

* **WebKit**, for the requesting frame's security origin (`WKFrameInfo.securityOrigin`) and the page's address
  (`WKWebView.url`). Nothing the page sends about where it is counts.
* **The user's own input events**, seen by an app event monitor (`NSEvent.addLocalMonitorForEvents`): a left
  mouse down or a key press in that very web view, within 5 s, while Kite is active and the window is key, used
  once. A page cannot make these. AI agents' clicks go to the web view directly and never pass the monitor; tabs an
  agent is driving, agents' hidden windows and preloaded pages are refused anyway.
* **Google Chrome**, after checking its code signature against Google's team (`anchor apple generic and
  certificate leaf[subject.OU] = "EQHXZ8M8AV"`). Chrome then applies its own WebAuthn rules (public suffix list,
  certificate, user verification), and macOS shows its own sheet.

Checks on every request: https only; the frame must have the top page's origin (a site embedding another one would
have that other origin as a top-level page in the helper, which is not how the site saw it); the relying party ID
must be the frame's host or a parent domain of it with a dot (`login.example.com` may use `example.com`; Chrome
rejects public suffixes like `co.uk`); options under 256 KB; one request at a time; one gesture per request.

What a malicious page **can** do: ask for a passkey for its own origin after the user clicked in it, exactly as in
Safari; learn that the browser "has" a platform authenticator; cause one `/robots.txt` request to its own origin
from the helper (strong signs only start Chrome beside the user's Chrome; at most once per site in 30 s); make the
helper Chrome start when the user's Chrome is open; send arbitrary JSON to the handler, which only ever answers with
an error name.

What it **cannot** do: request a passkey for another site (origin and relying party checks, then Chrome's own);
start a request without the user's click or key press in that page; run a request from a cross-origin frame; read
anything of the helper profile; get Chrome to load anything but the document of its own origin (every other request
is blocked, scripts are off); see how the request is run (the answers are the same everywhere).

What the helper Chrome sees: the site's document (`/robots.txt`, or the home page, or the page path without query),
the request's options (challenge, user name and id for a registration, allowed credential ids), the resulting
credential. Cookies the document sets are cleared after loading and after each request. The profile lives in the Kite
profile's folder (0700) and holds only what Chrome writes for itself.

The log (`~/Library/Logs/Kite/passkey.log`, `<KiteDataDir>/Logs` in test runs, 200 KB plus one older copy) holds
steps, timings, window sizes, error names and hosts; never paths, queries, options, challenges, user names or
credentials.

Limits: a page can make the user click "Continue" on a sheet for its own origin, as anywhere. With a Kite profile
per process, two Kite profiles each run their own helper, and each counts the other's helper as "the user's Chrome".
The relay uses private SPI (SkyLight Space calls, `CGWindowListCreateImage` looked up at run time,
`responsibility_spawnattrs_setdisclaim`) that a macOS update may change; each has a fallback.

## Enabling and testing it in Kite

* Turn it on: Settings, Passwords, Password settings, **Passkeys through Google Chrome**. Tabs open at that moment
  get it from their next page on. Google Chrome must be installed.
* Self-test (debug build, never starts Chrome, no network):
  `Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -agentAPIEnabled NO -KitePasskeySelfTest YES`.
  It covers the off default, the setting, the refusals (no click, another site's relying party, a suffix without a
  dot, a parent domain passing), the origin rules case by case, which pages prepare (dry run), private tabs, Clear
  History, the refusal after turning it off, Chrome's signature check, the full screen cover's own Space (with a
  small window far off screen) and the log's rotation and contents.
* By hand (needs a desktop session and Google Chrome): a debug build with its own data folder and a mock keychain
  for the helper, so nothing reaches the login keychain or the real Kite profile:
  `Kite -KiteDataDir "$(mktemp -d)" -restoreSession NO -passkeyRelay YES -KitePasskeyTest mock https://webauthn.io`.
  Type a user name, click Register: the "Save a passkey?" sheet appears over Kite. Then Authenticate. Then the same
  in full screen. `passkey.log` in `<data dir>/Logs` shows each step. `-KitePasskeyTest` (debug builds only) also
  takes `nofreeze` (no `SIGSTOP`), `nospace` (full screen fallback) and `virtual` (Chrome's virtual authenticator:
  proves the round trip without Touch ID, but skips Chrome's certificate check).
* With Touch ID, on a real Mac: register a test passkey on webauthn.io and sign in with it, windowed and in full
  screen, then delete it in the Passwords app.

## Removing it once Kite has the entitlement

1. Delete `Sources/Kite/Passkeys/` and this document.
2. Remove the hooks: `PasskeyRelay.shared.install` in `WebEngine.configureFresh`, `PasskeySelfTest.runIfRequested`
   and `PasskeyRelay.forgetSites()` in `AppDelegate`, the `passkeyRelay` entry in `Preferences` (also its registered
   default), `SettingsStore` and `settings.html`, and `"passkeyRelay"` in `AgentTools.agentMayChange`.
3. Optionally delete the helper's leftovers on users' Macs once: `<support>/PasskeyHelper` and the
   `passkeyRelaySites` default.
4. Follow docs/passwords.md, "Later: passkeys", for the entitlement itself.
