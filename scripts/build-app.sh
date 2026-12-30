#!/bin/bash
# Builds Kite.app (release, stripped, signed). Usage: scripts/build-app.sh [debug]
#
# Optional environment:
#   KITE_SCRATCH_PATH  SwiftPM scratch dir (default .build), e.g. .build-perf
#   KITE_BUILD_FLAGS   extra `swift build` arguments, word-split (used by scripts/bench-build.sh)
#   KITE_APP_OUT       output bundle path (default build/Kite.app)
#   KITE_PROVISIONING_PROFILE  macOS development profile for biometric password storage (release only)
#   KITE_SIGN_IDENTITY code signing identity (default: see KITE_ICLOUD; else ad hoc)
#   KITE_ICLOUD        release: 1 (default) signs with the team's Developer ID and its iCloud profile
#                      when this Mac has both (login sync; scripts/kite-provision.sh), 0 keeps ad hoc.
#                      debug: dev signs with Apple Development and the development profile
#                      (CloudKit's Development environment, for CloudKit tests); default ad hoc.
#   KITE_HARDENED=0    release build without the hardened runtime (profiling only)
#   KITE_NO_STRIP      keep symbols in a release build (for `sample` / Instruments)
#   KITE_ARCH=x86_64   the Intel build (Intel Macs, incl. macOS 13 Ventura): its own scratch folder
#                      (<scratch>-x86_64) and, in release, its own Sparkle feed (appcast-intel.xml).
#                      Unset: this Mac's architecture (Apple Silicon), exactly as before.
#                      Either way every Mach-O in the bundle has that one architecture only: universal
#                      parts (Sparkle, yt-dlp's curl library) are thinned and scripts/check-archs.sh checks it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
cd "$ROOT"
ARGS=(-c "$CONFIG")
if [ -n "${KITE_ARCH:-}" ]; then
  KITE_SCRATCH_PATH="${KITE_SCRATCH_PATH:-$ROOT/.build}-$KITE_ARCH"
  export KITE_SCRATCH_PATH
  ARGS+=(--arch "$KITE_ARCH")
fi
[ -n "${KITE_SCRATCH_PATH:-}" ] && ARGS+=(--scratch-path "$KITE_SCRATCH_PATH")
# shellcheck disable=SC2206
[ -n "${KITE_BUILD_FLAGS:-}" ] && ARGS+=($KITE_BUILD_FLAGS)
# KITE_PERSONAL=1 builds a private copy with an overlay from outside this repository (KITE_PERSONAL_DIR,
# default ~/kite-personal; docs/personal-overlay.md). Its Swift files are copied into Sources/Kite/Personal/
# (git-ignored) and compiled with -DKITE_PERSONAL, its tools are added to the bundle after the video tools.
# Without it that folder is removed first, so a public build never contains an overlay.
# scripts/publish-release.sh refuses KITE_PERSONAL=1.
PERSONAL_SRC="$ROOT/Sources/Kite/Personal"
if [ "${KITE_PERSONAL:-0}" = 1 ]; then
  # The owner's own install, like a public release, is built only from main (AGENTS.md).
  [ "$CONFIG" = release ] && "$ROOT/scripts/require-main.sh" "The owner's Kite install"
  PERSONAL_DIR="$(cd "${KITE_PERSONAL_DIR:-$HOME/kite-personal}" 2>/dev/null && pwd)" \
    && [ -x "$PERSONAL_DIR/build-hook.sh" ] \
    || { echo "error: KITE_PERSONAL=1 needs an overlay with build-hook.sh in ${KITE_PERSONAL_DIR:-$HOME/kite-personal}" >&2; exit 1; }
  rm -rf "$PERSONAL_SRC"
  "$PERSONAL_DIR/build-hook.sh" sources "$PERSONAL_SRC"
  ARGS+=(-Xswiftc -DKITE_PERSONAL)
else
  rm -rf "$PERSONAL_SRC"
