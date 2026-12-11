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

echo "==> Code signing (ad-hoc)"
codesign --force --deep --sign - "$APP"

echo "==> Done: $APP"