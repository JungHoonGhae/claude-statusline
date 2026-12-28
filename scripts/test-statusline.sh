#!/bin/bash
# Automated verification suite for claude-statusline:
#   - Shell syntax checks (bash -n) on every script
#   - Plugin manifest & hook schema validation (quoting, version parity)
#   - scripts/setup.sh across Unix, no-jq fallback, custom statusLine preservation,
#     spaces in paths, and simulated Windows/Git Bash (cygpath + legacy upgrade),
#     plus scripts/test-setup.sh (concurrent starts, empty/corrupt settings.json)
#   - statusline.sh across locales (de_DE.UTF-8 / C), model-scoped limits[],
#     ⚠️ 200k+ marker bytes, Windows paths & CRLF jq output, missing jq hint,
#     responsive tiers, and ultracode badge suite
#   - caches and config via scripts/test-cache.sh (single-flight lock, profiles,
#     statusline.conf values)
#
# Usage: bash scripts/test-statusline.sh

set -u

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$REPO_ROOT/statusline.sh"
SETUP="$REPO_ROOT/scripts/setup.sh"
ESC=$(printf '\033')
pass=0
fail=0

tmp=$(mktemp -d) && [ -n "$tmp" ] && [ -d "$tmp" ] || {
  echo "mktemp -d failed — aborting"
  exit 1
}
trap 'rm -rf "$tmp"' EXIT