fi
swift build "${ARGS[@]}" --product Kite
# The filter-list converter (GPL-3.0-only, AdGuard's SafariConverterLib): a separate program
# in Contents/Helpers that BlockerKit runs; nothing of it is linked into Kite.
swift build "${ARGS[@]}" --product kite-filter-tool
BIN="$(swift build "${ARGS[@]}" --product Kite --show-bin-path)"
APP="${KITE_APP_OUT:-$ROOT/build/Kite.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks" "$APP/Contents/Helpers"
cp "$BIN/Kite" "$APP/Contents/MacOS/Kite"
cp "$BIN/kite-filter-tool" "$APP/Contents/Helpers/kite-filter-tool"
# SwiftPM records the deployment target (14.0) as the binary's SDK version, so macOS 26+
# showed Kite in its compatibility look (12 pt traffic lights, pre-Liquid Glass controls,
# old window corners) while Safari, Brave and Arc link against the 26/27 SDK. Record the
# SDK Kite is really compiled against (it already uses its APIs, e.g. NSGlassEffectView).
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
MIN_OS="$(otool -l "$APP/Contents/MacOS/Kite" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
if [ -n "$SDK_VERSION" ] && [ -n "$MIN_OS" ] \
   && xcrun vtool -set-build-version macos "$MIN_OS" "$SDK_VERSION" -replace \
        -output "$APP/Contents/MacOS/Kite.sdk" "$APP/Contents/MacOS/Kite" 2>/dev/null; then
  mv "$APP/Contents/MacOS/Kite.sdk" "$APP/Contents/MacOS/Kite"
fi
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
# Embed Sparkle.framework from SwiftPM's binary artifact (matching Clamshell's bundle.sh).
# Non-sandboxed app: drop sandbox-only XPC services and compile-time headers/modules (and
# their top-level symlinks so codesign never sees a dangling link).
SCRATCH_DIR="${KITE_SCRATCH_PATH:-$ROOT/.build}"
SPARKLE_SRC="$SCRATCH_DIR/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [ ! -d "$SPARKLE_SRC" ]; then
  # Custom scratch paths reuse .build/artifacts if swift resolved there first.
  SPARKLE_SRC="$ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
