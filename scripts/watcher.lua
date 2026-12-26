-- rex-activitywatch daemon & snapshot script.
-- Run as:
--   rex do --all --autostart=false scripts/watcher.lua
--   rex do --all --autostart=false scripts/watcher.lua once=true
--   rex do --all --autostart=false scripts/watcher.lua dry_run=true
--   rex do --all --autostart=false scripts/watcher.lua spaces=false

local script_src = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
local root_dir = script_src:match("^(.*)[/\\]scripts[/\\][^/\\]+$")
if not root_dir then
  local data_home = os.getenv("XDG_DATA_HOME") or ((os.getenv("HOME") or "") .. "/.local/share")
  root_dir = data_home .. "/rex/plugins/iloveitaly/rex-activitywatch"
end

package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local core = require("rex-activitywatch.core")
local aw_mod = require("rex-activitywatch.aw")

local function env_number(name, fallback)
  local raw = os.getenv(name)
  if not raw or raw == "" then
    return fallback
  end
  local n = tonumber(raw)
  if not n or n <= 0 then
    error(string.format("%s must be a positive number, got %q", name, raw), 0)
  end
  return n
end

local function detect_hostname()
  local explicit = os.getenv("AW_REX_HOSTNAME")
  if explicit and explicit ~= "" then
    return explicit
  end
  local r = rex.exec({ "/bin/hostname", "-s" }, { timeout = 2 })
  if r and r.ok and r.stdout then
    local h = r.stdout:match("^%s*(.-)%s*$")
    if h and h ~= "" then
      return h
    end
  end
  return "localhost"
end

local args = rex.args or {}
local once = args.once == true or args.once == "true"
local dry_run = once or args.dry_run == true or args.dry_run == "true"
local force_session = type(args.session) == "string" and args.session ~= "" and args.session or nil
local with_spaces = (args.spaces ~= false and args.spaces ~= "false") and not force_session

local poll_s = env_number("AW_REX_POLL", 5)
local pulsetime_s = env_number("AW_REX_PULSETIME", poll_s + 2)
local spaces_poll_s = env_number("AW_REX_SPACES_POLL", 30)
local segment_s = env_number("AW_REX_SEGMENT_SECONDS", 300)
local busy_cpu_pct = env_number("AW_REX_BUSY_CPU", 2.5)
local rex_app = os.getenv("AW_REX_APP") or "Rex"
local hostname = detect_hostname()
local home_dir = os.getenv("HOME") or ""

local focus_bucket = os.getenv("AW_REX_BUCKET") or ("aw-watcher-rex_" .. hostname)
local spaces_bucket = os.getenv("AW_REX_SPACES_BUCKET") or ("aw-watcher-rex-spaces_" .. hostname)
local FOCUS_TYPE = "app.terminal.activity"
local SPACES_TYPE = "app.terminal.agent"

local aw = aw_mod.new({
  core = core,
  server = os.getenv("AW_SERVER") or "http://localhost:5600",
  hostname = hostname,
  timeout = 5,
  client = "rex-activitywatch",
})

local function log_err(msg)
  io.stderr:write("rex-activitywatch: " .. tostring(msg) .. "\n")
  io.stderr:flush()
end

local function make_noter()
  local last = ""
  return function(msg)
    msg = msg or ""
    if msg ~= "" and msg ~= last then
      log_err(msg)
    end
    last = msg
  end
end

-- Attach and return the session's current view (attach is idempotent and returns view).
local attached = {}
local function get_session_view(session_id)
  if attached[session_id] then
    local v, err = rex.call("session.view", { session_id = session_id })
    if v then
      return v, nil
    end
    attached[session_id] = nil
  end
  local att, err = rex.session.attach({ session_id = session_id })
  if not att or not att.view then
    return nil, err or "attach returned no view"
  end
  attached[session_id] = true
  return att.view, nil
end

local function find_active_window(view)
  if type(view) ~= "table" or type(view.windows) ~= "table" then
    return nil
  end
  for _, w in ipairs(view.windows) do
    if w.window_id == view.active_window_id then
      return w
    end
  end
  return nil
end

