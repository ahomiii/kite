#!/usr/bin/env bash
# One-command Kite release publisher targeting the public releases-only repo
# (ahomiii/kite-releases): the compiled signed DMGs, Sparkle deltas, signed appcast.xml and the
# third-party source archives are uploaded as GitHub Release assets. First, scripts/publish-source.sh
# publishes the source the release was built from (GPL-3.0) to ahomiii/kite, with the same tag. The
# private repo and its history are never pushed anywhere.
#
# Usage:
#   scripts/publish-release.sh [options]
#
# Options:
#   --version X.Y.Z           Set CFBundleShortVersionString (default: keep current)
#   --build N                 Set CFBundleVersion (default: auto-bump if current tag exists)
#   --no-bump                 Keep current CFBundleVersion even if tag exists
#   --notes "TEXT"            Release notes for GitHub Release (default: auto)
#   --beta                    Publish on Sparkle's "beta" channel (GitHub pre-release)
#   --notary-profile NAME     Notarize + staple the DMG with this notarytool Keychain profile
#                             (or set KITE_NOTARY_PROFILE)
#   --allow-unnotarized       Allow publishing without Apple notarization (friends may see a
#                             Gatekeeper warning on first open)
#   --dry-run                 Build, package, and generate appcast locally without uploading
#   --resume-arm64 SHA256     Reuse the verified, notarized Apple Silicon DMG after an interrupted release
#   --no-intel                Skip the Intel build (Kite-Intel-*.dmg + appcast-intel.xml). Intel Macs
#                             (incl. macOS 13 Ventura) read appcast-intel.xml from the latest release,
#                             so a release without it leaves them without update checks until the next.
#   --repo OWNER/NAME         Override public releases repo (default: ahomiii/kite-releases)
#   --no-site                 Don't upload the DMGs to trykite.dev's R2 bucket (kite-downloads). Stable
#                             releases do by default (/download/apple-silicon, /download/intel); betas never.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${KITE_PERSONAL:-0}" = 1 ]; then
  echo "KITE_PERSONAL=1 is for the owner's own copy only; public releases never allow YouTube downloads." >&2
  exit 1
fi
# build-app.sh removes the owner's overlay copy for a public build; a release never starts with one.
[ ! -e "$ROOT/Sources/Kite/Personal" ] || rm -rf "$ROOT/Sources/Kite/Personal"
cd "$ROOT"

PLIST="$ROOT/Resources/Info.plist"
REPO="${KITE_RELEASES_REPO:-ahomiii/kite-releases}"
NOTARY_PROFILE="${KITE_NOTARY_PROFILE:-}"
ALLOW_UNNOTARIZED="${KITE_ALLOW_UNNOTARIZED:-0}"
RESUME_ARM64=""
NEW_VERSION=""
NEW_BUILD=""
NO_BUMP=0
NOTES=""
BETA=0
DRY_RUN=0
INTEL=1
SITE=1
SITE_BUCKET="${KITE_SITE_BUCKET:-kite-downloads}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) NEW_VERSION="$2"; shift 2 ;;
        --build) NEW_BUILD="$2"; shift 2 ;;
        --no-bump) NO_BUMP=1; shift ;;
        --notes) NOTES="$2"; shift 2 ;;
        --beta) BETA=1; shift ;;
        --notary-profile) NOTARY_PROFILE="$2"; shift 2 ;;
        --allow-unnotarized) ALLOW_UNNOTARIZED=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --resume-arm64) RESUME_ARM64="$2"; shift 2 ;;
        --no-intel) INTEL=0; shift ;;
        --no-site) SITE=0; shift ;;
        --repo) REPO="$2"; shift 2 ;;
        -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; exit 1 ;;
    esac
done

command -v gh >/dev/null 2>&1 || { echo "error: gh (GitHub CLI) is required" >&2; exit 1; }

# Verify target repo is NOT the private source repo.
SOURCE_REMOTE="$(git remote get-url origin 2>/dev/null || true)"
if [[ "$SOURCE_REMOTE" == *"/$REPO"* ]] || [[ "$SOURCE_REMOTE" == *"/$REPO.git"* ]]; then
    echo "error: refusing to publish binaries to the private source repository ($REPO)" >&2
    exit 1
fi

# Releases are built only from main, with everything merged, committed and pushed (AGENTS.md).
# A dry run uploads nothing, so it may run elsewhere (with a warning).
if [[ "$DRY_RUN" -eq 1 ]]; then
    "$ROOT/scripts/require-main.sh" "A release" || echo "warning: dry run only; a real release from here would be refused." >&2
