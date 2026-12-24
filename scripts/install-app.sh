#!/bin/sh
# Builds Splatter, installs it in ~/Applications and opens it.
set -eu
cd "$(dirname "$0")/.."
DEST="$HOME/Applications/Splatter.app"

./scripts/bundle-app.sh
pkill -f 'Splatter.app/Contents/MacOS/splatter$' 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
ditto build/Splatter.app "$DEST"
codesign --verify --deep --strict "$DEST"
open "$DEST"
echo "installed: $DEST"
