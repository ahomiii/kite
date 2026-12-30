#!/usr/bin/env bash
# Regenerate the Sparkle update feed (build/appcast/appcast.xml) from released Kite DMGs,
# mirroring Clamshell's gen-appcast.sh guarantees:
#   1. Only Gatekeeper-clean (Developer ID signed + notarized) DMGs enter the feed
#      (unless KITE_ALLOW_UNNOTARIZED=1 for local testing).
#   2. Published filenames (Kite-<version>-<build>.dmg) are immutable: re-cutting with
#      different bytes is refused.
#   3. Every enclosure carries a verified EdDSA signature signed with the "kite" key in
#      the login Keychain (generated via Sparkle's `generate_keys --account kite`).
#
# The Intel feed (KITE_APPCAST_FLAVOR=intel): Kite-Intel-<version>-<build>.dmg into
# appcast-intel.xml and Kite-Intel.dmg, kept in build/appcast-archives-intel. Sparkle names
# deltas after the app and the builds only (Kite<new>-<old>.delta), which would collide with
# the Apple Silicon ones in the same GitHub release, so the Intel deltas are renamed to
# Kite-Intel<new>-<old>.delta and the feed's URLs with them (the EdDSA signature covers the
# bytes, not the name). Before the next run they get Sparkle's names back, so Sparkle keeps
# finding them.
#
# KITE_SPARKLE_KEY_FILE: a private EdDSA key file instead of the Keychain account (local tests
# with a throwaway key only; releases always sign with the "kite" Keychain key).
#
# Usage:
#   KITE_DOWNLOAD_URL_PREFIX="https://github.com/ahomiii/kite-releases/releases/latest/download/" \
#     scripts/gen-appcast.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SPARKLE_BIN="${KITE_SPARKLE_BIN:-$ROOT/.build/artifacts/sparkle/Sparkle/bin}"
if [[ ! -x "$SPARKLE_BIN/generate_appcast" ]]; then
    echo "error: $SPARKLE_BIN/generate_appcast missing; run 'swift package resolve' first" >&2
    exit 1
fi

if [[ "${KITE_APPCAST_FLAVOR:-}" == intel ]]; then
    DMG_PREFIX="Kite-Intel-"; FEED_NAME="appcast-intel.xml"; LATEST_NAME="Kite-Intel.dmg"; DELTA_PREFIX="Kite-Intel"
    DEFAULT_ARCHIVE="$ROOT/build/appcast-archives-intel"; DEFAULT_OUT="$ROOT/build/appcast-intel"
else
    DMG_PREFIX="Kite-"; FEED_NAME="appcast.xml"; LATEST_NAME="Kite.dmg"; DELTA_PREFIX=""
    DEFAULT_ARCHIVE="$ROOT/build/appcast-archives"; DEFAULT_OUT="$ROOT/build/appcast"
fi
ARCHIVE_DIR="${KITE_APPCAST_ARCHIVE_DIR:-$DEFAULT_ARCHIVE}"
OUT_DIR="${KITE_APPCAST_OUT_DIR:-$DEFAULT_OUT}"
FEED_OUT="$OUT_DIR/$FEED_NAME"
ACCOUNT="${KITE_SPARKLE_ACCOUNT:-kite}"
if [[ -n "${KITE_SPARKLE_KEY_FILE:-}" ]]; then KEY=(--ed-key-file "$KITE_SPARKLE_KEY_FILE"); else KEY=(--account "$ACCOUNT"); fi
URL_PREFIX="${KITE_DOWNLOAD_URL_PREFIX:-https://github.com/ahomiii/kite-releases/releases/latest/download/}"
LINK_URL="${KITE_LINK_URL:-https://github.com/ahomiii/kite-releases}"
NOTES_URL="${KITE_RELEASE_NOTES_URL:-https://github.com/ahomiii/kite-releases/releases}"

mkdir -p "$ARCHIVE_DIR" "$OUT_DIR"

shopt -s nullglob
RELEASES=(build/${DMG_PREFIX}[0-9]*.dmg)
for dmg in ${RELEASES[@]+"${RELEASES[@]}"}; do
    name="$(basename "$dmg")"
    if [[ "${KITE_ALLOW_UNNOTARIZED:-0}" != "1" ]]; then
        if ! spctl --assess --type open --context context:primary-signature "$dmg" >/dev/null 2>&1; then
            echo "error: $dmg is not Gatekeeper-clean (signed + notarized); refusing to publish it" >&2
            exit 1
        fi
    fi
    if [[ -f "$ARCHIVE_DIR/$name" ]] && ! cmp -s "$dmg" "$ARCHIVE_DIR/$name"; then
        echo "error: $name already exists in $ARCHIVE_DIR with DIFFERENT content." >&2
        echo "       A published URL is immutable; bump CFBundleVersion and use a new filename." >&2
        exit 1
    fi
    cp -p "$dmg" "$ARCHIVE_DIR/$name"
done

