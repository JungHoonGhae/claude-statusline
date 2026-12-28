#!/bin/bash
# Claude Code Custom Statusline
# https://github.com/JungHoonGhae/claude-statusline
#
# A rich statusline for Claude Code that shows context usage, rate limits,
# tool/agent activity, and daily token costs — all in pure bash.
#
# Dependencies: jq, curl
# Token costs: computed from local transcripts with LiteLLM pricing (no Node.js)

# ── Numeric Locale ────────────────────────────────────────────────────────────
# Every number reaching printf arrives from jq as a dot-decimal (cost,
# utilization, token totals). Under a locale whose decimal separator is a comma
# — de, fr, es, it, pt, ru, pl, tr, … — printf refuses to parse them: the cost
# prints as "$1,00" with a visible "invalid number" error, and that comma then
# breaks the integer-cents arithmetic reading it back, so the burn rate dies with
# a syntax error. Percentages fare worse: printf stops at the comma, its non-zero
# exit triggers the `|| echo 0` fallback, and the two concatenate — 13.7 becomes
# "130", rendering as "-30% left".
#
# LC_ALL outranks LC_NUMERIC, so pinning the numeric category is not enough on
# its own. Demote LC_ALL to LC_CTYPE first, which keeps the character semantics
# the user asked for while letting the numeric override take effect.
#
# Deliberately not LC_ALL=C: C collation counts bytes rather than characters, and
# the session-name truncation (${#sn} / ${sn:0:23}) would then cut multi-byte
# names mid-character.
if [ -n "$LC_ALL" ]; then
  export LC_CTYPE="$LC_ALL"
  unset LC_ALL
fi
export LC_NUMERIC=C

# ── Platform Detection ────────────────────────────────────────────────────────
OS_TYPE="$(uname -s)"
HOME_DIR="${HOME:-$USERPROFILE}"
case "$OS_TYPE" in
  MINGW*|MSYS*|CYGWIN*)
    set -o igncr 2>/dev/null || true
    if [ -n "$HOME_DIR" ] && command -v cygpath >/dev/null 2>&1; then
      HOME_DIR="$(cygpath -u "$HOME_DIR")"
    fi
    ;;
esac
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME_DIR/.claude}"
case "$OS_TYPE" in
  MINGW*|MSYS*|CYGWIN*)
    if command -v cygpath >/dev/null 2>&1; then
      CLAUDE_DIR="$(cygpath -u "$CLAUDE_DIR")"
    fi
    ;;
esac

get_mtime() {
  case "$OS_TYPE" in
    Darwin) stat -f %m "$1" 2>/dev/null || echo 0 ;;
    MINGW*|MSYS*|CYGWIN*) stat -c %Y "$1" 2>/dev/null || echo 0 ;;
    *) stat -c %Y "$1" 2>/dev/null || echo 0 ;;
  esac
}

parse_iso_to_epoch() {
  local ts=$1
  case "$OS_TYPE" in
    Darwin) TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%S" "$ts" "+%s" 2>/dev/null ;;
    *) TZ=UTC date -d "${ts}" "+%s" 2>/dev/null ;;
  esac
}

# First 8 hex digits of sha256(config dir): the suffix Claude Code >=2.1 gives
# the profile's keychain item, reused to give each profile its own cache dir.
# Must match config_hash in ccusage-cache.sh.
config_hash() {
  printf %s "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" \
    | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null || cksum; } | cut -c1-8
}
CONFIG_HASH=$(config_hash)

get_oauth_token() {
  local cred_file
  case "$OS_TYPE" in
    Darwin)
      # Claude Code >=2.1 suffixes the keychain item with sha256(config dir)[:8];
      # older logins used the bare name. Newest scheme first.
      local svc="Claude Code-credentials"
      { security find-generic-password -s "$svc-$CONFIG_HASH" -w 2>/dev/null \
        || security find-generic-password -s "$svc" -w 2>/dev/null; } \
        | jq -r '.claudeAiOauth.accessToken // empty'
      return
      ;;
    MINGW*|MSYS*|CYGWIN*)
      # Windows (Git Bash / MSYS2 / Cygwin): ~/.claude/.credentials.json
      cred_file="$CLAUDE_DIR/.credentials.json"
      if [ ! -f "$cred_file" ] && [ -n "$APPDATA" ]; then
        cred_file="$APPDATA/Claude/credentials.json"
      fi
      if [ -f "$cred_file" ]; then
        jq -r '.claudeAiOauth.accessToken // empty' "$cred_file" 2>/dev/null
      fi
      return
      ;;
  esac
  # Linux: try credentials file, then secret-tool (GNOME Keyring)
  cred_file="$CLAUDE_DIR/.credentials.json"
  if [ -f "$cred_file" ]; then
    jq -r '.claudeAiOauth.accessToken // empty' "$cred_file" 2>/dev/null
  elif command -v secret-tool >/dev/null 2>&1; then
    secret-tool lookup service "Claude Code-credentials" 2>/dev/null \
      | jq -r '.claudeAiOauth.accessToken // empty' 2>/dev/null
  fi
}

# ── Dependency Check ──────────────────────────────────────────────────────────
# Without this, a missing jq makes the statusline silently blank (common in
# Docker containers after restart — only the mounted ~/.claude survives)
if ! command -v jq >/dev/null 2>&1; then
  cat > /dev/null
  printf '\n  \033[1;31mclaude-statusline: jq not found\033[0m \033[2m— install it: brew install jq / apt-get install -y jq / winget install jqlang.jq\033[0m\n\n'
  exit 0
fi

# Native Windows jq.exe (winget/choco/scoop) emits CRLF line endings; strip \r
# so bash eval, integer tests, and path checks never see trailing CR bytes.
case "$OS_TYPE" in
  MINGW*|MSYS*|CYGWIN*)
    jq() {
      command jq "$@" | tr -d '\r'
      return "${PIPESTATUS[0]}"
    }
    ;;
esac

# ── Cache ─────────────────────────────────────────────────────────────────────
# Per-user dir — a shared /tmp path collides (and leaks data) between users —
# and per profile inside it, so two CLAUDE_CONFIG_DIRs never show each other's
# limits or costs. Must match CACHE_DIR, private_dir and cache_is_private in
# ccusage-cache.sh.
CACHE_UID=$(id -u 2>/dev/null || echo "$EUID")
CACHE_ROOT="${TMPDIR:-/tmp}/claude-statusline-$CACHE_UID"
CACHE_DIR="$CACHE_ROOT/$CONFIG_HASH"

