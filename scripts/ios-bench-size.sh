#!/bin/bash
# Kite for iPhone / iPad: what the app costs on disk. Builds an unsigned Release app for
# devices (arm64, CODE_SIGNING_ALLOWED=NO: no Apple account needed) and prints:
#   - the .app on disk, the main binary and its __TEXT, the asset catalog, Resources/Blocker
#   - per-device sizes after App Store thinning (asset catalog thinned with assetutil for
#     iPhone @3x and iPad @2x), and a zip of the thinned app (≈ the download, before
#     the App Store's own encryption/compression)
#   - linked libraries (no embedded frameworks: BlockerKit is linked statically)
# Usage: scripts/ios-bench-size.sh [--variant NAME 'BUILD_SETTING=value …']…
#   e.g. scripts/ios-bench-size.sh --variant osize 'SWIFT_OPTIMIZATION_LEVEL=-Osize'
#   (a setting on the command line applies to every target, BlockerKit's package included)
# Runs through the build slot lock. Output also in build/ios-size/report.txt.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${KITE_SIZE_OUT:-$ROOT/build/ios-size}"
mkdir -p "$OUT"
VARIANTS=("base|")
while [ $# -gt 0 ]; do
  case "$1" in
    --variant) VARIANTS+=("$2|$3"); shift 3 ;;
    *) echo "unknown argument $1" >&2; exit 64 ;;
  esac
done
(cd "$ROOT/iOS" && xcodegen --spec project.yml --quiet)

kb() { echo $(( ($1 + 512) / 1024 )); }

report() {
  local name=$1 app=$2
  local bin="$app/Kite" car="$app/Assets.car"
  local app_kb bin_bytes text car_bytes blocker_kb thin_phone thin_pad
  app_kb=$(du -sk "$app" | cut -f1)
  bin_bytes=$(stat -f %z "$bin")
  text=$(size -m "$bin" | awk '/^Segment __TEXT/ {print $3}')
  car_bytes=$(stat -f %z "$car" 2>/dev/null || echo 0)
  blocker_kb=$(du -sk "$app/Blocker" 2>/dev/null | cut -f1 || echo 0)
  local tmp; tmp=$(mktemp -d)
  thin_phone=0; thin_pad=0
  if [ -f "$car" ]; then
    xcrun assetutil --idiom phone --scale 3 --display-gamut P3 --deployment-target 26.0 --output "$tmp/phone.car" "$car" >/dev/null 2>&1 || true
    xcrun assetutil --idiom pad --scale 2 --display-gamut P3 --deployment-target 26.0 --output "$tmp/pad.car" "$car" >/dev/null 2>&1 || true
    thin_phone=$(stat -f %z "$tmp/phone.car" 2>/dev/null || echo 0)
    thin_pad=$(stat -f %z "$tmp/pad.car" 2>/dev/null || echo 0)
  fi
  # The thinned iPhone app, zipped (what a download roughly is).
  cp -R "$app" "$tmp/Kite.app"
  [ "$thin_phone" -gt 0 ] && cp "$tmp/phone.car" "$tmp/Kite.app/Assets.car"
  rm -f "$tmp/Kite.app"/AppIcon76x76*~ipad.png
  local thinned_kb zip_bytes
  thinned_kb=$(du -sk "$tmp/Kite.app" | cut -f1)
  (cd "$tmp" && zip -qry -9 app.zip Kite.app)
  zip_bytes=$(stat -f %z "$tmp/app.zip")
  rm -rf "$tmp"
  {
    echo "== $name =="
    echo "KITE_SIZE $name app_kb $app_kb"
    echo "KITE_SIZE $name binary_kb $(kb "$bin_bytes")"
    echo "KITE_SIZE $name text_kb $(kb "$text")"
    echo "KITE_SIZE $name assets_car_kb $(kb "$car_bytes")"
    echo "KITE_SIZE $name assets_car_iphone_kb $(kb "$thin_phone")"
    echo "KITE_SIZE $name assets_car_ipad_kb $(kb "$thin_pad")"
    echo "KITE_SIZE $name blocker_kb $blocker_kb"
    echo "KITE_SIZE $name iphone_app_kb $thinned_kb"
    echo "KITE_SIZE $name iphone_zip_kb $(kb "$zip_bytes")"
    echo "frameworks: $(ls "$app/Frameworks" 2>/dev/null | tr '\n' ' ' || true)(none = BlockerKit static)"
    echo "static initializers: $(otool -l "$bin" | grep -c 'sectname __mod_init_func\|sectname __init_offsets' || true)"
    echo "top resources:"; (cd "$app" && du -sk * | sort -rn | head -8 | sed 's/^/  /')
  } | tee -a "$OUT/report.txt"
}

: > "$OUT/report.txt"
for variant in "${VARIANTS[@]}"; do
  name="${variant%%|*}"; settings="${variant#*|}"
  dd="$OUT/dd-$name"
  # shellcheck disable=SC2086
  "$ROOT/scripts/build-slot.sh" xcodebuild -project "$ROOT/iOS/Kite.xcodeproj" -scheme Kite -configuration Release \
    -derivedDataPath "$dd" -destination 'generic/platform=iOS' -jobs "${KITE_JOBS:-4}" -skipPackagePluginValidation \
    CODE_SIGNING_ALLOWED=NO $settings build > "$OUT/build-$name.log" 2>&1 \
    || { echo "build $name failed: $OUT/build-$name.log" >&2; tail -20 "$OUT/build-$name.log" >&2; exit 1; }
  report "$name" "$dd/Build/Products/Release-iphoneos/Kite.app"
done
