# How Thunder handles sign-ins (for comparison)

Thunder is another WKWebView browser for macOS, whose saved-password code was ported from Kite
(`Sources/Kite/Passwords`, `Sources/Kite/Autofill`): `SiteOrigin` and its matching rules, the field roles of a form,
submit capture and its success signals, the password generator, the address and card script and the save offers.
This page lists only where Thunder now does things differently from docs/passwords.md and docs/login-sync.md, so
you can decide whether any of it is worth bringing back. It describes mechanisms as of 2026-12-08, read from
Thunder's source.

## Saved logins: where they live

| | Kite | Thunder |
|---|---|---|
| Keychain item | one internet-password item per login, in Kite's own data-protection access group when the build is provisioned | one generic-password item for all logins (service `<bundle id>.logins`, account `all`) holding a JSON list; addresses and cards in a second item (`<bundle id>.autofill`) |
| Per-login protection | biometric access control on each secret, device-only | none per login; the item is `kSecAttrAccessibleWhenUnlocked` in the login keychain |
| Who can read it | builds with the provisioning profile (Touch ID per fill); unprovisioned builds through the file keychain's ACL | the item's access list names Thunder's designated requirement (bundle id plus Developer ID team) and its partition list the team, so every build signed with the same Developer ID reads it silently; an ad-hoc build is refused without a dialog |
| Metadata | `passwords.plist` (use counts, last use, keyed by hashes) | inside the same JSON: title, notes, OTP URI, use count, last use, created, modified |
| Never-save list | `passwords.plist` | `passwords.neverSave` in user defaults (origins only) |

Why Thunder chose this: it is a Developer ID app without a provisioning profile, so no access group and no
data-protection keychain; one item means one keychain read per launch and no per-login ACL drift between builds.
Checked on a test Mac: a Developer ID build added the item, a rebuild with another code hash read and updated it
without a dialog, an ad-hoc build was refused (`errSecAuthFailed`) without a dialog.

**Quiet reads.** Every keychain call runs with user interaction turned off (`SecKeychainSetUserInteractionAllowed
(false)` around it), so a sign-in field never brings up "Thunder wants to use your confidential information". A
refused read leaves the cache unset, so a later write can never replace the stored list with an empty one. The
Passwords window then offers **Allow access**, the only path that shows macOS's dialog.

## Filling: no Touch ID

Kite asks for Touch ID before it fills a login (foreground form and dropdown) and fills on load under Chrome's rules
plus its own. Thunder:

* fills only from the list under a focused user name or current-password field, with one click or Return, and
  **asks for nothing**: no Touch ID, no password;
* has **no fill on page load** at all;
* asks for Touch ID (or the login password where Touch ID cannot be used, `LAContext` with
  `.deviceOwnerAuthentication`) only to show or copy a password as text, to edit one, to export, for anything about
  cards in the Passwords window, and before filling a card number. One success counts for 60 seconds while the
  Passwords window stays open.

The list's keys (arrows, Return, Escape) reach it through an app key monitor, so a page cannot pick a login by
sending its own key events.

Order within the list: exact logins first (the same host before `www.` variants), then related ones (other hosts of
the same registrable domain, only where the frame has the top page's origin), each group by frecency (use count
halved for every 30 days since the last fill), then filtered by what is typed in the user name field (prefix
matches first). A user name typed or picked on a username-only step is remembered for 10 minutes and put first on
the password step that follows.

Thunder also puts a small key in the field that opens the system Passwords picker (the Edit, AutoFill, Passwords
menu item AppKit adds), since macOS gives a WKWebView app no inline Passwords API.

## Capture and save

Same success signals as Kite, with two differences:

* a submit counts only with the person's recent gesture (`navigator.userActivation.isActive`), because
  `form.requestSubmit()` from a script produces a trusted submit event;
* a field counts only when a person can see it: not disabled, read-only or `aria-hidden`, at least 8 by 8 points, not
  pushed off the document, its and its ancestors' opacity at least 0.1, and for the focused field and fields filled
  with it, not covered by another element at its middle (`elementFromPoint`).

