#!/bin/bash
# Builds MacTree.app into ./build (release).
# Usage: ./build.sh [--install] [--zip]
set -euo pipefail
cd "$(dirname "$0")"

INSTALL=0
ZIP=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --zip) ZIP=1 ;;
    *) echo "Usage: ./build.sh [--install] [--zip]" >&2; exit 2 ;;
  esac
done

scripts/swift.sh build -c release
BIN=$(scripts/swift.sh build -c release --show-bin-path)/MacTree
test -f "$BIN"

APP=build/MacTree.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MacTree"
cp Resources/Info.plist "$APP/Contents/"

# icon
if [ ! -f Resources/MacTree.icns ]; then
  ICONSET=build/MacTree.iconset
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  swiftc -O -o build/make_icon scripts/make_icon.swift 2>/dev/null
  build/make_icon "$ICONSET" >/dev/null
  iconutil -c icns "$ICONSET" -o Resources/MacTree.icns
fi
cp Resources/MacTree.icns "$APP/Contents/Resources/MacTree.icns"

# Sign with hardened runtime (ad-hoc by default, or pass SIGN_IDENTITY="Developer ID Application: ...")
IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --options runtime --sign "$IDENTITY" --identifier com.kyanyang.mactree "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"

if [ "$ZIP" -eq 1 ]; then
  VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
  ARCH=$(uname -m)
  ARCHIVE="build/MacTree-v${VERSION}-macos-${ARCH}.zip"
  rm -f "$ARCHIVE"
  COPYFILE_DISABLE=1 ditto --norsrc -c -k --keepParent "$APP" "$ARCHIVE"
  SHASUM=$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')
  echo "Packaged $ARCHIVE (sha256: $SHASUM)"
fi

if [ "$INSTALL" -eq 1 ]; then
  rm -rf /Applications/MacTree.app
  cp -R "$APP" /Applications/MacTree.app
  echo "Installed /Applications/MacTree.app"
fi