ARCHIVED=("$ARCHIVE_DIR"/${DMG_PREFIX}[0-9]*.dmg)
if [[ ${#ARCHIVED[@]} -eq 0 ]]; then
    echo "error: no versioned DMGs (build/${DMG_PREFIX}<version>-<build>.dmg) in build/ or $ARCHIVE_DIR/" >&2
    exit 1
fi

# Renamed Intel deltas (see above) get Sparkle's own names back while it runs.
rename_deltas() {  # <from prefix> <to prefix>
    local delta
    for delta in "$ARCHIVE_DIR"/"$1"[0-9]*-[0-9]*.delta "$ARCHIVE_DIR"/old_updates/"$1"[0-9]*-[0-9]*.delta; do
        [[ "$(basename "$delta")" =~ ^$1[0-9]+-[0-9]+\.delta$ ]] || continue
        mv -f "$delta" "$(dirname "$delta")/$2${delta##*/$1}"
    done
}
[[ -n "$DELTA_PREFIX" ]] && rename_deltas "$DELTA_PREFIX" Kite

"$SPARKLE_BIN/generate_appcast" \
    "${KEY[@]}" \
    --maximum-versions 10 \
    --download-url-prefix "$URL_PREFIX" \
    --full-release-notes-url "$NOTES_URL" \
    --link "$LINK_URL" \
    -o "$FEED_OUT" \
    "$ARCHIVE_DIR"

if [[ -n "$DELTA_PREFIX" ]]; then
    rename_deltas Kite "$DELTA_PREFIX"
    python3 -I - "$FEED_OUT" "$DELTA_PREFIX" <<'PY'
import re, sys
feed, prefix = sys.argv[1], sys.argv[2]
xml = open(feed).read()
xml = re.sub(r'(url="[^"]*/)Kite(\d+-\d+\.delta")', lambda m: m.group(1) + prefix + m.group(2), xml)
open(feed, "w").write(xml)
PY
fi

if [[ -f "$ROOT/config/public-release.json" ]]; then
    python3 "$ROOT/scripts/release_artifacts.py" "$FEED_OUT" \
        --apply-policy "$ROOT/config/public-release.json" >/dev/null
fi

UNSIGNED="$(grep -c '<enclosure ' "$FEED_OUT" || true)"
SIGNED="$(grep -c '<enclosure [^>]*sparkle:edSignature="' "$FEED_OUT" || true)"
if [[ "$UNSIGNED" -eq 0 || "$UNSIGNED" != "$SIGNED" ]]; then
    echo "error: appcast has $UNSIGNED enclosure(s) but $SIGNED EdDSA signature(s); refusing to publish" >&2
    exit 1
fi

while IFS=$'\t' read -r file sig; do
    if [[ ! -f "$ARCHIVE_DIR/$file" ]]; then
        for retained in "$ARCHIVE_DIR/old_updates/$file" "$OUT_DIR/$file"; do
            if [[ -f "$retained" ]] \
               && "$SPARKLE_BIN/sign_update" "${KEY[@]}" --verify "$retained" "$sig" >/dev/null 2>&1; then
                cp -p "$retained" "$ARCHIVE_DIR/$file"
                break
            fi
        done
    fi
    if ! "$SPARKLE_BIN/sign_update" "${KEY[@]}" --verify "$ARCHIVE_DIR/$file" "$sig" >/dev/null 2>&1; then
        echo "error: EdDSA signature in appcast does not verify for $file" >&2
        exit 1
    fi
done < <(python3 - "$FEED_OUT" <<'PY'
import re, sys
xml = open(sys.argv[1]).read()
for m in re.finditer(r"<enclosure [^>]*>", xml):
    url = re.search(r'url="([^"]+)"', m.group(0))
    sig = re.search(r'sparkle:edSignature="([^"]+)"', m.group(0))
    if url and sig:
        print(url.group(1).rsplit("/", 1)[-1] + "\t" + sig.group(1))
PY
)

for dmg in "$ARCHIVE_DIR"/${DMG_PREFIX}[0-9]*.dmg; do
    cp -p "$dmg" "$OUT_DIR/$(basename "$dmg")"
done
while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    [[ -f "$ARCHIVE_DIR/$name" ]] || { echo "error: delta $name referenced in appcast is missing" >&2; exit 1; }
    cp -p "$ARCHIVE_DIR/$name" "$OUT_DIR/$name"
done < <(python3 - "$FEED_OUT" <<'PY'
import re, sys
xml = open(sys.argv[1]).read()
for m in re.finditer(r'url="([^"]+\.delta)"', xml):
    print(m.group(1).rsplit("/", 1)[-1])
PY
)

NEWEST="$ARCHIVE_DIR/$(python3 "$ROOT/scripts/release_artifacts.py" "$FEED_OUT")"
[[ -f "$NEWEST" ]] || { echo "error: latest feed archive is missing" >&2; exit 1; }
cp -p "$NEWEST" "$OUT_DIR/$LATEST_NAME"

echo "Appcast: $FEED_OUT ($(basename "$NEWEST") is latest; $SIGNED signed enclosure(s) verified)"
