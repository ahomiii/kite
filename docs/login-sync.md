# Login sync with iCloud

Sign in to a site in Kite on one device and it is signed in on your others: the session itself
(cookies and localStorage) syncs. Saved passwords sync too, through the same path in a zone of their own
(Passwords, below). Settings ▸ General ▸ Sync.

| Where | What |
|---|---|
| `Sources/LoginSyncKit` | the engine, CloudKit transport, test transport, WebKit store (Mac and iOS) |
| `Sources/Kite/Features/LoginSync.swift` | when it runs on the Mac, pages, navigations, Settings |
| `Sources/LoginSyncKit/PasswordSync*.swift` | password sync: portable login key, entries, merge (Mac and iOS) |
| `Sources/Kite/Passwords/PasswordSync.swift`, `iOS/Kite/Passwords/PasswordSync.swift` | password sync on the Mac and on iOS |
| `scripts/kite-provision.sh`, `scripts/signing/`, `scripts/build-app.sh` | signing |
| branch `feat/login-sync-ios` | the iPhone / iPad app |

## Before it works: deploy the schema (once, by the owner)

Release builds use CloudKit's **Production** environment, which has no record type until the schema is
deployed. Tests made it in Development. Until then Settings says iCloud isn't set up for Kite yet.

1. Open <https://icloud.developer.apple.com/dashboard>, team 4RL5BYZPK2, container `iCloud.com.arturberkovics.kite` (until 0.1.5: `iCloud.local.kite.browser` on team JFQ7SS546W).
2. In **Development**, check Record Types: `SiteLogin` with one field, `payload`, *Encrypted Bytes*.
3. **Deploy Schema Changes…** → Deploy.

Password sync needs nothing new: it saves the same record type (`SiteLogin`, its one `payload` field in
`encryptedValues`) in a zone of its own, and zones are made by the app at run time. A Production schema that
already has `SiteLogin` serves both; there is nothing to deploy for passwords.

## What syncs

* Every cookie of the profile's store, by registrable domain, with all attributes WebKit exposes
  (HttpOnly, Secure, SameSite, expiry, session cookies). WebKit has no public API for a cookie's
  partition; partitioned cookies may not survive the trip.
* localStorage of the pages you open (up to ~600 kB per site).
* Not: IndexedDB. Reading and writing it generically (schemas, versions, blobs, keys that can't be
  exported) could corrupt a site's data. Sites that keep their sign-in only there (Firebase Auth) ask again.
* Never: private windows, Kite's own pages, AI agents' tabs, cookie tools and headless runs, test and
  benchmark runs, localhost and IP addresses, sites on the "don't sync" list (which itself syncs).
* One CloudKit zone per profile. The default profile's is `Logins` (also the iPhone's); others are matched
  by original profile name, so "Work" on two Macs is the same zone. Renaming keeps the existing sync zone.
  A Mac reserves both the current label and the original sync name to keep local profiles separate.

localStorage is read by a script in Kite's isolated world, and written through an empty document with the
site's origin in a hidden web view, so no request is made. An item missing from a page's first report
isn't sent as a deletion (WebKit clears storage of unused sites by itself).

## How conflicts are decided

Each cookie and item carries the time it changed; the last write wins. Two things outrank the time, because
plain last-write-wins signed people out: a site gives every *signed-out* visitor a fresh session cookie,
often under the same name and newer than the real one.

1. **A later sign-in wins.** Kite notices a submitted password or an OAuth return followed by a page that
   doesn't ask again, and the site's record carries that time.
2. **A first-time visitor's cookie loses** to a value another device already synced.

A sign-in Kite doesn't notice (passkey, link in an email) falls back to the time.

A vanished cookie is a sign-out, sent to the other devices, only if it vanishes while Kite runs, hasn't
expired, and not together with other sites' (5 or more at once is a clean-up). Deleting browsing data affects
this device only.

**Sites that tie a session to a device.** A sign-in that arrives is on trial until 45 s after the site is first
opened: nothing of that site is sent from here meanwhile. If the site drops all its session cookies, or shows
its sign-in form, it refused: the other devices stay signed in, and Settings lists it under "Asked to sign in
again on this Mac". Signing out by hand within those 45 s looks the same and isn't sent either.

