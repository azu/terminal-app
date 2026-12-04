#!/bin/sh
# Installs terminal-app: builds it from source (Swift, Xcode command line tools), puts it in
# ~/.local/bin, and adds its commands to Rex's command palette.
#
#   ./scripts/install.sh                      from a checkout
#   gh api repos/frkcn/terminal-app/contents/scripts/install.sh -H 'Accept: application/vnd.github.raw' | sh
#
# TERMINAL_APP_INSTALL_DIR: where the binary goes (default ~/.local/bin).
# TERMINAL_APP_NO_REX=1: don't add the Rex commands.
# TERMINAL_APP_NO_SKILL=1: don't install the agent skill.
set -eu

DIR="${TERMINAL_APP_INSTALL_DIR:-$HOME/.local/bin}"
REPO="${TERMINAL_APP_REPO:-https://github.com/frkcn/terminal-app.git}"

command -v swift >/dev/null 2>&1 || { echo "terminal-app needs Swift: xcode-select --install" >&2; exit 1; }

if [ -f Package.swift ] && grep -q '"terminal-app"' Package.swift; then
  SRC=$(pwd)
else
  SRC=$(mktemp -d)/terminal-app
  echo "Getting the source..."
  git clone --quiet --depth 1 "$REPO" "$SRC"
fi

echo "Building (release)..."
(cd "$SRC" && swift build -c release --product terminal-app 2>&1 | tail -1)

mkdir -p "$DIR"
install -m 755 "$SRC/.build/release/terminal-app" "$DIR/terminal-app"
echo "Installed $DIR/terminal-app"

if [ -z "${TERMINAL_APP_NO_REX:-}" ] && command -v rex >/dev/null 2>&1; then
  "$DIR/terminal-app" rex install
fi
if [ -z "${TERMINAL_APP_NO_SKILL:-}" ]; then
  "$DIR/terminal-app" skill setup
fi

case ":$PATH:" in
  *":$DIR:"*) ;;
  *) echo "Add $DIR to your PATH to run terminal-app by name." ;;
esac
echo "Programs in Rex panes run as Rex Server: allow it Screen Recording and Accessibility"
echo "(System Settings > Privacy & Security) if you haven't."
