#!/bin/zsh
# Package build/Orkyn.app as build/Orkyn-<version>.dmg (run ./build_app.sh first)
set -e
cd "$(dirname "$0")/.."
APP="build/Orkyn.app"
[[ -d "$APP" ]] || { echo "Missing $APP, run ./build_app.sh first"; exit 1; }
VER=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
DMG="build/Orkyn-$VER.dmg"
STAGE=$(mktemp -d)
trap '/bin/rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Orkyn.app"
ln -s /Applications "$STAGE/Applications"
[[ -e "$DMG" ]] && /usr/bin/trash "$DMG"
hdiutil create -volname "Orkyn $VER" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
echo "built: $DMG ($(du -h "$DMG" | cut -f1))"
