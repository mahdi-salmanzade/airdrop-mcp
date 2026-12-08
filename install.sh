#!/bin/sh
# Installs airdrop-mcp: downloads the prebuilt binary (or builds from source if
# that is not possible) and registers it with Claude Code when it is installed.
#
#   curl -fsSL https://raw.githubusercontent.com/mahdi-salmanzade/airdrop-mcp/main/install.sh | sh
#
# Environment:
#   AIRDROP_MCP_DIR=/some/dir    install location (default: ~/.local/bin)
#   AIRDROP_MCP_NO_REGISTER=1    do not register with Claude Code
set -e

REPO="mahdi-salmanzade/airdrop-mcp"
DEST="${AIRDROP_MCP_DIR:-$HOME/.local/bin}"
BIN="$DEST/airdrop-mcp"

if [ "$(uname)" != "Darwin" ]; then
  echo "airdrop-mcp only runs on macOS." >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Installing airdrop-mcp to $BIN"
if curl -fsSL "https://github.com/$REPO/releases/latest/download/airdrop-mcp-macos-universal.tar.gz" -o "$TMP/release.tar.gz" 2>/dev/null \
  && tar -xzf "$TMP/release.tar.gz" -C "$TMP" 2>/dev/null && [ -f "$TMP/airdrop-mcp" ]; then
  echo "Downloaded the prebuilt binary."
else
  echo "No prebuilt binary available; building from source."
  if ! command -v swift >/dev/null 2>&1; then
    echo "Building needs the Xcode command line tools. Run: xcode-select --install" >&2
    exit 1
  fi
  git clone --quiet --depth 1 "https://github.com/$REPO.git" "$TMP/src"
  (cd "$TMP/src" && swift build -c release)
  cp "$TMP/src/.build/release/airdrop-mcp" "$TMP/airdrop-mcp"
fi

mkdir -p "$DEST"
install -m 755 "$TMP/airdrop-mcp" "$BIN"
"$BIN" --version

if [ -z "$AIRDROP_MCP_NO_REGISTER" ] && command -v claude >/dev/null 2>&1; then
  if claude mcp add --scope user airdrop -- "$BIN" >/dev/null 2>&1; then
    echo "Registered with Claude Code as \"airdrop\"."
  else
    echo "Claude Code already has an \"airdrop\" server, or registering failed. To add it yourself:"
    echo "  claude mcp add --scope user airdrop -- $BIN"
  fi
fi

cat <<TEXT

Done. Two things left:

1. Other MCP clients (Claude Desktop, Cursor, ...): add this to their MCP config

     { "mcpServers": { "airdrop": { "command": "$BIN" } } }

2. Allow the app you use it from to control the AirDrop panel:
   System Settings > Privacy & Security > Accessibility > enable Claude, Cursor,
   Terminal or whichever app runs the server, then restart that app.

Then ask your agent: "List the devices I can AirDrop to".
TEXT
