#!/bin/sh
set -eu

REPO="${SPLATTER_REPO:-ChiefAnthony/splatter}"
VERSION="${SPLATTER_VERSION:-}"
INSTALL_DIR="${SPLATTER_INSTALL_DIR:-}"
BIN_DIR="${SPLATTER_BIN_DIR:-}"
OPEN_APP=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      shift
      VERSION="${1:-}"
      ;;
    --dir)
      shift
      INSTALL_DIR="${1:-}"
      ;;
    --bin-dir)
      shift
      BIN_DIR="${1:-}"
      ;;
    --no-open)
      OPEN_APP=0
      ;;
    -h|--help)
      cat <<'HELP'
Install Splatter on macOS (Apple Silicon)

Usage:
  curl -fsSL https://raw.githubusercontent.com/ChiefAnthony/splatter/master/scripts/install.sh | sh
  sh install.sh [--version 0.1.0] [--dir ~/Applications] [--bin-dir ~/.local/bin] [--no-open]
HELP
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

PLATFORM="$(uname -sm)"
if [ "$PLATFORM" != "Darwin arm64" ]; then
  echo "error: prebuilt Splatter releases require macOS Apple Silicon (got: $PLATFORM)" >&2
  exit 1
fi

if [ -z "$VERSION" ]; then
  RELEASE_JSON="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest")" || {
    echo "error: failed to fetch latest release for ${REPO}" >&2
    exit 1
  }
  VERSION="$(printf '%s\n' "$RELEASE_JSON" | sed -n 's/.*"tag_name":[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' | head -n 1)"
fi
VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
  echo "error: could not resolve a Splatter release version" >&2
  exit 1
fi

if [ -z "$INSTALL_DIR" ]; then
  if [ -d "/Applications" ] && [ -w "/Applications" ]; then
    INSTALL_DIR="/Applications"
  else
    INSTALL_DIR="$HOME/Applications"
  fi
fi

if [ -z "$BIN_DIR" ]; then
  if [ -d "/opt/homebrew/bin" ] && [ -w "/opt/homebrew/bin" ]; then
    BIN_DIR="/opt/homebrew/bin"
  elif [ -d "/usr/local/bin" ] && [ -w "/usr/local/bin" ]; then
    BIN_DIR="/usr/local/bin"
  else
    BIN_DIR="$HOME/.local/bin"
  fi
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ARCHIVE="Splatter-${VERSION}-macos-arm64.tar.gz"
BASE_URL="https://github.com/${REPO}/releases/download/v${VERSION}"

echo "Downloading Splatter v${VERSION}..."
curl -fsSL "${BASE_URL}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}"
curl -fsSL "${BASE_URL}/SHA256SUMS.txt" -o "${TMP_DIR}/SHA256SUMS.txt"

(
  cd "$TMP_DIR"
  grep "  ${ARCHIVE}\$" SHA256SUMS.txt > archive.sha256
  shasum -a 256 -c archive.sha256 >/dev/null
)

mkdir -p "${TMP_DIR}/extract"
tar -xzf "${TMP_DIR}/${ARCHIVE}" -C "${TMP_DIR}/extract"
if [ ! -x "${TMP_DIR}/extract/Splatter.app/Contents/MacOS/splatter" ]; then
  echo "error: archive did not contain Splatter.app" >&2
  exit 1
fi

xattr -dr com.apple.quarantine "${TMP_DIR}/extract/Splatter.app" 2>/dev/null || true

pkill -f 'Splatter.app/Contents/MacOS/splatter$' 2>/dev/null || true
mkdir -p "$INSTALL_DIR"
DEST="${INSTALL_DIR}/Splatter.app"
rm -rf "$DEST"
ditto "${TMP_DIR}/extract/Splatter.app" "$DEST"
codesign --verify --deep --strict "$DEST"

mkdir -p "$BIN_DIR"
ln -sf "${DEST}/Contents/MacOS/splatter" "${BIN_DIR}/splatter"

echo "Installed Splatter v${VERSION} to ${DEST}"
echo "Linked CLI at ${BIN_DIR}/splatter"

case ":$PATH:" in
  *":${BIN_DIR}:"*) ;;
  *) echo "Add ${BIN_DIR} to PATH to run 'splatter' from your terminal." ;;
esac

if [ "$OPEN_APP" -eq 1 ]; then
  open "$DEST"
fi
