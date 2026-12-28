#!/bin/bash
# Tests for the caches and statusline.conf: the single-flight lock in
# ccusage-cache.sh, one cache per CLAUDE_CONFIG_DIR, the owner and permissions of
# the cache folder, and values from outside (stdin, API, caches, transcripts,
# config) that are never evaluated. Everything runs on synthetic transcripts in
# a throwaway HOME/TMPDIR/CLAUDE_CONFIG_DIR; curl and security are stubs, so no
# network, keychain or real ~/.claude is touched.
#   bash scripts/test-cache.sh                      # tests this checkout
#   SRC=/path/to/checkout bash scripts/test-cache.sh
#   PAR=20 ROUNDS=5 bash scripts/test-cache.sh      # concurrency knobs
SRC=${SRC:-$(cd "$(dirname "$0")/.." && pwd)}
PAR=${PAR:-20}
ROUNDS=${ROUNDS:-5}
S="$SRC/statusline.sh"
CC="$SRC/ccusage-cache.sh"
real_jq=$(command -v jq) || { echo "jq is required to run these tests"; exit 1; }
tmp=$(mktemp -d) && [ -n "$tmp" ] && [ -d "$tmp" ] || { echo "mktemp -d failed (TMPDIR=${TMPDIR:-unset}) — aborting"; exit 1; }
trap 'touch "$tmp/open"; wait; rm -rf "$tmp"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s%s\n' "$1" "${2:+ — $2}"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }

export HOME="$tmp/home" TMPDIR="$tmp/tmp" COLUMNS=200
export CLAUDE_CONFIG_DIR="$tmp/a"
unset STATUSLINE_CONF TMUX
mkdir -p "$HOME" "$TMPDIR" "$tmp/bin"

# ── Stubs ─────────────────────────────────────────────────────────────────────
# The aggregating jq (the only call with --slurpfile) is counted, then waits for
# $tmp/open, so a test decides how long an aggregation takes.
cat > "$tmp/bin/jq" <<STUB
#!/bin/bash
case " \$* " in *" --slurpfile "*)
  echo \$\$ >> "$tmp/started"
  i=0; while [ ! -e "$tmp/open" ] && [ \$i -lt 600 ]; do sleep 0.05; i=\$((i + 1)); done ;;
esac
exec "$real_jq" "\$@"
STUB
# The usage API answers with the profile that asked; the price fetch fails, so
# costs come from the built-in table.
cat > "$tmp/bin/curl" <<'STUB'
#!/bin/bash
case "$*" in *oauth/usage*) echo x >> "$CLAUDE_CONFIG_DIR/api-calls" ;; *) exit 22 ;; esac
[ -n "$API_BODY" ] && { cat "$API_BODY"; exit; }
case "$CLAUDE_CONFIG_DIR" in */a) u=11 ;; *) u=77 ;; esac
printf '{"seven_day":{"utilization":%s,"resets_at":null}}' "$u"
STUB
cat > "$tmp/bin/security" <<'STUB'
#!/bin/bash
echo '{"claudeAiOauth":{"accessToken":"test-token"}}'
STUB
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

# ── Synthetic transcripts ─────────────────────────────────────────────────────
now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
msg() { printf '{"type":"assistant","timestamp":"%s","requestId":"r%s","message":{"id":"m%s","model":"claude-sonnet-5","usage":{"input_tokens":%s,"output_tokens":0}}}\n' "$now" "$1" "$1" "$2"; }
for p in a b; do
  mkdir -p "$tmp/$p/projects/x"
  echo '{"claudeAiOauth":{"accessToken":"test-token"}}' > "$tmp/$p/.credentials.json"
done
{ msg 1 1000000; msg 1 1000000; msg 2 1000000; } > "$tmp/a/projects/x/s.jsonl"   # $6, one duplicate
msg 3 3000000 > "$tmp/b/projects/x/s.jsonl"                                      # $9

