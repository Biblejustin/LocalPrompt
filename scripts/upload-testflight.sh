#!/bin/bash
# Sends the Mac App Store build from scripts/build-appstore.sh to App Store
# Connect for TestFlight (internal testing only; nothing goes to App Review).
#
#   ./scripts/upload-testflight.sh            # re-sign, validate and upload
#   ./scripts/upload-testflight.sh --export   # re-sign into a local .pkg only (dry run)
#
# The upload uses the Apple account signed in to Xcode (Settings > Accounts),
# as an Xcode upload would: no password or API key lives here. SwiftPM builds
# have no Xcode archive, so this wraps the signed app in one and lets
# xcodebuild -exportArchive sign it with the two provisioning profiles
# embedded by build-appstore.sh and build the installer package.
#
# Every upload needs a build number App Store Connect has not seen: for a
# second upload of the same release run build-appstore.sh again with
# STORE_BUILD_NUMBER=25.1 (then 25.2, ...).
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-upload}"
case "$MODE" in
    upload) DESTINATION=upload ;;
    --export) DESTINATION=export ;;
    *) echo "Usage: $0 [--export]" >&2; exit 2 ;;
esac

APP="$PWD/.build/appstore-out.noindex/LocalPrompt.app"
APPEX="$APP/Contents/PlugIns/LocalPrompt Slides.appex"
[[ -f "$APP/Contents/embedded.provisionprofile" ]] || { echo "No store build: run scripts/build-appstore.sh first" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

TEAM_ID="$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "The app is not signed by a team" >&2; exit 1; }
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }
VERSION="$(plist_value "$APP/Contents/Info.plist" CFBundleShortVersionString)"
BUILD_NUMBER="$(plist_value "$APP/Contents/Info.plist" CFBundleVersion)"
APP_ID="$(plist_value "$APP/Contents/Info.plist" CFBundleIdentifier)"
SAFARI_ID="$(plist_value "$APPEX/Contents/Info.plist" CFBundleIdentifier)"

WORK="$PWD/.build/testflight.noindex/$VERSION-$BUILD_NUMBER"
rm -rf "$WORK"
mkdir -p "$WORK"

# Xcode finds manual-signing profiles by name among the installed ones, so
# install each embedded profile under its UUID (a copy; nothing is replaced).
PROFILES_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$PROFILES_DIR"
profile_name() {
    local decoded="$WORK/$(basename "$(dirname "$(dirname "$1")")").plist"
    security cms -D -i "$1" > "$decoded"
    local uuid; uuid="$(plist_value "$decoded" UUID)"
    [[ -f "$PROFILES_DIR/$uuid.provisionprofile" ]] || cp "$1" "$PROFILES_DIR/$uuid.provisionprofile"
    plist_value "$decoded" Name
}
APP_PROFILE="$(profile_name "$APP/Contents/embedded.provisionprofile")"
SAFARI_PROFILE="$(profile_name "$APPEX/Contents/embedded.provisionprofile")"

ARCHIVE="$WORK/LocalPrompt.xcarchive"
mkdir -p "$ARCHIVE/Products/Applications" "$ARCHIVE/dSYMs"
ditto "$APP" "$ARCHIVE/Products/Applications/LocalPrompt.app"
SIGNED_BY="$(codesign -dv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -n 1)"
python3 -I - "$ARCHIVE/Info.plist" "$WORK/ExportOptions.plist" "$APP_ID" "$VERSION" "$BUILD_NUMBER" \
    "$SIGNED_BY" "$TEAM_ID" "$DESTINATION" "$SAFARI_ID" "$APP_PROFILE" "$SAFARI_PROFILE" <<'PY'
import datetime, plistlib, sys
(archive_plist, options_plist, app_id, version, build, signed_by, team,
 destination, safari_id, app_profile, safari_profile) = sys.argv[1:]
with open(archive_plist, "wb") as f:
    plistlib.dump({
        "ApplicationProperties": {
            "ApplicationPath": "Applications/LocalPrompt.app",
            "Architectures": ["arm64"],
            "CFBundleIdentifier": app_id,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "SigningIdentity": signed_by,
            "Team": team,
        },
        "ArchiveVersion": 2,
        "CreationDate": datetime.datetime.now(datetime.timezone.utc),
        "Name": "LocalPrompt",
        "SchemeName": "LocalPrompt",
    }, f)
with open(options_plist, "wb") as f:
    plistlib.dump({
        "method": "app-store-connect",
        "destination": destination,
        "teamID": team,
        "signingStyle": "manual",
        "signingCertificate": "Apple Distribution",
        "installerSigningCertificate": "3rd Party Mac Developer Installer",
        "provisioningProfiles": {app_id: app_profile, safari_id: safari_profile},
        "manageAppVersionAndBuildNumber": False,
        "testFlightInternalTestingOnly": True,
        "uploadSymbols": False,
    }, f)
PY

echo "LocalPrompt $VERSION ($BUILD_NUMBER), profiles \"$APP_PROFILE\" and \"$SAFARI_PROFILE\": $DESTINATION"
# System PATH only: Xcode's /usr/bin/rsync must not meet Homebrew's rsync 3.x
# ("--extended-attributes: unknown option").
if ! env PATH=/usr/bin:/bin:/usr/sbin:/sbin xcodebuild -exportArchive -archivePath "$ARCHIVE" \
    -exportOptionsPlist "$WORK/ExportOptions.plist" -exportPath "$WORK/export" 2>&1 | tee "$WORK/xcodebuild.log"; then
    echo "Export failed; log: $WORK/xcodebuild.log" >&2
    exit 1
fi

if [[ "$DESTINATION" == export ]]; then
    PKG="$(ls "$WORK"/export/*.pkg)"
    # Show what Xcode signed: every binary must keep its sandbox.
    EXPANDED="$WORK/pkg-expanded"
    pkgutil --expand-full "$PKG" "$EXPANDED"
    OUT_APP="$(find "$EXPANDED" -maxdepth 3 -type d -name LocalPrompt.app | head -n 1)"
    for binary in "$OUT_APP" "$OUT_APP/Contents/MacOS/LocalPromptSlidesHost" "$OUT_APP/Contents/PlugIns/LocalPrompt Slides.appex"; do
        codesign -d --entitlements - --xml "$binary" 2>/dev/null | grep -q "com.apple.security.app-sandbox" \
            || { echo "Not sandboxed after export: $binary" >&2; exit 1; }
    done
    codesign --verify --deep --strict "$OUT_APP"
    pkgutil --check-signature "$PKG" | sed -n '1,3p'
    echo "Exported $PKG"
else
    echo "Uploaded $VERSION ($BUILD_NUMBER). App Store Connect processes it for a few minutes before TestFlight shows it."
fi
