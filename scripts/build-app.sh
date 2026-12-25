#!/bin/bash
# Builds Midframe.app into build/ (release, Apple silicon, ad-hoc signed). MIDFRAME_BUILD_DIR picks another folder.
#   scripts/build-app.sh            build only
#   scripts/build-app.sh --install  also copy it to /Applications (or ~/Applications)
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
  echo "Midframe needs macOS 26 or later." >&2
  exit 1
fi

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Midframe"

APP="${MIDFRAME_BUILD_DIR:-build}/Midframe.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Midframe"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/LICENSE"

# The icon: Assets.car (light, dark and tinted looks) and AppIcon.icns, from the Icon Composer file.
ICON_LOG="$(xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon \
  --platform macosx --minimum-deployment-target 26.0 --output-partial-info-plist /dev/null \
  --output-format human-readable-text --errors --warnings 2>&1)" || { echo "$ICON_LOG" >&2; exit 1; }
[ -f "$APP/Contents/Resources/Assets.car" ] || { echo "The icon wasn't built:" >&2; echo "$ICON_LOG" >&2; exit 1; }

codesign --force --sign - "$APP"
echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
  DEST_DIR="/Applications"
  [ -w "$DEST_DIR" ] || { DEST_DIR="$HOME/Applications"; mkdir -p "$DEST_DIR"; }
  rm -rf "$DEST_DIR/Midframe.app"
  ditto "$APP" "$DEST_DIR/Midframe.app"
  echo "Installed $DEST_DIR/Midframe.app"
fi