cache()     { find "$TMPDIR" -name ccusage.json | head -1; }
cost()      { "$real_jq" -r '.today.totalCost // .error' "$(cache)" 2>/dev/null; }
started()   { cat "$tmp/started" 2>/dev/null | wc -l | tr -d ' '; }
wait_for()  { local i=0; until eval "$1"; do i=$((i + 1)); [ "$i" -gt 200 ] && return 1; sleep 0.05; done; }
gone()      { ! kill -0 "$1" 2>/dev/null; }
make_stale() { touch -t 202001010000 "$(cache)"; }
leftovers() { find "$TMPDIR" -name '*.tmp*' | wc -l | tr -d ' '; }
# Fresh cache dir holding an old, recognizable result; aggregations block.
reset() {
  touch "$tmp/open"; wait
  rm -rf "$TMPDIR" "$tmp/open" "$tmp/started"; mkdir -p "$TMPDIR"
  touch "$tmp/open"; bash "$CC"; rm -f "$tmp/open" "$tmp/started"
  echo '{"today":{"totalCost":1}}' > "$(cache)"; make_stale
}
start_one() { bash "$CC" & run_pid=$!; wait_for '[ "$(started)" -ge 1 ]'; }
# How many of the given pids are still running
running() { local p n=0; for p in "$@"; do gone "$p" || n=$((n + 1)); done; echo "$n"; }
# Start $PAR runs at once; let the aggregations finish once everyone has decided.
stampede() {
  local i pids=""
  for i in $(seq 1 "$PAR"); do bash "$CC" & pids="$pids $!"; done
  wait_for '[ "$(running '"$pids"')" -le 1 ] || [ "$(started)" -ge '"$PAR"' ]'
  touch "$tmp/open"
  # shellcheck disable=SC2086
  wait $pids
}

# ── Single-flight lock ────────────────────────────────────────────────────────
reset; check "aggregates correctly (duplicate counted once)" 6 "$(touch "$tmp/open"; bash "$CC"; cost)"

reset; stampede
check "$PAR concurrent runs start one aggregation" 1 "$(started)"
check "the one aggregation updates the cache" 6 "$(cost)"

reset; start_one; bash "$CC" & second=$!
if wait_for "gone $second"; then ok "a second run exits while the first is aggregating"; else bad "a second run exits while the first is aggregating"; fi
check "the old cache is left alone meanwhile" 1 "$(cost)"

# A run that has been going for hours is slow, not abandoned.
reset; start_one
find "$TMPDIR" -name '*lock*' -exec touch -t 202001010000 {} +
bash "$CC" & second=$!; wait_for "gone $second"
check "a long-running aggregation is not taken for an abandoned one" 1 "$(started)"

reset; touch "$tmp/open"; bash "$CC"; make_stale; bash "$CC"
check "the lock is released after a normal exit" 2 "$(started)"

reset; mv "$tmp/a/projects" "$tmp/a/hidden"; bash "$CC"
case "$(cost)" in "no usage data"*) ok "an error exit writes the error" ;; *) bad "an error exit writes the error" "$(cost)" ;; esac
mv "$tmp/a/hidden" "$tmp/a/projects"; make_stale; touch "$tmp/open"; bash "$CC"
check "the lock is released after an error exit" 6 "$(cost)"

# A shell started with a signal ignored (INT, when this suite itself runs as a
# background job) cannot trap it, and neither can its children: nothing to test.
for sig in TERM INT HUP; do
  if [ -n "$(bash -c "kill -s $sig \$\$; echo ignored" 2>/dev/null)" ]; then
    echo "SKIP SIG$sig: ignored by the calling shell"
    continue
  fi
  reset
  set -m; start_one; set +m   # job control: background jobs ignore INT otherwise
  jq_pid=$(tail -1 "$tmp/started")
  kill -s "$sig" "$run_pid"
  if wait_for "gone $run_pid && gone $jq_pid"; then
    ok "SIG$sig stops the run and its jq at once"
  else
    bad "SIG$sig stops the run and its jq at once"
  fi
  check "SIG$sig leaves the old cache and no temp files" "1 0" "$(cost) $(leftovers)"
  touch "$tmp/open"; bash "$CC"
  check "the lock is released after SIG$sig" "2 6" "$(started) $(cost)"
done 2>/dev/null

