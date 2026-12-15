#!/bin/bash
# Builds build/Magic Mount.app (universal) on a Mac with Xcode 15 or later.
# SIGN_IDENTITY: code signing identity (name or SHA-1). Without it the app is signed ad hoc.
# VERSION / BUILD: override the version from Info.plist (the release workflow sets them from the tag).
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

ARCHS=(--arch arm64 --arch x86_64)
swift build -c release "${ARCHS[@]}"
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)/MagicMount"

APP="build/Magic Mount.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MagicMount"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD:?BUILD is needed with VERSION}" "$APP/Contents/Info.plist"
fi

# Sparkle, from the package's binary artifact.
mkdir -p "$APP/Contents/Frameworks"
SPARKLE="$(find .build/artifacts -path "*Sparkle.xcframework/macos-*/Sparkle.framework" -maxdepth 6 | head -1)"
[ -d "$SPARKLE" ] || { echo "Sparkle.framework not found" >&2; exit 1; }
ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
for catalog in Resources/Localizable.xcstrings Resources/InfoPlist.xcstrings; do
  xcrun xcstringstool compile "$catalog" --output-directory "$APP/Contents/Resources"
done

ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Inside out: Sparkle's helpers, the framework, then the app. A real identity gets a secure timestamp.
IDENTITY="${SIGN_IDENTITY:--}"
TIMESTAMP=--timestamp; [ "$IDENTITY" = "-" ] && TIMESTAMP=--timestamp=none
sign() {
  # Ad hoc binaries have no Team ID for hardened runtime library validation.
  if [ "$IDENTITY" = "-" ]; then
    codesign --force --timestamp=none --sign - "$@"
  else
    codesign --force --options runtime "$TIMESTAMP" --sign "$IDENTITY" "$@"
  fi
}
FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign "$FW/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$FW/XPCServices/Downloader.xpc"
sign "$FW/Autoupdate"
sign "$FW/Updater.app"
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign "$APP"
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/MagicMount" help >/dev/null
echo "Built $APP"
