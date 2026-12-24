#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' packages/splatter/package.blood | head -n 1)}"
VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
  echo "error: could not determine version" >&2
  exit 1
fi

ARCH="$(uname -m)"
if [ "$(uname -s)" != "Darwin" ] || [ "$ARCH" != "arm64" ]; then
  echo "error: Splatter release packaging requires macOS arm64 (got $(uname -sm))" >&2
  exit 1
fi

SPLATTER_VERSION="$VERSION" ./scripts/bundle-app.sh
codesign --verify --deep --strict build/Splatter.app

DIST_DIR="$ROOT/dist"
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

TAR_NAME="Splatter-${VERSION}-macos-arm64.tar.gz"
DMG_NAME="Splatter-${VERSION}-macos-arm64.dmg"

COPYFILE_DISABLE=1 tar -czf "$DIST_DIR/$TAR_NAME" -C "$ROOT/build" Splatter.app

DMG_STAGE="$(mktemp -d)"
cleanup() {
  rm -rf "$DMG_STAGE"
}
trap cleanup EXIT

ditto "$ROOT/build/Splatter.app" "$DMG_STAGE/Splatter.app"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "Splatter ${VERSION}" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DIST_DIR/$DMG_NAME" >/dev/null

(
  cd "$DIST_DIR"
  shasum -a 256 "$TAR_NAME" "$DMG_NAME" > SHA256SUMS.txt
)

TAR_SHA="$(awk -v f="$TAR_NAME" '$2 == f { print $1 }' "$DIST_DIR/SHA256SUMS.txt")"

mkdir -p "$ROOT/Casks"
cat > "$ROOT/Casks/splatter.rb" <<RUBY
cask "splatter" do
  version "${VERSION}"
  sha256 "${TAR_SHA}"

  url "https://github.com/ChiefAnthony/splatter/releases/download/v#{version}/Splatter-#{version}-macos-arm64.tar.gz"
  name "Splatter"
  desc "Native macOS launcher written in Blood with Psychoscript plugins and OpenCode AI"
  homepage "https://github.com/ChiefAnthony/splatter"

  depends_on macos: ">= :sequoia"
  depends_on arch: :arm64

  app "Splatter.app"
  binary "#{appdir}/Splatter.app/Contents/MacOS/splatter"

  caveats <<~EOS
    Splatter is currently ad-hoc signed. If macOS Gatekeeper blocks the first launch, run:
      xattr -dr com.apple.quarantine "#{appdir}/Splatter.app"
    Or install with:
      brew install --cask --no-quarantine ChiefAnthony/splatter/splatter
  EOS

  zap trash: [
    "~/.config/splatter",
    "~/.local/share/splatter",
  ]
end
RUBY

echo "Packaged Splatter v${VERSION}:"
ls -lh "$DIST_DIR/$TAR_NAME" "$DIST_DIR/$DMG_NAME" "$DIST_DIR/SHA256SUMS.txt"
cat "$DIST_DIR/SHA256SUMS.txt"
