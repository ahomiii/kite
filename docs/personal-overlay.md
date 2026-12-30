# Private build overlay

Kite's public source builds the public app: `scripts/build-app.sh` and `scripts/publish-release.sh` with no
overlay. A private build (never distributed) can add code that is not part of this repository:

```bash
KITE_PERSONAL=1 scripts/build-app.sh debug      # overlay in ~/kite-personal, or KITE_PERSONAL_DIR=<folder>
```

The overlay is a folder with an executable `build-hook.sh`:

| Call | When | Does |
|---|---|---|
| `build-hook.sh sources <dir>` | before `swift build` | puts its Swift files into `<dir>` (`Sources/Kite/Personal/`, git-ignored); they are compiled with `-DKITE_PERSONAL` and must define `PersonalVideoSites.all` |
| `build-hook.sh tools <app> <identity> [codesign options]` | after the video tools are in the bundle | adds and signs its own helpers in `<app>` |

The only place Kite's code uses an overlay is `VideoPolicy.sites` (`[VideoSiteSupport]`,
`Sources/Kite/Features/Video/VideoTransfer.swift`): video sites with their own rules for the download picker. In
public builds it is empty, and Kite refuses to save videos from YouTube everywhere a video can come from and on
every yt-dlp call.

Safeguards: without `KITE_PERSONAL=1`, `build-app.sh` deletes `Sources/Kite/Personal/` before building;
`publish-release.sh` refuses `KITE_PERSONAL=1` and checks the app for overlay helpers; `scripts/export-public.sh`
fails if an overlay file is in the exported tree.