else
    "$ROOT/scripts/require-main.sh" "A public release"
fi
BUILT_FROM="$(git rev-parse HEAD)"

# The source goes out before the binaries, so its public repository has to be there (not after an hour of building).
SOURCE_REPO="${KITE_SOURCE_REPO:-ahomiii/kite}"
if [[ "$(gh repo view "$SOURCE_REPO" --json visibility --jq .visibility 2>/dev/null)" != PUBLIC ]]; then
    echo "$([[ "$DRY_RUN" -eq 1 ]] && echo warning || echo error): $SOURCE_REPO is not a public repository; Kite's source is published there first (GPL-3.0)." >&2
    [[ "$DRY_RUN" -eq 1 ]] || exit 1
fi

CUR_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
CUR_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"

VERSION="${NEW_VERSION:-$CUR_VERSION}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: version must be X.Y.Z (got '$VERSION')" >&2
    exit 1
fi

# Settings ▸ What's new shows the bundled notes (Resources/whats-new.json): no release without its entry.
NOTES_FILE="$ROOT/Resources/whats-new.json"
HAS_NOTES=0
for ((i = 0; ; i++)); do
    ENTRY="$(plutil -extract "releases.$i.version" raw -o - "$NOTES_FILE" 2>/dev/null)" || break
    if [[ "$ENTRY" == "$VERSION" ]] && plutil -extract "releases.$i.notes.0" raw -o - "$NOTES_FILE" >/dev/null 2>&1; then
        HAS_NOTES=1; break
    fi
done
if [[ "$HAS_NOTES" -ne 1 && "$DRY_RUN" -eq 1 ]]; then
    echo "warning: Resources/whats-new.json has no notes for $VERSION; a real release would be refused." >&2
elif [[ "$HAS_NOTES" -ne 1 ]]; then
    echo "error: Resources/whats-new.json has no notes for $VERSION. Add an entry for it (newest first) and merge it into main first." >&2
    exit 1
fi

if [[ -n "$NEW_BUILD" ]]; then
    BUILD="$NEW_BUILD"
elif [[ "$NO_BUMP" -eq 1 ]]; then
    BUILD="$CUR_BUILD"
elif [[ "$VERSION" != "$CUR_VERSION" ]]; then
    # A new version always gets a new build number: Sparkle compares CFBundleVersion, so a
    # release with the installed build number would never be offered as an update.
    BUILD="$((CUR_BUILD + 1))"
else
    # Auto-bump build number if a release for the current version/build already exists.
    CANDIDATE_TAG="v${VERSION}-b${CUR_BUILD}"
    if gh release view "$CANDIDATE_TAG" --repo "$REPO" >/dev/null 2>&1; then
        BUILD="$((CUR_BUILD + 1))"
    else
        BUILD="$CUR_BUILD"
    fi
fi