# SIGKILL skips the traps. The jq left behind still counts as the aggregation;
# once it is gone too, exactly one of many simultaneous runs takes over.
reset; start_one; { kill -9 "$run_pid"; wait "$run_pid"; } 2>/dev/null
bash "$CC" & second=$!; wait_for "gone $second"
check "a jq orphaned by SIGKILL still holds the lock" 1 "$(started)"
r=1; got=""
while [ "$r" -le "$ROUNDS" ]; do
  reset; start_one
  { kill -9 "$run_pid" "$(tail -1 "$tmp/started")"; wait "$run_pid"; } 2>/dev/null
  rm -f "$tmp/started"
  stampede; got="$got$(started)/$(cost)/$(leftovers) "
  r=$((r + 1))
done
check "$PAR runs taking over a killed run's lock start one aggregation (x$ROUNDS)" \
  "$(printf '1/6/0 %.0s' $(seq 1 "$ROUNDS"))" "$got"

# The pid in a lock left by SIGKILL can belong to something else by now.
reset; start_one; { kill -9 "$run_pid" "$(tail -1 "$tmp/started")"; wait "$run_pid"; } 2>/dev/null
sleep 30 & other=$!
find "$TMPDIR" -name 'ccusage.lock.*' | while read -r f; do echo "$other" > "$f"; done
touch "$tmp/open"; bash "$CC"
check "a reused pid does not keep the lock" 6 "$(cost)"
{ kill "$other"; wait "$other"; } 2>/dev/null

# A run killed before it wrote its pid leaves an empty lock: held for a minute,
# since its owner may be just about to write, then abandoned.
reset; find "$TMPDIR" -name 'ccusage.lock.*' | while read -r f; do : > "$f"; done
touch "$tmp/open"; bash "$CC"
check "a lock without a pid yet is respected" 1 "$(cost)"
find "$TMPDIR" -name 'ccusage.lock.*' -exec touch -t 202001010000 {} +; bash "$CC"
check "an old lock without a pid is taken over" 6 "$(cost)"

# Readers never see a half-written cache: the file is replaced, not rewritten.
reset; ln "$(cache)" "$tmp/before"; touch "$tmp/open"; bash "$CC"
check "the cache is replaced, not rewritten in place" 1 "$("$real_jq" -r .today.totalCost "$tmp/before")"

# ── Profiles ──────────────────────────────────────────────────────────────────
payload='{"model":{"display_name":"Opus 5"},"cwd":"/","context_window":{"used_percentage":50,"context_window_size":200000},"cost":{"total_cost_usd":0}}'
esc=$(printf '\033')
render() { printf '%s' "$payload" | bash "$S" 2>&1 | sed "s/$esc\[[0-9;]*m//g"; }
field()  { render | grep "$1" | grep -oE "$2" | head -1; }
touch "$tmp/open"; wait; rm -rf "$TMPDIR"; mkdir -p "$TMPDIR"
for p in a b; do CLAUDE_CONFIG_DIR="$tmp/$p" bash "$CC"; done
rm -f "$tmp/started"
# Reading back what ccusage-cache.sh wrote also proves both use the same path.
check "profile a shows its own cost"   '$6.00' "$(CLAUDE_CONFIG_DIR="$tmp/a" field Today '\$[0-9.]+')"
check "profile b shows its own cost"   '$9.00' "$(CLAUDE_CONFIG_DIR="$tmp/b" field Today '\$[0-9.]+')"
check "profile a shows its own limits" '89% left' "$(CLAUDE_CONFIG_DIR="$tmp/a" field Weekly '[0-9]+% left')"
check "profile b shows its own limits" '23% left' "$(CLAUDE_CONFIG_DIR="$tmp/b" field Weekly '[0-9]+% left')"
wait
check "statusline.sh finds the fresh caches (no refresh started)" 0 "$(started)"
check "two profiles, two caches of each kind, one price table" "2 2 1" \
  "$(for f in ccusage.json usage.json litellm-prices.json; do find "$TMPDIR" -name "$f" | wc -l; done | xargs)"

rm -f "$tmp/open"; find "$TMPDIR" -name ccusage.json -exec touch -t 202001010000 {} +
bash "$CC" & CLAUDE_CONFIG_DIR="$tmp/b" bash "$CC" &
if wait_for '[ "$(started)" -eq 2 ]'; then ok "one profile's lock does not block the other"; else bad "one profile's lock does not block the other"; fi
touch "$tmp/open"; wait

