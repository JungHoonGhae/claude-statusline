#!/bin/bash
# Claude Statusline — Local Installer
# Copies scripts to ~/.claude/ and configures settings.json

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OS_TYPE="$(uname -s)"
IS_WINDOWS=0
case "$OS_TYPE" in
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=1 ;;
esac
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-${HOME:-$USERPROFILE}/.claude}"
SETTINGS_FILE="$CLAUDE_DIR/settings.json"
CONF_FILE="$CLAUDE_DIR/statusline.conf"
TARGET_CMD="$CLAUDE_DIR/statusline-command.sh"

echo "Installing Claude Code Custom Statusline..."
echo ""

# ── Dependencies (auto-install where possible) ────────────────────────────────
SUDO=""
[ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && SUDO="sudo"

install_pkg() {
  local pkg=$1
  if command -v brew >/dev/null 2>&1; then brew install "$pkg"
  elif command -v apt-get >/dev/null 2>&1; then $SUDO apt-get update -qq && $SUDO apt-get install -y "$pkg"
  elif command -v dnf >/dev/null 2>&1; then $SUDO dnf install -y "$pkg"
  elif command -v yum >/dev/null 2>&1; then $SUDO yum install -y "$pkg"
  elif command -v pacman >/dev/null 2>&1; then $SUDO pacman -S --noconfirm "$pkg"
  elif command -v apk >/dev/null 2>&1; then $SUDO apk add --no-cache "$pkg"
  else return 1
  fi
}

ensure_dep() {
  local cmd=$1 pkg=${2:-$1}
  command -v "$cmd" >/dev/null 2>&1 && return 0
  echo "  $cmd not found — installing $pkg..."
  if install_pkg "$pkg" >/dev/null 2>&1 && command -v "$cmd" >/dev/null 2>&1; then
    echo "  Installed $pkg"
    return 0
  fi
  echo "  Could not install $pkg automatically. Install it manually:"
  echo "    macOS:         brew install $pkg"
  echo "    Debian/Ubuntu: sudo apt-get install -y $pkg"
  echo "    Alpine:        apk add $pkg"
  echo "    Windows:       winget install jqlang.jq (for jq)"
  return 1
}

ensure_dep jq || exit 1
ensure_dep curl || echo "  Warning: continuing without curl — rate-limit API fallback disabled."
command -v npx >/dev/null 2>&1 || echo "  Note: Node.js (npx) not found — token cost section (ccusage) will show an install hint until available."

# Ensure ~/.claude/ exists
mkdir -p "$CLAUDE_DIR"

# Copy scripts
cp "$SCRIPT_DIR/statusline.sh" "$CLAUDE_DIR/statusline-command.sh"
cp "$SCRIPT_DIR/ccusage-cache.sh" "$CLAUDE_DIR/ccusage-cache.sh"
chmod +x "$CLAUDE_DIR/statusline-command.sh"
chmod +x "$CLAUDE_DIR/ccusage-cache.sh"
echo "  Copied statusline-command.sh"
echo "  Copied ccusage-cache.sh"

# Create default config if not present
if [ ! -f "$CONF_FILE" ]; then
  cp "$SCRIPT_DIR/statusline.conf.example" "$CONF_FILE"
  echo "  Created default statusline.conf"
else
  echo "  statusline.conf already exists — skipped"
fi

if [ "$IS_WINDOWS" -eq 1 ]; then
  if command -v cygpath >/dev/null 2>&1; then
    WIN_TARGET_CMD="$(cygpath -m "$TARGET_CMD")"
  else
    WIN_TARGET_CMD="${TARGET_CMD//\\//}"
  fi
  STATUSLINE_CMD="bash \"${WIN_TARGET_CMD}\""
elif [ -z "$CLAUDE_CONFIG_DIR" ]; then
  STATUSLINE_CMD="bash ~/.claude/statusline-command.sh"
else
  STATUSLINE_CMD="bash \"${TARGET_CMD}\""
fi

# Write settings.json through a temp file unique to this process, check the
# result, and rename it into place; never touch one that is not a JSON object
# (empty, corrupt, or caught mid-write by a running Claude Code session).
settings_is_object() {
  jq -s -e 'length == 1 and (.[0] | type) == "object"' "$1" >/dev/null 2>&1
}
write_settings() {
  local tmp="${SETTINGS_FILE}.tmp.$$"
  if jq --arg cmd "$STATUSLINE_CMD" '.statusLine = {"type": "command", "command": $cmd}' \
       "$SETTINGS_FILE" > "$tmp" && [ -s "$tmp" ] && settings_is_object "$tmp" \
     && mv -f "$tmp" "$SETTINGS_FILE"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Update settings.json
if [ -f "$SETTINGS_FILE" ]; then
  if ! settings_is_object "$SETTINGS_FILE"; then
    echo "  $SETTINGS_FILE is not a JSON object — left unchanged."
    echo "  Fix it or restore it from a backup, then run the installer again."
    exit 1
  fi
  if jq -e --arg cmd "$STATUSLINE_CMD" '.statusLine == {"type": "command", "command": $cmd}' \
       "$SETTINGS_FILE" >/dev/null 2>&1; then
    echo "  settings.json already points at this statusline — unchanged"
    echo ""
    echo "Done! Restart Claude Code to see the new statusline."
    exit 0
  fi
  if jq -e '.statusLine' "$SETTINGS_FILE" >/dev/null 2>&1; then
    echo ""
    echo "  statusLine is already configured in settings.json."
    echo "  Current: $(jq -r '.statusLine.command // "N/A"' "$SETTINGS_FILE")"
    echo ""
    read -p "  Overwrite? (y/N) " -n 1 -r
    echo ""
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
      echo "  Skipped settings.json update."
      echo ""
      echo "Done! Restart Claude Code to see the new statusline."
      exit 0
    fi
  fi

  if ! write_settings; then
    echo "  Could not update $SETTINGS_FILE — left unchanged."
    exit 1
  fi
  echo "  Updated settings.json"
else
  jq -n --arg cmd "$STATUSLINE_CMD" '{statusLine: {type: "command", command: $cmd}}' > "$SETTINGS_FILE"
  echo "  Created settings.json"
fi

echo ""
echo "Done! Restart Claude Code to see the new statusline."
echo ""
echo "Config: ~/.claude/statusline.conf"
echo "Optional: install Node.js for the token cost section (runs npx ccusage@latest)"
