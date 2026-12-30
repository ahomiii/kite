# Help improve Kite (unified anonymous telemetry)

**One single switch** (`shareTelemetry`, "Share anonymous usage analytics"). Since 2026-12-15 setup's last page ("Help make Kite better.") shows it on and "Start browsing" stores what it shows; nothing is sent before that, and an install that never finished setup stays off. It can be turned off there or in Settings ▸ About ▸ Help improve Kite (included automatically on the beta channel).

- Client: `Sources/Kite/Features/ImproveKite/ImproveKite.swift` + `HealthMonitor.swift`
- Server: `server/telemetry/` (Cloudflare Worker `kite-telemetry` + D1 database `kite-telemetry`), at `https://kite-telemetry.clamnotes.workers.dev` (`Info.plist` `KiteImproveURL`)

## What is sent (once every 24h while Kite is active, regardless of power/performance mode)

| Endpoint | Payload |
|---|---|
| `POST /v1/usage` | Daily JSON report (≤ 128 KB, `v == 1`): build, macOS major.minor, arch, RAM GB, layout, performance mode, ad blocking, window/tab/live/compacted tab counts, `Predict.stats`, model header metrics, and `health` counters (main-thread freezes >100/250/1000 ms, frame hitches, WebContent crashes, memory pressure, Tier 1 compaction & pre-warmed vs cold wake latencies, preloader drops, download error counts, unexpected quits, active minutes) |
| `POST /v1/models/<name>` | Changed `Predict.directory/*.net` model weight files (≤ 512 KB each, deduplicated by SHA-256). Never journals, vocabularies, priors, or salts |
| `POST /v1/samples/pointer`, `POST /v1/samples/links` | The anonymized in-app mouse/link kinematic rows stored since the last upload (from `pointer.samples` and `links.samples`; pure Float32 geometry + click/miss labels), zlib-compressed, up to 8,000 rows per upload (≤ 1,980,000 bytes). Collected inside Kite windows in Performance mode and passively in Efficiency mode when telemetry is on |
| `POST /v1/samples/logs` | Zlib-compressed non-personal diagnostic event log ring (coarse category tags, OS error codes, rounded durations for freezes, hitches, crashes, compaction, preloader drops — never URLs, domains, titles, file names, or user paths) |

Joining the beta channel enables telemetry automatically (the Settings switch shows on and locked). AI agents cannot modify `shareTelemetry` (or legacy `shareUsageStats` / `shareModels`) via `AgentBrowserTools.agentMayChange`.

`telemetry-health.json` marks a freeze `main`, or `napped` when macOS throttled a covered Kite at the time (not in the
freeze counters). `freeze-stacks.json` next to it holds the main thread's stack of the last 30 freezes of 2 s or more
(symbol names and offsets, `FreezeRecorder`): it stays on the Mac and is never part of any upload.

### Privacy Notice update prompt

When `Onboarding.termsVersion` advances, existing users who previously opted in to telemetry/models have uploads paused until they respond to the launch sheet:
- **Agree** (right, blue default): accepts the updated notice and sends all unified telemetry from that point.
- **Review** (left, grey): opens Settings ▸ About with the Privacy Notice displayed inline and the single telemetry switch right in the top bar.

### Identifiers, erasure & retention

Every request carries `X-Kite-Install` (a random UUID v4 generated on first send), `X-Kite-Version`, `X-Kite-Channel` and, from iPhone and iPad, `X-Kite-Platform` (`iOS` or `iPadOS`; none means macOS). The switch is read again before each request, so turning it off stops a run half way. No cookies (ephemeral `URLSession`), no IP addresses or user agents stored, Worker logs off (`observability.enabled = false`).

- **Delete shared data** calls `DELETE /v1/installs/<id>` (erasing `usage`, `models`, and `samples` for that install) and forgets the install ID.
- Each rolling 24-hour window allows up to 2 MiB of reports, 3 MiB of models and 6 MiB of samples across all installs. The server checks these limits with each insert and responds with HTTP 429 when a budget is exhausted.
- A daily cron (`17 3 * * *`) deletes rows older than 24 months across all three tables.

## iPhone and iPad

`iOS/Kite/Features/ImproveKite.swift`, one switch, Share Anonymous Telemetry (Settings ▸ About Kite ▸ Help Improve
Kite), off by default, and Delete Shared Data. The same key, report format, requests and limits as the Mac, with the
device's values:

- `X-Kite-Platform: iOS | iPadOS`, so the server stores the platform in its own column; `X-Kite-Version` is the app
  version plus `+ios`.
- The report has `platform` and `iOS` (major.minor) instead of `macOS`; `interface` is `iphone-bottom`,
  `iphone-top` or `ipad`; `compactedTabs` is 0 (iOS has no compaction tier).
- `health` comes from `iOS/Kite/Features/HealthMonitor.swift`: hangs and crashes from MetricKit, web content
  crashes, memory warnings, download failures, unexpected quits, active minutes. No watchdog timer: it only
  listens. Counts are kept only while the switch is on, and reset when it goes off or after they are sent.
- `logs` (`/v1/samples/logs`) carries the same event format as the Mac's `DiagnosticEvent`, with
  `X-Kite-Meta: {"events": n, "platform": …}`. No pointer or link samples (no mouse).
