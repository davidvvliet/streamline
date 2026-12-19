#!/bin/bash
# Builds Streamline.app into ./build. Pass "install" to also copy it to /Applications.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
BIN=.build/release
APP=build/Streamline.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Streamline" "$APP/Contents/MacOS/Streamline"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done
codesign --force --deep --sign - "$APP"
echo "Built $APP"
if [ "${1:-}" = "install" ]; then
    pkill -f "/Applications/Streamline.app/Contents/MacOS/Streamline" || true
    rm -rf /Applications/Streamline.app
    cp -R "$APP" /Applications/Streamline.app
    # The app is ad-hoc signed, so a rebuild invalidates the old Accessibility grant.
    # Clearing it makes macOS ask again on next launch instead of failing silently.
    tccutil reset Accessibility local.streamline.app >/dev/null || true
    echo "Installed /Applications/Streamline.app"
fi