fi
if [ -d "$SPARKLE_SRC" ]; then
  EMBEDDED_SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
  ditto "$SPARKLE_SRC" "$EMBEDDED_SPARKLE"
  rm -rf "$EMBEDDED_SPARKLE/Versions/B/XPCServices"/*.xpc
  rm -rf "$EMBEDDED_SPARKLE/Versions/B/Headers" \
         "$EMBEDDED_SPARKLE/Versions/B/PrivateHeaders" \
         "$EMBEDDED_SPARKLE/Versions/B/Modules"
  rm -f  "$EMBEDDED_SPARKLE/Headers" \
         "$EMBEDDED_SPARKLE/PrivateHeaders" \
         "$EMBEDDED_SPARKLE/Modules"
else
  echo "error: Sparkle.framework not found in $SCRATCH_DIR/artifacts (run swift package resolve)" >&2
  exit 1
fi
# Debug builds point SUFeedURL at localhost so a dev build never receives a prod update;
# release builds can override SUFeedURL via KITE_FEED_URL.
if [ "$CONFIG" != release ]; then
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL ${KITE_DEV_FEED_URL:-http://localhost:8767/appcast.xml}" "$APP/Contents/Info.plist"
elif [ -n "${KITE_FEED_URL:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL $KITE_FEED_URL" "$APP/Contents/Info.plist"
elif [ "${KITE_ARCH:-}" = x86_64 ]; then
  # Intel builds update from their own feed (separate DMGs; scripts/publish-release.sh).
  FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist")"
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL ${FEED%appcast.xml}appcast-intel.xml" "$APP/Contents/Info.plist"
fi
# App icon. macOS 26+: Resources/AppIcon.icon (Icon Composer: light, dark, tinted, clear) compiled by
# actool into Assets.car, found via CFBundleIconName. Older macOS / no Xcode 26: AppIcon.icns
# (CFBundleIconFile). The compiled catalog is cached by content hash, so this costs ~nothing after
# the first build. Deployment target 26 + --skip-app-store-deployment keeps the catalog ~0.2 MB
# (a 14.0 target adds ~1 MB of flattened bitmaps that the .icns already covers).
[ -f "$ROOT/Resources/AppIcon.icns" ] && cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
ICON_SRC="$ROOT/Resources/AppIcon.icon"
if [ -d "$ICON_SRC" ] && ACTOOL="$(xcrun --find actool 2>/dev/null)"; then
  ICON_KEY="$( { (cd "$ICON_SRC" && find . -type f ! -name .DS_Store -print0 | LC_ALL=C sort -z | xargs -0 shasum); "$ACTOOL" --version; } | shasum | cut -c1-16)"
  ICON_CACHE="$ROOT/.build/kite-icon"
  if [ ! -f "$ICON_CACHE/$ICON_KEY/Assets.car" ]; then
    rm -rf "$ICON_CACHE"; mkdir -p "$ICON_CACHE/tmp"
    if "$ACTOOL" "$ICON_SRC" --compile "$ICON_CACHE/tmp" --platform macosx --target-device mac \
         --minimum-deployment-target 26.0 --app-icon AppIcon --standalone-icon-behavior none \
         --skip-app-store-deployment --output-partial-info-plist "$ICON_CACHE/tmp/partial.plist" \
         --errors --warnings --output-format human-readable-text >"$ICON_CACHE/actool.log" 2>&1 \
       && [ -f "$ICON_CACHE/tmp/Assets.car" ]; then
      mv "$ICON_CACHE/tmp" "$ICON_CACHE/$ICON_KEY"
    else
      echo "warning: actool could not compile AppIcon.icon (see $ICON_CACHE/actool.log); using AppIcon.icns only" >&2
    fi
  fi
  [ -f "$ICON_CACHE/$ICON_KEY/Assets.car" ] && cp "$ICON_CACHE/$ICON_KEY/Assets.car" "$APP/Contents/Resources/"
else
  echo "note: actool (Xcode 26+) not found; app gets AppIcon.icns only (no dark/tinted icon)" >&2
fi
# SwiftPM resource bundles (ad-block data, public suffix list).
for bundle in "$BIN"/*.bundle; do
  [ -e "$bundle" ] && cp -R "$bundle" "$APP/Contents/Resources/"
done
if [ -d "$ROOT/Resources/Pages" ]; then
  cp -R "$ROOT/Resources/Pages" "$APP/Contents/Resources/"
  # The pages' text files go in LZFSE-compressed (372 -> 118 KB); BundledPages (Web/InternalPages.swift)
  # reads `<file>.lzfse`, or the plain file when there is none. Licenses and notices stay readable.
  if command -v compression_tool >/dev/null 2>&1; then
    find "$APP/Contents/Resources/Pages" -type f \( -name '*.html' -o -name '*.css' -o -name '*.js' -o -name '*.svg' \) -print0 |
      while IFS= read -r -d '' f; do
        compression_tool -encode -a lzfse -i "$f" -o "$f.lzfse" && [ -s "$f.lzfse" ] && rm "$f" || rm -f "$f.lzfse"
      done
  fi
fi
if [ -d "$ROOT/Resources/NTP" ]; then cp -R "$ROOT/Resources/NTP" "$APP/Contents/Resources/"; fi
if [ -d "$ROOT/Resources/Blocker" ]; then
  cp -R "$ROOT/Resources/Blocker" "$APP/Contents/Resources/"
  # The same license text ships once: byte-identical copies (GPL-3.0 for four components,
  # 35 KB each) become a one-line pointer to the first file with that text.
  LICENSES="$APP/Contents/Resources/Blocker/licenses"
  if [ -d "$LICENSES" ]; then
    (cd "$LICENSES" && for f in $(ls | LC_ALL=C sort); do
      [ -f "$f" ] && [ "$(stat -f %z "$f")" -gt 4096 ] || continue
      for g in $(ls | LC_ALL=C sort); do
        [ "$g" \> "$f" ] && [ -f "$g" ] && cmp -s "$f" "$g" || continue
        printf 'The license text of this component is identical to %s in this folder.\n' "$f" > "$g"
      done
    done)
  fi
fi
cp -R "$ROOT/Resources/TabSearch" "$APP/Contents/Resources/"
# Settings ▸ What's new: the release notes, read offline (App/WhatsNew.swift).
cp "$ROOT/Resources/whats-new.json" "$APP/Contents/Resources/"
# One architecture per app: the Apple Silicon build has no Intel code and the Intel build no Apple
# Silicon code, in every Mach-O (Sparkle.framework arrives universal; build-video-tools.sh thins the
# video tools). Checked after signing by scripts/check-archs.sh.
TARGET_ARCHS="$(lipo -archs "$APP/Contents/MacOS/Kite")"
if [ -n "${KITE_ARCH:-}" ] && [ "$TARGET_ARCHS" != "$KITE_ARCH" ]; then
  echo "error: KITE_ARCH=$KITE_ARCH but Contents/MacOS/Kite is $TARGET_ARCHS" >&2
  exit 1
fi
# shellcheck disable=SC2086
python3 -I "$ROOT/scripts/thin-archs.py" "$APP/Contents" $TARGET_ARCHS
if [ "$CONFIG" = release ] && [ -z "${KITE_NO_STRIP:-}" ]; then
  strip -rSTx "$APP/Contents/MacOS/Kite" 2>/dev/null || strip -x "$APP/Contents/MacOS/Kite"
  strip -rSTx "$APP/Contents/Helpers/kite-filter-tool" 2>/dev/null || strip -x "$APP/Contents/Helpers/kite-filter-tool"
fi
# Where the helper's source is (GPL-3.0 section 6: the offer goes with the binary).
if [ -d "$APP/Contents/Resources/Blocker/licenses" ]; then
  KITE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")"
  cat > "$APP/Contents/Resources/Blocker/licenses/kite-filter-tool-NOTICE.txt" <<NOTICE
Contents/Helpers/kite-filter-tool is a separate program that Kite runs to convert filter
lists. It is built from AdGuard's SafariConverterLib (with local changes) and is licensed
under the GNU General Public License version 3 only (SafariConverterLib-GPL-3.0.txt in
this folder). Kite itself does not contain or link this code.

Its complete corresponding source code for Kite $KITE_VERSION is part of Kite's own source:
https://github.com/ahomiii/kite
NOTICE
fi
# Sign with the stable local identity when present (keeps permissions across rebuilds), else ad hoc.
# A stable identity keeps Keychain access (saved passwords) and privacy permissions
# across rebuilds. KITE_SIGN_IDENTITY="Apple Development: …" (or a SHA-1) picks one;
# default is ad hoc, which never prompts but changes signature on every build.
IDENTITY="${KITE_SIGN_IDENTITY:--}"
# iCloud login sync (docs/login-sync.md, "Signing"): CloudKit needs the team's signature and a
# provisioning profile with the iCloud container. Release builds get the Developer ID identity and
# Developer ID profile (CloudKit Production, push) when both are on this Mac; without them the
# build stays ad hoc and Settings says login sync needs a signed Kite. No keychain access group is
# added, so saved passwords stay where they are. Debug builds stay ad hoc unless KITE_ICLOUD=dev.
ICLOUD_MODE=""
ICLOUD_TEAM="${KITE_TEAM:-4RL5BYZPK2}"
ICLOUD_CONTAINER="iCloud.com.arturberkovics.kite"
SIGNING_PY="$ROOT/scripts/signing/find-profile.py"
if [ -z "${KITE_PROVISIONING_PROFILE:-}" ] && [ -z "${KITE_SIGN_IDENTITY:-}" ]; then
  if [ "$CONFIG" = release ] && [ "${KITE_ICLOUD:-1}" != 0 ]; then ICLOUD_MODE=release; ICLOUD_KIND=direct; ICLOUD_PREFIX="Developer ID Application"
  elif [ "$CONFIG" != release ] && [ "${KITE_ICLOUD:-}" = dev ]; then ICLOUD_MODE=dev; ICLOUD_KIND=development; ICLOUD_PREFIX="Apple Development"; fi
fi
if [ -n "$ICLOUD_MODE" ]; then
  ICLOUD_PROFILE="$(python3 -I "$SIGNING_PY" "$ICLOUD_KIND" "$ICLOUD_TEAM.com.arturberkovics.kite" "$ICLOUD_CONTAINER" 2>/dev/null || true)"
  ICLOUD_SHA=""
  [ -n "$ICLOUD_PROFILE" ] && ICLOUD_SHA="$(python3 -I "$SIGNING_PY" identity "$ICLOUD_PROFILE" "$ICLOUD_PREFIX" 2>/dev/null || true)"
  if [ -n "$ICLOUD_PROFILE" ] && [ -n "$ICLOUD_SHA" ]; then
    IDENTITY="$ICLOUD_SHA"
  elif [ "$ICLOUD_MODE" = dev ] || [ "${KITE_ICLOUD:-}" = 1 ]; then
    echo "error: no $ICLOUD_KIND provisioning profile or $ICLOUD_PREFIX identity for iCloud signing; run scripts/kite-provision.sh" >&2
    exit 1
  else
    echo "note: ad hoc signature (no Developer ID iCloud profile on this Mac: scripts/kite-provision.sh); login sync is unavailable in this build" >&2
    ICLOUD_MODE=""
  fi
fi
# Release builds get the hardened runtime: macOS then ignores DYLD_INSERT_LIBRARIES and other
# DYLD_* variables for Kite, loads no library that isn't Apple's or signed by the same team, and
# lets no other process attach to it. Without it any program could run its own code inside Kite
# and use what macOS grants Kite: the saved passwords in the Keychain and the camera, microphone
# and location permissions. Debug builds stay open (lldb, Instruments, sample);
# KITE_HARDENED=0 builds a release without it, for profiling only.
# KITE_TIMESTAMP=0 (bench builds only): no trip to Apple's timestamp server, which fails when many
# builds ask at once.
TIMESTAMP=--timestamp
if [ "${KITE_TIMESTAMP:-1}" = 0 ]; then TIMESTAMP=--timestamp=none; fi
SIGN_OPTS=()
if [ "$CONFIG" = release ] && [ "${KITE_HARDENED:-1}" != 0 ]; then
  SIGN_OPTS=(--options runtime)
  [ "$IDENTITY" != - ] && SIGN_OPTS+=("$TIMESTAMP")
fi
# A debug build signed with a real identity gets its own signing identifier. With the release
# build's identifier it would satisfy the same code requirement, and macOS would hand the debug
# build (which has test hooks that skip prompts and run scripts) the release build's Keychain
# items and privacy permissions without asking. Ad hoc signatures already differ per build.
if [ "$CONFIG" != release ] && [ "$IDENTITY" != - ]; then SIGN_OPTS+=(--identifier com.arturberkovics.kite.debug); fi
ENTITLEMENTS="$ROOT/Resources/Kite.entitlements"
if [ -n "${KITE_PROVISIONING_PROFILE:-}" ]; then
  if [ "$CONFIG" != release ] || [ "$IDENTITY" = - ]; then
    echo "A keychain provisioning profile requires a release build and KITE_SIGN_IDENTITY." >&2
    exit 1
  fi
  SIGNING_DIR="$(mktemp -d)"
  trap 'rm -rf "$SIGNING_DIR"' EXIT
  security cms -D -i "$KITE_PROVISIONING_PROFILE" > "$SIGNING_DIR/profile.plist"
  python3 - "$SIGNING_DIR/profile.plist" "$ENTITLEMENTS" "$SIGNING_DIR/Kite.entitlements" <<'PYPROFILE'
import datetime, plistlib, sys
from pathlib import Path
profile, existing, output = map(Path, sys.argv[1:])
p = plistlib.loads(profile.read_bytes())
team, = p['TeamIdentifier']
allowed = p['Entitlements']
prefix, = p['ApplicationIdentifierPrefix']
identifier = prefix + '.com.arturberkovics.kite'
def permits(pattern):
    return pattern == identifier or (pattern.endswith('.*') and identifier.startswith(pattern[:-1]))
if (p['ExpirationDate'] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        or 'OSX' not in p['Platform']
        or not permits(allowed.get('com.apple.application-identifier', ''))
        or not any(permits(group) for group in allowed.get('keychain-access-groups', []))):
    sys.exit('The profile does not authorize com.arturberkovics.kite for this macOS keychain group.')
entitlements = plistlib.loads(existing.read_bytes())
entitlements.update({'com.apple.application-identifier': identifier,
                     'com.apple.developer.team-identifier': team, 'keychain-access-groups': [identifier]})
output.write_bytes(plistlib.dumps(entitlements))
PYPROFILE
  cp "$KITE_PROVISIONING_PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENTITLEMENTS="$SIGNING_DIR/Kite.entitlements"
fi
if [ -n "$ICLOUD_MODE" ]; then
  ICLOUD_DIR="$(mktemp -d)"
  trap 'rm -rf "${SIGNING_DIR:-}" "$ICLOUD_DIR"' EXIT
  python3 -I "$SIGNING_PY" entitlements "$ICLOUD_PROFILE" "$ENTITLEMENTS" "$ICLOUD_DIR/Kite.entitlements" "$ICLOUD_MODE" "$ICLOUD_CONTAINER"
  cp "$ICLOUD_PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENTITLEMENTS="$ICLOUD_DIR/Kite.entitlements"
fi
# Sign Sparkle inside-out before sealing the outer app (required for Developer ID notarization
# and so the stripped XPC/headers above carry a valid signature on ad-hoc builds too).
SPARKLE_B="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
SPARKLE_SIGN_OPTS=()
if [ "$CONFIG" = release ] && [ "${KITE_HARDENED:-1}" != 0 ] && [ "$IDENTITY" != - ]; then
  SPARKLE_SIGN_OPTS=(--options runtime "$TIMESTAMP")
elif [ "$CONFIG" = release ] && [ "${KITE_HARDENED:-1}" != 0 ]; then
  SPARKLE_SIGN_OPTS=(--options runtime)
fi
"$ROOT/scripts/build-video-tools.sh" "$APP" "$IDENTITY" ${SPARKLE_SIGN_OPTS[@]+"${SPARKLE_SIGN_OPTS[@]}"}
# The owner's overlay adds its own helpers (signed like the video tools); public builds have none.
if [ "${KITE_PERSONAL:-0}" = 1 ]; then
  "$PERSONAL_DIR/build-hook.sh" tools "$APP" "$IDENTITY" ${SPARKLE_SIGN_OPTS[@]+"${SPARKLE_SIGN_OPTS[@]}"}
fi
# The notice names the licences and where the corresponding source is (GPL/LGPL). Written here, not in
# build-video-tools.sh, so wording changes don't invalidate its cached ffmpeg build.
cat > "$APP/Contents/Resources/VideoTools/NOTICE.txt" <<'NOTICE'
Kite runs the following media tools as separate programs.
yt-dlp 2026.11.23 (https://github.com/yt-dlp/yt-dlp), packaged by Kite with Python 3.14.7: its code is released
under the Unlicense; this packaged program also contains components under other licences, including
GPL-3.0-or-later, so the program as a whole is licensed under GPL-3.0-or-later. See
_internal/THIRD_PARTY_LICENSES.txt.
FFmpeg 9.1 (LGPL 2.1 or later) and LAME 3.100 (LGPL 2.0 or later); their licence texts accompany this notice.
The complete corresponding source code of these programs, the exact configuration and the build script Kite
uses are available for each Kite version at https://github.com/ahomiii/kite (scripts/build-video-tools.sh);
the source archives are attached to each release at https://github.com/ahomiii/kite-releases/releases
NOTICE
# The filter-list helper: same signature options as the other nested code (release: hardened
# runtime, and a secure timestamp with a real identity).
codesign --force --sign "$IDENTITY" ${SPARKLE_SIGN_OPTS[@]+"${SPARKLE_SIGN_OPTS[@]}"} \
  --identifier com.arturberkovics.kite.filter-tool "$APP/Contents/Helpers/kite-filter-tool"
if [ -d "$APP/Contents/Frameworks/Sparkle.framework" ]; then
  codesign --force --sign "$IDENTITY" ${SPARKLE_SIGN_OPTS[@]+"${SPARKLE_SIGN_OPTS[@]}"} "$SPARKLE_B/Autoupdate"
  codesign --force --sign "$IDENTITY" ${SPARKLE_SIGN_OPTS[@]+"${SPARKLE_SIGN_OPTS[@]}"} "$SPARKLE_B/Updater.app"
  codesign --force --sign "$IDENTITY" ${SPARKLE_SIGN_OPTS[@]+"${SPARKLE_SIGN_OPTS[@]}"} "$APP/Contents/Frameworks/Sparkle.framework"
fi
codesign --force --sign "$IDENTITY" ${SIGN_OPTS[@]+"${SIGN_OPTS[@]}"} --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"
# shellcheck disable=SC2086
"$ROOT/scripts/check-archs.sh" "$APP" $TARGET_ARCHS
if [ -n "$ICLOUD_MODE" ]; then
  codesign --display --extract-certificates="$ICLOUD_DIR/signer" "$APP" 2>/dev/null
  security cms -D -i "$APP/Contents/embedded.provisionprofile" > "$ICLOUD_DIR/profile.plist"
  python3 -I - "$ICLOUD_DIR" <<'PYCERT'
import plistlib, sys
from pathlib import Path
directory = Path(sys.argv[1])
profile = plistlib.loads((directory / 'profile.plist').read_bytes())
if (directory / 'signer0').read_bytes() not in profile['DeveloperCertificates']:
    sys.exit('The signing certificate is not authorized by the embedded provisioning profile.')
PYCERT
  echo "Signed for iCloud ($ICLOUD_MODE): $(codesign -dvv "$APP" 2>&1 | grep -E '^Authority=' | head -1 | cut -d= -f2)"
fi
if [ -n "${KITE_PROVISIONING_PROFILE:-}" ]; then
  codesign --display --extract-certificates="$SIGNING_DIR/signer" "$APP" 2>/dev/null
  python3 - "$SIGNING_DIR" <<'PYCERT'
import plistlib, sys
from pathlib import Path
directory = Path(sys.argv[1])
profile = plistlib.loads((directory / 'profile.plist').read_bytes())
if (directory / 'signer0').read_bytes() not in profile['DeveloperCertificates']:
    sys.exit('The signing certificate is not authorized by the embedded provisioning profile.')
PYCERT
fi
echo "Built $APP ($(du -sh "$APP" | cut -f1))"