## When it happens

Changes go out about 2 s after they happen. They are fetched on a CloudKit push, at launch, when Kite becomes
active, and at most every 5 s when you open a page. If a site's sign-in arrives within 2 minutes of opening
it, its tab reloads once, unless you typed something there.

## Security

* Cookies are bearer credentials: whoever has one is signed in. They leave the Mac only inside CloudKit
  `encryptedValues`. Records have no other field and random names.
* Without end-to-end encryption (iCloud Keychain off) saving fails and nothing is sent; Settings says so.
* On disk (`Application Support/Kite/LoginSync`, 0600): cookie and item *names*, times and keyed digests. No values.
  Each state is a snapshot (`<zone>.state`, `<zone>.cloudkit`) and, while Kite runs, a log of what changed since
  (`.log` next to it, `LoginSyncKit/StateFile.swift`): one changed cookie writes about 500 bytes instead of the
  whole file (the owner's: 300 KB and 1.25 MB, several times a minute), off the main thread, and nothing is
  written when nothing changed. Records have checksums, so after a crash everything up to the last whole one
  counts; quitting or turning sync off leaves one snapshot. An older Kite reads the snapshot only.
* The engine's state reaches the disk before CloudKit's change token (`transportWillSaveState`), and a record the
  engine hasn't merged yet isn't recorded as fetched: a crash in between means fetching it again, never missing it.
* The system log gets site names as private data, never values.
* Another iCloud account: sync stops until you turn it on again.
* Any device signed in to your Apple Account with Kite gets your sessions. A compromised one exposes all of them.

### Why not CKSyncEngine

With `automaticallySync` on, a running engine never received another engine's later changes in our tests (same
Mac, one and two processes); the zone's change feed had them every time, and engines with it off received them.
Why is unknown. Apple also rules out several engines on one database in Production, and every Kite profile is a
process of its own. Plain zone operations avoid both.

## Passwords

Saved passwords and the "never save" sites sync between Kite on the Mac and on iPhone and iPad.
Settings ▸ Sync ▸ Sync passwords on the Mac, Settings ▸ Sync ▸ Passwords on iOS; both run only while login sync
is on.

**What syncs.** Each saved login: its origin (scheme, host, port), username, password and the time it was first
saved; and each "never save" site. Use counts, last-used times and the Mac's legacy keychain state stay local.
A login's identity is its **portable key**: the origin as both apps' `SiteOrigin.string` spells it
(`https://host` or `https://host:port`, lowercase, the default port left out) and the exact username
(`p␟origin␟username`; `n␟origin` for a "never save" site). `www.example.com` and `example.com` are two logins on
both platforms, as they already were in each store. The entry's value is JSON `{"o","u","p","c"}` (origin,
username, password, created), the same on the Mac and iOS.

**Where.** Zone `Passwords`: the Mac's default profile and the iPhone/iPad. The Mac's keychain holds one set of
logins for all its profiles, so only the default profile's Kite syncs them (other profiles say so in Settings).
Logins are spread over up to 256 records (`pw-00`…`pw-ff`, from an unsalted hash of the key, so every device
uses the same record for a login); the "never save" sites are one record. A change re-sends only its record.
Two devices that send a new record at the same time make two records for it: every device keeps the one with
the smaller name, sends it with the entries of both, and only then deletes the other. A device sends nothing
until its first fetch got through, so it doesn't make a second record for one it hasn't seen yet. A password
longer than 4096 bytes (or an origin and username over 2048) stays on its device and never blocks its record.

