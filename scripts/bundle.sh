#!/bin/bash
# Assemble a runnable .app bundle from the SwiftPM build output.
# Usage: scripts/bundle.sh [debug|release]   (default: release)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
ROOT="$(pwd)"
APP="$ROOT/build/Weightroom.app"

echo "==> Building ($CONFIG)"
swift build -c "$CONFIG"

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/WeightroomApp" "$APP/Contents/MacOS/Weightroom"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
    cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

echo "==> Embedding Sparkle.framework"
SPARKLE_FW=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [ ! -d "$SPARKLE_FW" ]; then
    echo "ERROR: Sparkle.framework not found at $SPARKLE_FW (run swift build first)" >&2
    exit 1
fi
mkdir -p "$APP/Contents/Frameworks"
cp -R "$SPARKLE_FW" "$APP/Contents/Frameworks/"

echo "==> Code signing (Developer ID + hardened runtime, inside-out)"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Anoop Kumar Latha (25Q4HQ7URV)}"
FW="$APP/Contents/Frameworks/Sparkle.framework"
# Nested Sparkle code first (XPC services, Updater.app, Autoupdate helper),
# then the framework, then the app itself — required for notarization.
for nested in "$FW/Versions/B/XPCServices/"*.app "$FW/Versions/B/XPCServices/"*.xpc; do
    [ -e "$nested" ] && codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$nested"
done
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$FW/Versions/B/Updater.app"
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$FW/Versions/B/Autoupdate"
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$FW"
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Done: $APP"