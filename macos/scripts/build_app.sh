#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_OUT="$MACOS_DIR/build"
APP_DIR="$BUILD_OUT/RAGStudio.app"

cd "$MACOS_DIR"
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)/RAGStudio"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/RAGStudio"
cp "$MACOS_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
if [[ -f "$MACOS_DIR/Resources/AppIcon.icns" ]]; then
    cp "$MACOS_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
chmod +x "$APP_DIR/Contents/MacOS/RAGStudio"

codesign --force --deep --sign - "$APP_DIR"
echo "Built $APP_DIR"

if [[ "${1:-}" == "--install" ]]; then
    rm -rf "/Applications/RAGStudio.app"
    cp -R "$APP_DIR" "/Applications/RAGStudio.app"
    echo "Installed to /Applications/RAGStudio.app"
fi
