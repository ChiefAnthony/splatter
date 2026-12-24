#!/bin/sh
set -eu

PATH="$HOME/.blood/bin:$PATH"
export PATH

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_DIR="build/Splatter.app"
SMOKE=--smoke
case "${1:-}" in
  --minimal) APP_DIR="build/Splatter Core.app"; SMOKE=--smoke-core ;;
  "") ;;
  *) echo "usage: $0 [--minimal]" >&2; exit 2 ;;
esac
VERSION="${SPLATTER_VERSION:-$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' packages/splatter/package.blood | head -n 1)}"
VERSION="${VERSION:-0.1.0}"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

blood build splatter.main -o "$MACOS_DIR/splatter"

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>Splatter</string>
	<key>CFBundleDisplayName</key>
	<string>Splatter</string>
	<key>CFBundleExecutable</key>
	<string>splatter</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>org.blood-lang.splatter</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${VERSION}</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
PLIST

rm -rf "$RESOURCES_DIR/assets"
cp -R assets "$RESOURCES_DIR/assets"
mv "$RESOURCES_DIR/assets/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"

if [ "$SMOKE" = --smoke ]; then
  blood build worker.main -o "$MACOS_DIR/splatter-worker"
  codesign --force --sign - "$MACOS_DIR/splatter-worker"
  rm -rf "$RESOURCES_DIR/plugins"
  cp -R plugins "$RESOURCES_DIR/plugins"
  cp packages/psychoscript/LICENSE "$RESOURCES_DIR/Psychoscript-LICENSE"
fi

codesign --force --deep --sign - "$APP_DIR"

"$MACOS_DIR/splatter" "$SMOKE"