# Make sure $1 is a real folder that belongs to this user and is closed to
# everyone else (0700), creating it if needed. One `ls` answers type, owner and
# mode together, and nobody else can replace a folder we own afterwards.
private_dir() {
  local mode owner
  mkdir -m 700 "$1" 2>/dev/null
  case "$OS_TYPE" in
    MINGW*|MSYS*|CYGWIN*)   # no reliable modes here; the temp folder is per user
      [ -d "$1" ] && [ ! -L "$1" ]
      return ;;
  esac
  read -r mode _ owner _ < <(ls -ldn "$1" 2>/dev/null)
  [ "$owner" = "$CACHE_UID" ] || return 1
  case "$mode" in
    drwx--[-S]---*) return 0 ;;
    d????w*|d???????w*|d????????[tT]*)
      # Others could write here, so start over empty. The sticky bit marks the
      # folder as not emptied yet, for a run that comes by meanwhile.
      chmod 1700 "$1" 2>/dev/null \
        && find "$1" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || return 1 ;;
    d*) ;;
    *) return 1 ;;
  esac
  chmod u=rwx,go=,-t "$1" 2>/dev/null
  read -r mode _ owner _ < <(ls -ldn "$1" 2>/dev/null)
  case "$owner $mode" in "$CACHE_UID drwx--"[-S]---*) return 0 ;; esac
  return 1
}

# True when CACHE_DIR can be used. Otherwise nothing in it may be read or written.
cache_is_private() {
  local base="${TMPDIR:-/tmp}" mode
  [ -d "$base" ] || mkdir -p "$base" 2>/dev/null
  case "$OS_TYPE" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *)
      # Open to everyone without the sticky bit: our folder could be swapped
      read -r mode _ < <(ls -ldn "$base/." 2>/dev/null)
      case "$mode" in d???????w[!tT]*) return 1 ;; esac ;;
  esac
  private_dir "$CACHE_ROOT" && private_dir "$CACHE_DIR"
}

# Without a cache every redraw would call the API and aggregate again, so the
# sections that need one show this instead.
cache_err=""
cache_is_private || cache_err="no private cache folder at $CACHE_ROOT — set TMPDIR to a folder of your own"

# ── Configuration ─────────────────────────────────────────────────────────────
# Defaults; overridable by environment, then by the conf file (conf wins).
SHOW_RATE_LIMITS=${SHOW_RATE_LIMITS:-true}
SHOW_TOOLS=${SHOW_TOOLS:-true}
SHOW_AGENTS=${SHOW_AGENTS:-true}
SHOW_CCUSAGE=${SHOW_CCUSAGE:-true}
SHOW_CONTEXT_BAR=${SHOW_CONTEXT_BAR:-true}
SHOW_BURN_RATE=${SHOW_BURN_RATE:-true}
SHOW_GIT_AHEAD=${SHOW_GIT_AHEAD:-true}
SHOW_LINKS=${SHOW_LINKS:-true}
SHOW_SESSION_NAME=${SHOW_SESSION_NAME:-false}
CONTEXT_WARN_PCT=${CONTEXT_WARN_PCT:-30}
CONTEXT_CRIT_PCT=${CONTEXT_CRIT_PCT:-70}
# "Smart zone": the span a model actually reasons sharply over (~120k tokens),
# far below the advertised window on 1M-token models. 0 disables.
SMART_ZONE_TOKENS=${SMART_ZONE_TOKENS:-120000}
DAILY_BUDGET=${DAILY_BUDGET:-0}

# Values are assigned as plain text, never evaluated. SHOW_*: only `true` shows a
# section. Every other value hides it, as it always has — `yes` and `1` included,
# so that nothing hidden reappears on an update. Values that make no sense are
# reported.
STATUSLINE_CONF="${STATUSLINE_CONF:-$CLAUDE_DIR/statusline.conf}"
conf_err=""
if [ -f "$STATUSLINE_CONF" ]; then
  while IFS='=' read -r key val; do
    key=$(echo "$key" | tr -d '[:space:]')
    val=$(echo "${val%%#*}" | tr -d '[:space:]')
    val=${val%;}
    case "$val" in   # KEY="value" and KEY='value' are fine too
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    case "$key" in
      SHOW_RATE_LIMITS|SHOW_TOOLS|SHOW_AGENTS|SHOW_CCUSAGE|\
      SHOW_CONTEXT_BAR|SHOW_BURN_RATE|SHOW_GIT_AHEAD|SHOW_LINKS|SHOW_SESSION_NAME)
        case "$val" in
          true) printf -v "$key" true; continue ;;
          ''|[Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|[Oo][Nn]|1) ;;
          [Ff][Aa][Ll][Ss][Ee]|[Nn][Oo]|[Oo][Ff][Ff]|0) ;;
          *) conf_err="$key='$val' is not true or false — hidden" ;;
        esac
        printf -v "$key" false ;;
      SMART_ZONE_TOKENS) SMART_ZONE_TOKENS=$val ;;   # checked below
      CONTEXT_WARN_PCT|CONTEXT_CRIT_PCT|DAILY_BUDGET)
        case "${val#[-+]}" in
          ''|*[!0-9]*)
            if [ "$key" = "DAILY_BUDGET" ]; then
              DAILY_BUDGET=0   # a budget that is no whole number never alerted
              conf_err="$key='$val' is not a whole number — budget alert off"
            else
              conf_err="$key='$val' is not a whole number — ignored"
            fi ;;
          *) printf -v "$key" '%s' "$val" ;;
        esac ;;
    esac
  done < <(grep -v '^\s*#' "$STATUSLINE_CONF" | grep -v '^\s*$')
fi

# A non-numeric SMART_ZONE_TOKENS would otherwise drop the Smart row without a
# word — 0 is the documented off-switch, garbage is a typo worth saying out loud.
smart_zone_err=""
case "$SMART_ZONE_TOKENS" in
  ''|*[!0-9]*) smart_zone_err=$SMART_ZONE_TOKENS; SMART_ZONE_TOKENS=0 ;;
esac

