# rex-activitywatch

Native [Rex](https://www.superlogical.com/rex) / [Amber](https://github.com/rawnly/amber) Lua plugin for [ActivityWatch](https://activitywatch.net).

Runs as a single persistent `rex do --all` Lua client over Rex's RPC stream—no subprocess polling storms, event-driven agent status tracking via `rex.on`, and first-class `owner.pid` matching (including Antigravity `agy`, Claude Code, Codex, Gemini, OpenCode, Aider, etc.).

## How It Works

1. **Focused pane (`aw-watcher-rex_<hostname>`):** Every 5 seconds (`AW_REX_POLL`), checks ActivityWatch's own `aw-watcher-window_<hostname>` bucket. If the frontmost app is not `Rex`, nothing is sent. Otherwise it matches the Rex window title (`<title> - <session>`) against local Rex sessions (disambiguating collisions via tab label and focused-pane OSC title), reads the focused pane's foreground process and `cwd` over the persistent Rex RPC stream, and sends a heartbeat.
2. **Agent spaces (`aw-watcher-rex-spaces_<hostname>`):** Subscribes to Rex's live event stream across all local sessions (`terminal.program_status_changed`, `terminal.program_status_removed`, `terminal.process_changed`, `window_closed`, `window_label_changed`, `session_created`) with a 2-second debounce, plus a 30-second periodic sync (`AW_REX_SPACES_POLL`). Tracks every open tab running a coding agent—focused or not—and writes finished stretches whenever state/label/directory changes, when the tab closes, or every 5 minutes (`AW_REX_SEGMENT_SECONDS`) while unchanged.

## Requirements

- macOS with [ActivityWatch](https://activitywatch.net) running (`aw-watcher-window` enabled with Accessibility permission so window titles are populated)
- [Rex](https://www.superlogical.com/rex) (`rex` CLI)
- `curl` (macOS built-in `/usr/bin/curl`)

## Installation

### 1. Add to Amber (`~/.config/rex/init.lua`)

```lua
amber.setup({
  plugins = {
    {
      "iloveitaly/rex-activitywatch",
      path = data_dir .. "/rex/plugins/iloveitaly/rex-activitywatch",
    },
  },
})
```

Reload Rex (`rex config reload`). This registers three command-palette actions:

- `activitywatch_snapshot` — run a one-shot dry-run snapshot of focus + agent spaces (sends nothing)
- `activitywatch_status` — inspect LaunchAgent status, PID, and recent stderr log
- `activitywatch_restart` — restart `dev.mise.rex-activitywatch` via `launchctl kickstart -k`

### 2. Run at Login with `launchd`

With `mise` (`~/.config/mise/conf.d/macos.toml`):

```toml
[bootstrap.macos.launchd.agents.rex-activitywatch]
program = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
args = [
  "do",
  "--all",
  "--autostart=false",
  "{{ config_root }}/.local/share/rex/plugins/iloveitaly/rex-activitywatch/scripts/watcher.lua",
]
run_at_load = true
keep_alive = true
throttle_interval = 30
process_type = "Background"
stdout_path = "/var/tmp/rex_activitywatch_out.log"
stderr_path = "/var/tmp/rex_activitywatch_err.log"
```

Then apply with `mise bootstrap macos launchd-agents apply --yes` (or write an equivalent `~/Library/LaunchAgents/*.plist` and load with `launchctl bootstrap`).

`--autostart=false` ensures the LaunchAgent never spawns Rex Server on its own; `launchd` retries every `ThrottleInterval` until Rex is running.

## Data Logged

Bucket names and event schemas match `aw-watcher-rex` so existing ActivityWatch queries and dashboards work directly.

### 1. Focused Pane — `aw-watcher-rex_<hostname>`

- **Bucket type:** `app.terminal.activity`
- **Client:** `rex-activitywatch`
- **Cadence:** Heartbeat every 5s (`AW_REX_POLL`) while `Rex` is frontmost; merges identical heartbeats within `AW_REX_PULSETIME` (default `7s`). On pane/program/directory switches, carries the prior event up to the switch timestamp; after leaving Rex, starts a fresh event.

| Field | Example | Meaning |
| --- | --- | --- |
| `session` | `"dotfiles"` | Rex session label |
| `window` | `"Window 21ecd006"` | Active tab (window) label in Rex |
| `program` | `"Antigravity"` | Normalized program name (see [Program Classification](#program-classification)) |
| `process` | `"agy"` | Raw foreground process name (`fg.name`) |
| `cwd` | `"/Users/mike/Projects/dotfiles"` | Foreground process working directory |
| `project` | `"dotfiles"` | Basename of nearest `.git` root strictly below `$HOME`, `"~"` for `$HOME`, else `basename(cwd)` |

Example event:

```json
{
  "timestamp": "2026-12-26T20:33:25Z",
  "duration": 42.0,
  "data": {
    "session": "dotfiles",
    "window": "Window 21ecd006",
    "program": "Antigravity",
    "process": "agy",
    "cwd": "/Users/mike/Projects/dotfiles",
    "project": "dotfiles"
  }
}
```

### 2. Agent Spaces — `aw-watcher-rex-spaces_<hostname>`

- **Bucket type:** `app.terminal.agent`
- **Client:** `rex-activitywatch`
- **Cadence:** Plain finished-stretch events written on state/label/directory change, tab close, or every 5 minutes (`AW_REX_SEGMENT_SECONDS`) while unchanged. Captures wall-clock time (not filtered by AFK, since agents run unattended).

| Field | Example | Meaning |
| --- | --- | --- |
| `session` | `"email-assistant"` | Rex session label |
| `window` | `"Window d94b1ca2"` | Tab label |
| `window_id` | `"window:01a29972-..."` | Stable Rex tab ID (persists across tab renames) |
| `agent` | `"antigravity"` | Comma-separated sorted unique agent names in the tab (from OSC 7577 `program_status` or classified agent name) |
| `state` | `"working"` | Busiest agent state across panes in the tab (see [Agent States](#agent-states)) |
| `cwd` | `"/Users/mike/Assistants/networking-assistant"` | Working directory of the first agent pane with a `cwd` |
| `project` | `"networking-assistant"` | Project name derived from `cwd` (same rule as above) |

Example event:

```json
{
  "timestamp": "2026-12-26T20:33:07Z",
  "duration": 180.0,
  "data": {
    "session": "email-assistant",
    "window": "Window d94b1ca2",
    "window_id": "window:01a29972-b9d9-72ed-aa65-e7afd94b1ca2",
    "agent": "antigravity",
    "state": "working",
    "cwd": "/Users/mike/Assistants/networking-assistant",
    "project": "networking-assistant"
  }
}
```

### Program Classification

`program` is resolved in `lua/rex-activitywatch/core.lua` by matching lowercased process name, `argv[0]`, and—when the foreground process is an interpreter (`node`, `bun`, `deno`, `python*`)—the executed script/module name:

| Process / Script | `program` | Tracked as Agent |
| --- | --- | --- |
| `agy` | `Antigravity` | Yes |
| `claude`, `claude.exe` | `Claude` | Yes |
| `codex` | `Codex` | Yes |
| `gemini`, `opencode`, `aider`, `goose`, `copilot`, `amp`, `cursor-agent`, `crush`, `qwen` | `Gemini`, `OpenCode`, `Aider`, `Goose`, `Copilot`, `Amp`, `Cursor`, `Crush`, `Qwen` | Yes |
| `python*`, `ipython*`, `bpython` | `Python` | No |
| `zsh`, `bash`, `fish`, `sh`, `dash`, `ksh`, `tcsh`, `nu`, `xonsh` | `Shell` | No |
| `vim`, `nvim`, `vi` | `Vim` | No |
| Anything else | Raw `fg.name` | Only if it reports Rex `program_status` |

### Agent States

When a tab has multiple agent panes, the tab's `state` is the highest-priority (busiest) pane state in this order:

`working` → `running` → `blocked` → `error` → `idle` → `done` → `exited`

How state is determined per pane:

1. **Exact PID ownership (`record.owner.pid == fg.pid`):** If a Rex `program_status` (OSC 7577) record belongs to the foreground process PID, its reported `effective_app`/`app` and `state` are used directly (handles binary/app name differences such as `agy` → `antigravity`).
2. **App name match:** Otherwise matches `program_status` records against the classified program name (e.g. `claude-code` for `Claude`).
3. **CPU inference:** For known agents in front without a `program_status` report (e.g. Codex, Gemini, Aider), uses `working` if the process and its descendants used at least `AW_REX_BUSY_CPU`% (default `2.5%`) of one core since the previous sample, else `idle`.
4. **Leftover reports:** If a shell or unrelated program is in front while a `program_status` record remains attached to the pane, records `state = "exited"`.

## ActivityWatch Queries

Replace `<hostname>` with your bucket suffix (e.g. `BiancoBook`).

### Focused Time by Project and Program (Excluding AFK)

```text
afk = flood(query_bucket("aw-watcher-afk_<hostname>"));
rex = query_bucket("aw-watcher-rex_<hostname>");
rex = filter_period_intersect(rex, filter_keyvals(afk, "status", ["not-afk"]));
RETURN = sort_by_duration(merge_events_by_keys(rex, ["project", "program"]));
```

Swap `["project", "program"]` for `["session", "program"]`, `["project"]`, or `["cwd"]` as needed.

### Open vs. Working Time per Agent Tab (Wall Clock)

```text
spaces = query_bucket("aw-watcher-rex-spaces_<hostname>");
RETURN = {
  "open": sort_by_duration(merge_events_by_keys(spaces, ["session", "project", "window_id"])),
  "working": sort_by_duration(merge_events_by_keys(filter_keyvals(spaces, "state", ["working"]), ["session", "project", "window_id"]))
};
```

Multiple open agent tabs each accrue their own time, so totals across tabs can exceed wall-clock elapsed time.

## Running Manually & Testing

```sh
# Unit tests (runs inside Rex's Lua 5.1 runtime)
rex do --autostart=false tests/core_test.lua

# One-shot dry run (prints focus + spaces JSON lines, sends nothing)
rex do --all --autostart=false scripts/watcher.lua once=true

# Force-inspect a specific session even when Rex is not frontmost
rex do --all --autostart=false scripts/watcher.lua once=true session=dotfiles

# Continuous dry run
rex do --all --autostart=false scripts/watcher.lua dry_run=true

# Disable background agent spaces tracking
rex do --all --autostart=false scripts/watcher.lua spaces=false
```

## Configuration (Environment Variables)

| Variable | Default | Description |
| --- | --- | --- |
| `AW_SERVER` | `http://localhost:5600` | ActivityWatch server URL |
| `AW_REX_HOSTNAME` | `hostname -s` | Hostname suffix for buckets & `aw-watcher-window` lookup |
| `AW_REX_APP` | `Rex` | App name reported by `aw-watcher-window` |
| `AW_REX_POLL` | `5` | Focus poll interval in seconds |
| `AW_REX_PULSETIME` | `poll + 2` | Focus heartbeat merge pulsetime in seconds |
| `AW_REX_SPACES_POLL` | `30` | Periodic reconciliation interval for agent spaces (seconds) |
| `AW_REX_SEGMENT_SECONDS` | `300` | Max unchanged agent-space stretch before flushing to AW (seconds) |
| `AW_REX_BUSY_CPU` | `2.5` | CPU % threshold for agents without `program_status` |
| `AW_REX_BUCKET` | `aw-watcher-rex_<hostname>` | Focus bucket ID |
| `AW_REX_SPACES_BUCKET` | `aw-watcher-rex-spaces_<hostname>` | Agent spaces bucket ID |

## Limitations

- **Local Rex server only:** Sessions on remote Rex servers (`rex -S HOST`) are not tracked.
- **macOS frontmost focus:** Focused-pane tracking depends on `aw-watcher-window` reporting `Rex` and the macOS window title.
- **Abrupt termination:** Because Lua 5.1 in `rex do` does not intercept `SIGTERM`, up to `AW_REX_SEGMENT_SECONDS` (default 5 minutes) of an unchanged in-progress agent-space stretch can be lost on abrupt daemon stop/reboot.

## License

MIT