# ── id -u fallback ────────────────────────────────────────────────────────────
printf '#!/bin/bash\nexit 1\n' > "$tmp/bin/id"; chmod +x "$tmp/bin/id"
rm -rf "$TMPDIR"; mkdir -p "$TMPDIR"; bash "$CC"; render >/dev/null; wait
check "a failing id -u falls back to \$EUID" "claude-statusline-$EUID" "$(ls "$TMPDIR")"
rm -f "$tmp/bin/id"

# ── Cache folder: owner and permissions ───────────────────────────────────────
root="$TMPDIR/claude-statusline-$(id -u)"
prof="$root/$(printf %s "$CLAUDE_CONFIG_DIR" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-8)"
perms() { ls -ld "$1" | cut -c1-10; }
calls() { cat "$tmp/a/api-calls" 2>/dev/null | wc -l | tr -d ' '; }
# A cache folder at $1 with recognizable values: 42% left, $4242
fill() {
  (umask 077; mkdir -p "$1")
  echo '{"seven_day":{"utilization":58,"resets_at":null}}' > "$1/usage.json"
  echo '{"today":{"totalCost":4242}}' > "$1/ccusage.json"
}
fresh() { wait; rm -rf "$TMPDIR" "$tmp/other" "$tmp/a/api-calls" "$tmp/started"; mkdir -p "$TMPDIR"; }
# Draws twice; the folder in $2 must be neither read nor changed, and the rest
# of the statusline must be there with one hint per section that needs a cache.
refused() {
  local before out
  before=$(cd "$2" && find . | sort; cat "$2"/*.json "$2"/*/*.json 2>/dev/null)
  out=$(render; render); bash "$CC" 2>/dev/null; wait
  check "$1: header and hints only" "2 2 2 0" \
    "$(for p in 'Opus 5' 'usage API: no private cache folder' 'ccusage: no private cache folder' '42% left\|4242'; do printf '%s\n' "$out" | grep -c "$p"; done | xargs)"
  check "$1: left untouched" "$before" "$(cd "$2" && find . | sort; cat "$2"/*.json "$2"/*/*.json 2>/dev/null)"
  check "$1: no request, no aggregation" "0 0" "$(calls) $(started)"
}
# What a redraw shows of the values above
shown() { render | grep -oE '42% left|4242' | xargs; }

fresh; bash "$CC"; render >/dev/null; wait
check "a new cache folder is private" "drwx------ drwx------" "$(perms "$root") $(perms "$prof")"
fresh; fill "$prof"
check "a private folder is used as it is" "42% left 4242" "$(shown)"

fresh; fill "$tmp/other/${prof##*/}"; ln -s "$tmp/other" "$root"
refused "a link instead of the cache folder" "$tmp/other"
fresh; fill "$tmp/other"; (umask 077; mkdir "$root"); ln -s "$tmp/other" "$prof"
refused "a link instead of the profile folder" "$tmp/other"

# As if this user had another id: the folder's owner is then someone else
printf '#!/bin/bash\necho 5151515\n' > "$tmp/bin/id"; chmod +x "$tmp/bin/id"
fresh; fill "$TMPDIR/claude-statusline-5151515/${prof##*/}"
refused "a folder of another owner" "$TMPDIR/claude-statusline-5151515"
rm -f "$tmp/bin/id"

fresh; fill "$prof"; chmod 1777 "$TMPDIR"
check "a shared parent with the sticky bit is fine" "42% left 4242" "$(shown)"
chmod 777 "$TMPDIR"; refused "a shared parent without the sticky bit" "$prof"

fresh; fill "$prof"; chmod 755 "$root" "$prof"
check "a readable folder keeps its caches" "42% left 4242" "$(shown)"
check "a readable folder is closed" "drwx------ drwx------" "$(perms "$root") $(perms "$prof")"
for m in 775 777 1700; do
  for d in "$root" "$prof"; do
    fresh; fill "$prof"; chmod "$m" "$d"
    out=$(shown); wait
    check "mode $m on the $([ "$d" = "$root" ] && echo cache || echo profile) folder: emptied and closed" " drwx------ drwx------" "$out $(perms "$root") $(perms "$prof")"
  done