# Terminal width — Claude Code exports $COLUMNS. The header and the rate-limit
# lines compact at *independent* thresholds (the header is far longer, so it
# needs to shrink well before the rate-limit lines do — otherwise the gauges get
# packed together while there's still plenty of room).
#   WIDE      (>= WIDE_COLS):     full header incl. ctx bar, token detail, burn rate
#   medium:                       standard header, no extras
#   COMPACT   (<  COMPACT_COLS):  minimal header (model | ctx% | project | cost)
#   RL_COMPACT(<  RLCOMPACT_COLS):tight rate-limit lines (5 spaced dots, no labels)
# COLUMNS unset (0) → assume wide so piped/test use keeps the full layout.
COLS=${COLUMNS:-0}
COMPACT_COLS=100   # minimal header below this (standard header needs ~96 cols)
WIDE_COLS=132      # ctx bar + tokens + burn rate above this (full header ~129 cols)
RLCOMPACT_COLS=64  # tighten rate-limit lines only below this (normal line ~56 cols)
COMPACT=0
WIDE=1
RL_COMPACT=0
if [ "$COLS" -gt 0 ] 2>/dev/null; then
  [ "$COLS" -lt "$COMPACT_COLS" ] && COMPACT=1
  [ "$COLS" -lt "$WIDE_COLS" ] && WIDE=0
  [ "$COLS" -lt "$RLCOMPACT_COLS" ] && RL_COMPACT=1
fi
# Links can leak escape codes through tmux without passthrough — disable there
[ -n "$TMUX" ] && SHOW_LINKS=false

# ── Parse stdin from Claude Code ──────────────────────────────────────────────
input=$(cat)

# jq filters for every value handed to eval. @sh alone is not enough: it turns
# an array into several shell words. `s` always makes one quoted word, whatever
# the type; `n` lets only a number through (else 0), `o` a number or nothing.
JQ_DEFS='
  def s: tostring | @sh;
  def o: if type == "number" then . elif type == "string" then (tonumber? // "") else "" end;
  def n: o | if . == "" then 0 else . end;
'

eval "$(jq -r "$JQ_DEFS"'
  "model=\(.model.display_name // "Unknown" | s)",
  "used=\(.context_window.used_percentage // 0 | n | floor | s)",
  "ctx_size=\(.context_window.context_window_size // 0 | n | s)",
  "ctx_tokens=\(if .context_window.current_usage then ((.context_window.current_usage.input_tokens | n) + (.context_window.current_usage.cache_creation_input_tokens | n) + (.context_window.current_usage.cache_read_input_tokens | n)) else "" end | s)",
  "cwd=\(.workspace.current_dir // .cwd // "" | s)",
  "cost=\(.cost.total_cost_usd // 0 | n | s)",
  "duration_ms=\(.cost.total_duration_ms // 0 | n | s)",
  "lines_added=\(.cost.total_lines_added // 0 | n | s)",
  "lines_removed=\(.cost.total_lines_removed // 0 | n | s)",
  "git_branch=\(.git.branch // "" | s)",
  "git_dirty=\(.git.dirty // false | s)",
  "worktree=\(.worktree.name // .workspace.git_worktree // "" | s)",
  "fast_mode=\(.fast_mode // false | s)",
  "effort=\(.effort.level // "" | s)",
  "thinking=\(.thinking.enabled // false | s)",
  "exceeds_200k=\(.exceeds_200k_tokens // false | s)",
  "output_style=\(.output_style.name // "" | s)",
  "agent_name=\(.agent.name // "" | s)",
  "pr_number=\(.pr.number // "" | s)",
  "pr_state=\(.pr.review_state // "" | s)",
  "pr_url=\(.pr.url // "" | s)",
  "session_name=\(.session_name // "" | s)",
  "transcript_path=\(.transcript_path // "" | s)",
  "stdin_5h_used=\(.rate_limits.five_hour.used_percentage // "" | o | s)",
  "stdin_5h_reset=\(.rate_limits.five_hour.resets_at // "" | s)",
  "stdin_7d_used=\(.rate_limits.seven_day.used_percentage // "" | o | s)",
  "stdin_7d_reset=\(.rate_limits.seven_day.resets_at // "" | s)"
' <<< "$input")"

# ── Ultracode ─────────────────────────────────────────────────────────────────
# Ultracode = xhigh effort plus standing dynamic-workflow orchestration, scoped
# to the session. Claude Code does not put it in the stdin payload — effort.level
# reads "xhigh" either way — so the state is read from the transcript, the most
# recent event winning: the ultra_effort_enter / ultra_effort_exit attachments
# Claude Code writes once per turn, and the output of /effort and of the /model
# picker's effort column (a whole local_command record, or a legacy user line
# that is nothing but the wrapped output). No event yet → the launch state from
# ~/.claude/settings.json (`ultracode: true` seeds every new session).
# Only the last 4 MB of the transcript are scanned, so a refresh stays cheap on
# very long sessions; an event older than that falls back to the launch state.
# Known limits: a resumed session shows its last event until the next turn
# writes a corrective one; project/local settings, --settings on the CLI and
# a disabled dynamic-workflows toggle are not consulted.
ultracode=false
if [ "$effort" = "xhigh" ]; then
  uc_event=""
  if [ -n "$transcript_path" ] && [ -s "$transcript_path" ]; then
    uc_event=$(tail -c 4194304 -- "$transcript_path" 2>/dev/null \
      | grep -aE '"ultra_effort_(enter|exit)"|<local-command-stdout>' | jq -R -r '
      (fromjson? // empty) | select(type == "object") |
      def cmd: capture("^<local-command-stdout>(?<s>[^<]*)</local-command-stdout>\\s*$").s;
      def verdict:
        if test("^Set effort level to ultracode") or test("^Set model to .* with `ultracode` effort")
          or test("^CLAUDE_CODE_EFFORT_LEVEL=.* clear it and ultracode takes over") then "on"
        elif test("^Set effort level to ") or test("^Effort level set to ") or test("^Effort set to auto")
          or test("^Cleared effort from settings") or test("^Effort \u0027[^\u0027]*\u0027 exceeds your organization")
          or test("^Set model to .* with `[^`]+` effort") or test("^CLAUDE_CODE_EFFORT_LEVEL=")
          or test("^Not applied: CLAUDE_CODE_EFFORT_LEVEL=")
          or (test("^Not applied: the launch-effort pin") and (test("ultracode needs xhigh") | not)) then "off"
        else empty end;
      if .type == "attachment" then
        (if .attachment.type == "ultra_effort_enter" then "on"
         elif .attachment.type == "ultra_effort_exit" then "off" else empty end)
      elif .type == "system" and .subtype == "local_command" and (.content | type) == "string" then (.content | cmd | verdict)
      elif .type == "user" and (.message.content | type) == "string" then (.message.content | cmd | verdict)
      else empty end' 2>/dev/null | tail -n 1)
  fi
  case "$uc_event" in
    on)  ultracode=true ;;
    off) ultracode=false ;;
    *)   [ "$(jq -r '.ultracode // false' "$CLAUDE_DIR/settings.json" 2>/dev/null)" = "true" ] && ultracode=true ;;
  esac
