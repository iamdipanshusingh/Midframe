#!/bin/bash
# Packages Midframe for download: build/release/Midframe-<version>.dmg and .zip, each with a .sha256.
#
#   scripts/release.sh
#       Ad-hoc signed. People who download it allow it once in System Settings → Privacy & Security.
#
#   MIDFRAME_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   MIDFRAME_NOTARY_PROFILE=midframe scripts/release.sh
#       Signed with your Developer ID and the hardened runtime, notarized by Apple and stapled, so it opens
#       without warnings. Create the profile once with `xcrun notarytool store-credentials midframe`.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
export MIDFRAME_BUILD_DIR=build/release # leaves build/Midframe.app (perhaps running) alone
APP="$MIDFRAME_BUILD_DIR/Midframe.app"
ZIP="$MIDFRAME_BUILD_DIR/Midframe-$VERSION.zip"

scripts/build-app.sh

if [ -n "${MIDFRAME_SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --entitlements Resources/Midframe.entitlements \
    --sign "$MIDFRAME_SIGN_IDENTITY" "$APP"
elif [ -n "${MIDFRAME_NOTARY_PROFILE:-}" ]; then
  echo "Notarizing needs MIDFRAME_SIGN_IDENTITY (a Developer ID Application certificate)." >&2
  exit 1
fi
codesign --verify --strict --verbose=2 "$APP"

rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP"

if [ -n "${MIDFRAME_NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$ZIP" --keychain-profile "$MIDFRAME_NOTARY_PROFILE" --wait --output-format json \
    > "$MIDFRAME_BUILD_DIR/notary.json"
  STATUS=$(plutil -extract status raw -o - "$MIDFRAME_BUILD_DIR/notary.json")
  if [ "$STATUS" != "Accepted" ]; then
    echo "Notarization $STATUS. Details: xcrun notarytool log <id> --keychain-profile $MIDFRAME_NOTARY_PROFILE" >&2
    cat "$MIDFRAME_BUILD_DIR/notary.json" >&2
    exit 1
  fi
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose "$APP"
  rm -f "$ZIP"
  ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP" # re-zip so the download carries the stapled ticket
fi

# A disk image with an Applications shortcut, for the usual drag-to-install window. Made from the final (stapled) app.
DMG="$MIDFRAME_BUILD_DIR/Midframe-$VERSION.dmg"
STAGE="$MIDFRAME_BUILD_DIR/dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto --norsrc --noextattr --noacl "$APP" "$STAGE/Midframe.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Midframe" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "$STAGE"
if [ -n "${MIDFRAME_SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$MIDFRAME_SIGN_IDENTITY" "$DMG"
fi

(cd "$MIDFRAME_BUILD_DIR" && for file in "$(basename "$DMG")" "$(basename "$ZIP")"; do
  shasum -a 256 "$file" > "$file.sha256"
done)
echo "Release ready: $DMG and $ZIP"
cat "$DMG.sha256" "$ZIP.sha256"
