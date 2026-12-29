#!/usr/bin/env bash
# Build "Pearmium Updater.app" from main.swift using Xcode's swiftc.
# Usage: updater-app/build.sh <output-dir> [signing-identity]
# Signing with a stable cert identity preserves macOS Login Items / notification permissions across rebuilds.
set -euo pipefail

PEAR_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PEAR_OUT="${1:?usage: build.sh <output-dir> [identity]}"
PEAR_ID="${2:-}"
PEAR_APP="$PEAR_OUT/Pearmium Updater.app"
if [ -f "$PEAR_HERE/../assets/pearmium.icns" ]; then
  PEAR_ICON="${PEAR_ICON:-$PEAR_HERE/../assets/pearmium.icns}"
else
  PEAR_ICON="${PEAR_ICON:-/Applications/Pearmium.app/Contents/Resources/app.icns}"
fi

command -v xcrun > /dev/null || { echo "build.sh: xcrun not found - install Xcode" >&2; exit 1; }

rm -rf "$PEAR_APP"
mkdir -p "$PEAR_APP/Contents/MacOS" "$PEAR_APP/Contents/Resources"
cp "$PEAR_HERE/Info.plist" "$PEAR_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d.%H%M)" "$PEAR_APP/Contents/Info.plist"
plutil -lint "$PEAR_APP/Contents/Info.plist" > /dev/null

# -swift-version 5: the semaphore-and-closure style in main.swift is fine for a
# tool that only ever blocks background threads, but Swift 6 mode rejects it.
PEAR_TARGET_ARCH="${PEAR_TARGET_ARCH:-$(uname -m)}"
case "$PEAR_TARGET_ARCH" in
  arm64|x86_64) ;;
  *) echo "build.sh: unsupported arch '$PEAR_TARGET_ARCH'" >&2; exit 1 ;;
esac
xcrun swiftc -O -swift-version 5 -target "${PEAR_TARGET_ARCH}-apple-macos12.0" \
  -framework AppKit -framework UserNotifications \
  -o "$PEAR_APP/Contents/MacOS/Pearmium Updater" "$PEAR_HERE/main.swift"

# The browser's own icon, so the thing in Login Items is recognisably Pearmium's.
if [ -f "$PEAR_ICON" ]; then
  cp "$PEAR_ICON" "$PEAR_APP/Contents/Resources/AppIcon.icns"
else
  echo "build.sh: no icon at $PEAR_ICON - building without one" >&2
fi

if [ -n "$PEAR_ID" ]; then
  /usr/bin/codesign --force --options runtime --sign "$PEAR_ID" "$PEAR_APP"
else
  /usr/bin/codesign --force --sign - "$PEAR_APP"
fi
/usr/bin/codesign --verify --strict "$PEAR_APP"
echo "$PEAR_APP"
