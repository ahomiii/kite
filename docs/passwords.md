# Passwords

Kite saves, fills, updates and manages website passwords like Brave/Chrome, with the
macOS keychain as the only place secrets live. Everything is in `Sources/Kite/Passwords/`
plus the Passwords section of `Resources/Pages/settings.html`.

| File | What |
|---|---|
| `PasswordStore.swift` | `SiteOrigin`, `Login`, storage backends (keychain, in-memory for tests), metadata plist, password generator |
| `PasswordScript.swift` | the content script (isolated world, all frames) |
| `PasswordManager.swift` | message handler, fill/save rules, LocalAuthentication, settings, test hooks |
| `PasswordUI.swift` | "Save/Update password?" bubble and autofill dropdown (child windows) |
| `PasswordsPage.swift` | `passwords.*` bridge commands of Settings ▸ Passwords & autofill, CSV import/export |

## Storage

* A provisioned release stores Kite’s internet-password items in its own data-protection keychain access group (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, isolated to Kite's signed team and bundle group, with no per-item biometric ACL). Existing items saved under `.biometryAny` by older builds are migrated once with a single Touch ID prompt so launches, updates, saves, syncs, and website autofill never prompt. Viewing, copying, editing, deleting, or exporting passwords in Settings ▸ Passwords still asks for Touch ID (or login password) when `Require Touch ID or your password` is enabled (default on, 60 s grace per Settings tab).
* Package with `KITE_SIGN_IDENTITY` and `KITE_PROVISIONING_PROFILE` set to the authorized identity and macOS profile for `com.arturberkovics.kite`. The build verifies the application's signature and the profile's certificate, identifier and keychain group. Debug builds have no access to the release group.
* The signed (iCloud) release build gets this group too: `scripts/signing/find-profile.py` adds `keychain-access-groups: [<team>.com.arturberkovics.kite]` whenever the profile allows it (the team's Direct profile allows `<team>.*`). Without it, every file-keychain item trusted only the exact build that saved it: 108 of the owner's logins were locked to ad-hoc test builds, so after Touch ID the silent read failed and nothing was filled.
* The first launch with the group copies, once and silently, the older logins it can read (`copyReadableLegacyLoginsOnce`). Locked ones can't be read without one macOS dialog each: import them again from the other browser (they are new to the protected store, so nothing conflicts). **Copy logins** in Settings does the same silent copy and reports how many are locked.
* Never write to a file-keychain item Kite can't read: its "encrypt" right is open to every app, so the write succeeds, but afterwards no app can read the item and Kite can't delete it (`KeychainBackend.write` refuses).
* Builds without this profile can use existing Kite-tagged file-keychain items after Touch ID if their ACL already permits the read. Ordinary reads suppress the file-keychain password dialog. If access is refused, **Kite → Passwords → Unlock saved passwords** retries the affected entries after Touch ID. Choosing **Always Allow** in the macOS prompt records trust for the current signature. Kite checks this with a silent read. A provisioned build offers **Passwords → Settings → Copy logins** when it finds older entries. Copying is explicit and may require the old keychain password for each item. It preserves the originals, skips destination entries and verifies each copied secret.
* Only attributes are read at launch (one query, no prompt); a secret is read on a background
  queue only when it is filled, revealed, copied, compared or exported.
* `~/Library/Application Support/Kite/passwords.plist`: "never save" origins and per-login
  last-used time / use count, keyed by a truncated SHA-256 of origin+username (no usernames,
  no secrets).
* Notes from imported CSVs are not stored (they would be plaintext keychain attributes).
* Password sync (docs/login-sync.md, Passwords; `PasswordSync.swift`, default profile only): logins saved,
  changed or deleted while Kite runs are sent from memory; turning it on asks Touch ID once to send the stored
  ones; other devices' logins are written with `PasswordStore.applySynced` / `KeychainBackend.writeSynced`,
  never prompting, never into an item Kite can't read, and never leaving a login without an item. Its state
  (`LoginSync/Passwords.state`) holds keyed digests and times only; their key is in the keychain, not in the file.

## Capture (content script)

Injected at document end in every frame into `WKContentWorld.world(name: "Kite")` (Kite's one isolated world, shared with its other scripts);
its `kitePasswords` handler exists only in that world, so page scripts can neither see the
script nor post to native.

Cost on pages without a password field: one `querySelector('input[type=password]')`, the same
check 7 more times with back-off during the first ~20 s (late SPA forms), one `focusin`
listener (catches forms that appear later, shadow DOM, type switches) and one `mousedown`
listener (remembers what was pressed). No MutationObserver:
a subtree observer was measured to make DOM-heavy pages ~3× slower (20 000 inserts: 5 ms →
17 ms), the back-off checks cost nothing measurable (5 ms vs 5 ms; setup < 1 ms). The functions
and tables for a password field are made when one is first used (`build`).

Once a password field exists it classifies fields (autocomplete tokens first, then
name/id/placeholder heuristics): login, sign-up (new + confirm) and change-password
(current + new + confirm); one-time-code, `cc-*`, OTP/PIN/CVC-like and ≤ 6-character fields
are ignored. Username = `autocomplete=username|email` field or the last text/email/tel input
before the password (also a hidden `autocomplete=username` field on change forms).

It reports a submission on `submit`, Enter, and clicks on buttons/links when a password
field has a value; native waits for a success signal before offering to save: a main-frame
navigation or URL change (incl. `pushState`), the password field disappearing within ~9 s
(fetch/XHR logins), or `pagehide`.

## Save / update bubble

`PasswordUI.showSavePrompt(_:controller:anchor:)` — a borderless child panel at the top
right of `controller.webContainer`, or under `anchor` when given. Username editable,
password masked with an eye toggle, buttons Never/Save ("Update password?": Not now/Update).
A suggested strong password is saved right away and shows "Password saved". Clicking
elsewhere, switching tabs or Escape closes it; the offer stays available:

```swift
// For the omnibox key icon (Brave UI):
NotificationCenter.default.addObserver(forName: .passwordOfferDidChange, …)  // object: WKWebView
if let offer = PasswordManager.shared.offer(for: tab) {
    PasswordUI.showSavePrompt(offer, controller: controller, anchor: keyButton)
}
```

Rules: nothing is offered if the same username+password is already saved; same username
with a different password → Update; change form without username → updates the login whose
password was the "current" one (or the only one).

## Autofill

* Pressing a username or current-password field (or its label), moving into it with Tab, or
  pressing the down arrow in it shows a dropdown (non-activating child
  panel) under the field: saved logins of the site, then logins of other subdomains of the
  same registrable domain (with their host shown), then "Manage passwords…". New-password
  fields get "Suggest strong password" (20 chars, CSPRNG, all 4 classes, no look-alikes).
  Position = field rect in the top viewport (summing same-origin iframe offsets, visual
  viewport scroll/scale) × `pageZoom`, plus `obscuredContentInsets`. Scroll, resize, typing,
  blur, Escape, Tab, tab switch and navigation hide it. Arrow keys and Enter work (trusted
  key events only).
* Against clickjacking, as in Chrome: a page's own `focus()` (or `autofocus`) never opens the
  dropdown, only trusted input on that field does, and a click or Enter less than 0.5 s after
  the dropdown appeared or moved is ignored (`PasswordUI.earlyInput`; also for addresses and cards).
* Filling uses the native `HTMLInputElement` value setter + `input` and `change` events
  (React/Vue/Angular see it), executed in the isolated world in the exact frame, after the
  script re-checks `location.origin` against the origin native verified.
* Fill on load needs a field the user can see (`seen` in the script): not outside the page, under
  0.1 opacity, clipped away (`overflow`, `clip`, `clip-path`) or under 8 px, itself or through an
  ancestor. Below the fold, or further down in a scrolling part of the page, is fine. A form that
  fades or slides in is looked at again with the same back-off as a late one. A form covered by
  something else on the page isn't detected.
* Fill on page load (Chrome behavior, setting "Sign in automatically", default on): only
  when exactly one login matches the exact site, the form is a visible login form, the origin
  is secure (https or loopback), and the frame is the main frame or same-origin with it.
  Never over plain http, never overwriting typed values. On top of Chrome's rules, the page
  must either have had a user gesture (`navigator.userActivation.hasBeenActive`, e.g. the
  form appeared after the user clicked "Sign in" in an SPA), or the form must be the only
  visible login form of a top-level page. Ordinary login pages still fill like in Chrome,
  but a page can't harvest the password on load through a hidden, duplicated or framed
  form: those only fill from the dropdown, after a click. Safari's stricter "click first"
  behavior is one toggle away.
* Related logins ("same site", offered in the dropdown, never filled on load) use the
  Public Suffix List with private suffixes: `alice.github.io` and `evil.github.io` are
  different sites.

## Security

* Native trusts only `message.frameInfo.securityOrigin` (never page-provided origins) and
  only messages from the isolated world.
* Cross-origin iframes are never filled and get no dropdown; saving from them is allowed
  (stored under the iframe's own origin). "Same origin" is judged against the document on
  screen (the origin recorded at the last main-frame commit), not `webView.url`, which
  already names the next page while a navigation is pending.
* An http login may be offered on the https version of the site, never the reverse.
* Secrets are never logged; test logs print origins and usernames only.
* In Settings ▸ Passwords & autofill, revealing, copying, editing, deleting and exporting follow the password-manager authentication preference (`Require Touch ID or your password`, default on). The grace period belongs to the settings page that
  authenticated and ends when it navigates or closes. Turning "require authentication" off
  always asks (even within the grace period); turning fill-on-load or private-window fill on
  asks like revealing a password. Copy marks the pasteboard item concealed and clears it
  after 60 s. Export asks for confirmation and writes the CSV with mode 0600; names and
  usernames starting with = + - @ get a leading ' (spreadsheet formula injection), passwords
  are written exactly as saved.
* Tabs an AI agent drives never get the `passwords.*` bridge commands, and agents can't
  open, read or script kite:// pages at all.
* "Driven" means an agent's own tab, or a tab of yours while an agent works in it and for a minute after
  (docs/agent-api.md, Behaviour notes).
* A tab an AI agent is driving (while its session is active) gets no fill on load and no
  suggestions dropdown: an agent's script could read the field, and its key presses could
  pick a login. There a saved login is filled only by the agent's `fill_saved_login` tool,
  which asks you each time. Wherever a saved password is filled (on load, from the dropdown,
  by that tool), agents' `evaluate_js` is off until the page navigates (a pushState or
  #fragment change doesn't count), and nothing is filled into a page an agent script already
  ran in. `AgentHooks.DocumentMark` (Agent/AgentUI.swift).
* Known inherent limit: once filled (by a click, or on load), a page's own scripts can read
  the field value, as in every browser. Fill on load is limited as above for that reason.

## Private windows

Never capture or save (the private script variant has no capture code at all). Filling saved
logins is allowed, like Chrome; setting "Fill passwords in private windows" turns it off,
and then no script is injected in private windows. Private means the window's own in-memory store: a
named profile whose data lasts only for the session (Ventura with a WebKit that can't keep a second
store) still offers to save.

## Settings ▸ Passwords & autofill

Accounts on the left, the selected one on the right (show/copy/edit/delete), search, Add,
settings (offer to save, sign in automatically, private-window filling, require auth),
import/export, "Never saved" list. Menu: Kite ▸ Passwords (⌥⌘A);
kite://passwords lands here. Site icons are only those Kite already has from visits: listing logins
never contacts their sites. A shown password is forgotten when you leave it. Bridge commands:
`passwords.list/icons/reveal/copy/update/add/delete/export/import/never.remove/settings.set/generate`.

Import reads CSV by header names: Chrome/Brave/Edge/Arc (`name,url,username,password,note`),
Safari (`Title,URL,Username,Password,Notes,OTPAuth`), 1Password (`Title,Url,Username,Password,…`),
Firefox (`url,username,password,…`), Bitwarden (`login_uri,login_username,login_password`).
Existing logins are never overwritten: identical rows are skipped, different ones reported as
conflicts; rows without a password or with a non-web URL (android://) are skipped.
Export writes Chrome's format.

## Testing without disturbing anyone

All hooks need a **debug build** and `-KiteBackground YES -KitePasswordTest YES`, passed as
launch arguments (values stored with `defaults write` are ignored). Release builds have none
of them. Isolated background release runs use an empty in-memory store. A hook that runs scripts in pages or presses Save
would let any program that can start Kite read the real keychain through it.
`scripts/agent-test.sh` checks that on a release build.

* `-KitePasswordSelfTest YES` (with the memory store) runs `PasswordSelfTest.swift`: fill on load, the
  dropdown, saving, updating, never saving, private windows. Background runs save nothing without the
  memory store, and in release builds never.
* `-KitePasswordStore memory` — secrets only in memory (no keychain, no plist, no prompts);
  also lets synthetic key events drive the dropdown and skips LocalAuthentication.
* `-KitePasswordSeed "origin|user|pass;…"`, `-KitePasswordAutoSave <s>` (press Save, or Never
  with `-KitePasswordAutoAnswer never`), `-KitePasswordTestJS <js>` (page world, once a login
  form is found), `-KitePasswordEvalJS <js> -KitePasswordEvalAfter <s>`,
  `-KitePasswordStats <s>`, `-KitePasswordPrivateURL " <url>"`,
  `-KitePasswordImport <csv> [-KitePasswordExport <csv>]`.
* `-KitePasswordPurge <host>` (background only) deletes Kite's keychain items for a host
  (pass an http(s) URL too: the password module starts with the first web view).
* With the real keychain in background mode, reveal/copy/export are refused instead of
  showing an authentication prompt.

Because dev builds are ad-hoc signed, every rebuild has a new code signature: items saved by
an older build make macOS ask "Kite wants to use your confidential information…" when read.
Test with the memory store; touch the real keychain from one build only.

## Limitations

* The registrable domain comes from the bundled Public Suffix List (`Resources/Blocker/psl`);
  a binary run outside the app bundle has no list and treats every host as its own site.
* Username from a previous page of a two-step login is not remembered (Kite uses a hidden or
  prefilled username field when the page has one; otherwise the bubble lets you type it).
* Password fields inside closed shadow roots are only found on focus.
* No password-breach/reuse checkup. Sync: docs/login-sync.md, Passwords.

## Later: passkeys

Using the passkeys saved in the Mac's Apple account needs Apple's managed capability "Web Browser Public Key
Credential Requests" (entitlement `com.apple.developer.web-browser.public-key-credential`). The team's Account
Holder requests it in Certificates, Identifiers & Profiles ▸ Identifiers ▸ `com.arturberkovics.kite` ▸ Capability
Requests; developers report waits of weeks. Requested for `com.arturberkovics.kite` on 2026-12-07 (request ID HNX4A45QF6). Until it is granted, WebKit refuses every WebAuthn request in Kite, so
sites fall back to their other sign-in options. Once granted: regenerate the Direct profile, add the entitlement in
`find-profile.py` when the profile allows it (a restricted entitlement the profile lacks stops the app from
launching), ask for access once (`ASAuthorizationWebBrowserPublicKeyCredentialManager`), test on real sites.

Until then, an optional stopgap (off by default): **Passkeys through Google Chrome** runs the request in a hidden
copy of the user's Google Chrome and shows its system sheet over Kite (docs/passkey-relay.md, `Sources/Kite/Passkeys`).
