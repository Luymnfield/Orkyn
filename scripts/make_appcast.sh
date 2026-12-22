#!/bin/zsh
# Sign the DMG and the update feed. Upload both to the GitHub release v<version>.
# Usage: scripts/make_appcast.sh [release-notes.md]   (run ./build_app.sh and scripts/make_dmg.sh first)
set -e
cd "$(dirname "$0")/.."
VER=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' build/Orkyn.app/Contents/Info.plist)
DMG="build/Orkyn-$VER.dmg"
[[ -f "$DMG" ]] || { echo "Missing $DMG, run scripts/make_dmg.sh first"; exit 1; }
BIN=(.build/artifacts/*/Sparkle/bin(N/))
ACCOUNT=com.toolula.ai-photo-edit.sparkle   # private key in the login Keychain
[[ "$($BIN[1]/generate_keys --account $ACCOUNT -p)" == "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' build/Orkyn.app/Contents/Info.plist)" ]] \
  || { echo "The signing key does not match SUPublicEDKey"; exit 1; }
OUT="build/appcast-$VER"
mkdir -p "$OUT"
cp "$DMG" "$OUT/"
[[ -n "$1" ]] && cp "$1" "$OUT/Orkyn-$VER.md"
$BIN[1]/generate_appcast --account $ACCOUNT --embed-release-notes \
  --download-url-prefix "https://github.com/Luymnfield/ToolulaAI/releases/download/v$VER/" "$OUT"
echo "built: $OUT/appcast.xml"