- Each net's `X-Kite-Meta` adds `"platform"`. Nets come from `PredictFeature.directory` and keep the Mac's format.
- Consent belongs to the privacy notice version (`improve.noticeVersion`, the Mac's `Onboarding.termsVersion`); the
  earlier iOS switches are not carried over, so sharing starts only when the owner turns it on after this notice.
- Debug builds send as `beta`, others as `stable`. Never in unit tests, UI-test runs or benchmarks; the first check
  is 90 s after launch, then hourly while Kite is in front and when it comes back to the front. Tests use a stub
  transport, never the network.

## Server

```
POST   /v1/usage               JSON ≤ 128 KB, v == 1, ≤ 6 per install per day
POST   /v1/models/<name>       raw bytes ≤ 512 KB, X-Kite-Schema, X-Kite-Meta (JSON ≤ 2 KB), deduplicated by SHA-256, ≤ 60 per day
POST   /v1/samples/<name>      pointer | links | logs; zlib or raw ≤ 1,980,000 bytes, ≤ 12 uploads and ≤ 5 MB per install per day, deduplicated by SHA-256
DELETE /v1/installs/<id>       must match X-Kite-Install
GET    /v1/health
```

Each table (`usage`, `models`, `samples`) has a `platform` column (`macOS`, `iOS`, `iPadOS`; `macOS` for rows
from before it existed and for requests without `X-Kite-Platform`). A database made before it needs the migration
once, before the Worker that writes it is deployed:

```bash
npx wrangler d1 execute kite-telemetry --remote --file migrations/0001_platform.sql
```

```bash
cd server/telemetry
npx wrangler d1 execute kite-telemetry --remote --file schema.sql
npx wrangler deploy
npx wrangler d1 execute kite-telemetry --remote --command "SELECT platform, app, channel, COUNT(*) FROM usage GROUP BY 1, 2, 3"
npx wrangler d1 execute kite-telemetry --remote --command "SELECT name, COUNT(*), SUM(LENGTH(bytes)) FROM samples GROUP BY 1"
```

## Sample uploads

Since 2026-12-30 only new rows are sent. Before, the whole file went up every day, and a full `pointer.samples`
(2.8 MB compressed) was over the limit and never sent. `improve.sentSampleRows` remembers how many rows ever
stored have arrived, so an interrupted upload continues where it stopped. `X-Kite-Meta` tells the two apart:

- `{"format": "rows", "rows", "width", "from", "rawBytes"}`: `rows` × `width` little-endian Float32, no header and
  no checksums. `from` is the first row's number among all rows that install ever stored; it starts at 0 again when
  the user clears the data.
- only `{"rawBytes"}`: a whole sample file (`SampleStore`), from earlier versions. It overlaps the uploads around it.

A pointer row that did not end on a tab has 8 in its position column when its movement stands for eight
(`PointerLearning.missesPerKept`), 0 when every movement was stored.

## Prediction training results on macOS

The existing daily usage report carries cumulative, per-profile counters. For changes between
reports, subtract the previous values from the same install, starting over after a reset.

- `predict.feedback.<source>` counts search decisions, pointer movements, link choices and
  clicks outside the list. For each preload kind it counts used, unused and excluded loads.
  The existing `drop`, `skip`, `wastedMS`, `headStartMS`, `covered` and `ready` counters
  give the reasons and timing. A choice can be correct even if the load could not be reused.
  Since Dec 18: `feedback.bar.sameSite` counts guesses taken on to another page of their site,
  `feedback.search.guessSameSite` the searches whose loaded guess was such a page (else
  `guessMatched` or `guessMissed`), and the bar's search results pages count under the kind
  `barSearch` (`predict.loaded.barSearch`, `predict.used.barSearch`, `skip.barSearch.*`), no
  longer under `bar`.
- `predict.skip.hover.linkNet` counts hovers the live link net judged too unlikely to load, and
  `predict.skip.hover.linkNetUnscored` those on a link it had not scored. Both only opened the
  connection (macOS, 2026-12-18).
- Each `nets.<name>.extras` records the results **before** learning, also saved in that net's
  header. Divide `onlineLossSum` by `onlineScored` for the mean loss per new batch.
  `onlineRecentLoss` gives 6% weight to each new observation. Compare losses within a model.
  `onlineRank1` through `onlineRank6` count chosen candidates at each rank (6 includes all lower
  ranks). Count candidate lists, not clicks. Next-site ranks include the catch-all class.
  `onlineNone` counts all-negative lists or pointer samples without a landing. For the pointer,
  divide `onlineError` by `onlineLandings` for mean error as a fraction of the strip.
- `onlineRows`, `onlineReplay`, `onlineAccepted`, `onlineSkipped`, `onlineFits`, `onlineSteps`
  and `onlineMS` count new scored rows, replayed examples, accepted and skipped gradient steps,
  full fits, updates since a fit and elapsed training milliseconds. `onlineKept` counts pointer
  rebuilds that kept the previous live weights. These are training diagnostics, separate
  from accuracy. Missing counters start at zero.

- `nets.nextsite.extras` also has `binN0` to `binN4`, `binNet0` to `binNet4` and `binRule0` to
  `binRule4`: scored navigations, the net's right first picks and the time-of-day rule's, by the
  net's confidence (from 0, 0.2, 0.35, 0.5 and 0.75). They are decayed (0.98 per navigation in the
  bin), so don't subtract reports: compare `binNet` with `binRule` within one.

No additional upload endpoint. The original sharing switch, file allowlist, size limits and
deletion path apply. The local base checkpoints, search examples, navigation journal and the
demo's history stay on the device. Demo interactions never enter these counters.
