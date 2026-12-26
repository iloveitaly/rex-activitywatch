# rex-activitywatch

Native [Rex](https://www.superlogical.com/rex) / [Amber](https://github.com/rawnly/amber) Lua plugin for [ActivityWatch](https://activitywatch.net).

Runs as a single persistent `rex do --all` Lua client over Rex's RPC stream—no subprocess polling storms, event-driven agent status tracking via `rex.on`, and first-class Antigravity (`agy`) / `owner.pid` support.

## Buckets

Schema matches `aw-watcher-rex` so existing ActivityWatch queries work directly:

- **`aw-watcher-rex_<hostname>`** (`type: app.terminal.activity`): Focused Rex pane (`session`, `window`, `program`, `process`, `cwd`, `project`) whenever `aw-watcher-window` reports `Rex` as frontmost.
- **`aw-watcher-rex-spaces_<hostname>`** (`type: app.terminal.agent`): Background + foreground agent tabs across all local Rex sessions (`session`, `window`, `window_id`, `agent`, `state`, `cwd`, `project`), updated immediately on `terminal.program_status_changed` / `terminal.process_changed` / window lifecycle events and reconciled every 30s.

## Amber Setup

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

Registers Rex command palette actions:
- `activitywatch_snapshot` — run a one-shot dry-run snapshot of focus + agent spaces
- `activitywatch_status` — inspect LaunchAgent health and recent stderr log
- `activitywatch_restart` — restart `dev.mise.rex-activitywatch` via `launchctl kickstart -k`

## Running & Testing

```sh
# Unit tests (inside Rex's Lua 5.1 runtime)
rex do --autostart=false tests/core_test.lua

# One-shot dry run (prints JSON lines, sends nothing)
rex do --all --autostart=false scripts/watcher.lua once=true

# Continuous dry run
rex do --all --autostart=false scripts/watcher.lua dry_run=true
```

## Configuration (Environment Variables)

| Variable | Default | Description |
| --- | --- | --- |
| `AW_SERVER` | `http://localhost:5600` | ActivityWatch server URL |
| `AW_REX_HOSTNAME` | `hostname -s` | Hostname suffix for buckets & window-watcher lookup |
| `AW_REX_APP` | `Rex` | App name reported by `aw-watcher-window` |
| `AW_REX_POLL` | `5` | Focus poll interval in seconds |
| `AW_REX_PULSETIME` | `poll + 2` | Focus heartbeat merge pulsetime in seconds |
| `AW_REX_SPACES_POLL` | `30` | Periodic reconciliation interval for agent spaces |
| `AW_REX_SEGMENT_SECONDS` | `300` | Max unchanged segment length before flushing to AW |
| `AW_REX_BUSY_CPU` | `2.5` | CPU % threshold for agents without `program_status` |
| `AW_REX_BUCKET` | `aw-watcher-rex_<hostname>` | Focus bucket ID |
| `AW_REX_SPACES_BUCKET` | `aw-watcher-rex-spaces_<hostname>` | Agent spaces bucket ID |
