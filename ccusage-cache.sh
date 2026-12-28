#!/bin/bash
# Token cost aggregator for the statusline — pure bash + jq, no Node.js.
#
# Reads Claude Code transcripts (~/.claude/projects/**/*.jsonl) directly and
# prices them per-model. Pricing comes from LiteLLM's public database — the same
# source ccusage uses — fetched with curl and cached for a day; when the fetch is
# unavailable it falls back to a built-in table. Output is cached for 10 minutes
# and written as {"today":..,"yesterday":..,"last30":..} (or {"error":..}) so the
# statusline can render or explain the section.
#
# Dependencies: jq only. curl is used opportunistically to keep prices current —
# without it (or offline) the built-in table is used, so the section still works.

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
    *) stat -c %Y "$1" 2>/dev/null || echo 0 ;;
  esac
}

days_ago() {
  case "$OS_TYPE" in
    Darwin) date -v-"$1"d +%Y-%m-%d ;;
    *) date -d "$1 days ago" +%Y-%m-%d ;;
  esac
}

# Must match config_hash, CACHE_DIR, private_dir and cache_is_private in statusline.sh
config_hash() {
  printf %s "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" \
    | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null || cksum; } | cut -c1-8
}
CACHE_UID=$(id -u 2>/dev/null || echo "$EUID")
CACHE_ROOT="${TMPDIR:-/tmp}/claude-statusline-$CACHE_UID"
CACHE_DIR="$CACHE_ROOT/$(config_hash)"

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

if ! cache_is_private; then
  echo "ccusage-cache.sh: no private cache folder at $CACHE_ROOT" >&2
  exit 1
fi
CACHE_FILE="$CACHE_DIR/ccusage.json"
CACHE_TMP="$CACHE_FILE.tmp.$$"
PRICE_FILE="$CACHE_ROOT/litellm-prices.json"   # same for every profile
LOCK="$CACHE_DIR/ccusage.lock"
CACHE_TTL=600         # 10 minutes for a successful result
ERROR_CACHE_TTL=60    # 1 minute for an error result
PRICE_TTL=86400       # refresh the LiteLLM price table once a day
PROJECTS_DIR="$CLAUDE_DIR/projects"
LITELLM_URL="https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"

write_error() {
  printf '{"error":"%s"}\n' "$1" > "$CACHE_TMP" && mv -f "$CACHE_TMP" "$CACHE_FILE"
  exit 0
}

# Check if cache is fresh. Error results expire faster so that fixing the
# underlying cause recovers on the next refresh instead of showing a stale
# error for the full 10 minutes.
cache_is_fresh() {
  local cache_age ttl=$CACHE_TTL
  [ -f "$CACHE_FILE" ] || return 1
  cache_age=$(( $(date +%s) - $(get_mtime "$CACHE_FILE") ))
  if grep -q '"error"' "$CACHE_FILE" 2>/dev/null; then
    ttl=$ERROR_CACHE_TTL
  fi
  [ "$cache_age" -lt "$ttl" ]
}
cache_is_fresh && exit 0

# ── Single-flight lock ────────────────────────────────────────────────────────
# statusline.sh starts this script on every redraw while the cache is stale, and
# one run can outlast CACHE_TTL on a large history. Only one run per cache may
# aggregate; the rest exit and leave the old cache alone.
#
# The lock is a numbered file, ccusage.lock.N, holding the owner's pid; the
# highest N is the current one. It is held for as long as its owner is running,
# however long that takes, so a slow run is never mistaken for an abandoned one.
# Exiting is what releases it, so a run killed with SIGKILL needs no cleanup:
# its pid is gone (an empty file, from a run killed before it wrote its pid,
# expires after a minute). Taking over means
# creating N+1, which noclobber (O_EXCL) lets exactly one process do, and nobody
# ever deletes or rewrites a lock that another run may hold.
lock_is_held() {
  local pid pids cmd
  pids=$(cat "$1" 2>/dev/null)
  if [ -z "$pids" ]; then
    # Created, pid not written yet — unless the run died right there
    [ $(( $(date +%s) - $(get_mtime "$1") )) -lt 60 ]
    return
  fi
  for pid in $pids; do
    kill -0 "$pid" 2>/dev/null || continue
    # The pid may have been reused by an unrelated process since
    if [ -r "/proc/$pid/cmdline" ]; then
      cmd=$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ')
    else
      cmd=$(ps -ww -p "$pid" -o command= 2>/dev/null) || return 0
    fi
    case "$cmd" in
      *"${0##*/}"*|*"${PRICE_FILE##*/}"*) return 0 ;;
    esac
  done
  return 1
}