done

fresh; : > "$tmp/file"
out=$(TMPDIR="$tmp/file" render; TMPDIR="$tmp/file" render); wait
check "no usable temp folder: hints, no request, no aggregation" "2 2 0 0" \
  "$(printf '%s\n' "$out" | grep -c 'usage API: no private') $(printf '%s\n' "$out" | grep -c 'ccusage: no private') $(calls) $(started)"
fresh

# ── Values from outside stay values ───────────────────────────────────────────
# Every field the scripts read, in every shape, one redraw each. A value that got
# evaluated leaves a file named after its source, field and shape.
mkdir -p "$tmp/evald" "$tmp/out"
good_api='{"five_hour":{"utilization":10,"resets_at":null},"seven_day":{"utilization":20,"resets_at":null},"extra_usage":{"is_enabled":true,"utilization":5}}'
good_cc='{"today":{"totalCost":1,"totalTokens":1},"yesterday":{"totalCost":1,"totalTokens":1},"last30":{"totalCost":1,"totalTokens":1}}'
good_in='{"model":{"display_name":"M"},"cwd":"/","context_window":{"used_percentage":50,"context_window_size":1000000},"cost":{"total_cost_usd":1,"total_duration_ms":3600000}}'
good_tx='{"type":"assistant","message":{"content":[{"type":"tool_use","id":"1","name":"Read","input":{"file_path":"f"}},{"type":"tool_use","id":"2","name":"Agent","input":{"description":"d","subagent_type":"t"}}]}}'
# probe <name> <in|api|cc|tx> <jq edit using $v, the value under test> <shape>
probe() {
  local id="$1.$4" v d in="$good_in" api="$good_api" cc="$good_cc" tx="$good_tx"
  local m="$tmp/evald/$id"; d="$tmp/probe/$id"
  case "$4" in
    list)   v="[\"x\",\"touch\",\"$m\"]" ;;
    object) v="{\"a\":[\"x\",\"touch\",\"$m\"]}" ;;
    text)   v="\"';touch $m;'\\n\`touch $m\`\\n\$(touch $m)\\ntouch $m\\n\"" ;;
    index)  v="\"a[\$(touch $m)]\"" ;;
  esac
  edit() { printf '%s' "$1" | "$real_jq" -c --argjson v "$v" "$2"; }
  case "$2" in
    in) in=$(edit "$in" "$3") ;; api) api=$(edit "$api" "$3") ;;
    cc) cc=$(edit "$cc" "$3") ;; tx) tx=$(edit "$tx" "$3") ;;
  esac
  (umask 077; mkdir -p "$d/claude-statusline-$(id -u)/${prof##*/}")
  printf '%s\n' "$api" > "$d/api"; printf '%s\n' "$tx" > "$d/tx"
  printf '%s\n' "$cc" > "$d/claude-statusline-$(id -u)/${prof##*/}/ccusage.json"
  [ "$1" = transcript_path ] || in=$(printf '%s' "$in" | "$real_jq" -c --arg t "$d/tx" '.transcript_path = $t')
  printf '%s' "$in" | API_BODY="$d/api" TMPDIR="$d" bash "$S" > "$tmp/out/$id" 2>/dev/null
}
fresh; n=0
while read -r name src edit; do
  [ -n "$name" ] || continue
  for shape in list object text index; do
    probe "$name" "$src" "$edit" "$shape" &
    n=$((n + 1)); [ $((n % 8)) -eq 0 ] && wait
  done