**Conflicts.** Each login carries the time its password last changed; the later change wins, per login, the
same way on every device (a tie is broken by the values). Kite keeps no password history, so the losing password
of two changes to the same login is replaced. A deletion is a tombstone with its time: a login deleted on one
device goes away on the others and doesn't come back from a device that still had an older copy (tombstones are
kept a year). Deletions are only sent for an explicit delete on a device, never inferred from a login that is
missing, so the first sync between a Mac with 100 logins and a phone with 5 ends with both having all of them
(the store's modification dates decide logins both have). Turning password sync off forgets what the device
recorded, so turning it on again is such a first sync too: changes made while it was off, deletions included,
aren't sent. A first sync sends no deletion, but deletions other devices already sent still apply: a login
deleted elsewhere in the last year is deleted here too if this device's copy is older than the deletion; a copy
changed here after it stays and is sent. A change made here that the engine didn't record (another profile's
save, a password the Mac couldn't read yet) isn't overwritten by an older change from another device. An
incoming change that can't be written (a locked iPhone, a keychain error) is fetched again at the next launch
or fetch, until it is written.

**The Mac and Touch ID.** The Mac's logins are protected items whose secret only Touch ID can read
(docs/passwords.md, Storage). So:

1. A login saved, changed (also by a CSV import) or deleted while Kite runs is sent from memory at that moment,
   no prompt and no keychain read.
2. Turning Sync passwords on asks for Touch ID once; that one authenticated context reads the logins already
   stored, for that first sync only, and is invalidated right after. Without it nothing is turned on.
3. Logins the Mac couldn't read later (saved while sync was off, copied from older items, saved by another
   profile) are never sent half-known: Settings shows "n passwords aren't in iCloud yet" with **Send** (Touch ID).
4. Other devices' logins are written without a prompt: adding a protected item and deleting one need no
   authentication. When the keychain refuses an update without it, the new value is first added as a pending
   item no listing shows, then the old item is deleted, then the pending item is renamed to the login (or the
   login's item is added again): the login always has an item with its old or its new password
   (`KeychainBackend.writeSynced`). The file keychain (builds without the access group) goes through `write`,
   which refuses items Kite can't read, so nothing is ever written into an item no app can read back.
5. A change made here and not sent yet goes out when Kite quits (from memory, no prompt, at most 3 s).

The switch is off on the Mac until the user turns it on (because of step 2); on iOS it is on whenever login sync
is on: the app's own keychain items are read without a prompt (Face ID guards filling and showing).

**When.** Changes go out about 2 s after they happen. They are fetched on a CloudKit push (a push for the
`Passwords` zone fetches only passwords, one for `Logins` only logins), at launch, and when Kite becomes active.
Incoming logins update the Passwords list at once, and on iOS the AutoFill bar if it is up.

**Security.**
* A password leaves a device only inside a payload in CloudKit `encryptedValues`, like a session. Without
  end-to-end encryption (iCloud Keychain off) saving fails and nothing is sent; Settings says so.
* On disk (`LoginSync/Passwords.state`, 0600, excluded from backups): an HMAC of each login's key and of its
  password, and times. No sites, usernames or passwords. The HMAC key is random per device and kept in the
  keychain (this device only, readable without a prompt, never in iCloud Keychain or a backup), not in the file:
  the file alone can't be used to check a guessed password, nor to see that two logins share one. (Files written
  before this kept the key inside; the first launch with a keychain moves it out and starts a new key, and moves
  each record over when its login is next seen, without sending anything.) Test runs keep the key in memory.
  `Passwords.cloudkit`: record names, change tags, bucket names.
* Other devices' passwords are held in memory only from a fetch until their record is merged and nothing of it
  waits to be sent; a record is fetched again before it is sent.
* The system log gets counts only. Private windows and AI agents' tabs never save a login, so they send nothing.
* Clearing browsing data doesn't touch passwords. **Remove synced data from iCloud** deletes the `Passwords` zone
  too (from any profile) and turns password sync off on every device until it is turned on again; no device loses
  a saved password.
* Any device signed in to your Apple Account with Kite and password sync on gets all your saved passwords.

## Signing

Release builds are signed with the team's Developer ID and its iCloud provisioning profile when this Mac has
both; `scripts/kite-provision.sh` gets the profiles (`--check` only looks). `KITE_ICLOUD=0` keeps the ad-hoc
signature. Debug builds stay ad hoc; `KITE_ICLOUD=dev` signs one for CloudKit's Development environment.
Without a profile a release build falls back to ad hoc, with a note: don't install that one over a signed Kite.

### What the owner sees at the first signed update

| | |
|---|---|
| Settings, history, bookmarks, tabs, website logins | Unchanged: they belong to the bundle identifier, which stays |
| Default browser | Stays (bundle identifier) |
| Saved passwords | All listed, none lost. macOS ties each to the Kite build that saved it, so filling may do nothing until **Passwords ▸ Unlock saved passwords**: Touch ID, then one macOS dialog per login (108 on this Mac), choose **Always Allow**. Every ad-hoc update already did this; a team signature should make it the last time |
| Camera, microphone, location, Downloads | macOS may ask once more |
| Another Mac | The app isn't notarized: a downloaded copy is blocked until System Settings ▸ Privacy & Security ▸ Open Anyway |

