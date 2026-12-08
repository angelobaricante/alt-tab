#!/bin/bash
# Build AltTab.app. Usage: ./build.sh [install]
#   install  -> copy to /Applications and (re)launch it
# Env: SIGN_IDENTITY overrides the signing identity ("-" = ad-hoc).
set -euo pipefail
cd "$(dirname "$0")"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 0)"   # monotonically increasing on main

ARCHS=(--arch arm64 --arch x86_64)
swift build -c release "${ARCHS[@]}" -q
BIN_DIR="$(swift build -c release "${ARCHS[@]}" --show-bin-path)"

APP="build/AltTab.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN_DIR/AltTab" "$APP/Contents/MacOS/AltTab"
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

PLIST="$APP/Contents/Info.plist"
cp Resources/Info.plist "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$PLIST"

if [ ! -f build/AppIcon.icns ]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sign with a stable identity so macOS keeps Accessibility/Screen Recording grants across
# updates. Developer ID is preferred (required for notarized public releases).
if [ -z "${SIGN_IDENTITY:-}" ]; then
  IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  SIGN_IDENTITY="$(awk -F'"' '/Developer ID Application/{print $2; exit}' <<<"$IDS")"
  [ -n "$SIGN_IDENTITY" ] || SIGN_IDENTITY="$(awk -F'"' '/Apple Development/{print $2; exit}' <<<"$IDS")"
  [ -n "$SIGN_IDENTITY" ] || SIGN_IDENTITY="-"
fi
TS="--timestamp=none"
[[ "$SIGN_IDENTITY" == Developer\ ID* ]] && TS="--timestamp"
sign() {  # Apple's timestamp server is occasionally unavailable; retry a few times.
  for i in 1 2 3 4 5; do
    codesign --force --options runtime $TS --sign "$SIGN_IDENTITY" "$@" && return 0
    sleep 2
  done
  return 1
}

# Sparkle's nested helpers first (inside-out), then the framework, then the app.
SP="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign "$SP/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SP/XPCServices/Downloader.xpc"
sign "$SP/Autoupdate"
sign "$SP/Updater.app"
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP $VERSION ($BUILD), signed: $SIGN_IDENTITY"

if [ "${1:-}" = "install" ]; then
  pkill -x AltTab 2>/dev/null || true
  sleep 0.3
  rm -rf /Applications/AltTab.app
  cp -R "$APP" /Applications/AltTab.app
  open /Applications/AltTab.app
  echo "Installed to /Applications/AltTab.app"
fi