A sign-in that comes back with the form again offers nothing. The page script uses no timers and no
MutationObserver on pages without a sign-in field; after a submit, one 300 ms check for up to 9 s.

The save bubble ("Save password for site?") is Thunder's own panel, shared with card and address offers; the
Passwords window (Option-Command-A) is a native window, not an internal page: logins, addresses, cards and the
never-saved sites, with search. Import reads CSVs by header names (Passwords, Safari, Chrome, Firefox, Bitwarden),
offers to move the CSV to the Trash afterwards, and export writes the Passwords app's columns
(`Title,URL,Username,Password,Notes,OTPAuth`) with mode 0600 after Touch ID.

## Agents

As in Kite, a page into which a saved password or card number was filled refuses agents' script evaluation until it
navigates, and nothing is offered in a tab an agent holds or a page loading ahead.

## Sign-ins across machines

Kite syncs sessions between the user's devices through CloudKit (docs/login-sync.md). Thunder does something
different in purpose and transport: it hands the browser's signed-in sessions to **automation profiles on other
Macs the same person owns** (headless browser agents there use them). There is no sync between two Thunder
browsers.

* **What.** Every cookie of Thunder's default data store (HttpOnly too, `WKHTTPCookieStore.allCookies`) and the
  `localStorage` of sites open in regular tabs, as a Playwright storage state (JSON). Not: sessionStorage, IndexedDB,
  localStorage of sites not open, saved passwords.
* **Sealing.** The state goes over a pipe to a separate command-line tool; the app never writes it to disk. The tool
  seals it with CryptoKit HPKE (X25519, SHA-256, ChaCha20-Poly1305, info string `thunder-logins v1`, a 4-byte magic
  as associated data) to each enrolled machine's public key, writes only sealed bundles (0600) into an outbox folder
  under Thunder's Application Support, and sends each one over ssh stdin to the receiving tool on that machine.
  Delivered bundles are deleted; undelivered ones wait for the next push. One push runs at a time (`lockf`).
  The sealing lives in the tool rather than the app to keep the app small.
* **Keys.** Each receiving machine keeps an X25519 private key as a 0600 file (not a keychain item, because over ssh
  a server's login keychain is locked); its public key is fetched once over ssh (the receiver creates the key pair if it has none) and stored in the
  sender's configuration folder. The sending Mac also enrolls itself, for its own local automation profile.
* **Merge on the receiver.** Three-way against the previous delivery: the receiver keeps hashes (never values) of
  what the last delivery held. An incoming value the sender has not changed since then does not replace the
  receiver's (which a session there may have refreshed, for example a rotated session cookie); a value the sender
  changed (a new sign-in) wins; values only one side has stay. A delivery to a profile in use is refused and retried.
  Sign-outs do not propagate.
* **When.** While Thunder runs, after cookies change (a `WKHTTPCookieStoreObserver` counts changes), at most one push
  every 30 minutes (10 after a push that did not reach every machine), one at quit when something changed (quitting
  waits up to 30 s), and on demand from the menu. No prompts; a status line in the app menu shows the last result.
  Test copies launch with a switch that turns it off.
* **Import.** The reverse direction exists for cookies only: from a storage state file, or from the user's Chrome
  through a browser automation tool that writes Chrome's state into a private temporary folder removed right after.

Compared with Kite's login sync: Kite's is between the user's own browsers on every device, encrypted end to end by
iCloud, with per-cookie conflict rules and sign-out propagation; Thunder's is one-way to machines the user controls,
encrypted to each machine's key, with a three-way merge on arrival and no sign-out propagation. Kite's design is the
one to keep for a browser shipped to other people; the parts of Thunder's that might be worth a look are the
three-way merge (it protects sessions the other side refreshed) and the "sealed in a separate process, never on disk
in plain text" rule.

## Passkeys

Thunder runs passkeys through Google Chrome with the relay this branch adds to Kite as an option
(docs/passkey-relay.md), because its own request for Apple's browser passkey entitlement is still pending. Thunder
has it on; in Kite it is off until turned on.
