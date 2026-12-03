#!/bin/bash
# Tests for scripts/setup.sh (the plugin's SessionStart hook) and how it treats
# settings.json. Every run uses a throwaway CLAUDE_CONFIG_DIR, never ~/.claude.
#   bash scripts/test-setup.sh                         # tests ./scripts/setup.sh
#   SETUP=/path/to/setup.sh bash scripts/test-setup.sh
#   PAR=24 ROUNDS=20 bash scripts/test-setup.sh        # concurrency knobs
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SETUP=${SETUP:-$REPO_ROOT/scripts/setup.sh}
PAR=${PAR:-24}
ROUNDS=${ROUNDS:-20}
tmp=$(mktemp -d) && [ -n "$tmp" ] && [ -d "$tmp" ] || { echo "mktemp -d failed (TMPDIR=${TMPDIR:-unset}) — aborting"; exit 1; }
trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s%s\n' "$1" "${2:+ — $2}"; }

[ -f "$SETUP" ] || { echo "setup.sh not found at $SETUP"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq is required to run these tests"; exit 1; }

n=0
newdir() { n=$((n + 1)); mkdir -p "$tmp/c$n" && printf '%s' "$tmp/c$n"; }
run()    { CLAUDE_CONFIG_DIR="$1" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SETUP" >/dev/null 2>&1; }
show()   { head -c 120 "$1" | tr '\n' ' '; }
size()   { wc -c < "$1" | tr -d ' '; }
inode()  { ls -i "$1" | awk '{print $1}'; }
leftovers() { ls -A "$1" | grep -v -x -e settings.json -e statusline.conf -e statusline-command.sh -e ccusage-cache.sh; }

# A large settings.json (~56 KB) widens the window a shared temp file leaves open.
big_settings() {  # big_settings <file> <with statusLine: yes|no>
  jq -n --arg sl "$2" '
    (if $sl == "yes" then {statusLine: {type: "command", command: "bash x"}} else {} end)
    + {enabledPlugins: ([range(3000)] | map({key: "p\(.)", value: true}) | from_entries)}' > "$1"
}
intact() { jq -e '(.enabledPlugins | length) == 3000 and .statusLine != null' "$1" >/dev/null 2>&1; }

# concurrent <name> <statusLine present: yes|no>
concurrent() {
  local d r i broke=""
  d=$(newdir); big_settings "$d/settings.json" "$2"
  for r in $(seq 1 "$ROUNDS"); do
    for i in $(seq 1 "$PAR"); do run "$d" & done
    wait
    intact "$d/settings.json" || { broke="round $r: settings.json is $(size "$d/settings.json") bytes"; break; }
  done
  if [ -z "$broke" ] && [ -z "$(leftovers "$d")" ]; then
    ok "$1"
  else
    bad "$1" "${broke:-temp files left behind: $(leftovers "$d" | tr '\n' ' ')}"
  fi
}

concurrent "$PAR parallel starts x $ROUNDS rounds keep settings.json intact" yes
concurrent "$PAR parallel starts adding a missing statusLine keep settings.json intact" no

# An empty settings.json (or one caught mid-write) is left exactly as it is.
for body in '' '{"enabledPlugins": {"a": tr' '[1, 2]' 'null'; do
  d=$(newdir); printf '%s' "$body" > "$d/settings.json"; ino=$(inode "$d/settings.json")
  run "$d"; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(cat "$d/settings.json")" = "$body" ] && [ "$(inode "$d/settings.json")" = "$ino" ] \
     && [ -z "$(leftovers "$d")" ]; then
    ok "settings.json '${body:-<empty>}' is left untouched (exit 0)"
  else
    bad "settings.json '${body:-<empty>}' is left untouched" "rc=$rc now: $(show "$d/settings.json")"
  fi
done

# A missing statusLine is added; every other key is kept.
d=$(newdir); printf '{"enabledPlugins":{"a":true},"nested":{"x":[1,2]}}\n' > "$d/settings.json"
run "$d"
if jq -e --arg c "bash \"$d/statusline-command.sh\"" \
     '.statusLine == {type: "command", command: $c} and .enabledPlugins.a == true and .nested.x == [1,2]' \
     "$d/settings.json" >/dev/null 2>&1 && [ -z "$(leftovers "$d")" ]; then
  ok "missing statusLine is added, other keys kept"
else
  bad "missing statusLine is added" "got: $(show "$d/settings.json")"
fi

# A custom statusLine is kept, and the file is not rewritten at all.
d=$(newdir); printf '{"statusLine":{"type":"command","command":"my-custom-statusline"},"z":1}\n' > "$d/settings.json"
before=$(cat "$d/settings.json"); ino=$(inode "$d/settings.json")
run "$d"
if [ "$(cat "$d/settings.json")" = "$before" ] && [ "$(inode "$d/settings.json")" = "$ino" ]; then
  ok "custom statusLine is kept and settings.json is not rewritten"
else
  bad "custom statusLine is kept" "got: $(show "$d/settings.json")"
fi

# No settings.json yet: one is created.
d=$(newdir); run "$d"
if jq -e '.statusLine.type == "command"' "$d/settings.json" >/dev/null 2>&1; then
  ok "fresh settings.json is created when none exists"
else
  bad "fresh settings.json is created"
fi

# Installed scripts are replaced only when their content differs, and then by a
# rename, so a session already running the old copy never reads a half-written one.
d=$(newdir); run "$d"
touch -t 200001010000 "$d/statusline-command.sh" "$d/ccusage-cache.sh"
touch -t 200001010001 "$tmp/ref"
run "$d"
if [ -z "$(find "$d/statusline-command.sh" "$d/ccusage-cache.sh" -newer "$tmp/ref")" ]; then
  ok "unchanged installed scripts are not copied again"
else
  bad "unchanged installed scripts are not copied again"
fi
printf 'old\n' > "$d/statusline-command.sh"; ino=$(inode "$d/statusline-command.sh")
run "$d"
if cmp -s "$REPO_ROOT/statusline.sh" "$d/statusline-command.sh" && [ "$(inode "$d/statusline-command.sh")" != "$ino" ] \
   && [ -x "$d/statusline-command.sh" ] && [ -z "$(leftovers "$d")" ]; then
  ok "outdated statusline-command.sh is replaced by a rename (executable, no temp left)"
else
  bad "outdated statusline-command.sh is replaced"
fi

# Without jq, setup.sh edits settings.json with node or python; the same rules hold.
for fb in node python3; do
  fb_path=$(command -v "$fb" 2>/dev/null) || { ok "without jq, via $fb (skipped: $fb not installed)"; continue; }
  bin="$tmp/bin_$fb"; mkdir -p "$bin"
  for tool in bash sh uname dirname mkdir cmp cp chmod mv rm cat tr; do
    p=$(command -v "$tool" 2>/dev/null) && ln -sf "$p" "$bin/$tool"
  done
  ln -sf "$fb_path" "$bin/$fb"
  runfb() { PATH="$bin" CLAUDE_CONFIG_DIR="$1" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SETUP" >/dev/null 2>&1; }

  for body in '' '[1, 2]'; do
    d=$(newdir); printf '%s' "$body" > "$d/settings.json"; ino=$(inode "$d/settings.json")
    runfb "$d"; rc=$?
    if [ "$rc" -eq 0 ] && [ "$(cat "$d/settings.json")" = "$body" ] && [ "$(inode "$d/settings.json")" = "$ino" ] \
       && [ -z "$(leftovers "$d")" ]; then
      ok "without jq, via $fb: settings.json '${body:-<empty>}' is left untouched"
    else
      bad "without jq, via $fb: settings.json '${body:-<empty>}' is left untouched" "rc=$rc now: $(show "$d/settings.json")"
    fi
  done

  d=$(newdir); printf '\357\273\277{"z":1}\n' > "$d/settings.json"   # UTF-8 BOM, as some Windows editors write
  runfb "$d"
  if jq -e '.statusLine.type == "command" and .z == 1' "$d/settings.json" >/dev/null 2>&1 && [ -z "$(leftovers "$d")" ]; then
    ok "without jq, via $fb: missing statusLine is added (BOM-prefixed file)"
  else
    bad "without jq, via $fb: missing statusLine is added" "got: $(show "$d/settings.json")"
  fi

  d=$(newdir); big_settings "$d/settings.json" no; broke=""
  for i in $(seq 1 "$PAR"); do runfb "$d" & done
  wait
  intact "$d/settings.json" || broke="settings.json is $(size "$d/settings.json") bytes"
  if [ -z "$broke" ] && [ -z "$(leftovers "$d")" ]; then
    ok "without jq, via $fb: $PAR parallel starts keep settings.json intact"
  else
    bad "without jq, via $fb: $PAR parallel starts keep settings.json intact" "${broke:-temp files left behind}"
  fi
done

echo "---- $pass passed, $fail failed"; [ "$fail" -eq 0 ]
