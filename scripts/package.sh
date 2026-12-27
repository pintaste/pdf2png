#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG_DIR="$ROOT_DIR/PDF2PNG-Swift"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/PDF2PNG.app"
ZIP_PATH="$DIST_DIR/PDF2PNG-Swift-macOS.zip"

INSTALL=0
MAKE_ZIP=0
UNIVERSAL=0

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --zip) MAKE_ZIP=1 ;;
    --universal) UNIVERSAL=1 ;;
    -h|--help)
      echo "Usage: scripts/package.sh [--universal] [--zip] [--install]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

PLIST_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PKG_DIR/Info.plist")"
echo "Building PDF2PNG v${PLIST_VER}..."

cd "$PKG_DIR"
if [[ "$UNIVERSAL" -eq 1 ]]; then
  swift build -c release --arch arm64 --arch x86_64
  BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
else
  swift build -c release
  BIN_DIR="$(swift build -c release --show-bin-path)"
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_DIR/PDF2PNG" "$APP_DIR/Contents/MacOS/PDF2PNG"
cp "$PKG_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$PKG_DIR/Sources/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp -R "$BIN_DIR/PDF2PNG_PDF2PNG.bundle" "$APP_DIR/Contents/Resources/PDF2PNG_PDF2PNG.bundle"

/usr/bin/codesign --force --deep --sign - "$APP_DIR"
/usr/bin/codesign --verify --deep --strict "$APP_DIR"

CLI_VER="$("$APP_DIR/Contents/MacOS/PDF2PNG" --version)"
echo "Packaged: $APP_DIR ($CLI_VER)"

if [[ "$MAKE_ZIP" -eq 1 ]]; then
  rm -f "$ZIP_PATH"
  (cd "$DIST_DIR" && /usr/bin/ditto -c -k --sequesterRsrc --keepParent "PDF2PNG.app" "$ZIP_PATH")
  echo "Archive:  $ZIP_PATH"
fi

if [[ "$INSTALL" -eq 1 ]]; then
  pkill -x PDF2PNG || true
  sleep 0.3
  rm -rf /Applications/PDF2PNG.app
  /usr/bin/ditto "$APP_DIR" /Applications/PDF2PNG.app
  /usr/bin/codesign --verify --deep --strict /Applications/PDF2PNG.app
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/PDF2PNG.app
  echo "Installed: /Applications/PDF2PNG.app"
fi
