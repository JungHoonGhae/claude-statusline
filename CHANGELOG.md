# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/), and this project adheres to
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.8.3] — 2026-12-28

Security release. Everyone should update.

### Security
- **On Linux systems that use the shared `/tmp`, another local user could run
  commands with the permissions of the statusline's user.** Both scripts now use
  the cache folder only when it is a real folder of your own that is closed to
  other users (0700).
- **Values from the usage API and from stdin can no longer run as shell code
  either.** Every value read from JSON is now treated as plain text or as a
  number, whatever its type. We found no way for a third party to attack
  through these two paths.

### Changed
- Your own cache folder with looser permissions is closed to other users. If
  others could write to it, it is emptied once, and the costs come back after
  the next refresh.
- When there is no safe cache folder, the usage API and token-cost lines show a
  dim hint and the rest of the statusline renders as usual. Pointing `TMPDIR` to
  a folder of your own brings them back.

### Known limits
- A `TMPDIR` inside a folder that other users can change is not fully protected.
- Not verified on a real Git Bash. There, only links are refused; owner and
  permissions are not checked.

## [1.8.2] — 2026-12-28

### Fixed
- **Token-cost refreshes piled up while the cache was stale.** Every redraw
  started another `ccusage-cache.sh`, and on a large history one run outlasts
  the 10-minute cache, so `jq` processes accumulated. Now one refresh runs per
  cache and the others exit at once, leaving the old numbers up. The lock lasts
  exactly as long as its owner: a slow run keeps it, and one left by a killed
  run is taken over by a single successor. TERM, INT and HUP also stop the
  aggregating `jq` right away. (#14)
- **Profiles no longer share caches.** `usage.json` and `ccusage.json` moved
  into a directory per `CLAUDE_CONFIG_DIR` (named after the same hash as the
  profile's keychain item), so one account's limits and costs never show up
  under another. The LiteLLM price table is still shared. The first refresh
  after updating rebuilds both caches. (#13)
- **`statusline.conf` values are no longer evaluated by the shell.** Plain
  values keep the effect they had: only `true` shows a section, and everything
  else (`false`, `no`, `off`, `0`, but also `yes`, `1` and `TRUE`) hides it.
  Values that make no sense now show a dim hint, including a decimal
  `DAILY_BUDGET`, which never triggered an alert. A trailing `# comment`, as in
  the README example, now works. Values that relied on the shell, such as
  `$((20+10))` or `$VAR`, no longer do. (#13)
- When `id -u` fails, the cache directory uses `$EUID` instead of `0`. (#13)
- Both caches are written to a temp file and renamed into place, so a redraw
  never reads a half-written one.

### Added
- `scripts/test-cache.sh`: tests for the lock, the per-profile caches and
  `statusline.conf` parsing. `scripts/test-statusline.sh` runs it.

## [1.8.1] — 2026-12-03

### Fixed
- **Starting several sessions at once could empty `settings.json`.** Since
  1.8.0 the plugin's `SessionStart` hook (`scripts/setup.sh`) rewrote
  `settings.json` on every session start, even when nothing changed, through a
  single shared `settings.json.tmp`. Two sessions starting in the same moment
  could truncate each other's temp file and rename it into place, leaving
  `settings.json` at 0 bytes. Every later start then renamed another empty
  file onto it, so it never recovered by itself, and Claude Code ran with no
  plugins, hooks, permissions or other settings until the file was restored.
  Now `setup.sh`, in every branch (`jq`, Windows `jq`, `node`, `python`,
  PowerShell):
  - writes `settings.json` only when `statusLine` actually has to change;
  - leaves a `settings.json` that is not a JSON object (empty, corrupt, or
    caught mid-write by another process) untouched, instead of rewriting or
    replacing it;
  - writes through a temp file unique to its own process, checks the result
    is a non-empty JSON object, renames it into place, and removes the temp
    file on any failure.
  `install.sh` and `install-remote.sh` follow the same rules, and stop with an
  error rather than touch a `settings.json` that is not a JSON object.
- `setup.sh` copies `statusline-command.sh` and `ccusage-cache.sh` only when
  their content differs, through a temp file and a rename, instead of
  rewriting them in place on every start while other sessions run them.

**If you ran 1.8.0:** check that `~/.claude/settings.json` (or
`$CLAUDE_CONFIG_DIR/settings.json`) is not empty. If it is, restore it from a
backup (Time Machine, a dotfiles repo, or another copy you keep), then update
the plugin. This release leaves an empty `settings.json` alone rather than
guessing at its contents, so it cannot bring the lost settings back.

### Added
- `scripts/test-setup.sh`: runs `setup.sh` 24 times in parallel for 20 rounds
  against a ~56 KB `settings.json` and checks the file stays intact, plus
  empty/corrupt/non-object `settings.json`, a missing or custom `statusLine`,
  the no-`jq` fallbacks, and the script copies. `scripts/test-statusline.sh`
  runs it.

## [1.8.0] — 2026-12-02

### Added
- **Ultracode badge.** When ultracode is active (`/effort ultracode`, the
  `/model` picker, or `ultracode: true` in `settings.json`) the header shows a
  bold `ultracode` badge in place of the bare `xhigh` effort badge. Claude Code
  reports `xhigh` on stdin either way, so the state is read from the last 4 MB
  of the transcript (the `ultra_effort_enter`/`exit` events and the `/effort` +
  `/model` command output), falling back to the launch state in `settings.json`.
  (Thanks to @notbucki, #10.)
- **Automated verification scripts** (`scripts/test-statusline.sh` and
  `scripts/test-ultracode-badge.sh`) covering manifest/hook checks, plugin setup,
  locale handling, model-scoped limits, Windows CRLF/path handling, and ultracode
  detection.

### Fixed
- **Windows PowerShell plugin visibility (#4, #12).**
  - Quoted `${CLAUDE_PLUGIN_ROOT}` in `hooks/hooks.json` so Windows backslashes
    and spaces in user paths no longer break the `SessionStart` setup hook.
  - `scripts/setup.sh` no longer silently skips registering `statusLine` in an
    existing `settings.json` when `jq` is absent (falling back to `node`,
    `python3`/`python`, or `powershell.exe`/`pwsh`), emits a Windows-safe quoted
    forward-slash command (`bash "C:/Users/.../.claude/statusline-command.sh"`),
    and upgrades the legacy `bash ~/.claude/statusline-command.sh` entry on
    Windows.
  - Native Windows `jq.exe` CRLF output (`\r\n`) is now stripped in
    `statusline.sh` and `ccusage-cache.sh` while preserving `jq`'s exit code,
    and Windows backslash paths are normalized for `cwd` and transcript file
    targets.
- **Model-scoped weekly limits from `limits[]` (#5, #6).** Read both legacy
  top-level `seven_day_<model>` keys and newer `limits[]` entries with
  `kind: "weekly_scoped"`, folding display names (e.g. `Claude Opus 4.5` →
  `Opus`) and deduplicating to the highest utilization so exhausted quotas are
  never silently hidden. (Thanks to @notbucki.)
- **Comma-decimal locales (#7, #8).** Pin `LC_NUMERIC=C` (demoting `LC_ALL` to
  `LC_CTYPE` first) so locales such as `de_DE.UTF-8` and `fr_FR.UTF-8` parse
  costs, burn rate, and rate-limit percentages cleanly while keeping UTF-8
  multi-byte character slicing for session names. (Thanks to @notbucki.)
- **Premium long-context marker width (#11).** The marker now reads `⚠️ 200k+`:
  U+26A0 is drawn two cells wide by most terminal fonts but counted as one cell
  (wcwidth 1), so the sign overlapped the `2` — and a space alone still lets the
  next cell clip the glyph under a multiplexer such as tmux. The variation
  selector U+FE0F declares the emoji width so the cell count matches the glyph;
  the space keeps it legible. (Thanks to @notbucki.)

## [1.7.1] — 2026-10-31

### Changed
- **Plans without a 5-hour window (Ultra) no longer break the usage API cache.**
  The fallback cached a response only if it carried `five_hour`, so once that
  bucket is gone the Weekly / per-model / Extra rows went stale and every render
  re-hit the API. Any JSON object is cached now; the `Session` row is simply
  omitted when neither stdin nor the API reports a 5-hour bucket.
- **Keychain lookup follows Claude Code's new item name.** Recent Claude Code
  stores the OAuth token under `Claude Code-credentials-<sha256(config dir)[:8]>`;
  the bare name is still tried second, so older logins keep working.

### Fixed
- A usage API error (`429`, `401`, …) now prints a dim `✗ usage API: <message>`
  row instead of blanking the per-model buckets, and is cached for 60s so an
  erroring API isn't called on every render.

## [1.7.0] — 2026-07-28

### Added
- **Smart zone row.** A `Smart` line above the rate limits shows how much of the
  *smart zone* — the ~120k-token span a model still reasons sharply over, far
  below a 1M advertised window — the session has used. The header keeps saying
  how full the window is; this says how much of it the model reads well. Sized
  via `SMART_ZONE_TOKENS` (`0` hides the row), green below 70% of the zone,
  yellow to the edge, red past it.

### Changed
- The rate-limit rows keep the word `left` on the narrowest tier, so they can't
  be mistaken for the `Smart` row above them, which fills by what's *used*.

### Fixed
- A non-numeric `SMART_ZONE_TOKENS` now prints a dim hint instead of dropping
  the row without a word.
## [1.6.0] — 2026-07-13

### Changed
- **Token cost tracking no longer needs Node.js.** The Today / Yesterday /
  Last 30 Days section previously shelled out to `npx ccusage@latest`, so the
  cost line silently disappeared on machines without Node.js. It now reads
  Claude Code's local transcripts directly and prices them in pure bash + jq —
  the plugin works fully on install with only `jq` (already a dependency).
  - Per-model rates come from [LiteLLM's pricing database](https://github.com/BerriAI/litellm)
    (the same source ccusage uses), fetched once a day via `curl` and cached.
    Offline or without `curl`, a built-in price table keeps the section working.
  - Output matches `ccusage` exactly (validated token-for-token and cent-for-cent
    on Opus/Sonnet/Haiku), and refreshes in ~0.6s instead of ~5s.
  - Covers all current model families including Opus 4.x, Sonnet 5/4.6, Haiku 4.5,
    and Fable/Mythos 5.

### Fixed
- **Errored ccusage cache no longer sticks for 10 minutes.** A failure (e.g.
  `npx not found` before Node is installed) was cached under the same 10-minute
  TTL as a success, so the statusline kept showing the stale error long after
  the cause was fixed. Error results now expire after 1 minute, so installing
  Node — or otherwise resolving the cause — recovers on the next refresh.

## [1.5.0] — 2026-07-09

### Added
- **Premium long-context marker.** On >200k-window models (e.g. the 1M-context
  Opus), the header shows `⚠200k+` next to the token count once
  `exceeds_200k_tokens` trips — the point where tokens bill at the premium
  long-context rate. Suppressed on standard 200k models, where the existing
  compaction warning already covers "context full".
- **Output-style badge.** A `◑<name>` badge surfaces the active output style
  when it is anything other than `default`, so a behavior-changing style is
  never silently in effect.
- **Agent badge.** A `⛭<name>` badge shows the active agent during `--agent`
  sessions.
- Korean translation of the README ([README.ko.md](README.ko.md)), with
  English ↔ 한국어 language links at the top of both files.

## [1.4.2] — 2026-06-15

### Fixed
- Rate-limit gauges no longer pack their dots together on medium-width terminals.
  The rate-limit lines now compact at their own threshold (~64 cols) instead of
  sharing the header's (~100), and the tight form uses 5 spaced dots — so the
  dots stay legible and evenly spaced at every width.

## [1.4.1] — 2026-06-15

### Added
- **Responsive layout** — three tiers sized to the terminal width via `$COLUMNS`:
  full (≥132 cols) with context bar, token detail, and burn rate; medium (≥100)
  standard header; compact (<100) minimal header plus tightened rate-limit lines.
- `idle` label on unused rate-limit buckets (0% utilization, `resets_at: null`)
  instead of a blank that read as missing data.

### Changed
- Context gauge is now a lighter 5-dot spaced bar (was 10 packed dots).
- Session name in the header is opt-in (`SHOW_SESSION_NAME`, default off).

### Fixed
- `marketplace.json` version was pinned at `1.0.0`, so `/plugin update` never
  saw a newer release — kept in sync with `plugin.json` now.
- Screenshot shows only buckets that really render (Session/Weekly/Sonnet); the
  fictional Fable/Opus lines and the Opus-only `⚡fast` badge were removed.

## [1.4.0] — 2026-06-11

### Added
- Header extras, each toggleable (conf file or env var, conf wins):
  - `SHOW_CONTEXT_BAR` — mini gauge next to ctx %.
  - `SHOW_BURN_RATE` — ~$/hr spend rate (cost ÷ session duration).
  - `SHOW_GIT_AHEAD` — ↑ahead ↓behind vs upstream branch.
  - `SHOW_LINKS` — clickable PR link via OSC 8 (auto-off inside tmux).

## [1.3.0] — 2026-06-11

### Added
- Installers (`install.sh`, `install-remote.sh`) auto-install `jq`/`curl` via the
  detected package manager (brew / apt / dnf / yum / pacman / apk).
- Per-model rate buckets are ordered by capability (Fable > Opus > Sonnet > Haiku),
  with unknown buckets sorted after.
- `scripts/screenshot.sh` — reusable README screenshot generator that renders the
  statusline inside a mock Claude Code UI.

### Fixed
- Every previously-silent failure now surfaces a dim hint (missing `jq`, missing
  `curl`, `npx`/ccusage errors) instead of a blank section.
- Caches moved from shared `/tmp` files to a per-user directory (multi-user
  collision and data-leak fix).

## [1.2.2] — 2026-06-11

### Fixed
- Show a visible `jq not found` hint instead of going silently blank — common in
  Docker containers after a restart drops the in-container `jq`.

## [1.2.1] — 2026-06-11

### Fixed
- ccusage section broke under ccusage v18 (removed `--days`, renamed
  `.daily[].date` → `.period`, optional per-agent rows). The cache script now
  handles both the old and new schemas.

## [1.2.0] — 2026-06-11

### Added
- Auto-detect per-model weekly rate buckets from the OAuth usage API, so new
  models appear without a script update; `null` buckets are hidden, and an
  `Extra` gauge shows when extra-usage credits are enabled.

## [1.1.0] — 2026-06-11

### Added
- Support for the v2.1.x statusline stdin schema: model badges (⚡ fast mode,
  effort level, ✦ thinking), context token detail (e.g. `143.5K/1M`), PR badge
  with review state, and session lines +/-.

### Fixed
- stdin no longer carries `.git`, so branch and dirty state are read from the
  `git` CLI directly (the branch display had silently stopped working).

## [1.0.0]

### Added
- Initial release: pure-bash Claude Code statusline with context %, rate limits,
  tool/agent activity, and daily/monthly token costs. Plugin marketplace support,
  one-liner installer, and Windows (Git Bash / MSYS2 / WSL) support.

[1.8.3]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.8.2...v1.8.3
[1.8.2]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.8.0...v1.8.2
[1.8.1]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.7.1...v1.8.0
[1.7.1]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.4.2...v1.5.0
[1.4.2]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/JungHoonGhae/claude-statusline/releases/tag/v1.4.1
[1.4.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.2.2...v1.3.0
[1.2.2]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.2.0...v1.2.2
[1.2.1]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/JungHoonGhae/claude-statusline/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/JungHoonGhae/claude-statusline/releases/tag/v1.0.0