done <<'FIELDS'
model in .model.display_name=$v
used in .context_window.used_percentage=$v
ctx_size in .context_window.context_window_size=$v
ctx_input in .context_window.current_usage={input_tokens:$v}
ctx_all in .context_window.current_usage={input_tokens:$v,cache_creation_input_tokens:$v,cache_read_input_tokens:$v}
cwd in .cwd=$v
current_dir in .workspace.current_dir=$v
cost in .cost.total_cost_usd=$v
duration in .cost.total_duration_ms=$v
lines_added in .cost.total_lines_added=$v
lines_removed in .cost.total_lines_removed=$v
git_branch in .git.branch=$v
git_dirty in .git.dirty=$v
worktree in .worktree.name=$v
git_worktree in .workspace.git_worktree=$v
fast_mode in .fast_mode=$v
effort in .effort.level=$v
thinking in .thinking.enabled=$v
exceeds_200k in .exceeds_200k_tokens=$v
output_style in .output_style.name=$v
agent_name in .agent.name=$v
pr_number in .pr.number=$v
pr_state in .pr={number:1,review_state:$v}
pr_url in .pr={number:1,url:$v}
session_name in .session_name=$v
transcript_path in .transcript_path=$v
stdin_5h_used in .rate_limits.five_hour.used_percentage=$v
stdin_5h_reset in .rate_limits.five_hour={used_percentage:1,resets_at:$v}
stdin_7d_used in .rate_limits.seven_day.used_percentage=$v
stdin_7d_reset in .rate_limits.seven_day={used_percentage:1,resets_at:$v}
api_5h_used api .five_hour.utilization=$v
api_5h_reset api .five_hour.resets_at=$v
api_7d_used api .seven_day.utilization=$v
api_7d_reset api .seven_day.resets_at=$v
extra_enabled api .extra_usage.is_enabled=$v
extra_used api .extra_usage.utilization=$v
api_error api .error.message=$v
api_error_type api .error.type=$v
bucket_used api .seven_day_opus={utilization:$v}
bucket_reset api .seven_day_opus={utilization:1,resets_at:$v}
bucket_noname api .seven_day_={utilization:1,resets_at:$v}
bucket_key api .["seven_day_x\t\($v|tostring)\t"]={utilization:1}
limit_percent api .limits=[{kind:"weekly_scoped",percent:$v,scope:{model:{display_name:"x"}}}]
limit_name api .limits=[{kind:"weekly_scoped",percent:1,scope:{model:{display_name:"x\t\($v|tostring)\t"}}}]
limit_reset api .limits=[{kind:"weekly_scoped",percent:1,resets_at:$v,scope:{model:{display_name:"x"}}}]
limit_reset_line api .limits=[{kind:"weekly_scoped",percent:1,resets_at:"1\nx\t\($v|tostring)\t",scope:{model:{display_name:"x"}}}]
today_cost cc .today.totalCost=$v
today_tokens cc .today.totalTokens=$v
yest_cost cc .yesterday.totalCost=$v
yest_tokens cc .yesterday.totalTokens=$v
m30_cost cc .last30.totalCost=$v
m30_tokens cc .last30.totalTokens=$v
cc_error cc .error=$v
tool_name tx .message.content[0].name=$v
tool_target tx .message.content[0].input.file_path=$v
agent_desc tx .message.content[1].input.description=$v
agent_type tx .message.content[1].input.subagent_type=$v
FIELDS
wait
check "no outside value is evaluated ($n redraws)" "" "$(cd "$tmp/evald" && ls | xargs)"
check "each of those redraws still has its header" "$n" "$(grep -l 'ctx .*%' "$tmp/out/"* | wc -l | tr -d ' ')"

# The same for the transcripts ccusage-cache.sh adds up
export CLAUDE_CONFIG_DIR="$tmp/c"; mkdir -p "$tmp/c/projects/x"; n=0
for f in .message.model .message.id .requestId .timestamp .message.usage.input_tokens \
         '(.message.usage|(.input_tokens,.output_tokens,.cache_read_input_tokens,.cache_creation_input_tokens))'; do
  for v in "[\"x\",\"touch\",\"$tmp/evald/cc$n\"]" "\"';touch $tmp/evald/cc$n;'\\n\$(touch $tmp/evald/cc$n)\"" "\"a[\$(touch $tmp/evald/cc$n)]\""; do
    fresh; msg 1 1000 | "$real_jq" -c --argjson v "$v" "$f = \$v" > "$tmp/c/projects/x/s.jsonl"
    touch "$tmp/open"; bash "$CC"; render >/dev/null; wait; n=$((n + 1))
  done
