#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-dist}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
swift build -c release --arch arm64 --arch x86_64 --product MacSyncLite --scratch-path "$scratch/build"
bin="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path --scratch-path "$scratch/build")"
app="$out/MacSync-Lite.app"
test ! -e "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$bin/MacSyncLite" "$app/Contents/MacOS/MacSyncLite"
cp Packaging/Info.plist "$app/Contents/Info.plist"
bash Packaging/prepare-rclone.sh "$scratch/rclone"
cp "$scratch/rclone/rclone" "$app/Contents/Helpers/rclone"
cp "$scratch/rclone/provenance.txt" "$out/rclone-provenance.txt"
# Independent vector-generated icon, not the original MacSync app icon.
swift Packaging/icon.swift "$scratch/MacSyncLite.iconset"
iconutil -c icns "$scratch/MacSyncLite.iconset" -o "$app/Contents/Resources/MacSyncLite.icns"
lipo "$app/Contents/MacOS/MacSyncLite" -verify_arch arm64 x86_64
codesign --force --sign - "$app/Contents/Helpers/rclone"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" = com.peppio1.macsync-lite
ditto -c -k --sequesterRsrc --keepParent "$app" "$out/MacSync-Lite-v0.1.0-universal.zip"
mkdir "$scratch/dmg"
ditto "$app" "$scratch/dmg/MacSync-Lite.app"
ln -s /Applications "$scratch/dmg/Applications"
hdiutil create -volname "MacSync-Lite" -srcfolder "$scratch/dmg" -format UDZO "$out/MacSync-Lite-v0.1.0-universal.dmg"
hdiutil verify "$out/MacSync-Lite-v0.1.0-universal.dmg"
(cd "$out" && shasum -a 256 MacSync-Lite-v0.1.0-universal.{zip,dmg} > SHA256SUMS)