ok()   { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL %s%s\n' "$1" "${2:+ — $2}"; }

strip_ansi() {
  sed "s/${ESC}\[[0-9;]*m//g"
}

# ── 1. Syntax checks ──────────────────────────────────────────────────────────
if bash -n "$REPO_ROOT/statusline.sh" "$REPO_ROOT/ccusage-cache.sh" \
  "$REPO_ROOT/install.sh" "$REPO_ROOT/install-remote.sh" "$REPO_ROOT"/scripts/*.sh; then
  ok "bash -n passes on all scripts"
else
  bad "bash -n syntax check failed"
fi

# ── 2. Plugin manifests & hooks/hooks.json ────────────────────────────────────
for mf in ".claude-plugin/plugin.json" ".claude-plugin/marketplace.json" "hooks/hooks.json"; do
  if jq -e . "$REPO_ROOT/$mf" >/dev/null 2>&1; then
    ok "valid JSON: $mf"
  else
    bad "invalid JSON: $mf"
  fi
done

p_ver=$(jq -r '.version // empty' "$REPO_ROOT/.claude-plugin/plugin.json")
m_ver=$(jq -r '.plugins[0].version // empty' "$REPO_ROOT/.claude-plugin/marketplace.json")
if [ -n "$p_ver" ] && [ "$p_ver" = "$m_ver" ]; then
  ok "plugin.json and marketplace.json versions match ($p_ver)"
else
  bad "version mismatch" "plugin.json=$p_ver marketplace.json=$m_ver"
fi

hook_cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command // empty' "$REPO_ROOT/hooks/hooks.json")
case "$hook_cmd" in
  *'bash "${CLAUDE_PLUGIN_ROOT}/scripts/setup.sh"'*)
    ok "hooks/hooks.json quotes \${CLAUDE_PLUGIN_ROOT} for Windows backslashes/spaces"
    ;;
  *)
    bad "hooks/hooks.json does not quote \${CLAUDE_PLUGIN_ROOT}" "got: $hook_cmd"
    ;;
esac

# ── 3. scripts/setup.sh tests ─────────────────────────────────────────────────

# 3a. Fresh Unix install (no settings.json yet)
h1="$tmp/home with spaces"
mkdir -p "$h1"
if HOME="$h1" CLAUDE_CONFIG_DIR= CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SETUP"; then
  cmd1=$(jq -r '.statusLine.command // empty' "$h1/.claude/settings.json" 2>/dev/null)
  if [ "$cmd1" = "bash ~/.claude/statusline-command.sh" ] && [ -x "$h1/.claude/statusline-command.sh" ] && [ -x "$h1/.claude/ccusage-cache.sh" ]; then
    ok "setup.sh fresh Unix install with spaces in HOME"
  else
    bad "setup.sh fresh Unix install" "cmd=$cmd1"
  fi
else
  bad "setup.sh fresh Unix install exited non-zero"
fi

# 3b. Existing settings.json WITHOUT jq (simulates fresh Windows/minimal install)
h2="$tmp/home_nojq"
mkdir -p "$h2/.claude"
cat > "$h2/.claude/settings.json" <<'EOF'
{
  "enabledPlugins": {
    "claude-statusline@claude-statusline": true
  },
  "nested": {
    "a": { "b": { "c": 1 } }
  }
}
EOF
nojq_bin="$tmp/nojq_bin"
mkdir -p "$nojq_bin"
for tool in bash sh cp mkdir chmod dirname mv rm tr uname cat cmp; do
  p=$(command -v "$tool" 2>/dev/null || true)
  [ -n "$p" ] && ln -sf "$p" "$nojq_bin/$tool"
done
# Provide python3 or node as fallback JSON editor (no jq in PATH)
has_fallback=0
for fb in python3 node python; do
  p=$(command -v "$fb" 2>/dev/null || true)
  if [ -n "$p" ]; then
    ln -sf "$p" "$nojq_bin/$fb"
    has_fallback=1
    break
  fi
done
if [ "$has_fallback" -eq 1 ]; then
  if PATH="$nojq_bin" HOME="$h2" CLAUDE_CONFIG_DIR= CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SETUP"; then
    cmd2=$(jq -r '.statusLine.command // empty' "$h2/.claude/settings.json" 2>/dev/null)
    kept_plugin=$(jq -r '.enabledPlugins["claude-statusline@claude-statusline"] // empty' "$h2/.claude/settings.json" 2>/dev/null)
    kept_deep=$(jq -r '.nested.a.b.c // empty' "$h2/.claude/settings.json" 2>/dev/null)
    if [ "$cmd2" = "bash ~/.claude/statusline-command.sh" ] && [ "$kept_plugin" = "true" ] && [ "$kept_deep" = "1" ]; then
      ok "setup.sh updates existing settings.json without jq (preserves nested keys)"
    else
      bad "setup.sh without jq" "cmd=$cmd2 kept_plugin=$kept_plugin kept_deep=$kept_deep"
    fi
  else
    bad "setup.sh without jq exited non-zero"
  fi
else
  ok "setup.sh without jq (skipped: no python3/node available)"
fi

# 3c. Existing custom statusLine is NOT overwritten
h3="$tmp/home_custom"
mkdir -p "$h3/.claude"
printf '{"statusLine":{"type":"command","command":"my-custom-statusline"}}\n' > "$h3/.claude/settings.json"
HOME="$h3" CLAUDE_CONFIG_DIR= CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SETUP"
cmd3=$(jq -r '.statusLine.command // empty' "$h3/.claude/settings.json" 2>/dev/null)
if [ "$cmd3" = "my-custom-statusline" ]; then
  ok "setup.sh preserves existing custom statusLine"
else
  bad "setup.sh overwrote custom statusLine" "got: $cmd3"
fi

# 3d. Simulated Windows (MINGW64_NT + cygpath) with legacy command upgrade
h4="$tmp/home_win"
mkdir -p "$h4/.claude"
printf '{"enabledPlugins":{"claude-statusline@claude-statusline":true},"statusLine":{"type":"command","command":"bash ~/.claude/statusline-command.sh"}}\n' > "$h4/.claude/settings.json"
win_bin="$tmp/win_bin"
mkdir -p "$win_bin"
cat > "$win_bin/uname" <<'EOF'
#!/bin/bash
echo "MINGW64_NT-10.0-26100"
EOF
cat > "$win_bin/cygpath" <<'EOF'
#!/bin/bash
mode=$1; p=$2
case "$mode" in
  -u) printf '%s\n' "${p//\\//}" ;;
  -m) printf 'C:/Users/Sung Hyun%s\n' "${p#*home_win}" ;;
  -w) printf '%s\n' "$p" ;;
  *)  printf '%s\n' "$p" ;;
esac
EOF
chmod +x "$win_bin/uname" "$win_bin/cygpath"
if PATH="$win_bin:$PATH" HOME="$h4" CLAUDE_CONFIG_DIR= CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SETUP"; then
  cmd4=$(jq -r '.statusLine.command // empty' "$h4/.claude/settings.json" 2>/dev/null)
  expected_win='bash "C:/Users/Sung Hyun/.claude/statusline-command.sh"'
  if [ "$cmd4" = "$expected_win" ]; then
    ok "setup.sh on Windows upgrades legacy ~ command to quoted forward-slash path"
  else
    bad "setup.sh Windows upgrade" "expected=$expected_win got=$cmd4"
  fi
else
  bad "setup.sh Windows simulation exited non-zero"
fi

# 3e. settings.json safety under concurrent session starts (separate suite)
if bash "$REPO_ROOT/scripts/test-setup.sh" >/dev/null; then
  ok "scripts/test-setup.sh passes (concurrent starts, empty/corrupt settings.json)"
else
  bad "scripts/test-setup.sh failed"
fi

# ── 4. statusline.sh tests ────────────────────────────────────────────────────

# 4a. Missing jq shows visible install hint including winget
miss_bin="$tmp/miss_jq_bin"
mkdir -p "$miss_bin"
for tool in bash sh uname cat printf; do
  p=$(command -v "$tool" 2>/dev/null || true)
  [ -n "$p" ] && ln -sf "$p" "$miss_bin/$tool"
done
miss_out=$(printf '{}' | PATH="$miss_bin" bash "$S" 2>&1 | strip_ansi)
if echo "$miss_out" | grep -q 'jq not found' && echo "$miss_out" | grep -q 'winget install jqlang.jq'; then
  ok "missing jq prints loud hint including winget install jqlang.jq"
else
  bad "missing jq hint" "got: $miss_out"
fi

# 4b. Simulated Windows CRLF jq.exe output + Windows backslash cwd & transcript paths
crlf_bin="$tmp/crlf_bin"
mkdir -p "$crlf_bin"
real_jq=$(command -v jq)
cat > "$crlf_bin/uname" <<'EOF'
#!/bin/bash
echo "MINGW64_NT-10.0-26100"
EOF
cat > "$crlf_bin/jq" <<EOF
#!/bin/bash
"$real_jq" "\$@" | sed \$'s/\$/\r/'
exit \${PIPESTATUS[0]}
EOF
chmod +x "$crlf_bin/uname" "$crlf_bin/jq"

win_tx="$tmp/win-tx.jsonl"
printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"C:\\\\Users\\\\SungHyun\\\\app\\\\src\\\\main.ts"}}]}}\n' > "$win_tx"
win_payload=$(printf '{"model":{"display_name":"Opus 5"},"cwd":"C:\\\\Users\\\\SungHyun\\\\my-win-app","transcript_path":"%s","context_window":{"used_percentage":25,"context_window_size":1000000,"current_usage":{"input_tokens":50000}},"cost":{"total_cost_usd":2.5,"total_duration_ms":3600000}}' "$win_tx")
win_out=$(printf '%s' "$win_payload" | PATH="$crlf_bin:$PATH" TMPDIR="$tmp/wtmp" COLUMNS=200 STATUSLINE_CONF=/dev/null SHOW_RATE_LIMITS=false SHOW_CCUSAGE=false SHOW_LINKS=false bash "$S" 2>&1 | strip_ansi)
if echo "$win_out" | grep -q 'my-win-app' \
   && echo "$win_out" | grep -q 'Read:main.ts' \
   && echo "$win_out" | grep -q '\$2.50' \
   && ! echo "$win_out" | grep -qiE 'integer expression|syntax error|invalid number'; then
  ok "Windows CRLF jq output and backslash paths render cleanly"
else
  bad "Windows CRLF/backslash rendering" "got: $win_out"
fi

# 4c. Comma-decimal locale (de_DE.UTF-8) + UTF-8 Korean session name truncation
loc_payload=$(printf '{"model":{"display_name":"Opus 5"},"cwd":"%s","session_name":"프로젝트 리팩터링 세션 이름이 아주아주 깁니다","context_window":{"used_percentage":20,"context_window_size":200000},"cost":{"total_cost_usd":1.87,"total_duration_ms":5400000},"rate_limits":{"five_hour":{"used_percentage":13.7,"resets_at":"2099-01-01T02:00:00+00:00"},"seven_day":{"used_percentage":57.2,"resets_at":"2099-01-03T09:00:00+00:00"}}}' "$tmp")
de_out=$(printf '%s' "$loc_payload" | LC_ALL=de_DE.UTF-8 TMPDIR="$tmp/ltmp" COLUMNS=160 STATUSLINE_CONF=/dev/null SHOW_SESSION_NAME=true SHOW_CCUSAGE=false SHOW_TOOLS=false SHOW_AGENTS=false SHOW_LINKS=false bash "$S" 2>&1 | strip_ansi)
if echo "$de_out" | grep -q '\$1.87' \
   && echo "$de_out" | grep -q '~\$1.24/hr' \
   && echo "$de_out" | grep -q '86% left' \
   && echo "$de_out" | grep -q '43% left' \
   && echo "$de_out" | grep -q '프로젝트 리팩터링 세션 이름이 아주아주 깁…' \
   && ! echo "$de_out" | grep -qiE 'invalid number|syntax error'; then
  ok "LC_ALL=de_DE.UTF-8 parses decimals and preserves UTF-8 session truncation"
else
  bad "de_DE.UTF-8 locale rendering" "got: $de_out"
fi

# 4d. Model-scoped weekly limits from limits[] and highest-utilization dedup
lim_tmp="$tmp/lim_tmp"
lim_cache="$lim_tmp/claude-statusline-$(id -u)/$(printf %s "$lim_tmp/cfg" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-8)"
(umask 077; mkdir -p "$lim_cache")
cat > "$lim_cache/usage.json" <<'EOF'
{
  "seven_day": {"utilization": 57.0, "resets_at": "2099-01-03T09:00:00+00:00"},
  "seven_day_fable": {"utilization": 88.0, "resets_at": "2099-01-03T09:00:00+00:00"},
  "limits": [
    {"kind": "weekly_scoped", "percent": 100, "scope": {"model": {"display_name": "Fable"}}, "resets_at": "2099-01-03T09:00:00+00:00"},
    {"kind": "weekly_scoped", "percent": 30, "scope": {"model": {"display_name": "Claude Opus 4.5"}}, "resets_at": "2099-01-03T09:00:00+00:00"}
  ]
}
EOF
lim_out=$(printf '{"model":{"display_name":"Fable 5"},"cwd":"%s","context_window":{"used_percentage":10,"context_window_size":1000000},"cost":{"total_cost_usd":1}}' "$tmp" \
  | CLAUDE_CONFIG_DIR="$lim_tmp/cfg" TMPDIR="$lim_tmp" COLUMNS=160 STATUSLINE_CONF=/dev/null SHOW_CCUSAGE=false SHOW_TOOLS=false SHOW_AGENTS=false SHOW_LINKS=false bash "$S" 2>&1 | strip_ansi)
if echo "$lim_out" | grep -qE 'Fable.*0% left' && echo "$lim_out" | grep -qE 'Opus.*70% left'; then
  ok "model-scoped limits[] folds names and deduplicates to highest utilization"
else
  bad "model-scoped limits[]" "got: $lim_out"
fi

# 4e. ⚠️ 200k+ emoji width (U+26A0 U+FE0F + space)
m200_out=$(printf '{"model":{"display_name":"Fable 5"},"cwd":"%s","exceeds_200k_tokens":true,"context_window":{"used_percentage":40,"context_window_size":1000000,"current_usage":{"input_tokens":397200}},"cost":{"total_cost_usd":1}}' "$tmp" \
  | TMPDIR="$tmp/m200" COLUMNS=200 STATUSLINE_CONF=/dev/null SHOW_RATE_LIMITS=false SHOW_CCUSAGE=false SHOW_TOOLS=false SHOW_AGENTS=false SHOW_LINKS=false bash "$S" 2>&1 | strip_ansi)
if printf '%s' "$m200_out" | grep -q '⚠️ 200k+'; then
  ok "200k+ marker renders with U+FE0F emoji width and space (⚠️ 200k+)"
else
  bad "200k+ marker" "got: $m200_out"
fi

# 4f. Responsive tiers (compact COLUMNS=60 vs full COLUMNS=200)
c60_out=$(printf '{"model":{"display_name":"Fable 5"},"cwd":"%s","context_window":{"used_percentage":14,"context_window_size":1000000,"current_usage":{"input_tokens":141280}},"cost":{"total_cost_usd":24.32,"total_duration_ms":2563618}}' "$tmp" \
  | TMPDIR="$tmp/c60" COLUMNS=60 STATUSLINE_CONF=/dev/null SHOW_RATE_LIMITS=false SHOW_CCUSAGE=false SHOW_TOOLS=false SHOW_AGENTS=false SHOW_LINKS=false bash "$S" 2>&1 | strip_ansi)
if echo "$c60_out" | grep -q 'ctx 14%' && ! echo "$c60_out" | grep -q '/hr'; then
  ok "compact tier (COLUMNS=60) omits wide-only burn rate"
else
  bad "compact tier" "got: $c60_out"
fi

# 4g. Ultracode badge suite
if bash "$REPO_ROOT/scripts/test-ultracode-badge.sh" >/dev/null; then
  ok "scripts/test-ultracode-badge.sh passes (28/28)"
else
  bad "scripts/test-ultracode-badge.sh failed"
fi

# 4h. Cache suite: single-flight lock, per-profile caches, statusline.conf parsing
if bash "$REPO_ROOT/scripts/test-cache.sh" >/dev/null; then
  ok "scripts/test-cache.sh passes (lock, profiles, statusline.conf values)"
else
  bad "scripts/test-cache.sh failed"
fi

echo "---- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