latest_lock() {
  local f n max=0
  for f in "$LOCK".*; do
    n=${f##*.}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    [ "$n" -gt "$max" ] && max=$n
  done
  echo "$max"
}

acquire_lock() {
  local last f
  last=$(latest_lock)
  [ "$last" -gt 0 ] && lock_is_held "$LOCK.$last" && return 1
  MY_LOCK="$LOCK.$((last + 1))"
  ( set -C; echo "$$" > "$MY_LOCK" ) 2>/dev/null || return 1
  # If this run was slow, others may have moved past N+1 and cleaned it up
  if [ "$(latest_lock)" -ne $((last + 1)) ]; then
    rm -f "$MY_LOCK"
    return 1
  fi
  for f in "$LOCK".*; do
    [ "${f##*.}" -lt "$last" ] 2>/dev/null && rm -f "$f"
  done
  return 0
}

acquire_lock || exit 0
trap 'rm -f "$CACHE_TMP" "$PRICE_FILE.tmp.$$"' EXIT   # exiting is the release
# $! is the aggregating jq (if it has started): stop it before letting go
trap 'kill $! 2>/dev/null; wait; exit 143' TERM INT HUP
rm -f "$CACHE_FILE".tmp.*   # left by a run killed with SIGKILL
cache_is_fresh && exit 0    # another run finished between the check and the lock

command -v jq >/dev/null 2>&1 || write_error "jq not found"
case "$OS_TYPE" in
  MINGW*|MSYS*|CYGWIN*)
    jq() {
      command jq "$@" | tr -d '\r'
      return "${PIPESTATUS[0]}"
    }
    ;;
esac
[ -d "$PROJECTS_DIR" ] || write_error "no usage data at ~/.claude/projects"

# Refresh the LiteLLM price table (curl) when it's older than a day. On any
# failure keep the previous copy; aggregation falls back to the built-in table
# for models the file doesn't cover.
if command -v curl >/dev/null 2>&1; then
  price_age=$PRICE_TTL
  [ -f "$PRICE_FILE" ] && price_age=$(( $(date +%s) - $(get_mtime "$PRICE_FILE") ))
  if [ "$price_age" -ge "$PRICE_TTL" ]; then
    tmp="$PRICE_FILE.tmp.$$"
    if curl -fsSL --max-time 10 "$LITELLM_URL" -o "$tmp" 2>/dev/null && jq -e . "$tmp" >/dev/null 2>&1; then
      mv -f "$tmp" "$PRICE_FILE"
    else
      rm -f "$tmp"
    fi
  fi
fi
# noclobber: another profile's run may have just put the real table there
[ -f "$PRICE_FILE" ] || ( set -C; echo '{}' > "$PRICE_FILE" ) 2>/dev/null

today=$(date +%Y-%m-%d)
yest=$(days_ago 1)
d30=$(days_ago 30)

