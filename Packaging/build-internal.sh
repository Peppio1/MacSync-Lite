#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-dist}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
if test -s Packaging/SparklePublicKey.txt; then
  public="$(cat Packaging/SparklePublicKey.txt)"
  production=true
else
  test -n "${MACSYNC_LITE_LAB_PUBLIC_KEY:-}" || { echo "Configure independent production public key or run isolated lab"; exit 1; }
  public="$MACSYNC_LITE_LAB_PUBLIC_KEY"
  production=false
fi
swift Packaging/verify-public-key.swift "$public"
for arch in arm64 x86_64; do
  cache="$(mktemp -d "$scratch/cache-$arch.XXXXXX")"
  log="$scratch/build-$arch.log"
  if ! swift build -c release --arch "$arch" --cache-path "$cache" --scratch-path "$scratch/build-$arch" --product MacSyncLite 2>&1 | tee "$log"; then
    grep -F 'failed downloading' "$log" | grep -F 'Sparkle-for-Swift-Package-Manager.zip' | grep -Fq 'already exists in file system'
    rm -rf "$scratch/build-$arch"
    cache="$(mktemp -d "$scratch/retry-$arch.XXXXXX")"
    swift build -c release --arch "$arch" --cache-path "$cache" --scratch-path "$scratch/build-$arch" --product MacSyncLite
  fi
  bin="$(swift build -c release --arch "$arch" --cache-path "$cache" --scratch-path "$scratch/build-$arch" --show-bin-path)"
  install -m 755 "$bin/MacSyncLite" "$scratch/$arch.macho"
  lipo "$scratch/$arch.macho" -verify_arch "$arch"
done
app="$out/MacSync-Lite.app"
test ! -e "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
lipo -create "$scratch/arm64.macho" "$scratch/x86_64.macho" -output "$app/Contents/MacOS/MacSyncLite"
chmod 755 "$app/Contents/MacOS/MacSyncLite"
framework="$(find "$scratch/build-arm64/artifacts" -type d -path '*/macos-*/Sparkle.framework' -print -quit)"
test -d "$framework"
mkdir -p "$app/Contents/Frameworks"
ditto "$framework" "$app/Contents/Frameworks/Sparkle.framework"
lipo "$app/Contents/Frameworks/Sparkle.framework/Sparkle" -verify_arch arm64 x86_64
otool -L "$app/Contents/MacOS/MacSyncLite" | grep -q '@rpath/Sparkle.framework/Versions/B/Sparkle'
cp Packaging/Info.plist "$app/Contents/Info.plist"
info="$app/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$info")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
/usr/libexec/PlistBuddy -c "Add SUPublicEDKey string $public" "$info"
/usr/libexec/PlistBuddy -c "Set MacSyncLiteProductionTrust $production" "$info"
printf '%s\n' "$production" > "$out/production-trust.txt"
printf '%s\n' "$public" > "$out/sparkle-public-key.txt"
plutil -lint "$info"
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
ditto -c -k --sequesterRsrc --keepParent "$app" "$out/MacSync-Lite-v$version-universal.zip"
mkdir "$scratch/dmg"
ditto "$app" "$scratch/dmg/MacSync-Lite.app"
ln -s /Applications "$scratch/dmg/Applications"
hdiutil create -volname "MacSync-Lite" -srcfolder "$scratch/dmg" -format UDZO "$out/MacSync-Lite-v$version-universal.dmg"
hdiutil verify "$out/MacSync-Lite-v$version-universal.dmg"
(cd "$out" && shasum -a 256 MacSync-Lite-v$version-universal.{zip,dmg} > SHA256SUMS)
