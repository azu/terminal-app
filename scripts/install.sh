#!/bin/sh
# Installs terminal-app (macOS 15+): the latest release, or a build of this checkout.
#
#   curl -fsSL https://raw.githubusercontent.com/frkcn/terminal-app/main/scripts/install.sh | sh
#   ./scripts/install.sh          (from a checkout: builds it; needs the Xcode command line tools)
#
# Then it teaches agents to use it. The Rex command is separate: terminal-app rex install.
#   TERMINAL_APP_VERSION=0.1.0     a given release (default: the latest)
#   TERMINAL_APP_INSTALL_DIR=...   where the binary goes (default: ~/.local/bin)
#   TERMINAL_APP_FROM_SOURCE=1     build from source even outside a checkout
#   TERMINAL_APP_NO_SKILL=1        skip the agent skill
set -eu

REPO=frkcn/terminal-app
ASSET=terminal-app-darwin-universal.tar.gz
DIR="${TERMINAL_APP_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${TERMINAL_APP_VERSION:-}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

[ "$(uname -s)" = Darwin ] || { echo "terminal-app runs on macOS only." >&2; exit 1; }

build_from() {
  echo "Building $1 (release)..."
  (cd "$1" && swift build -c release --product terminal-app 2>&1 | tail -1)
  BIN="$1/.build/release/terminal-app"
}

if [ -f Package.swift ] && grep -q '"terminal-app"' Package.swift; then
  command -v swift >/dev/null 2>&1 || { echo "Building needs Swift: xcode-select --install" >&2; exit 1; }
  build_from "$(pwd)"
elif [ -n "${TERMINAL_APP_FROM_SOURCE:-}" ]; then
  git clone --quiet --depth 1 ${VERSION:+--branch "v$VERSION"} "https://github.com/$REPO.git" "$TMP/src"
  build_from "$TMP/src"
else
  BASE="${TERMINAL_APP_DOWNLOAD_URL:-https://github.com/$REPO/releases}"   # (tests point this elsewhere)
  if [ -z "$VERSION" ] && [ -z "${TERMINAL_APP_DOWNLOAD_URL:-}" ] && ! curl -fsSLI "$BASE/latest/download/$ASSET" >/dev/null 2>&1; then
    # No stable release yet, only release candidates (GitHub's "latest" skips them): the newest one.
    VERSION=$(curl -fsSL "https://api.github.com/repos/$REPO/releases?per_page=1" 2>/dev/null | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1)
  fi
  if [ -n "$VERSION" ]; then URL="$BASE/download/v$VERSION"; else URL="$BASE/latest/download"; fi
  echo "Downloading terminal-app ${VERSION:-(latest)}..."
  if ! curl -fsSL "$URL/$ASSET" -o "$TMP/$ASSET" || ! curl -fsSL "$URL/$ASSET.sha256" -o "$TMP/$ASSET.sha256"; then
    # A private repository (before it's public): the GitHub CLI's login can read it.
    { [ -z "${TERMINAL_APP_DOWNLOAD_URL:-}" ] && command -v gh >/dev/null 2>&1; } || { echo "Couldn't download $URL/$ASSET" >&2; exit 1; }
    gh release download ${VERSION:+"v$VERSION"} -R "$REPO" -p "$ASSET" -p "$ASSET.sha256" -D "$TMP" --clobber
  fi
  (cd "$TMP" && shasum -a 256 -c "$ASSET.sha256" >/dev/null) || { echo "Checksum mismatch: not installing." >&2; exit 1; }
  tar -xzf "$TMP/$ASSET" -C "$TMP"
  BIN=$(find "$TMP" -type f -name terminal-app -perm -u+x | head -1)
fi

mkdir -p "$DIR"
install -m 755 "$BIN" "$DIR/terminal-app"
echo "Installed $("$DIR/terminal-app" --version) to $DIR/terminal-app"

if [ -z "${TERMINAL_APP_NO_SKILL:-}" ]; then
  "$DIR/terminal-app" skill setup
fi

case ":$PATH:" in
  *":$DIR:"*) ;;
  *) echo "Add $DIR to your PATH to run terminal-app by name." ;;
esac
if command -v rex >/dev/null 2>&1; then
  echo "For Rex's command palette (Open App in a Pane): terminal-app rex install"
fi
echo "Programs in Rex panes run as Rex Server: allow it Screen Recording and Accessibility"
echo "(System Settings > Privacy & Security) if you haven't."
