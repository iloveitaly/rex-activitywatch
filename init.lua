-- rex-activitywatch: Native Rex / Amber plugin for ActivityWatch time tracking.
--
-- Registers command-palette actions to inspect and manage the event-driven
-- `rex do --all scripts/watcher.lua` daemon (run via launchd on macOS).

local M = {}

local LAUNCHD_LABEL = "dev.mise.rex-activitywatch"
local DEFAULT_REX_BIN = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

local function resolve_root(ctx, opts)
  if opts and type(opts.path) == "string" and opts.path ~= "" then
    return opts.path
  end
  if ctx and type(ctx.dir) == "string" and ctx.dir ~= "" then
    return ctx.dir
  end
  local src = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
  if src:find("[/\\]") then
    return src:match("^(.*)[/\\][^/\\]+$")
  end
  local data_home = os.getenv("XDG_DATA_HOME") or ((os.getenv("HOME") or "") .. "/.local/share")
  return data_home .. "/rex/plugins/iloveitaly/rex-activitywatch"
end

local function resolve_rex_bin(opts)
  if opts and type(opts.rex_bin) == "string" and opts.rex_bin ~= "" then
    return opts.rex_bin
  end
  local f = io.open(DEFAULT_REX_BIN, "r")
  if f then
    f:close()
    return DEFAULT_REX_BIN
  end
  return "rex"
end

local function launchd_domain()
  local r = rex.exec({ "/usr/bin/id", "-u" }, { timeout = 2 })
  local uid = r and r.ok and r.stdout and r.stdout:match("^(%d+)")
  return uid and ("gui/" .. uid) or nil
end

local function parse_json_lines(stdout)
  local items = {}
  for line in (stdout or ""):gmatch("[^\r\n]+") do
    local ok, decoded = pcall(rex.json.decode, line)
    if ok and type(decoded) == "table" then
      items[#items + 1] = decoded
    end
  end
  return items
end

---@param opts? table
---@param ctx? AmberPluginContext
function M.setup(opts, ctx)
  opts = opts or {}
  local root_dir = resolve_root(ctx, opts)
  local watcher_script = root_dir .. "/scripts/watcher.lua"
  local rex_bin = resolve_rex_bin(opts)
  local label = opts.launchd_label or LAUNCHD_LABEL
  local stderr_log = opts.stderr_log or "/var/tmp/rex_activitywatch_err.log"

  rex.action({
    name = "activitywatch_snapshot",
    title = "ActivityWatch: Snapshot",
    description = "Run rex-activitywatch once and print the focus event and tracked agent spaces (sends nothing)",
    category = "Workflows",
    keywords = "activitywatch aw watcher snapshot rex spaces tracking",
    run = function()
      local r, err = rex.exec(
        { rex_bin, "do", "--all", "--autostart=false", watcher_script, "once=true" },
        { timeout = 10 }
      )
      if not r then
        error("rex-activitywatch: failed to run watcher: " .. tostring(err), 0)
      end
      local items = parse_json_lines(r.stdout)
      return {
        ok = r.ok,
        events = items,
        stderr = (r.stderr and r.stderr ~= "") and r.stderr or nil,
      }
    end,
  })

  rex.action({
    name = "activitywatch_status",
    title = "ActivityWatch: Watcher Status",
    description = "Check the rex-activitywatch LaunchAgent state, recent stderr log, and live snapshot",
    category = "Workflows",
    keywords = "activitywatch aw watcher status launchd health",
    run = function()
      local domain = launchd_domain()
      local service = { label = label, loaded = false, running = false }
      if domain then
        local pr = rex.exec({ "/bin/launchctl", "print", domain .. "/" .. label }, { timeout = 3 })
        if pr and pr.ok and pr.stdout then
          service.loaded = true
          service.state = pr.stdout:match("state = (%S+)")
          service.pid = tonumber(pr.stdout:match("pid = (%d+)"))
          service.running = (service.state == "running") or (service.pid ~= nil)
        end
      end

      local log_tail
      local lf = io.open(stderr_log, "r")
      if lf then
        local content = lf:read("*a") or ""
        lf:close()
        local lines = {}
        for line in content:gmatch("[^\r\n]+") do
          lines[#lines + 1] = line
        end
        local start_i = math.max(1, #lines - 9)
        local tail = {}
        for i = start_i, #lines do
          tail[#tail + 1] = lines[i]
        end
        log_tail = tail
      end

      return {
        watcher_script = watcher_script,
        service = service,
        recent_log = log_tail,
      }
    end,
  })

  rex.action({
    name = "activitywatch_restart",
    title = "ActivityWatch: Restart Watcher",
    description = "Restart the rex-activitywatch LaunchAgent via launchctl kickstart -k",
    category = "Workflows",
    keywords = "activitywatch aw watcher restart launchd kickstart",
    run = function()
      local domain = launchd_domain()
      if not domain then
        error("rex-activitywatch: could not determine macOS user UID", 0)
      end
      local target = domain .. "/" .. label
      local r, err = rex.exec({ "/bin/launchctl", "kickstart", "-k", target }, { timeout = 15 })
      if not r or not r.ok then
        error(
          "rex-activitywatch: launchctl kickstart failed: "
            .. tostring((r and r.stderr ~= "" and r.stderr) or err or (r and r.code)),
          0
        )
      end
      return { restarted = target }
    end,
  })
end

return M