local function read_process_table()
  local r, err = rex.exec({ "/bin/ps", "-A", "-o", "pid=,ppid=,time=,command=" }, { timeout = 5 })
  if not r or not r.ok then
    return nil, nil, "ps failed: " .. tostring(err or (r and r.stderr) or "unknown")
  end
  local proc_table, kids = core.parse_ps(r.stdout)
  return proc_table, kids, nil
end

local function read_pid_command(pid)
  if not pid then
    return nil
  end
  local r = rex.exec({ "/bin/ps", "-p", tostring(pid), "-o", "command=" }, { timeout = 2 })
  if r and r.ok and r.stdout then
    return r.stdout:match("^%s*(.-)%s*$")
  end
  return nil
end

-- Focused-pane poll: inspects aw-watcher-window and resolves active Rex session/pane.
local function poll_focus(now_s)
  local win
  if not force_session then
    local wdata, werr = aw.front_window(now_s, poll_s)
    if werr then
      return nil, nil, werr
    end
    win = wdata
    if not win or win.app ~= rex_app then
      return nil, "frontmost app is " .. tostring(win and win.app or "unknown"), nil
    end
  end

  local list, lerr = rex.call("session.list")
  if not list or type(list.sessions) ~= "table" then
    return nil, nil, "session.list failed: " .. tostring(lerr)
  end
  local sessions = list.sessions

  local session, window
  if force_session then
    for _, s in ipairs(sessions) do
      if s.label == force_session or s.session_id == force_session then
        session = s
        break
      end
    end
    if not session then
      return nil, "no session " .. force_session, nil
    end
    local view, verr = get_session_view(session.session_id)
    if not view then
      return nil, nil, "session.view failed: " .. tostring(verr)
    end
    window = find_active_window(view)
  else
    local candidates = core.sessions_from_title(win.title, sessions)
    if #candidates == 0 then
      return nil, "Rex window title matches no local session: " .. tostring(win.title or ""), nil
    end

    local seen = {}
    for _, c in ipairs(candidates) do
      local view = get_session_view(c.session.session_id)
      if view then
        local w = find_active_window(view)
        seen[#seen + 1] = { session = c.session, window = w, wanted = c.window }
      end
    end
    if #seen == 0 then
      return nil, "could not inspect candidate sessions", nil
    end

    local pick = seen
    if #seen > 1 then
      -- First try matching explicit window label.
      local by_label = {}
      for _, c in ipairs(seen) do
        if c.window and c.window.label == c.wanted then
          by_label[#by_label + 1] = c
        end
      end
      if #by_label == 1 then
        pick = by_label
      else
        -- Fall back to matching the focused pane's OSC terminal title.
        local by_title = {}
        for _, c in ipairs(seen) do
          if c.window and c.window.focused_block_id then
            local t = rex.call("block.method", {
              session_id = c.session.session_id,
              block_id = c.window.focused_block_id,
              method = "title",
            })
            if t and type(t.title) == "string" and t.title ~= "" then
              if t.title == c.wanted or c.wanted:find(t.title, 1, true) then
                by_title[#by_title + 1] = c
              end
            end
          end
        end
        if #by_title == 1 then
          pick = by_title
        else
          return nil, "Rex window title fits several sessions", nil
        end
      end
    end
    session = pick[1].session
    window = pick[1].window
  end

  if not window or not window.focused_block_id then
    return nil, "no focused pane", nil
  end

  local proc, perr = rex.call("block.method", {
    session_id = session.session_id,
    block_id = window.focused_block_id,
    method = "process",
  })
  if not proc then
    return nil, nil, "block.method process failed: " .. tostring(perr)
  end
  local fg = proc.foreground or proc.child
  if not fg then
    return nil, "focused pane runs no process", nil
  end

  local script
  if core.is_interpreter(fg.name) or core.is_interpreter(fg.argv0) then
    local cmd = read_pid_command(fg.pid)
    if cmd then
      script = core.script_word(cmd, fg.argv0)
    end
  end

  local cwd = fg.cwd or ""
  return {
    session = session.label,
    window = window.label or "",
    program = core.classify(fg.name, fg.argv0, script),
    process = fg.name or "",
    cwd = cwd,
    project = core.project(cwd, home_dir),
  },
    nil,
    nil
end

-- Agent spaces scan across all local sessions over the single persistent RPC stream.
local cpu_before = {}
local cpu_before_at = 0

local function scan_spaces(now_s)
  local list, lerr = rex.call("session.list")
  if not list or type(list.sessions) ~= "table" then
    return nil, "session.list failed: " .. tostring(lerr)
  end

  local current = {}
  local unsure = {}
  local tabs = {}
  local need_ps = false

  for _, s in ipairs(list.sessions) do
    local view = get_session_view(s.session_id)
    if not view then
      unsure[s.session_id] = true
    else
      for _, w in ipairs(view.windows or {}) do
        local panes = {}
        local win_ok = true
        for _, l in ipairs(w.layers or {}) do
          for _, b in ipairs(l.blocks or {}) do
            if b.creator_name == "com.superlogical.terminal" then
              local st = rex.call("block.method", {
                session_id = s.session_id,
                block_id = b.block_id,
                method = "program_status",
              })
              local proc = rex.call("block.method", {
                session_id = s.session_id,
                block_id = b.block_id,
                method = "process",
              })
              if not proc then
                win_ok = false
              else
                local fg = proc.foreground or proc.child
                local records = st and st.records or nil
                local interp = fg and (core.is_interpreter(fg.name) or core.is_interpreter(fg.argv0)) or false
                if interp then
                  need_ps = true
                else
                  -- Check if this is a known agent without its own program_status report (needs CPU sampling).
                  local prog = fg and core.classify(fg.name, fg.argv0) or ""
                  if core.AGENTS[prog] then
                    local has_status = false
                    if type(records) == "table" then
                      for _, r in ipairs(records) do
                        local app = (r.effective_app and r.effective_app ~= "" and r.effective_app) or r.app or ""
                        if app ~= "" then
                          if (type(r.owner) == "table" and fg and r.owner.pid == fg.pid) or app:lower():sub(1, #prog) == prog:lower() then
                            has_status = true
                            break
                          end
                        end
                      end
                    end
                    if not has_status then
                      need_ps = true
                    end
                  end
                end
                panes[#panes + 1] = {
                  records = records,
                  fg = fg,
                  cwd = (fg and fg.cwd) or "",
                  interp = interp,
                }
              end
            end
          end
        end
        if win_ok then
          tabs[#tabs + 1] = { s = s, w = w, panes = panes }
        else
          unsure[w.window_id] = true
        end
      end
    end
  end

  local proc_table, kids
  if need_ps then
    local perr
    proc_table, kids, perr = read_process_table()
    if perr then
      return nil, perr
    end
  end

  for _, tab in ipairs(tabs) do
    local agent_panes = {}
    for _, p in ipairs(tab.panes) do
      local pid = p.fg and p.fg.pid or nil
      local script
      if p.interp and proc_table and pid and proc_table[pid] then
        script = core.script_word(proc_table[pid].command, p.fg.argv0)
      end
      local program = core.classify(p.fg and p.fg.name, p.fg and p.fg.argv0, script)
      local busy = false
      if core.AGENTS[program] and pid and proc_table then
        busy = core.busy_since(proc_table, kids, pid, now_s, cpu_before, cpu_before_at, busy_cpu_pct)
      end
      local a = core.pane_agent(p.records, program, busy, pid)
      if a then
        agent_panes[#agent_panes + 1] = { agent = a.agent, state = a.state, cwd = p.cwd }
      end
    end

    local state = core.space_state(agent_panes)
    if state then
      local cwd = ""
      for _, ap in ipairs(agent_panes) do
        if ap.cwd and ap.cwd ~= "" then
          cwd = ap.cwd
          break
        end
      end
      current[tab.w.window_id] = {
        session_id = tab.s.session_id,
        data = {
          session = tab.s.label,
          window = tab.w.label or "",
          window_id = tab.w.window_id,
          agent = state.agent,
          state = state.state,
          cwd = cwd,
          project = core.project(cwd, home_dir),
        },
      }
    end
  end

  if proc_table then
    local next_cpu = {}
    for pid, info in pairs(proc_table) do
      next_cpu[pid] = info.cpu
    end
    cpu_before = next_cpu
    cpu_before_at = now_s
  end

  return { current = current, unsure = unsure }, nil
end

-- One-shot mode (`once=true`): print JSON lines and exit without writing to AW.
if once then
  local ok = true
  local now_s = os.time()
  local ts = core.iso_utc(now_s)

  local data, skip, err = poll_focus(now_s)
  if err then
    log_err(err)
    ok = false
  elseif data then
    print(rex.json.encode({ timestamp = ts, bucket = focus_bucket, data = data }))
  else
    print(rex.json.encode({ timestamp = ts, skip = skip }))
  end

  if with_spaces then
    local scan, serr = scan_spaces(now_s)
    if serr then
      log_err("spaces: " .. serr)
      ok = false
    else
      local list = {}
      for _, entry in pairs(scan.current) do
        list[#list + 1] = entry.data
      end
      table.sort(list, function(a, b)
        if a.session ~= b.session then
          return a.session < b.session
        end
        return a.window_id < b.window_id
      end)
      print(rex.json.encode({ timestamp = ts, bucket = spaces_bucket, spaces = list }))
    end
  end

  rex.stop(ok and 0 or 1)
  return
end

-- Single-instance PID lockfile (only needed when writing spaces to AW).
local lock_file
if not dry_run and with_spaces then
  local state_home = os.getenv("XDG_STATE_HOME") or (home_dir .. "/.local/state")
  local state_dir = state_home .. "/rex/amber/iloveitaly/rex-activitywatch"
  rex.exec({ "/bin/mkdir", "-p", state_dir }, { timeout = 2 })
  lock_file = state_dir .. "/watcher.pid"

  local existing = io.open(lock_file, "r")
  if existing then
    local old_pid = (existing:read("*a") or ""):match("^(%d+)")
    existing:close()
    if old_pid then
      local alive = rex.exec({ "/bin/kill", "-0", old_pid }, { timeout = 2 })
      if alive and alive.ok then
        log_err("another rex-activitywatch instance is already running (pid " .. old_pid .. ")")
        rex.stop(1)
        return
      end
    end
  end

  local pid_r = rex.exec({ "/bin/sh", "-c", "echo $PPID" }, { timeout = 2 })
  local my_pid = pid_r and pid_r.ok and pid_r.stdout and pid_r.stdout:match("^(%d+)") or nil
  if my_pid then
    local f = io.open(lock_file, "w")
    if f then
      f:write(my_pid .. "\n")
      f:close()
    end
  end
end

if not dry_run then
  log_err(
    string.format(
      "sending to %s every %ds%s",
      focus_bucket,
      poll_s,
      with_spaces and string.format(" and %s (event-driven + %ds sync)", spaces_bucket, spaces_poll_s) or ""
    )
  )
  -- Pre-create buckets eagerly when AW is reachable so queries do not 404 before the first event.
  aw.ensure_bucket(focus_bucket, FOCUS_TYPE)
  if with_spaces then
    aw.ensure_bucket(spaces_bucket, SPACES_TYPE)
  end
end

-- Focus-tracking state.
local note_focus = make_noter()
local last_focus = nil
local last_focus_at = 0

local function run_focus_tick()
  local now_s = os.time()
  local ts = core.iso_utc(now_s)
  local data, skip, err = poll_focus(now_s)
  if err then
    note_focus(err)
    last_focus = nil
    aw.reset_bucket(focus_bucket)
    aw.window_bucket = nil
    return
  end

  if dry_run then
    if data then
      print(rex.json.encode({ timestamp = ts, bucket = focus_bucket, data = data }))
    else
      print(rex.json.encode({ timestamp = ts, skip = skip }))
    end
  elseif data then
    local recent = last_focus ~= nil and (now_s - last_focus_at) <= pulsetime_s
    if recent and not core.same_data(last_focus, data) then
      local ok, herr = aw.heartbeat(focus_bucket, FOCUS_TYPE, ts, last_focus, pulsetime_s)
      if not ok then
        note_focus(herr)
        last_focus = nil
        return
      end
    end
    local ok, herr = aw.heartbeat(focus_bucket, FOCUS_TYPE, ts, data, recent and pulsetime_s or 0)
    if not ok then
      note_focus(herr)
      last_focus = nil
      return
    end
  end

  last_focus = data
  last_focus_at = now_s
  if skip and skip:sub(1, 13) ~= "frontmost app" then
    note_focus(skip)
  else
    note_focus("")
  end
end

-- Agent-spaces state + retry queue (drops permanent 4xx, caps size at 500).
local note_spaces = make_noter()
local note_spaces_write = make_noter()
local open_spaces = {}
local spaces_queue = {}
local MAX_QUEUE = 500
local spaces_dirty = false
local last_spaces_at = 0

local function flush_spaces_queue()
  while #spaces_queue > 0 do
    local item = spaces_queue[1]
    local already = false
    if item.tried then
      local exists, eerr = aw.event_exists(spaces_bucket, item.start, item.end_s, item.data)
      if eerr then
        note_spaces_write("spaces: " .. eerr)
        return
      end
      already = exists == true
    end
    if not already then
      item.tried = true
      local ok, perr, status = aw.post_event(spaces_bucket, SPACES_TYPE, item.start, item.end_s, item.data)
      if not ok then
        if status and status >= 400 and status < 500 then
          note_spaces_write("spaces: dropping rejected event (" .. tostring(perr) .. ")")
          table.remove(spaces_queue, 1)
        else
          note_spaces_write("spaces: " .. tostring(perr))
          return
        end
      else
        table.remove(spaces_queue, 1)
      end
    else
      table.remove(spaces_queue, 1)
    end
  end
  note_spaces_write("")
end

local function run_spaces_pass()
  local now_s = os.time()
  last_spaces_at = now_s
  spaces_dirty = false

  local scan, err = scan_spaces(now_s)
  if err then
    note_spaces("spaces: " .. err)
  else
    note_spaces("")
  end

  if dry_run then
    if scan then
      local list = {}
      for _, entry in pairs(scan.current) do
        list[#list + 1] = entry.data
      end
      print(rex.json.encode({ timestamp = core.iso_utc(now_s), bucket = spaces_bucket, spaces = list }))
    end
    return
  end

  local finished = core.advance(open_spaces, scan, now_s, spaces_poll_s * 3, segment_s)
  for _, seg in ipairs(finished) do
    if #spaces_queue >= MAX_QUEUE then
      table.remove(spaces_queue, 1)
    end
    spaces_queue[#spaces_queue + 1] = seg
  end
  flush_spaces_queue()
end

-- Event hooks: react immediately (debounced to 2s) when agent status, foreground
-- process, or window lifecycle changes, instead of waiting for the 30s timer.
if with_spaces then
  local function mark_dirty()
    spaces_dirty = true
  end
  rex.on("terminal.program_status_changed", mark_dirty)
  rex.on("terminal.program_status_removed", mark_dirty)
  rex.on("terminal.process_changed", mark_dirty)
  rex.on("window_closed", mark_dirty)
  rex.on("window_label_changed", mark_dirty)
  rex.on("session_created", function(_, ev)
    if ev and ev.session_id then
      pcall(get_session_view, ev.session_id)
    end
    spaces_dirty = true
  end)

  -- Lightweight 2s debounce check for event-driven updates.
  rex.every(2, function()
    if spaces_dirty and (os.time() - last_spaces_at) >= 2 then
      run_spaces_pass()
    end
  end)

  -- Periodic reconciliation for CPU-inferred agents and 5-minute segment flushes.
  rex.every(spaces_poll_s, run_spaces_pass)
  rex.after(0.2, run_spaces_pass)
else
  -- Keep `--all` attached to sessions even when spaces tracking is disabled.
  rex.on("session_created", function(_, ev)
    if ev and ev.session_id then
      pcall(get_session_view, ev.session_id)
    end
  end)
end

-- Focus polling timer.
rex.every(poll_s, run_focus_tick)
rex.after(0.1, run_focus_tick)
