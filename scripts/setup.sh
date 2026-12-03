#!/bin/bash
# Claude Statusline — Plugin Auto-Setup
# Runs on SessionStart via plugin hook.
# Copies scripts to ~/.claude/ and configures settings.json if needed.

set -e

OS_TYPE="$(uname -s)"
IS_WINDOWS=0
case "$OS_TYPE" in
  MINGW*|MSYS*|CYGWIN*)
    IS_WINDOWS=1
    set -o igncr 2>/dev/null || true
    ;;
esac

# Resolve plugin root (handle Windows backslashes if CLAUDE_PLUGIN_ROOT came from PowerShell/cmd)
if [ -n "$CLAUDE_PLUGIN_ROOT" ]; then
  PLUGIN_ROOT="$CLAUDE_PLUGIN_ROOT"
else
  PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fi
if [ "$IS_WINDOWS" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then
  PLUGIN_ROOT="$(cygpath -u "$PLUGIN_ROOT")"
fi

# Resolve ~/.claude (respect CLAUDE_CONFIG_DIR and Windows USERPROFILE fallback)
HOME_DIR="${HOME:-$USERPROFILE}"
if [ "$IS_WINDOWS" -eq 1 ] && [ -n "$HOME_DIR" ] && command -v cygpath >/dev/null 2>&1; then
  HOME_DIR="$(cygpath -u "$HOME_DIR")"
fi
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME_DIR/.claude}"
if [ "$IS_WINDOWS" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then
  CLAUDE_DIR="$(cygpath -u "$CLAUDE_DIR")"
fi

SETTINGS_FILE="$CLAUDE_DIR/settings.json"
CONF_FILE="$CLAUDE_DIR/statusline.conf"
TARGET_CMD="$CLAUDE_DIR/statusline-command.sh"
TARGET_CACHE="$CLAUDE_DIR/ccusage-cache.sh"

# Ensure ~/.claude/ exists
mkdir -p "$CLAUDE_DIR"

# Copy a script into place only when its content differs, through a temp file and
# a rename: other sessions may be running the installed copy, and a plain `cp`
# rewrites it in place while they read it.
install_script() {
  local src=$1 dst=$2 tmp
  cmp -s "$src" "$dst" 2>/dev/null && return 0
  tmp="${dst}.tmp.$$"
  if cp "$src" "$tmp" && chmod +x "$tmp" && mv -f "$tmp" "$dst"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Copy scripts (update if plugin version is newer)
install_script "$PLUGIN_ROOT/statusline.sh" "$TARGET_CMD"
install_script "$PLUGIN_ROOT/ccusage-cache.sh" "$TARGET_CACHE"

# Create default config if not present
if [ ! -f "$CONF_FILE" ]; then
  cp "$PLUGIN_ROOT/statusline.conf.example" "$CONF_FILE"
fi

# Build the statusLine command.
# On Windows, cmd.exe and PowerShell do not expand `~` for arguments passed to
# `bash`, so emit a quoted forward-slash path that works across Git Bash,
# PowerShell, and cmd.exe (and survives spaces in usernames).
LEGACY_CMD='bash ~/.claude/statusline-command.sh'
if [ "$IS_WINDOWS" -eq 1 ]; then
  if command -v cygpath >/dev/null 2>&1; then
    WIN_TARGET_CMD="$(cygpath -m "$TARGET_CMD")"
  else
    WIN_TARGET_CMD="${TARGET_CMD//\\//}"
  fi
  STATUSLINE_CMD="bash \"${WIN_TARGET_CMD}\""
elif [ -z "$CLAUDE_CONFIG_DIR" ]; then
  STATUSLINE_CMD="$LEGACY_CMD"
else
  STATUSLINE_CMD="bash \"${TARGET_CMD}\""
fi

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

write_fresh_settings() {
  local escaped_cmd
  escaped_cmd=$(json_escape "$STATUSLINE_CMD")
  cat > "$SETTINGS_FILE" <<EOF
{
  "statusLine": {
    "type": "command",
    "command": "${escaped_cmd}"
  }
}
EOF
}

# Update an existing settings.json without clobbering a user's custom statusLine.
# On Windows, also upgrade our own legacy `bash ~/.claude/statusline-command.sh`
# entry, which breaks when invoked from PowerShell/cmd.exe.
# Falls back to node / python3 / python / PowerShell when jq is not installed so
# the statusline still registers (and can surface its own "jq not found" hint).
#
# This runs on every session start, often several at once, so every branch:
#   - writes only when statusLine actually needs to change;
#   - leaves a settings.json that is not a JSON object alone (empty, corrupt, or
#     caught mid-write by another process) instead of rewriting or replacing it;
#   - writes through a temp file unique to this process, checks the result, and
#     renames it into place, removing the temp file on any failure.
#
# The node / python / PowerShell editors exit 3 for "not a JSON object".
note_not_object() {
  printf 'claude-statusline: %s is not a JSON object; left unchanged\n' "$SETTINGS_FILE" >&2
}

update_existing_settings() {
  local upgrade_legacy=$IS_WINDOWS
  local tmp_settings="${SETTINGS_FILE}.tmp.$$"
  local rc

  if command -v jq >/dev/null 2>&1; then
    local jq_needs_update='
      (.statusLine == null) or ($upgrade == "1" and (.statusLine | type) == "object" and .statusLine.command == $legacy)
    '
    # One JSON object, nothing else; jq prints nothing and exits 0 on empty input.
    if ! jq -s -e 'length == 1 and (.[0] | type) == "object"' "$SETTINGS_FILE" >/dev/null 2>&1; then
      note_not_object
      return 0
    fi
    if ! jq -e --arg legacy "$LEGACY_CMD" --arg upgrade "$upgrade_legacy" \
      "$jq_needs_update" "$SETTINGS_FILE" >/dev/null 2>&1; then
      return 0
    fi
    local wrote=1
    if [ "$IS_WINDOWS" -eq 1 ]; then
      command jq --arg cmd "$STATUSLINE_CMD" '.statusLine = {"type": "command", "command": $cmd}' \
        "$SETTINGS_FILE" | tr -d '\r' > "$tmp_settings" && [ "${PIPESTATUS[0]}" -eq 0 ] || wrote=0
    else
      jq --arg cmd "$STATUSLINE_CMD" '.statusLine = {"type": "command", "command": $cmd}' \
        "$SETTINGS_FILE" > "$tmp_settings" || wrote=0
    fi
    if [ "$wrote" -eq 1 ] && [ -s "$tmp_settings" ] \
      && jq -s -e 'length == 1 and (.[0] | type) == "object" and .[0].statusLine != null' "$tmp_settings" >/dev/null 2>&1 \
      && mv -f "$tmp_settings" "$SETTINGS_FILE"; then
      return 0
    fi
    rm -f "$tmp_settings"
    printf 'claude-statusline: could not update %s; left unchanged\n' "$SETTINGS_FILE" >&2
    return 0
  fi

  local native_settings="$SETTINGS_FILE"
  if [ "$IS_WINDOWS" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then
    native_settings="$(cygpath -w "$SETTINGS_FILE")"
  fi

  local native_tmp="${native_settings}.tmp.$$"

  if command -v node >/dev/null 2>&1; then
    rc=0
    CLAUDE_SL_SETTINGS="$native_settings" CLAUDE_SL_TMP="$native_tmp" CLAUDE_SL_CMD="$STATUSLINE_CMD" \
       CLAUDE_SL_LEGACY="$LEGACY_CMD" CLAUDE_SL_UPGRADE="$upgrade_legacy" \
       node -e '
         const fs = require("fs");
         const p = process.env.CLAUDE_SL_SETTINGS;
         const tmp = process.env.CLAUDE_SL_TMP;
         let d;
         try { d = JSON.parse(fs.readFileSync(p, "utf8").replace(/^\uFEFF/, "")); } catch (e) { process.exit(3); }
         if (d === null || typeof d !== "object" || Array.isArray(d)) process.exit(3);
         const upgrade = process.env.CLAUDE_SL_UPGRADE === "1";
         const legacy = process.env.CLAUDE_SL_LEGACY;
         if (!d.statusLine || (upgrade && typeof d.statusLine === "object" && d.statusLine.command === legacy)) {
           d.statusLine = { type: "command", command: process.env.CLAUDE_SL_CMD };
           try {
             fs.writeFileSync(tmp, JSON.stringify(d, null, 2) + "\n", "utf8");
             fs.renameSync(tmp, p);
           } catch (e) {
             try { fs.unlinkSync(tmp); } catch (_) {}
             throw e;
           }
         }
       ' 2>/dev/null || rc=$?
    case $rc in 0) return 0 ;; 3) note_not_object; return 0 ;; esac
  fi

  local py_cmd=""
  if command -v python3 >/dev/null 2>&1; then
    py_cmd="python3"
  elif command -v python >/dev/null 2>&1; then
    py_cmd="python"
  fi
  if [ -n "$py_cmd" ]; then
    rc=0
    CLAUDE_SL_SETTINGS="$native_settings" CLAUDE_SL_TMP="$native_tmp" CLAUDE_SL_CMD="$STATUSLINE_CMD" \
       CLAUDE_SL_LEGACY="$LEGACY_CMD" CLAUDE_SL_UPGRADE="$upgrade_legacy" \
       "$py_cmd" -c '
import json, os, sys
p = os.environ["CLAUDE_SL_SETTINGS"]
tmp = os.environ["CLAUDE_SL_TMP"]
try:
    with open(p, "r", encoding="utf-8-sig") as f:
        d = json.load(f)
except ValueError:
    sys.exit(3)
if not isinstance(d, dict):
    sys.exit(3)
upgrade = os.environ["CLAUDE_SL_UPGRADE"] == "1"
legacy = os.environ["CLAUDE_SL_LEGACY"]
sl = d.get("statusLine")
if sl is None or (upgrade and isinstance(sl, dict) and sl.get("command") == legacy):
    d["statusLine"] = {"type": "command", "command": os.environ["CLAUDE_SL_CMD"]}
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(d, f, indent=2)
            f.write("\n")
        os.replace(tmp, p)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise
' 2>/dev/null || rc=$?
    case $rc in 0) return 0 ;; 3) note_not_object; return 0 ;; esac
  fi

  local ps_cmd=""
  if command -v powershell.exe >/dev/null 2>&1; then
    ps_cmd="powershell.exe"
  elif command -v pwsh >/dev/null 2>&1; then
    ps_cmd="pwsh"
  fi
  if [ -n "$ps_cmd" ]; then
    rc=0
    CLAUDE_SL_SETTINGS="$native_settings" CLAUDE_SL_TMP="$native_tmp" CLAUDE_SL_CMD="$STATUSLINE_CMD" \
       CLAUDE_SL_LEGACY="$LEGACY_CMD" CLAUDE_SL_UPGRADE="$upgrade_legacy" \
       "$ps_cmd" -NoProfile -NonInteractive -Command '
         $ErrorActionPreference = "Stop"
         $p = $env:CLAUDE_SL_SETTINGS
         $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
         try { $obj = $raw | ConvertFrom-Json } catch { exit 3 }
         if ($obj -isnot [System.Management.Automation.PSCustomObject]) { exit 3 }
         $has = $null -ne $obj.PSObject.Properties["statusLine"] -and $null -ne $obj.statusLine
         $isLegacy = $has -and ($env:CLAUDE_SL_UPGRADE -eq "1") -and ($obj.statusLine.command -eq $env:CLAUDE_SL_LEGACY)
         if (-not $has -or $isLegacy) {
           $val = [ordered]@{ type = "command"; command = $env:CLAUDE_SL_CMD }
           $obj | Add-Member -NotePropertyName statusLine -NotePropertyValue $val -Force
           $json = ($obj | ConvertTo-Json -Depth 32) + "`n"
           $tmp = $env:CLAUDE_SL_TMP
           try {
             [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding $false))
             Move-Item -LiteralPath $tmp -Destination $p -Force
           } catch {
             Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
             throw
           }
         }
       ' 2>/dev/null || rc=$?
    case $rc in 0) return 0 ;; 3) note_not_object; return 0 ;; esac
  fi

  printf 'claude-statusline: could not update %s (install jq, or add statusLine manually)\n' "$SETTINGS_FILE" >&2
  return 0
}

# Configure settings.json if statusLine is not set
if [ -f "$SETTINGS_FILE" ]; then
  update_existing_settings
else
  write_fresh_settings
fi
