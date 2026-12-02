#!/usr/bin/env bash
# Builds "Nextcloud Folder Sync.app" (universal, with bundled rclone) and a DMG.
# Usage: scripts/build.sh [build-number]
set -euo pipefail

BUILD_NUMBER="${1:-1}"
APP_NAME="Nextcloud Folder Sync"
EXE="NextcloudFolderSync"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
WORK="$(mktemp -d)"

cd "$ROOT"

echo "==> Compiling (arm64 + x86_64)"
swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/$EXE"

echo "==> Assembling app bundle"
rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$EXE"
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"

echo "==> Localizations"
for f in Resources/*.lproj/*.strings; do plutil -lint "$f"; done
cp -R Resources/*.lproj "$APP/Contents/Resources/"

echo "==> App icon"
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size*2)) $((size*2)) Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Fetching rclone"
for arch in arm64 amd64; do
  curl -fsSL -o "$WORK/rclone-$arch.zip" "https://downloads.rclone.org/rclone-current-osx-$arch.zip"
  unzip -q -o "$WORK/rclone-$arch.zip" -d "$WORK/$arch"
done
lipo -create "$WORK"/arm64/*/rclone "$WORK"/amd64/*/rclone -output "$APP/Contents/Resources/rclone"
chmod 755 "$APP/Contents/Resources/rclone"
cp "$WORK"/arm64/*/README.txt "$APP/Contents/Resources/rclone-README.txt" 2>/dev/null || true
"$APP/Contents/Resources/rclone" version | head -1

echo "==> Ad-hoc signing"
codesign --force --timestamp=none -s - "$APP/Contents/Resources/rclone"
codesign --force --timestamp=none -s - "$APP"
codesign --verify --verbose "$APP"

echo "==> Creating DMG"
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Programme"
for i in 1 2 3; do
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DIST/NextcloudFolderSync.dmg" && break
  echo "hdiutil failed, retrying ($i)"; sleep 5
done
test -f "$DIST/NextcloudFolderSync.dmg"

echo "==> Done: $DIST/NextcloudFolderSync.dmg"
