#!/bin/sh
set -eu

PATH="/Users/anthony/.blood/bin:$PATH"
export PATH

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_DIR="build/Splatter.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

(
  log=$(mktemp) || exit 1
  trap 'rm -f "$log"' EXIT
  rc=0
  blood build splatter.main -o "$MACOS_DIR/splatter" >"$log" 2>&1 || rc=$?
  tail -c 65536 "$log"
  exit "$rc"
)

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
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
	<key>CFBundleIdentifier</key>
	<string>org.blood-lang.splatter</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.1.0</string>
	<key>CFBundleVersion</key>
	<string>0.1.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
PLIST

rm -rf "$RESOURCES_DIR/plugins"
cp -R plugins "$RESOURCES_DIR/plugins"

codesign --force --deep --sign - "$APP_DIR"

"$MACOS_DIR/splatter" --smoke
