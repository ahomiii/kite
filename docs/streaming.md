# Streaming in top quality (Netflix, Disney+, Prime Video, Apple TV+, Max, YouTube, Twitch, Spotify)

Goal: every streaming service gives Kite the same player, DRM and top quality it
gives Safari on the same Mac. Kite is WebKit, so the media stack is Safari's; what a
service sees beyond that is *identity* (user agent, Safari-only globals, signs of
an embedded web view). This page covers what the services check, what Kite does,
what was verified on this Mac, and what only a real account can confirm.

Measured 2026-11-29 on an M1 Pro MacBook Pro (built-in Liquid Retina XDR, HDR), macOS
27.0.1, Safari 27.0.1, Kite debug build of this branch.

## Summary

| | Kite | Safari | How verified |
|---|---|---|---|
| User agent | `… Version/27.0.1 Safari/605.1.15`, byte-identical | same | probe, self-test |
| FairPlay (`com.apple.fps`, `.1_0/.2_0/.3_0`), modern EME + legacy `WebKitMediaKeys` | yes | yes | probe |
| FairPlay decrypting a real stream (EZDRM public demo: certificate → SPC → license → key → playback) | **plays** | plays | streams page |
| FairPlay codecs: H.264, HEVC Main10, Dolby Vision 5/8, AAC, AC-3, E-AC-3 | yes | yes | probe |
| MSE + ManagedMediaSource: HEVC 2160p60, DV, PQ, VP9 2160p (incl. profile 2 HDR), E-AC-3 JOC (Atmos), Opus | yes | yes | probe |
| Media Capabilities: HEVC/DV/VP9 2160p HDR `supported+smooth+powerEfficient` | yes | yes | probe |
| `matchMedia('(dynamic-range: high)')`, P3, `screen.colorDepth` | same as Safari | | probe |
| Native HLS 4K Dolby Vision / HDR10 + Atmos (Apple's example) | 3840x2160 | 3840x2160 | streams page |
| YouTube quality list (4K HDR video) | up to `hd2160` | same list | streams page |
| PiP, AirPlay picker, Media Session (all actions), Now Playing session | yes | yes | probe, self-test |
| Autoplay: muted plays, audible needs a click | yes | yes | probe |
| `window.safari.pushNotification` (Safari detection) | yes (Kite adds it) | yes | probe |
| No `window.webkit` on web pages | yes (Kite hides it) | yes | probe, self-test |
| Fullscreen API looks native (`[native code]`, names, lengths) | yes (WebKit API) | yes | probe, self-test |
| `ApplePaySession` | **no** | yes | known gap (below) |

`scripts/media-probe.sh` result on this Mac: all 278 keys equal Safari's except
`ApplePaySession` (two keys are machine noise: the label and `hardwareConcurrency`).

## What the services check, and where Kite stands

**Identity.** Netflix serves 4K/HDR/Dolby Vision/Atmos only to Safari on macOS
(other browsers on a Mac get 720p/1080p), and most services choose their player per
browser from the user agent. Kite's user agent was `Version/27.0` while Safari's is
`Version/27.0.1`; it now carries the installed Safari's exact `CFBundleShortVersionString`
(`MediaCompat.safariVersion`, read once from `/Applications/Safari.app`; WebKit is
updated together with Safari, so the two always agree; falls back to macOS's version).
The global UA is now Safari's byte for byte, so no per-site UA is needed.

Classic "is this Safari?" checks test
`safari.pushNotification.toString() === '[object SafariRemoteNotification]'`. Kite
now defines `window.safari.pushNotification` with Safari's shape (property flags,
prototype methods `permission()` → `{deviceToken: null, permission: 'default'}`,
`requestPermission()` → denied, native-looking functions). Not replicable by script:
Safari's object is a JSC API callback object whose `Symbol.toStringTag` lookup answers
`CallbackObject` without an own symbol; Kite's has an own `SafariRemoteNotification` tag.

Embedded-web-view tells: WebKit gives every page a `window.webkit.messageHandlers`
object when the app registers a page-world message handler. Safari pages have no
`window.webkit`. Kite's only page-world handler is the `kite` bridge of its own
kite:// pages; it is now attached only while a tab shows a kite:// page and detached
before any other main-frame navigation (`MediaCompat.prepareMainFrame`, called from
`TabWebDelegate`'s navigation policy). WebKit decides when a document's window is
created, so web pages, their iframes and pages restored from the back/forward cache
never see it; kite:// pages (also restored from history) keep their bridge.
Exception: while an AI agent drives a tab its log handler (`kiteAgentLog`, page world)
makes `window.webkit` visible there.

**DRM.** Safari's DRM is FairPlay Streaming only (no Widevine, no PlayReady: identical
in Kite). WKWebView exposes it with default preferences: modern EME
(`requestMediaKeySystemAccess('com.apple.fps')`, init data `cenc`, `sinf`, `skd`) and
legacy `WebKitMediaKeys('com.apple.fps.1_0')`; `createMediaKeys`, `setServerCertificate`,
sessions. `distinctiveIdentifier`/`persistentState` are `not-allowed` and
`persistent-license` sessions unsupported, in both. `MediaKeys.getStatusForPolicy`
(HDCP query) does not exist in WebKit (neither browser); HDCP is enforced by FairPlay /
AVFoundation itself (see 4K conditions). The streams page plays EZDRM's public FairPlay
demo through the legacy API in both browsers (license server answers 200, key added,
25 s of decrypted playback). Its modern-EME variant fails identically in both (TS
SAMPLE-AES content needs the legacy API in Safari too).

**Codecs, HDR, Atmos.** HEVC Main10 (`hvc1.2.4.L153.B0`), Dolby Vision profiles 5
and 8 (`dvh1`; `dvhe` and `hev1` are not accepted by FairPlay, same in Safari), VP9
profile 2, E-AC-3 with JOC (Atmos), AC-3 are supported by MSE, ManagedMediaSource,
`canPlayType` and Media Capabilities exactly as in Safari. AV1 is not supported on
an M1 (no hardware decoder; M3 and later have one), in both. `dynamic-range: high`
matches; `video-dynamic-range: high` is false in both.

**Player features.** PiP (`requestPictureInPicture`, `webkitSetPresentationMode`),
AirPlay (`webkitShowPlaybackTargetPicker`), Media Session (play/pause/seek/track/skipad/
stop handlers, position state), `navigator.audioSession`, autoplay policy (muted video
plays, audible media rejected without a gesture) are identical. A tab playing audio
becomes the app's Now Playing session (`_hasActiveNowPlayingSession`), which is what
routes the keyboard's media keys and Control Center to Kite (self-test).

**WKWebView preferences.** None needed to change: encrypted media (modern and legacy),
MSE, ManagedMediaSource, Media Capabilities, element fullscreen and picture in picture
are on (PiP by `Features.configure`). AirPlay is allowed (`allowsAirPlayForMediaPlayback`),
autoplay follows Safari (`mediaTypesRequiringUserActionForPlayback = .audio`).

**Page fullscreen.** WebKit owns the fullscreen element, top layer, iframe permissions,
events and video decoder. On WebKit versions with the supported fullscreen client
interface, Kite prepares the destination viewport in an AppKit presentation window.
WebKit’s rendering update coordinates its appearance and the return to the original
browser pane. Other WebKit versions use the system fullscreen controller. The
fullscreen suite checks transformed players, fullscreenchange-driven layouts, muted
H.264 frames and keyboard focus. [Physical-display verification](page-fullscreen.md)

## Conditions for 4K (and HDR, Dolby Vision, Atmos)

These come from the services, not the browser; Kite meets every browser-side one.

**Netflix** (help.netflix.com, "How to use Netflix on your Mac computer"):
- Safari (Kite is treated as Safari), latest version, macOS 11 Big Sur or later;
- a Mac with Apple silicon or an Apple T2 Security Chip;
- a plan that includes Ultra HD (Premium) and playback quality set to High/Auto;
- display: the built-in display must be UHD-capable; each external display must be
  4K/UHD at 60 Hz or more, connected with an HDCP 2.2 cable/adapter (also any
  mirrored or extended display: one non-HDCP-2.2 screen caps the stream);
- HDR / Dolby Vision: an HDR-capable display (e.g. Liquid Retina XDR, Pro Display XDR,
  HDR external monitor with HDR enabled in System Settings ▸ Displays);
- Atmos: plan with spatial audio and a compatible output (AirPods / built-in speakers
  on recent MacBook Pros, Atmos-capable receiver via HDMI).

**Others** (service rules vary and change; confirm with an account):
- *Apple TV+ (tv.apple.com)*: up to 4K HDR / Dolby Vision in Safari on a recent Mac.
- *Disney+, Max, Prime Video*: FairPlay in Safari; their browser tiers are
  typically 1080p (HD), some titles HDR. 4K is reserved for TV apps on most of them.
- *YouTube*: no DRM for regular videos; 4K/8K VP9 (and HDR on HDR displays) offered to
  Safari since Big Sur; the quality list depends on the video and the display.
- *Twitch*: HLS over MSE, up to 1080p60 source quality; no DRM.
- *Spotify Web*: DRM-protected audio; in Safari through FairPlay EME (the only key system
  Safari has), so Kite gets the same path. Confirm by playing a track while signed in.

## Verified here vs. needs an account

Verified without accounts (this Mac, Kite and Safari side by side):
- all capability checks above (probe: identical except Apple Pay);
- FairPlay end to end on EZDRM's demo (license round trip, decrypted playback);
- native HLS 4K Dolby Vision/Atmos, hls.js/MSE and YouTube's quality list (below);
- the public service pages load without a "browser not supported" message (below).

Needs a real account (not testable here):
- that Netflix actually streams 2160p/Dolby Vision/Atmos to Kite (open a title, press
  ⌃⌥⇧D in the player for Netflix's stats overlay: "Playing bitrate (a/v)" shows the
  resolution, and the video codec shows `hevc`/`dvh` for 4K HDR);
- Disney+, Prime Video, Max, Apple TV+, Spotify license requests with their servers;
- HDCP 2.2 behaviour on an external display;
- whether Netflix counts a given built-in display as "UHD-capable" (e.g. the 14" MacBook
  Pro's 3024x1964 panel): that is Netflix's decision, identical for Safari and Kite.

## Stream results (`scripts/media-probe.sh --page streams`)

Public streams, no account, same page in both browsers (Kite in background test mode):

| Test | Safari | Kite |
|---|---|---|
| Apple `adv_dv_atmos` (native HLS, DV/HDR10 up to 2160p, E-AC-3 Atmos) | 720p → 1080p → **2160p** at 34 s | 576p → 1080p → **2160p** at 28 s |
| Apple `bipbop_adv_example_hevc` (native HLS HEVC) | 1080p at 1 s | 1080p at 1 s |
| hls.js (MSE), Mux 1080p | 720p → 1080p at 11 s | 720p → 1080p at 11 s |
| hls.js (MSE) forced to the 2160p HEVC PQ rendition | 3840x2160 decoded | 3840x2160 decoded |
| FairPlay, EZDRM demo, legacy `WebKitMediaKeys` | cert → SPC → CKC 200 → key added → plays to the end (38 s) | same |
| FairPlay, same stream, modern EME | fails (TS needs legacy API) | fails identically |
| YouTube IFrame API, 4K HDR video | `hd2160,hd1440,hd1080,…` | same list |

Native-HLS ramp-up depends on Apple's CDN bandwidth at that moment, not on the browser:
in the runs above each browser reached 2160p; in a later run Kite stayed at 576p on the
4K stream, and in the back-to-back rerun after it Safari stayed at 576p for 70 s while
Kite reached 1080p. Both use the same AVFoundation ABR. With
hls.js forced to the 2160p HDR rendition both decode 3840x2160 at once. Netflix-style
services ramp the same way; their stats overlay shows where a session settles.

## Site check (`-KiteMediaSiteCheck`)

Kite loaded the public pages of Netflix (home and login), Disney+, Prime Video,
Apple TV, Max, YouTube, Twitch and Spotify Web Player with no "browser not supported"
or "update your browser" text (2026-11-29; each redirected to its
regional page normally).

## How to test

```sh
scripts/build-slot.sh scripts/build-app.sh debug
scripts/media-probe.sh                     # probe in Safari + Kite, diff (prints the report dir)
scripts/media-probe.sh --page streams      # public streams in both (network, ~5 min)
K=build/Kite.app/Contents/MacOS/Kite; D=$(mktemp -d)
$K -KiteBackground YES -KiteDataDir $D/m -restoreSession NO -agentAPIEnabled NO -KiteMediaSelfTest YES \
   [-KiteMediaBaseline <report dir>/safari.json]          # + every key must equal Safari's
$K -KiteBackground YES -KiteDataDir $D/n -restoreSession NO -agentAPIEnabled NO -KiteMediaSelfTest YES \
   -KiteMediaSiteCheck https://www.netflix.com/,https://www.disneyplus.com/   # site check
```

`-KiteMediaSelfTest` is offline: it runs the probe in a tab (secure `https://kite.test`
origin), checks the FairPlay/codec/HDR/player keys streaming needs, Safari's exact UA,
`window.safari`, no `window.webkit` (incl. iframes and back/forward between kite://
and web pages, with the kite:// bridge still working), WebKit’s fullscreen API,
that a playing video survives page fullscreen at full resolution, and the Now
Playing session. Files: `Tests/MediaProbe/{probe,streams}.html`,
`scripts/media-probe.sh`, `scripts/media-probe/{server,diff}.py`,
`Sources/Kite/Web/MediaCompat.swift`.

## Known gaps

- `ApplePaySession` exists in Safari, not in Kite (Apple Pay in a third-party
  WKWebView needs Apple's merchant entitlements; not a streaming signal, so left alone).
- Safari's `window.safari.pushNotification` `Symbol.toStringTag` quirk (above).
- An AI agent driving a tab makes `window.webkit` visible in that tab (agent logging).
