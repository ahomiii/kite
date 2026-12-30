# LoginSyncKit

Login sync for Kite on macOS and iOS: a profile's cookies and localStorage, grouped by
registrable domain, end-to-end encrypted in the user's private CloudKit database. See
`docs/login-sync.md` for the design, security model and setup.

| File | What |
|---|---|
| `SyncModels.swift` | `SyncEntry` (value + change time, tombstones), `SitePayload`, `PortableCookie` (every cookie attribute), codec (LZFSE, size limit) |
| `SyncState.swift` | what a device recorded: salted digests, change times, flags; never values |
| `LoginSyncEngine.swift` | diff, per-entry last-write-wins merge, apply, loop and sign-out rules, "don't sync" list |
| `SyncTransport.swift` | the transport protocol and the status Settings shows |
| `CloudKitTransport.swift` | plain zone operations: one zone per profile, one record per site, payload in `encryptedValues` |
| `SignInWatcher.swift`, `PageStorageReport.swift` | notices sign-ins on this device; reports a page's localStorage |
| `FolderTransport.swift` | test transport: a shared folder of sealed files with CloudKit-like conflicts |
| `WebKitStore.swift` | the profile's `WKWebsiteDataStore`: cookie jar, observer, localStorage of any origin |
| `PasswordSyncModels.swift` | password sync: `PortableLogin`, the portable key and buckets, its state (keyed digests, times) |
| `PasswordSyncEngine.swift` | password sync: per-login last write wins, tombstones, "never save" sites, reads only what must be sent |

`Tests/LoginSyncSmoke` runs the engine with two simulated devices (`swift run LoginSyncSmoke`);
`Tests/PasswordSyncSmoke` does the same for passwords (`swift run PasswordSyncSmoke`).