if [[ ! "$BUILD" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: build number must be a positive integer (got '$BUILD')" >&2
    exit 1
fi

TAG="v${VERSION}-b${BUILD}"
DMG_NAME="Kite-${VERSION}-${BUILD}.dmg"
VERSIONED_DMG="$ROOT/build/$DMG_NAME"

if [[ "$DRY_RUN" -eq 0 ]] && gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    echo "error: release $TAG already exists in $REPO; pass --build $((BUILD + 1))" >&2
    exit 1
fi

echo "==> Preparing Kite $VERSION (build $BUILD) -> $REPO ($TAG)"

# Stage the version edit. An aborted build or dry run restores only our
# own change, never edits made in another session while the build was running.
WORK="$(mktemp -d)"
PUBLISHED=0
release_cleanup() {
    if [[ -d "$WORK/arm64/Kite.app" ]]; then hdiutil detach -quiet "$WORK/arm64" || return 1; fi
    if [[ "$PUBLISHED" == 0 && -f "$WORK/version.plist" ]] && cmp -s "$PLIST" "$WORK/version.plist"; then
        cp -p "$WORK/original.plist" "$PLIST"
    fi
    rm -rf -- "$WORK"
}
trap release_cleanup EXIT
cp -p "$PLIST" "$WORK/original.plist"
cp -p "$PLIST" "$WORK/version.plist"
if [[ "$VERSION" != "$CUR_VERSION" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$WORK/version.plist"
fi
if [[ "$BUILD" != "$CUR_BUILD" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$WORK/version.plist"
fi
cmp -s "$PLIST" "$WORK/original.plist" || { echo "Info.plist changed during preparation" >&2; exit 1; }
cp -p "$WORK/version.plist" "$PLIST"

# 1. Build signed release app (Apple Silicon: arm64 only, in every Mach-O of the bundle).
if [[ -n "$RESUME_ARM64" ]]; then
    [[ "$RESUME_ARM64" =~ ^[0-9a-f]{64}$ && -n "$NOTARY_PROFILE" ]] || { echo "A digest and notary profile are required" >&2; exit 1; }
    echo "$RESUME_ARM64  $VERSIONED_DMG" | shasum -a 256 -c -
    cmp "$VERSIONED_DMG" "$ROOT/build/appcast-archives/$DMG_NAME"
    codesign --verify --strict "$VERSIONED_DMG"
    xcrun stapler validate "$VERSIONED_DMG"
    spctl --assess --type open --context context:primary-signature "$VERSIONED_DMG"
    mkdir "$WORK/arm64"
    hdiutil attach -quiet -readonly -nobrowse -mountpoint "$WORK/arm64" "$VERSIONED_DMG"
    APP="$WORK/arm64/Kite.app"
    ALLOW_UNNOTARIZED=0
else
    "$ROOT/scripts/build-app.sh" release
    APP="$ROOT/build/Kite.app"
fi
codesign --verify --deep --strict "$APP"
"$ROOT/scripts/check-archs.sh" "$APP" arm64
[[ ! -e "$APP/Contents/Resources/VideoTools/qjs" && ! -e "$APP/Contents/Resources/VideoTools/_internal/yt_dlp_ejs" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" == com.arturberkovics.kite ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" == "$VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" == "$BUILD" ]]

# Detect the Developer ID identity that signed Kite.app so we sign the DMG with the same key.
SIGN_AUTHORITY="$(codesign -dvv "$APP" 2>&1 | grep -E '^Authority=' | head -1 | cut -d= -f2 || true)"
if [[ "$SIGN_AUTHORITY" != Developer\ ID\ Application:* ]]; then
    echo "error: Kite.app is not signed with a Developer ID Application certificate (got: '${SIGN_AUTHORITY:-ad-hoc}')" >&2
    exit 1
fi
echo "==> Signed app with: $SIGN_AUTHORITY"

if [[ -n "$RESUME_ARM64" ]]; then
    hdiutil detach -quiet "$WORK/arm64"
else
    # 2. Build & sign DMG.
    KITE_SIGN_IDENTITY="$SIGN_AUTHORITY" "$ROOT/scripts/make-dmg.sh"
    cp -f "$ROOT/build/Kite.dmg" "$VERSIONED_DMG"
    codesign --force --sign "$SIGN_AUTHORITY" --timestamp "$VERSIONED_DMG"
    codesign --verify --strict "$VERSIONED_DMG"

    # 3. Optional Apple notarization & stapling.
    if [[ -n "$NOTARY_PROFILE" ]]; then
        echo "==> Notarizing $DMG_NAME with profile '$NOTARY_PROFILE'…"
        xcrun notarytool submit "$VERSIONED_DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$VERSIONED_DMG"
        spctl --assess --type open --context context:primary-signature "$VERSIONED_DMG"
        ALLOW_UNNOTARIZED=0
    elif [[ "$ALLOW_UNNOTARIZED" -ne 1 ]]; then
        echo "error: DMG is Developer ID signed but not notarized." >&2
        echo "       Pass --notary-profile <keychain-profile> to notarize (recommended for friends)," >&2
        echo "       or pass --allow-unnotarized to publish without notarization." >&2
        exit 1
    else
        echo "note: publishing unnotarized DMG (--allow-unnotarized). Friends may need right-click -> Open on first install."
    fi
fi

# 4. Generate EdDSA-signed appcast.xml with immutable per-tag download URLs.
#    Preserve any existing appcast.xml so older releases keep their original tag URLs.
ARCHIVE_DIR="$ROOT/build/appcast-archives"
OUT_DIR="$ROOT/build/appcast"
mkdir -p "$ARCHIVE_DIR" "$OUT_DIR"
if [[ -f "$OUT_DIR/appcast.xml" && ! -f "$ARCHIVE_DIR/appcast.xml" ]]; then
    cp -p "$OUT_DIR/appcast.xml" "$ARCHIVE_DIR/appcast.xml"
fi

KITE_ALLOW_UNNOTARIZED="$ALLOW_UNNOTARIZED" \
KITE_DOWNLOAD_URL_PREFIX="https://github.com/${REPO}/releases/download/${TAG}/" \
KITE_LINK_URL="https://github.com/${REPO}" \
KITE_RELEASE_NOTES_URL="https://github.com/${REPO}/releases" \
    "$ROOT/scripts/gen-appcast.sh"

# Rebuilding the feed may omit earlier channel tags. Never silently turn
# a retained beta into a stable build or publish a feed missing this build.
preserve_channels() {
    python3 - "$1" "$2" "$BUILD" "$BETA" <<'PY'
from pathlib import Path
import sys, xml.etree.ElementTree as ET
feed, previous, build, beta = sys.argv[1:]
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", ns)
version, channel = f"{{{ns}}}version", f"{{{ns}}}channel"
prior = {}
# generate_appcast can give old installers the new tag's URL. Keep the
# published address of each retained, byte-identical update or delta.
urls = {}
if Path(previous).is_file():
    for item in ET.parse(previous).findall("./channel/item"):
        for enclosure in item.iter("enclosure"):
            signature = enclosure.get(f"{{{ns}}}edSignature")
            if signature and enclosure.get("url"):
                urls[signature] = enclosure.get("url")
        if item.findtext(channel):
            prior[item.findtext(version)] = item.findtext(channel)
tree = ET.parse(feed)
items = tree.findall("./channel/item")
if sum(item.findtext(version) == build for item in items) != 1:
    raise SystemExit(f"Expected one feed item for build {build}")
changed = False
for item in items:
    number = item.findtext(version)
    if number != build:
        for enclosure in item.iter("enclosure"):
            url = urls.get(enclosure.get(f"{{{ns}}}edSignature"))
            if url and url != enclosure.get("url"):
                enclosure.set("url", url)
                changed = True
    expected = prior.get(number)
    actual = item.findtext(channel)
    if number == build:
        expected = "beta" if beta == "1" else None
        if prior.get(number) and prior[number] != expected:
            raise SystemExit(f"Refusing to change the channel for build {number}")
    if actual and actual != expected and (expected or number == build):
        raise SystemExit(f"Unexpected channel for build {number}")
    if expected and actual != expected:
        tag = item.find(channel)
        if tag is None:
            tag = ET.SubElement(item, channel)
        tag.text = expected
        changed = True
if changed:
    tree.write(feed, encoding="utf-8", xml_declaration=True)
PY
}
preserve_channels "$OUT_DIR/appcast.xml" "$ARCHIVE_DIR/appcast.xml"

# Keep archive copy of appcast in sync for subsequent releases.
cp -p "$OUT_DIR/appcast.xml" "$ARCHIVE_DIR/appcast.xml"

# Collect assets for this release: versioned DMG, Kite.dmg, appcast.xml, and any deltas for this build.
ASSETS=("$OUT_DIR/$DMG_NAME" "$OUT_DIR/appcast.xml")
if [[ "$BETA" -eq 0 ]]; then
    ASSETS+=("$OUT_DIR/Kite.dmg")
fi
add_deltas() {  # <feed dir> <feed file>: the deltas this release's tag serves
    local delta
    while IFS= read -r delta; do
        [[ -n "$delta" && -f "$1/$delta" ]] && ASSETS+=("$1/$delta")
    done < <(python3 - "$1/$2" "$TAG" <<'PY'
import re, sys
xml, tag = open(sys.argv[1]).read(), sys.argv[2]
for m in re.finditer(r'url="([^"]+\.delta)"', xml):
    url = m.group(1)
    if f"/releases/download/{tag}/" in url:
        print(url.rsplit("/", 1)[-1])
PY
)
}
add_deltas "$OUT_DIR" appcast.xml

# 4b. Intel build (Intel Macs, incl. macOS 13 Ventura): the same version as its own DMG
#     (Kite-Intel-<version>-<build>.dmg, Kite-Intel.dmg), feed (appcast-intel.xml, which
#     the Intel app's SUFeedURL names) and deltas (Kite-Intel<build>-<old>.delta), in the same
#     GitHub release. x86_64 only, in every Mach-O of the bundle.
if [[ "$INTEL" -eq 1 ]]; then
    INTEL_DIR="$ROOT/build/intel"
    INTEL_APP="$INTEL_DIR/Kite.app"
    INTEL_DMG_NAME="Kite-Intel-${VERSION}-${BUILD}.dmg"
    INTEL_VERSIONED_DMG="$ROOT/build/$INTEL_DMG_NAME"
    mkdir -p "$INTEL_DIR"
    KITE_ARCH=x86_64 KITE_APP_OUT="$INTEL_APP" "$ROOT/scripts/build-app.sh" release
    codesign --verify --deep --strict "$INTEL_APP"
    "$ROOT/scripts/check-archs.sh" "$INTEL_APP" x86_64
    INTEL_AUTHORITY="$(codesign -dvv "$INTEL_APP" 2>&1 | grep -E '^Authority=' | head -1 | cut -d= -f2 || true)"
    if [[ "$INTEL_AUTHORITY" != "$SIGN_AUTHORITY" ]]; then
        echo "error: the Intel app is signed by '${INTEL_AUTHORITY:-ad-hoc}', not '$SIGN_AUTHORITY'" >&2
        exit 1
    fi
    KITE_SIGN_IDENTITY="$SIGN_AUTHORITY" KITE_DMG_APP="$INTEL_APP" KITE_DMG_OUT="$INTEL_DIR/Kite.dmg" "$ROOT/scripts/make-dmg.sh"
    cp -f "$INTEL_DIR/Kite.dmg" "$INTEL_VERSIONED_DMG"
    codesign --force --sign "$SIGN_AUTHORITY" --timestamp "$INTEL_VERSIONED_DMG"
    codesign --verify --strict "$INTEL_VERSIONED_DMG"
    if [[ -n "$NOTARY_PROFILE" ]]; then
        echo "==> Notarizing $INTEL_DMG_NAME with profile '$NOTARY_PROFILE'…"
        xcrun notarytool submit "$INTEL_VERSIONED_DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$INTEL_VERSIONED_DMG"
        spctl --assess --type open --context context:primary-signature "$INTEL_VERSIONED_DMG"
    fi
    INTEL_OUT_DIR="$ROOT/build/appcast-intel"
    KITE_APPCAST_FLAVOR=intel \
    KITE_ALLOW_UNNOTARIZED="$ALLOW_UNNOTARIZED" \
    KITE_DOWNLOAD_URL_PREFIX="https://github.com/${REPO}/releases/download/${TAG}/" \
    KITE_LINK_URL="https://github.com/${REPO}" \
    KITE_RELEASE_NOTES_URL="https://github.com/${REPO}/releases" \
        "$ROOT/scripts/gen-appcast.sh"
    preserve_channels "$INTEL_OUT_DIR/appcast-intel.xml" "$ROOT/build/appcast-archives-intel/appcast-intel.xml"
    cp -p "$INTEL_OUT_DIR/appcast-intel.xml" "$ROOT/build/appcast-archives-intel/appcast-intel.xml"
    ASSETS+=("$INTEL_OUT_DIR/$INTEL_DMG_NAME" "$INTEL_OUT_DIR/appcast-intel.xml")
    add_deltas "$INTEL_OUT_DIR" appcast-intel.xml
    [[ "$BETA" -eq 0 ]] && ASSETS+=("$INTEL_OUT_DIR/Kite-Intel.dmg")
fi

# One GitHub release holds both architectures: no two assets may share a name (Sparkle's delta
# names would, which is why gen-appcast.sh renames the Intel ones).
DUPLICATES="$(for asset in "${ASSETS[@]}"; do basename "$asset"; done | sort | uniq -d)"
if [[ -n "$DUPLICATES" ]]; then
    echo "error: two release assets share a name: $DUPLICATES" >&2
    exit 1
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "==> Dry run complete. Would create release $TAG in $REPO with:"
    printf '    - %s\n' "${ASSETS[@]}"
    echo "    - Kite-${VERSION}-${BUILD}-third-party-sources.tar.gz"
    echo "    (after publishing the source as $TAG in $SOURCE_REPO)"
    exit 0
fi

# 4c. Corresponding source (GPL-3.0 section 6), BEFORE the binaries: Kite's own source, tagged $TAG, in the
# public source repository, and the third-party source archives as an asset of this release.
SOURCES="Kite-${VERSION}-${BUILD}-third-party-sources"
echo "==> Collecting the third-party sources…"
"$ROOT/scripts/stage-open-components.sh" "$VERSION" "$WORK/$SOURCES"
tar -czf "$WORK/$SOURCES.tar.gz" -C "$WORK" "$SOURCES"
rm -rf "${WORK:?}/$SOURCES"
ASSETS+=("$WORK/$SOURCES.tar.gz")
echo "==> Publishing the source of $TAG to ${SOURCE_REPO}…"
KITE_SOURCE_REPO="$SOURCE_REPO" "$ROOT/scripts/publish-source.sh" --tag "$TAG" --plist "$WORK/version.plist" --commit "$BUILT_FROM"

# 5. Publish to public kite-releases repo.
TITLE="Kite ${VERSION} (build ${BUILD})"
[[ "$BETA" -eq 1 ]] && TITLE="Kite ${VERSION} Beta (build ${BUILD})"
if [[ -z "$NOTES" ]]; then
    NOTES="Signed macOS release of Kite ${VERSION} (build ${BUILD})."
fi

CREATE_ARGS=(--repo "$REPO" --title "$TITLE" --notes "$NOTES")
[[ "$BETA" -eq 1 ]] && CREATE_ARGS+=(--prerelease)

echo "==> Creating GitHub release $TAG in ${REPO}…"
cmp -s "$PLIST" "$WORK/version.plist" || { echo "Info.plist changed during build" >&2; exit 1; }
gh release create "$TAG" "${ASSETS[@]}" "${CREATE_ARGS[@]}"
PUBLISHED=1
# Record the published build even if the later website or feed upload fails.
if ! git diff --quiet -- "$PLIST"; then
    git commit -q --only -m "Kite ${VERSION} (build ${BUILD}), released as ${TAG}" -- "$PLIST"
    git push -q origin main
fi

# For beta (pre-release) builds, also refresh appcast.xml on the latest stable release
# so /releases/latest/download/appcast.xml advertises the beta to opted-in testers.
if [[ "$BETA" -eq 1 ]]; then
    LATEST_TAG="$(gh release view --repo "$REPO" --json tagName --jq '.tagName' 2>/dev/null || true)"
    if [[ -n "$LATEST_TAG" && "$LATEST_TAG" != "$TAG" ]]; then
        echo "==> Updating appcast.xml on latest stable release ($LATEST_TAG) for beta testers…"
        gh release upload "$LATEST_TAG" "$OUT_DIR/appcast.xml" --repo "$REPO" --clobber
        if [[ "$INTEL" -eq 1 ]]; then
            gh release upload "$LATEST_TAG" "$INTEL_OUT_DIR/appcast-intel.xml" --repo "$REPO" --clobber
        fi
    fi
fi

# 6. The website's downloads (trykite.dev/download/apple-silicon and /intel, served by website/worker.js
#    on main from Kite's own R2 bucket, never ClamNotes'): the same notarized DMGs, stable releases only.
if [[ "$SITE" -eq 1 && "$BETA" -eq 0 ]]; then
    echo "==> Uploading the DMGs to R2 ($SITE_BUCKET) for trykite.dev…"
    npx --yes wrangler@4 r2 object put "$SITE_BUCKET/Kite.dmg" --file "$OUT_DIR/Kite.dmg" \
        --content-type application/x-apple-diskimage --remote
    if [[ "$INTEL" -eq 1 ]]; then
        npx --yes wrangler@4 r2 object put "$SITE_BUCKET/Kite-Intel.dmg" --file "$INTEL_OUT_DIR/Kite-Intel.dmg" \
            --content-type application/x-apple-diskimage --remote
    fi
fi

echo ""
echo "Published $TITLE!"
echo "  Source:       https://github.com/${SOURCE_REPO}/tree/${TAG}"
echo "  Release page: https://github.com/${REPO}/releases/tag/${TAG}"
echo "  Direct DMG:   https://github.com/${REPO}/releases/download/${TAG}/${DMG_NAME}"
echo "  Sparkle feed: https://github.com/${REPO}/releases/latest/download/appcast.xml"
if [[ "$INTEL" -eq 1 ]]; then
    echo "  Intel DMG:    https://github.com/${REPO}/releases/download/${TAG}/${INTEL_DMG_NAME}"
    echo "  Intel feed:   https://github.com/${REPO}/releases/latest/download/appcast-intel.xml"
fi
if [[ "$SITE" -eq 1 && "$BETA" -eq 0 ]]; then
    echo "  Website:      https://trykite.dev/download/apple-silicon  https://trykite.dev/download/intel"
fi