done
check "no transcript value is evaluated ($n aggregations)" "" "$(cd "$tmp/evald" && ls | grep '^cc[0-9]' | xargs)"
export CLAUDE_CONFIG_DIR="$tmp/a"; fresh

# ── statusline.conf values ────────────────────────────────────────────────────
export SHOW_RATE_LIMITS=false SHOW_CCUSAGE=false
payload="${payload%\}},\"session_name\":\"my-session\"}"
conf()  { printf '%s\n' "$1" > "$CLAUDE_CONFIG_DIR/statusline.conf"; }
shows() { if render | grep -q "$1"; then echo yes; else echo no; fi; }

conf "SHOW_TOOLS=\$(touch\${IFS}$tmp/ran1)
DAILY_BUDGET=\`touch\${IFS}$tmp/ran2\`
SHOW_LINKS=true;touch\${IFS}$tmp/ran3"
render >/dev/null
check "commands in statusline.conf do not run" "" "$(cd "$tmp" && ls -d ran* 2>/dev/null)"
check "a rejected value is reported" yes "$(shows 'statusline.conf: SHOW_LINKS=.* hidden')"

for v in 'true' '"true"' "'true'" ' true ' 'true   # comment (with; symbols)' "true$(printf '\r')"; do
  conf "SHOW_SESSION_NAME=$v"
  check "SHOW_SESSION_NAME=$(printf %s "$v" | tr -d '\r') turns the name on" "yes no" "$(shows my-session) $(shows statusline.conf)"
done
# What each value did in v1.8.1, when it was still evaluated, it must go on doing:
# only `true` shows a section. These rows also pass with SRC pointing at v1.8.1.
hidden=""; hinted=""
for v in false no off 0 No OFF False FALSE yes on 1 Yes True TRUE '' '"no"' "'off'" 'false;'; do
  conf "SHOW_SESSION_NAME=$v"; export SHOW_SESSION_NAME=true
  [ "$(shows my-session)" = no ] || hidden="$hidden [$v]"
  [ "$(shows statusline.conf)" = no ] || hinted="$hinted [$v]"
  unset SHOW_SESSION_NAME
done
check "same as v1.8.1: every value but true still hides" "" "$hidden"
check "values with a clear meaning give no hint" "" "$hinted"
conf 'SHOW_SESSION_NAME=true;'
check "same as v1.8.1: a trailing semicolon is fine" yes "$(shows my-session)"
conf 'SHOW_SESSION_NAME=maybe'
check "same as v1.8.1: an unknown value hides" no "$(SHOW_SESSION_NAME=true shows my-session)"
check "an unknown value is reported" yes "$(shows "SHOW_SESSION_NAME='maybe' is not true or false")"

budget() { conf "DAILY_BUDGET=$1"; SHOW_CCUSAGE=true shows 'Budget:'; }
rm -rf "$TMPDIR"; mkdir -p "$TMPDIR"; bash "$CC"; got=""   # today: $6
for v in 5 7 +5 -1 05 '"5"' '5;' 5.50 off; do got="$got$v:$(budget "$v") "; done
check "same as v1.8.1: which budgets alert at \$6" \
  '5:yes 7:no +5:yes -1:no 05:yes "5":yes 5;:yes 5.50:no off:no ' "$got"
conf 'DAILY_BUDGET=5.50'
check "a decimal budget, which never worked, is now reported" yes "$(shows "DAILY_BUDGET='5.50' is not a whole number")"
conf 'SMART_ZONE_TOKENS=12k'
check "same as v1.8.1: a bad SMART_ZONE_TOKENS turns the row off with a hint" yes "$(shows "SMART_ZONE_TOKENS='12k' is not a number")"

conf 'SHOW_SESSION_NAME=false'
check "the conf file still wins over the environment" no "$(SHOW_SESSION_NAME=true shows my-session)"
conf 'CONTEXT_CRIT_PCT=50   # Red'
check "integer values apply" "yes no" "$(shows 'compaction imminent') $(shows statusline.conf)"
conf 'CONTEXT_CRIT_PCT=abc'
check "a non-integer keeps the default" "no yes" "$(shows 'compaction imminent') $(shows 'statusline.conf: CONTEXT_CRIT_PCT')"

echo "---- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