# Aggregate token cost per local day across all transcripts, de-duplicating
# repeated API responses (the same message id + request id can reappear in
# resumed sessions). Pricing: LiteLLM per-token rates keyed by the exact model
# id, with a built-in per-family fallback ($/1M ÷ 1e6) for anything LiteLLM lacks.
#
# Runs in the background so a signal is handled at once, not after jq is done.
# `exec` makes $! the jq process itself, not a subshell (or the Windows wrapper
# function) around it.
find "$PROJECTS_DIR" -name '*.jsonl' -type f -mtime -31 -print0 2>/dev/null \
  | xargs -0 cat 2>/dev/null \
  | exec jq -n --slurpfile prices "$PRICE_FILE" \
        --arg today "$today" --arg yest "$yest" --arg d30 "$d30" '
    ($prices[0] // {}) as $ll
    | def fallback_price($m):
        if   ($m|test("haiku"))        then {i:1e-6, o:5e-6,  r:1e-7, w5:1.25e-6, w1:2e-6}
        elif ($m|test("sonnet"))       then {i:3e-6, o:15e-6, r:3e-7, w5:3.75e-6, w1:6e-6}
        elif ($m|test("fable|mythos")) then {i:1e-5, o:5e-5,  r:1e-6, w5:1.25e-5, w1:2e-5}
        else                                {i:5e-6, o:25e-6, r:5e-7, w5:6.25e-6, w1:1e-5} end;
      def price($m):
        $ll[$m] as $p
        | if ($p != null) and ($p.input_cost_per_token != null)
          then { i:  $p.input_cost_per_token,
                 o: ($p.output_cost_per_token // 0),
                 r: ($p.cache_read_input_token_cost // 0),
                 w5:($p.cache_creation_input_token_cost // 0),
                 w1:($p.cache_creation_input_token_cost_above_1hr
                     // (($p.cache_creation_input_token_cost // 0) * 1.6)) }
          else fallback_price($m) end;
      reduce inputs as $l ({seen:{}, days:{}};
        if ($l.type == "assistant") and ($l.message.usage != null)
           and ((($l.message.model // "") | test("<synthetic>")) | not)
        then
          (($l.message.id // "") + "|" + ($l.requestId // "")) as $key
          | if .seen[$key] then .
            else
              .seen[$key] = true
              | ($l.timestamp | sub("\\.[0-9]+Z$";"Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d")) as $date
              | price($l.message.model // "") as $p
              | $l.message.usage as $u
              | ($u.input_tokens // 0) as $in
              | ($u.output_tokens // 0) as $out
              | ($u.cache_read_input_tokens // 0) as $cr
              | ($u.cache_creation.ephemeral_5m_input_tokens
                  // ($u.cache_creation_input_tokens // 0)) as $w5
              | ($u.cache_creation.ephemeral_1h_input_tokens // 0) as $w1
              | ($in*$p.i + $out*$p.o + $cr*$p.r + $w5*$p.w5 + $w1*$p.w1) as $cost
              | ($in + $out + $cr + $w5 + $w1) as $tok
              | .days[$date].cost   = ((.days[$date].cost   // 0) + $cost)
              | .days[$date].tokens = ((.days[$date].tokens // 0) + $tok)
            end
        else . end
      )
      | .days as $d
      | { today:     {totalTokens: ($d[$today].tokens // 0), totalCost: ($d[$today].cost // 0)},
          yesterday: {totalTokens: ($d[$yest].tokens  // 0), totalCost: ($d[$yest].cost  // 0)},
          last30:    {totalTokens: ([$d|to_entries[]|select(.key>=$d30)|.value.tokens]|add // 0),
                      totalCost:   ([$d|to_entries[]|select(.key>=$d30)|.value.cost]|add   // 0)} }
  ' > "$CACHE_TMP" 2>/dev/null &
# If only this script is killed, the jq it leaves behind still holds the lock.
# (SIGKILL in the instant before this line can let one extra run through, once.)
echo "$!" >> "$MY_LOCK"
wait

if [ -s "$CACHE_TMP" ] && jq -e '.today' "$CACHE_TMP" >/dev/null 2>&1; then
  mv -f "$CACHE_TMP" "$CACHE_FILE"
else
  write_error "usage aggregation failed"
fi