fi

# ── Project & Branch ──────────────────────────────────────────────────────────
project=$(basename "${cwd//\\//}" 2>/dev/null)

# Claude Code no longer sends .git in stdin (v2.1.x) — read from the repo directly
if [ -z "$git_branch" ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then
  git_branch=$(git -C "$cwd" branch --show-current 2>/dev/null)
  [ -z "$git_branch" ] && git_branch=$(git -C "$cwd" rev-parse --short HEAD 2>/dev/null)
  if [ -n "$git_branch" ] && [ "$git_dirty" != "true" ]; then
    [ -n "$(git -C "$cwd" status --porcelain --untracked-files=no 2>/dev/null | head -1)" ] && git_dirty=true
  fi
fi

# Ahead/behind vs upstream (one cheap git call; skipped if no upstream)
ahead_behind=""
if [ "$SHOW_GIT_AHEAD" = "true" ] && [ -n "$git_branch" ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then
  ab=$(git -C "$cwd" rev-list --left-right --count '@{upstream}...HEAD' 2>/dev/null)
  if [ -n "$ab" ]; then
    behind=${ab%%[	 ]*}
    ahead=${ab##*[	 ]}
    [ "$ahead" -gt 0 ] 2>/dev/null && ahead_behind="${ahead_behind} \033[32m↑${ahead}\033[0m"
    [ "$behind" -gt 0 ] 2>/dev/null && ahead_behind="${ahead_behind} \033[31m↓${behind}\033[0m"
  fi
fi

dirty_mark=""
if [ "$git_dirty" = "true" ]; then
  dirty_mark="\033[31m*\033[0m"
fi

location_str=""
if [ -n "$worktree" ]; then
  location_str=" \033[35m⎇ ${worktree}\033[0m${dirty_mark}${ahead_behind}"
elif [ -n "$git_branch" ]; then
  location_str=" \033[35m(${git_branch})\033[0m${dirty_mark}${ahead_behind}"
fi

# ── Format Duration ───────────────────────────────────────────────────────────
if [ "$duration_ms" -gt 0 ] 2>/dev/null; then
  total_sec=$((duration_ms / 1000))
  hours=$((total_sec / 3600))
  mins=$(( (total_sec % 3600) / 60 ))
  if [ "$hours" -gt 0 ]; then
    duration_str="${hours}h ${mins}m"
  elif [ "$mins" -gt 0 ]; then
    duration_str="${mins}m"
  else
    duration_str="${total_sec}s"
  fi
else
  duration_str="0s"
fi

# ── Format Cost ───────────────────────────────────────────────────────────────
if [ "$cost" != "0" ] && [ -n "$cost" ]; then
  cost_str=$(printf '$%.2f' "$cost")
else
  cost_str='$0.00'
fi

# ── Burn Rate ($/hr) ──────────────────────────────────────────────────────────
# Only meaningful past the first minute; integer-cents math, no bc/awk
burn_str=""
if [ "$SHOW_BURN_RATE" = "true" ] && [ "$duration_ms" -ge 60000 ] 2>/dev/null; then
  cstr=${cost_str#\$}                      # "24.32"
  cfrac=${cstr#*.}00                        # decimals, padded
  cents=$(( ${cstr%%.*} * 100 + 10#${cfrac:0:2} ))
  if [ "$cents" -gt 0 ] 2>/dev/null; then
    rate_cents=$(( cents * 3600000 / duration_ms ))
    burn_str=$(printf ' \033[2m· ~$%d.%02d/hr\033[0m' $((rate_cents / 100)) $((rate_cents % 100)))
  fi
fi

# ── OSC 8 Hyperlink ───────────────────────────────────────────────────────────
# Wraps text in a clickable link; unsupported terminals just show the text.
# Returns *literal* escape sequences so it survives the header's printf '%b'.
osc_link() {
  local url=$1 text=$2
  if [ "$SHOW_LINKS" = "true" ] && [ -n "$url" ]; then
    printf '%s' '\033]8;;'"$url"'\033\\'"$text"'\033]8;;\033\\'
  else
    printf '%s' "$text"
  fi
}

# Session name (opt-in; truncated, since long /rename labels blow up line 1)
session_str=""
if [ "$SHOW_SESSION_NAME" = "true" ] && [ -n "$session_name" ]; then
  sn=$session_name
  [ "${#sn}" -gt 24 ] && sn="${sn:0:23}…"
  session_str=" \033[2m· ${sn}\033[0m"
fi

# ── Color Helpers ─────────────────────────────────────────────────────────────

ctx_color() {
  local pct=$1
  if [ "$pct" -lt "$CONTEXT_WARN_PCT" ]; then
    printf "\033[32m"
  elif [ "$pct" -lt "$CONTEXT_CRIT_PCT" ]; then
    printf "\033[33m"
  else
    printf "\033[31m"
  fi
}

make_bar() {
  local pct=$1 count=${2:-10}
  local filled=$(( pct * count / 100 ))
  [ "$filled" -gt "$count" ] && filled=$count

  local color
  if [ "$pct" -gt 50 ]; then
    color="\033[32m"
  elif [ "$pct" -gt 20 ]; then
    color="\033[33m"
  else
    color="\033[31m"
  fi

  local bar="" i=0
  while [ "$i" -lt "$count" ]; do
    [ "$i" -gt 0 ] && bar="${bar} "   # always spaced for legibility
    if [ "$i" -lt "$filled" ]; then
      bar="${bar}${color}●\033[0m"
    else
      bar="${bar}\033[2m○\033[0m"
    fi
    i=$((i + 1))
  done
  printf '%b' "$bar"
}

# Smart-zone color: fine until 70% of the zone, warn to the edge, red past it.
sz_color() {
  local pct=$1
  if [ "$pct" -lt 70 ]; then
    printf "\033[32m"
  elif [ "$pct" -lt 100 ]; then
    printf "\033[33m"
  else
    printf "\033[31m"
  fi
}

# Context gauge (spaced, like the rate-limit bars). $2 overrides the color so the
# gauge can track the smart zone instead of the window; $3 sets the dot count.
ctx_bar() {
  local pct=$1 c=$2 count=${3:-5}
  [ -n "$c" ] || c=$(ctx_color "$pct")
  local filled=$(( (pct * count + 99) / 100 ))   # round up so any usage shows ≥1 dot
  [ "$filled" -gt "$count" ] && filled=$count
  [ "$filled" -lt 0 ] && filled=0
  local bar="" i=0
  while [ "$i" -lt "$count" ]; do
    [ "$i" -gt 0 ] && bar="${bar} "
    if [ "$i" -lt "$filled" ]; then
      bar="${bar}${c}●\033[0m"
    else
      bar="${bar}\033[2m○\033[0m"
    fi
    i=$((i + 1))
  done
  printf '%b' "$bar"
}

status_dot() {
  local pct=$1
  if [ "$pct" -gt 50 ]; then
    printf "\033[32m●\033[0m"
  elif [ "$pct" -gt 20 ]; then
    printf "\033[33m●\033[0m"
  else
    printf "\033[31m●\033[0m"
  fi
}

# ── Rate Limit Helpers ────────────────────────────────────────────────────────

format_remaining_epoch() {
  local reset_epoch=$1
  # null/empty reset = bucket idle (0% used) — the window hasn't started yet
  if [ -z "$reset_epoch" ] || [ "$reset_epoch" = "" ] || [ "$reset_epoch" = "null" ]; then
    echo "idle"
    return
  fi
  if echo "$reset_epoch" | grep -qE '^[0-9]+\.?[0-9]*$'; then
    reset_epoch=${reset_epoch%%.*}
  else
    local utc_ts=${reset_epoch%%+*}
    utc_ts=${utc_ts%%.*}
    reset_epoch=$(parse_iso_to_epoch "$utc_ts")
  fi
  local now_epoch remaining rd rh rm
  now_epoch=$(date +%s)
  if [ -n "$reset_epoch" ] && [ "$reset_epoch" -gt "$now_epoch" ] 2>/dev/null; then
    remaining=$(( reset_epoch - now_epoch ))
    rd=$((remaining / 86400))
    rh=$(( (remaining % 86400) / 3600 ))
    rm=$(( (remaining % 3600) / 60 ))
    if [ "$rd" -gt 0 ]; then
      echo "Resets in ${rd}d ${rh}h"
    elif [ "$rh" -gt 0 ]; then
      echo "Resets in ${rh}h ${rm}m"
    else
      echo "Resets in ${rm}m"
    fi
  else
    echo "Resetting"
  fi
}

# The smart zone gets its own row above the rate limits: the window % in the
# header says how much room is left, this says how much of it the model still
# reads sharply. Aligned with the rate-limit lines so the three read as one block.
print_smart_line() {
  local pct=$1 tokens=$2 c
  if [ -n "$smart_zone_err" ]; then
    printf "  \033[2m✗ SMART_ZONE_TOKENS='%s' is not a number — Smart row off\033[0m\n" "$smart_zone_err"
    return
  fi
  [ -n "$pct" ] || return
  c=$(sz_color "$pct")
  local zone; zone=$(fmt_tokens "$SMART_ZONE_TOKENS")
  if [ "$RL_COMPACT" -eq 1 ]; then
    # "used" stays even here: without it this row is indistinguishable from the
    # rate-limit rows below, which fill by what's *left* — the opposite sense.
    printf "  \033[2m%-7.7s\033[0m %b %b%s%% used\033[0m\n" \
      "Smart" "$(ctx_bar "$pct" "$c" 5)" "$c" "$pct"
  else
    printf "  \033[2m%-7.7s\033[0m %b%s\033[0m %b  %b%s%% used\033[0m  \033[2m%s/%s zone\033[0m\n" \
      "Smart" "$c" "●" "$(ctx_bar "$pct" "$c" 10)" "$c" "$pct" "$(fmt_tokens "$tokens")" "$zone"
  fi
}

print_limit_line() {
  local label=$1 used_val=$2 reset_val=$3
  # $(( )) would evaluate anything that is not a plain number
  case "$used_val" in ''|*[!0-9-]*) return ;; esac
  local left=$((100 - used_val))
  if [ "$RL_COMPACT" -eq 1 ]; then
    # Very narrow: 5 spaced dots, short reset, no "Resets in" ("left" stays —
    # it's what separates these rows from the Smart row, which fills by usage)
    local rem; rem=$(format_remaining_epoch "$reset_val"); rem=${rem#Resets in }; rem=${rem// /}
    printf "  \033[2m%-7.7s\033[0m %b \033[36m%s%% left\033[0m \033[2m%s\033[0m\n" \
      "$label" "$(make_bar "$left" 5)" "$left" "$rem"
  else
    printf "  \033[2m%-7.7s\033[0m %b %s  \033[36m%s%% left\033[0m  \033[2m%s\033[0m\n" \
      "$label" "$(status_dot "$left")" "$(make_bar "$left")" "$left" "$(format_remaining_epoch "$reset_val")"
  fi
}

# Bucket key → display label (works on bash 3.2 — no ${var^})
pretty_bucket() {
  case "$1" in
    oauth_apps) echo "Apps" ;;
    *) echo "$1" | awk -F_ '{ print toupper(substr($1,1,1)) substr($1,2) }' ;;
  esac
}

fmt_tokens() {
  local t=$1 div unit
  if [ "$t" -ge 1000000000 ] 2>/dev/null; then
    div=1000000000; unit=B
  elif [ "$t" -ge 1000000 ] 2>/dev/null; then
    div=1000000; unit=M
  elif [ "$t" -ge 1000 ] 2>/dev/null; then
    div=1000; unit=K
  else
    printf "%d" "$t"
    return
  fi
  local whole=$((t / div)) dec=$(( (t % div) * 10 / div ))
  if [ "$dec" -eq 0 ]; then
    printf "%d%s" "$whole" "$unit"
  else
    printf "%d.%d%s" "$whole" "$dec" "$unit"
  fi
}

# ── Rate Limits: stdin first, API fallback ────────────────────────────────────

# Try stdin rate_limits first (Claude Code v2.1.6+)
if [ -n "$stdin_5h_used" ] && [ "$stdin_5h_used" != "null" ]; then
  five_hour_used=$(printf '%.0f' "$stdin_5h_used" 2>/dev/null || echo 0)
  five_hour_reset="$stdin_5h_reset"
else
  five_hour_used=""
fi

if [ -n "$stdin_7d_used" ] && [ "$stdin_7d_used" != "null" ]; then
  seven_day_used=$(printf '%.0f' "$stdin_7d_used" 2>/dev/null || echo 0)
  seven_day_reset="$stdin_7d_reset"
else
  seven_day_used=""
fi

# API fallback: model-specific buckets (auto-detected) + Session/Weekly if stdin missing
api_buckets=""; api_error=$cache_err
extra_enabled=""; extra_used_pct=""

if [ "$SHOW_RATE_LIMITS" = "true" ] && [ -z "$cache_err" ]; then
  CACHE_FILE="$CACHE_DIR/usage.json"
  CACHE_TTL=120

  fetch_usage() {
    local TOKEN
    command -v curl >/dev/null 2>&1 || return 0
    TOKEN=$(get_oauth_token)
    if [ -n "$TOKEN" ]; then
      curl -s --max-time 3 "https://api.anthropic.com/api/oauth/usage" \
        -H "Authorization: Bearer $TOKEN" \
        -H "anthropic-beta: oauth-2025-04-20" 2>/dev/null
    fi
  }

  need_refresh=1
  if [ -f "$CACHE_FILE" ]; then
    cache_age=$(( $(date +%s) - $(get_mtime "$CACHE_FILE") ))
    # An error body is cached too (so a 429/401 doesn't re-hit the API on every
    # render), but it retries sooner than good data
    jq -e '.error' "$CACHE_FILE" >/dev/null 2>&1 && CACHE_TTL=60
    if [ "$cache_age" -lt "$CACHE_TTL" ]; then
      need_refresh=0
    fi
  fi

  if [ "$need_refresh" -eq 1 ]; then
    usage_data=$(fetch_usage)
    # Any JSON object counts: plans without a 5h window (Ultra) have no .five_hour
    if [ -n "$usage_data" ] && echo "$usage_data" | jq -e 'type == "object"' >/dev/null 2>&1; then
      # Rename into place so a concurrent render never reads half a file
      echo "$usage_data" > "$CACHE_FILE.tmp.$$" && mv -f "$CACHE_FILE.tmp.$$" "$CACHE_FILE"
    fi
  fi

  if [ -s "$CACHE_FILE" ]; then
    eval "$(jq -r "$JQ_DEFS"'
      "api_5h_used=\(.five_hour.utilization | o | if . != "" then floor else . end | s)",
      "api_5h_reset=\(.five_hour.resets_at // "" | s)",
      "api_7d_used=\(.seven_day.utilization | o | if . != "" then floor else . end | s)",
      "api_7d_reset=\(.seven_day.resets_at // "" | s)",
      "extra_enabled=\(.extra_usage.is_enabled // false | s)",
      "extra_used_pct=\(.extra_usage.utilization | o | if . != "" then floor else . end | s)",
      "api_error=\(if .error then (.error.message // .error.type // "unknown error") else "" end | s)"
    ' "$CACHE_FILE")"

    # Any seven_day_<bucket> with data (Opus/Sonnet/Fable/... — keys change over time).
    # Order by model capability (best first); unknown buckets keep API order after.
    #
    # Two response shapes carry the same thing, so read both:
    #   old — top-level seven_day_<model> objects
    #   new — limits[] entries with kind "weekly_scoped" and scope.model.display_name
    # Accounts on the new shape return every seven_day_<model> as null, so scanning
    # only the top-level keys silently drops the model lines entirely.
    #
    # Names are folded to the capability word when one is recognizable, so a
    # display_name like "Claude Opus 4.5" still prints as "Opus" — the label column
    # is 7 chars wide, and an unfolded name truncates to a useless "Claude ".
    #
    # Folding means duplicates: the same model arriving in both shapes, or two
    # display names folding to one capability word. They collapse to the HIGHEST
    # utilization, never to whichever was seen first — a legacy reading of 88
    # beside a weekly_scoped 100 would otherwise render "12% left" over an
    # exhausted quota, the silent failure the conventions rule out. Ties go to
    # the limits[] reading so the choice is deterministic.
    api_buckets=$(jq -r '
      ["fable","opus","sonnet","haiku"] as $rank
      | ( [ to_entries[]
            | select(.key | startswith("seven_day_"))
            | select((.value | type) == "object" and .value.utilization != null)
            | { name: (.key | sub("^seven_day_"; "")),
                used: (.value.utilization | floor),
                reset: (.value.resets_at // ""),
                src: "legacy" } ]
        + [ (.limits // [])[]
            | select(.kind == "weekly_scoped")
            | select(.percent != null and .scope.model.display_name != null)
            | { name: (.scope.model.display_name | ascii_downcase),
                used: (.percent | floor),
                reset: (.resets_at // ""),
                src: "limits" } ] )
      | map( .name as $n
             | ( [ $rank[] | . as $r | select($n | contains($r)) ][0] ) as $fam
             | .name = ($fam // $n)
             | .rank = (if $fam then ($rank | index($fam)) else 99 end) )
      | group_by(.name) | map(sort_by(.used, .src) | last)
      | sort_by(.rank, .name)
      | .[] | [.name, .used, (.reset | tostring)] | @tsv
    ' "$CACHE_FILE" 2>/dev/null)

    [ -z "$five_hour_used" ] && five_hour_used="$api_5h_used" && five_hour_reset="$api_5h_reset"
    [ -z "$seven_day_used" ] && seven_day_used="$api_7d_used" && seven_day_reset="$api_7d_reset"
  fi
fi

ctx_c=$(ctx_color "$used")

# ── ccusage Token Stats (cached 10 min, background refresh) ──────────────────
has_ccusage=0
cc_error=$cache_err

if [ "$SHOW_CCUSAGE" = "true" ] && [ -z "$cache_err" ]; then
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  CCUSAGE_CACHE="$CACHE_DIR/ccusage.json"
  CCUSAGE_TTL=600

  if [ -f "$CCUSAGE_CACHE" ]; then
    cc_age=$(( $(date +%s) - $(get_mtime "$CCUSAGE_CACHE") ))
    if [ "$cc_age" -ge "$CCUSAGE_TTL" ]; then
      bash "$SCRIPT_DIR/ccusage-cache.sh" &>/dev/null &
    fi
  else
    bash "$SCRIPT_DIR/ccusage-cache.sh" &>/dev/null &
  fi

  if [ -s "$CCUSAGE_CACHE" ]; then
    cc_error=$(jq -r '.error // empty' "$CCUSAGE_CACHE" 2>/dev/null)
  fi

  if [ -s "$CCUSAGE_CACHE" ] && [ -z "$cc_error" ]; then
    eval "$(jq -r "$JQ_DEFS"'
      "today_cost=\(.today.totalCost // 0 | n | s)",
      "today_tokens=\(.today.totalTokens // 0 | n | floor | s)",
      "yest_cost=\(.yesterday.totalCost // 0 | n | s)",
      "yest_tokens=\(.yesterday.totalTokens // 0 | n | floor | s)",
      "m30_cost=\(.last30.totalCost // 0 | n | s)",
      "m30_tokens=\(.last30.totalTokens // 0 | n | floor | s)"
    ' "$CCUSAGE_CACHE")"

    today_cost_str=$(printf '$%.2f' "$today_cost")
    today_tok_str=$(fmt_tokens "$today_tokens")
    yest_cost_str=$(printf '$%.2f' "$yest_cost")
    yest_tok_str=$(fmt_tokens "$yest_tokens")
    m30_cost_str=$(printf '$%.2f' "$m30_cost")
    m30_tok_str=$(fmt_tokens "$m30_tokens")
    has_ccusage=1
  fi
fi

# ══════════════════════════════════════════════════════════════════════════════
# OUTPUT
# ══════════════════════════════════════════════════════════════════════════════
echo ""

# Model badges: fast mode / effort / thinking / output style / agent.
# Each surfaces hidden session state that silently changes Claude's behavior;
# style and agent show only when set (default/absent = no badge = no noise).
model_badges=""
[ "$fast_mode" = "true" ] && model_badges="${model_badges} \033[36m⚡fast\033[0m"
# Ultracode replaces the bare effort badge: it *is* xhigh, plus workflows.
if [ "$ultracode" = "true" ]; then
  model_badges="${model_badges} \033[1;35multracode\033[0m"
elif [ -n "$effort" ]; then
  model_badges="${model_badges} \033[2m${effort}\033[0m"
fi
[ "$thinking" = "true" ] && model_badges="${model_badges} \033[2m✦\033[0m"
[ -n "$output_style" ] && [ "$output_style" != "default" ] && model_badges="${model_badges} \033[35m◑${output_style}\033[0m"
[ -n "$agent_name" ] && model_badges="${model_badges} \033[34m⛭${agent_name}\033[0m"

# Smart zone: only meaningful when the window is bigger than the zone — otherwise
# the window itself is the limit and `ctx %` already says everything.
smart_pct=""
if [ "$SMART_ZONE_TOKENS" -gt 0 ] 2>/dev/null && [ -n "$ctx_tokens" ] &&
   [ "$ctx_size" -gt "$SMART_ZONE_TOKENS" ] 2>/dev/null; then
  smart_pct=$(( ctx_tokens * 100 / SMART_ZONE_TOKENS ))
fi

# Context mini-bar (low usage = good = green) + used/total tokens — wide only
ctx_bar_str=""
if [ "$SHOW_CONTEXT_BAR" = "true" ] && [ "$WIDE" -eq 1 ]; then
  ctx_bar_str=" $(ctx_bar "$used")"
fi
ctx_detail=""
if [ -n "$ctx_tokens" ] && [ "$ctx_size" -gt 0 ] 2>/dev/null && [ "$WIDE" -eq 1 ]; then
  ctx_detail=" \033[2m$(fmt_tokens "$ctx_tokens")/$(fmt_tokens "$ctx_size")\033[0m"
  # Premium long-context pricing marker: only on >200k-window models, where
  # crossing 200k means premium billing (not just "context full" — the
  # compaction warning already covers that on standard 200k models).
  if [ "$exceeds_200k" = "true" ] && [ "$ctx_size" -gt 200000 ] 2>/dev/null; then
    ctx_detail="${ctx_detail} \033[33m⚠️ 200k+\033[0m"
  fi
fi

# PR badge with review state (clickable when a URL is present)
pr_str=""
if [ -n "$pr_number" ]; then
  case "$pr_state" in
    approved)          pr_mark=" \033[32m✓\033[0m" ;;
    changes_requested) pr_mark=" \033[31m✗\033[0m" ;;
    draft)             pr_mark=" \033[2m◌\033[0m" ;;
    *)                 pr_mark=" \033[33m●\033[0m" ;;
  esac
  pr_label=$(osc_link "$pr_url" "PR #${pr_number}")
  pr_str=" \033[2m│\033[0m \033[36m${pr_label}\033[0m${pr_mark}"
fi

# Lines added/removed this session
lines_str=""
if [ "$lines_added" -gt 0 ] 2>/dev/null || [ "$lines_removed" -gt 0 ] 2>/dev/null; then
  lines_str=" \033[32m+${lines_added}\033[0m \033[31m-${lines_removed}\033[0m"
fi

# Burn rate is a wide-only extra; session name drops on the narrowest tier
[ "$WIDE" -ne 1 ] && burn_str=""
[ "$COMPACT" -eq 1 ] && session_str=""

if [ "$COMPACT" -eq 1 ]; then
  # Minimal header for narrow terminals: model | ctx% | project (branch) | cost
  printf "  \033[1;37m%s\033[0m \033[2m│\033[0m %bctx %s%%\033[0m \033[2m│\033[0m \033[33m%s\033[0m%b \033[2m│\033[0m \033[2m%s\033[0m\n" \
    "$model" "$ctx_c" "$used" "$project" "$location_str" "$cost_str"
else
  # Full / medium: extras (bar, tokens, burn) are pre-blanked unless WIDE
  printf "  \033[1;37m%s\033[0m%b \033[2m│\033[0m %bctx %s%%\033[0m%b%b \033[2m│\033[0m \033[33m%s\033[0m%b%b \033[2m│\033[0m \033[2m%s · %s\033[0m%b%b%b\n" \
    "$model" "$model_badges" "$ctx_c" "$used" "$ctx_bar_str" "$ctx_detail" "$project" "$location_str" "$pr_str" "$cost_str" "$duration_str" "$burn_str" "$lines_str" "$session_str"
fi

# Compaction warning
if [ "$used" -ge "$CONTEXT_CRIT_PCT" ]; then
  printf "  \033[1;31m⚠ Context %s%% — compaction imminent\033[0m\n" "$used"
fi

[ -n "$conf_err" ] && printf "  \033[2m✗ statusline.conf: %s\033[0m\n" "$conf_err"

print_smart_line "$smart_pct" "$ctx_tokens"

# Rate limit lines
if [ "$SHOW_RATE_LIMITS" = "true" ]; then
  if [ -z "$five_hour_used" ] && [ -z "$seven_day_used" ] && ! command -v curl >/dev/null 2>&1; then
    printf "  \033[2m✗ rate limits unavailable — curl not found\033[0m\n"
  fi
  print_limit_line "Session" "$five_hour_used" "$five_hour_reset"
  print_limit_line "Weekly"  "$seven_day_used" "$seven_day_reset"
  [ -n "$api_error" ] && printf "  \033[2m✗ usage API: %s\033[0m\n" "$api_error"
  if [ -n "$api_buckets" ]; then
    while IFS=$'\t' read -r bkt_name bkt_used bkt_reset; do
      [ -z "$bkt_name" ] && continue
      print_limit_line "$(pretty_bucket "$bkt_name")" "$bkt_used" "$bkt_reset"
    done <<< "$api_buckets"
  fi
  if [ "$extra_enabled" = "true" ] && [ -n "$extra_used_pct" ]; then
    print_limit_line "Extra" "$extra_used_pct" ""
  fi
fi

# Tool / Agent Activity (from transcript)
if [ "$SHOW_TOOLS" = "true" ] || [ "$SHOW_AGENTS" = "true" ]; then
  if [ -n "$transcript_path" ] && [ -s "$transcript_path" ]; then
    transcript_data=$(tail -500 "$transcript_path" | jq -c -s '
      [.[] |
        if .type == "assistant" and (.message.content | type) == "array" then
          (.message.content)[] | select(.type == "tool_use") |
          {action: "use", id: .id, name: .name, target: (
            if .name == "Read" or .name == "Write" or .name == "Edit" then (.input.file_path // .input.path // "" | gsub("\\\\"; "/") | split("/") | .[-1:] | join(""))
            elif .name == "Glob" or .name == "Grep" then (.input.pattern // "")
            elif .name == "Bash" then (.input.command // "" | .[0:30])
            elif .name == "Agent" then (.input.description // .input.subagent_type // "")
            else ""
            end
          ), subagent_type: (.input.subagent_type // ""), agent_desc: (.input.description // "")}
        elif .type == "user" and (.message.content | type) == "array" then
          (.message.content)[] | select(.type == "tool_result") |
          {action: "result", id: .tool_use_id, is_error: (.is_error // false)}
        else empty
        end
      ] |
      (reduce .[] as $item (
        {tools: {}, agents: {}, completed: {}};
        if $item.action == "use" then
          if $item.name == "Agent" then
            .agents[$item.id] = {type: $item.subagent_type, desc: $item.agent_desc, status: "running"}
          elif $item.name != "TodoWrite" and $item.name != "TaskCreate" and $item.name != "TaskUpdate" then
            .tools[$item.id] = {name: $item.name, target: $item.target, status: "running"}
          else .
          end
        elif $item.action == "result" then
          if .agents[$item.id] then
            .agents[$item.id].status = "done"
          elif .tools[$item.id] then
            .tools[$item.id] as $t |
            .tools[$item.id].status = "done" |
            .completed[$t.name] = ((.completed[$t.name] // 0) + 1)
          else .
          end
        else .
        end
      )) |
      {
        running_tools: [.tools | to_entries[] | select(.value.status == "running") | {name: .value.name, target: .value.target}] | .[-3:],
        completed: .completed,
        running_agents: [.agents | to_entries[] | select(.value.status == "running") | {type: .value.type, desc: .value.desc}] | .[-3:],
        done_agents: [.agents | to_entries[] | select(.value.status != "running")] | length
      }
    ' 2>/dev/null)

    if [ -n "$transcript_data" ] && [ "$transcript_data" != "null" ]; then
      IFS=$'\x1e' read -r running_tools completed_tools running_agents done_agent_count <<< "$(
        jq -r '[
          (.running_tools | if length > 0 then [.[] | "◐ \(.name)" + (if .target != "" then ":\(.target)" else "" end)] | join("  ") else "" end),
          (.completed | to_entries | sort_by(-.value) | if length > 0 then [.[:5][] | "✓ \(.key)×\(.value)"] | join("  ") else "" end),
          (.running_agents | if length > 0 then [.[] | "◐ \(.type)" + (if .desc != "" then " \(.desc)" else "" end)] | join("  ") else "" end),
          (.done_agents | tostring)
        ] | join("\u001e")' <<< "$transcript_data"
      )"

      # Tools line
      if [ "$SHOW_TOOLS" = "true" ]; then
        if [ -n "$running_tools" ] || [ -n "$completed_tools" ]; then
          tool_line="  "
          if [ -n "$running_tools" ]; then
            tool_line="${tool_line}\033[33m${running_tools}\033[0m"
            [ -n "$completed_tools" ] && tool_line="${tool_line}  \033[2m${completed_tools}\033[0m"
          else
            tool_line="${tool_line}\033[2m${completed_tools}\033[0m"
          fi
          printf '%b\n' "$tool_line"
        fi
      fi

      # Agents line
      if [ "$SHOW_AGENTS" = "true" ]; then
        if [ -n "$running_agents" ]; then
          agent_line="  \033[35m${running_agents}\033[0m"
          [ "$done_agent_count" -gt 0 ] 2>/dev/null && agent_line="${agent_line}  \033[2m(${done_agent_count} done)\033[0m"
          printf '%b\n' "$agent_line"
        elif [ "$done_agent_count" -gt 0 ] 2>/dev/null; then
          printf '  \033[2m✓ %s agents done\033[0m\n' "$done_agent_count"
        fi
      fi
    fi
  fi
fi

# Token Usage Stats (ccusage)
if [ "$SHOW_CCUSAGE" = "true" ] && [ -n "$cc_error" ]; then
  printf "  \033[2m✗ ccusage: %s\033[0m\n" "$cc_error"
fi
if [ "$SHOW_CCUSAGE" = "true" ] && [ "$has_ccusage" -eq 1 ]; then
  printf "  \033[2m─────────────────────────────────────────────\033[0m\n"
  printf "  \033[2mToday       \033[0m%20s\033[2m · %s tokens\033[0m\n" "$today_cost_str" "$today_tok_str"
  printf "  \033[2mYesterday   \033[0m%20s\033[2m · %s tokens\033[0m\n" "$yest_cost_str" "$yest_tok_str"
  printf "  \033[2mLast 30 Days\033[0m%20s\033[2m · %s tokens\033[0m\n" "$m30_cost_str" "$m30_tok_str"

  # Daily budget warning
  if [ "$DAILY_BUDGET" -gt 0 ] 2>/dev/null; then
    today_cost_int=${today_cost%%.*}
    [ -z "$today_cost_int" ] && today_cost_int=0
    if [ "$today_cost_int" -ge "$DAILY_BUDGET" ]; then
      printf "  \033[1;31m⚠ Budget: %s / \$%s daily limit exceeded\033[0m\n" "$today_cost_str" "$DAILY_BUDGET"
    fi
  fi
fi

echo ""