These follow from how macOS identifies apps. Since 0.1.5 the signed build has Kite's own keychain access group
(docs/passwords.md, Storage): logins live under Touch ID and every later signed build reads them; readable older
logins are copied once, locked ones are imported again from the other browser.

## Checks by hand (two devices)

Both with a signed Kite, the same Apple Account, and iCloud Keychain on.

1. Settings ▸ General ▸ Sync says "Synced…" on both.
2. Keep Kite open on Mac 2. Sign in to a site on Mac 1, wait 10 s, open it on Mac 2: signed in. (Push can't be
   tested on one Mac.)
3. Sign out on Mac 2 after a minute: Mac 1 is signed out after a reload.
4. Try Google Classroom. If Google asks again on Mac 2, Mac 1 must stay signed in.
5. A private window on Mac 1: nothing arrives on Mac 2.

### Checks by hand: passwords (Mac and iPhone)

Signed builds on both (the Mac's with its keychain access group), the same Apple Account, iCloud Keychain on,
Sync logins on. Use a test site and a throwaway account.

1. Mac: Settings ▸ Sync ▸ Sync passwords. Touch ID is asked once; the line under the switch says "Synced…".
   Cancel Touch ID first once: the switch stays off.
2. iPhone: Settings ▸ Sync ▸ Passwords is on. Within a minute (or after opening Kite) Settings ▸ Passwords lists
   the Mac's logins. Fill one on the iPhone: Face ID, then the Mac's password.
3. Save a new login on the iPhone. On the Mac it appears in Passwords within seconds with no Touch ID prompt;
   filling it asks Touch ID as usual (it is a protected item).
4. Change that password on the Mac (Passwords ▸ edit, Touch ID as usual): the iPhone has the new one.
5. Change the same login on both while the iPhone is in airplane mode, the iPhone second; turn airplane mode
   off: both end with the iPhone's password.
6. Delete it on the iPhone: it disappears on the Mac and doesn't come back after relaunching either app.
7. "Never save" a site on the Mac: the iPhone doesn't offer to save there.
8. Mac: Settings ▸ Sync ▸ Remove synced data from iCloud…: both keep every password; password sync is off on the
   Mac, and on the iPhone the Passwords switch is off and its status says the data was removed. Try it once from
   a second profile too: the `Passwords` zone is gone as well.
9. Optional: the CloudKit dashboard (Development or Production, private database, your account) shows a zone
   `Passwords` with `SiteLogin` records whose only field is encrypted.

## Tests

* `swift run LoginSyncSmoke`: two and three simulated devices, and what is on the disk after a crash, a torn
  write or no change at all (`StateFileChecks`).
* `swift run PasswordSyncSmoke`: password sync with two and three simulated devices (add, change, delete,
  concurrent changes, first-sync merge, "never save", tombstones, Touch ID device, no end-to-end encryption,
  relaunch, zone removal, no loops; a write that failed retried after a relaunch, duplicate records, a failed
  first fetch, changes while sync is off, an unrecorded newer change, the state file without its key and its
  migration, too long passwords, pruned tombstones). The folder transport keeps its fetch state across
  relaunches like CloudKit's change token, and can make duplicate records (`uniqueRecordNames`).
* `-KitePasswordSyncSelfTest YES` (see `Passwords/PasswordSyncSelfTest.swift`): Kite's own PasswordStore (memory)
  and a second engine, with the Touch ID step simulated.
* `iOS/KiteTests/PasswordSyncTests.swift`: the iOS store and glue, two devices, the Mac's wire format both ways.
* `-KiteLoginSyncSelfTest YES` (see `LoginSyncSelfTest.swift`): Kite and a second WebKit store.
* `scripts/login-sync-test.sh`: two Kite processes.
* Real CloudKit: a `KITE_ICLOUD=dev` build with `-KiteLoginSyncZone LoginSyncTest-<uuid>` instead of the folder; the zone is deleted at the end.
