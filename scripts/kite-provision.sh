#!/bin/bash
# Makes sure this Mac has the provisioning profiles Kite's iCloud login sync needs, and prints them.
#
#   scripts/kite-provision.sh            # both profiles (Developer ID for release, development for CloudKit tests)
#   scripts/kite-provision.sh --check    # only report; never contacts Apple
#
# SwiftPM can't provision an app, so this builds a throwaway one-file Xcode project (in a temp
# folder, generated with xcodegen) with Kite's bundle identifier and iCloud entitlements and lets
# Xcode's automatic signing (`-allowProvisioningUpdates`, the team's account signed in to Xcode)
# register what is missing in team $TEAM and download the profiles:
#   * "Mac Team Provisioning Profile: com.arturberkovics.kite" (development; this Mac must be a registered
#     device): CloudKit Development and Production, push development. Debug builds with KITE_ICLOUD=dev.
#   * "Mac Team Direct Provisioning Profile: com.arturberkovics.kite" (Developer ID, any Mac): CloudKit
#     Production, push production. Release builds use it with the Developer ID Application identity.
# Xcode keeps them in ~/Library/Developer/Xcode/UserData/Provisioning Profiles, where
# scripts/build-app.sh finds them (newest valid one of each kind). The first run registers the App ID
# com.arturberkovics.kite with iCloud (CloudKit, container iCloud.com.arturberkovics.kite) and push notifications.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEAM="${KITE_TEAM:-4RL5BYZPK2}"
BUNDLE_ID="com.arturberkovics.kite"
CONTAINER="iCloud.com.arturberkovics.kite"

find_profile() {   # $1: direct | development → path of the newest valid profile, or nothing
  python3 -I "$ROOT/scripts/signing/find-profile.py" "$1" "$TEAM.$BUNDLE_ID" "$CONTAINER"
}

if [ "${1:-}" = "--check" ]; then
  for kind in direct development; do
    printf '%-12s %s\n' "$kind" "$(find_profile "$kind" || true)"
  done
  exit 0
fi

command -v xcodegen >/dev/null || { echo "error: xcodegen is needed (brew install xcodegen)" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/project.yml" <<EOF
name: KiteProvisioning
targets:
  Kite:
    type: application
    platform: macOS
    deploymentTarget: "14.0"
    sources: [main.swift]
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: $BUNDLE_ID
        PRODUCT_NAME: Kite
        DEVELOPMENT_TEAM: $TEAM
        CODE_SIGN_STYLE: Automatic
        CODE_SIGN_ENTITLEMENTS: Kite.entitlements
        ENABLE_HARDENED_RUNTIME: YES
        GENERATE_INFOPLIST_FILE: YES
EOF
cat > "$WORK/Kite.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.developer.aps-environment</key><string>development</string>
	<key>com.apple.developer.icloud-container-identifiers</key><array><string>$CONTAINER</string></array>
	<key>com.apple.developer.icloud-services</key><array><string>CloudKit</string></array>
</dict>
</plist>
EOF
echo 'print("Kite provisioning placeholder")' > "$WORK/main.swift"
cat > "$WORK/export.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>signingStyle</key><string>automatic</string>
<key>teamID</key><string>$TEAM</string>
</dict></plist>
EOF
(cd "$WORK" && xcodegen generate --quiet)
if [ -z "$(find_profile development || true)" ]; then
  echo "Requesting the development profile…"
  xcodebuild -project "$WORK/KiteProvisioning.xcodeproj" -scheme Kite -configuration Debug -derivedDataPath "$WORK/dd" \
    -allowProvisioningUpdates build >"$WORK/dev.log" 2>&1 || { tail -20 "$WORK/dev.log" >&2; exit 1; }
fi
if [ -z "$(find_profile direct || true)" ]; then
  echo "Requesting the Developer ID profile…"
  xcodebuild -project "$WORK/KiteProvisioning.xcodeproj" -scheme Kite -configuration Release -derivedDataPath "$WORK/dd" \
    -archivePath "$WORK/Kite.xcarchive" -allowProvisioningUpdates archive >"$WORK/archive.log" 2>&1 || { tail -20 "$WORK/archive.log" >&2; exit 1; }
  xcodebuild -exportArchive -archivePath "$WORK/Kite.xcarchive" -exportOptionsPlist "$WORK/export.plist" \
    -exportPath "$WORK/export" -allowProvisioningUpdates >"$WORK/export.log" 2>&1 || { tail -20 "$WORK/export.log" >&2; exit 1; }
fi
for kind in direct development; do
  printf '%-12s %s\n' "$kind" "$(find_profile "$kind" || echo "MISSING")"
done
