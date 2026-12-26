-- Pure-Lua core logic for rex-activitywatch (no I/O side effects except project .git check).

local M = {}

-- Process name (lowercased, without .exe/.js/.ts/.py) -> human-readable program name.
-- First match wins.
M.PROGRAMS = {
  { "^agy$", "Antigravity" },
  { "^claude$", "Claude" },
  { "^codex$", "Codex" },
  { "^gemini$", "Gemini" },
  { "^opencode$", "OpenCode" },
  { "^aider$", "Aider" },
  { "^goose$", "Goose" },
  { "^copilot$", "Copilot" },
  { "^amp$", "Amp" },
  { "^cursor%-agent$", "Cursor" },
  { "^crush$", "Crush" },
  { "^qwen$", "Qwen" },
  { "^python[%d%.]*$", "Python" },
  { "^ipython[%d%.]*$", "Python" },
  { "^bpython$", "Python" },
  { "^%-?zsh$", "Shell" },
  { "^%-?bash$", "Shell" },
  { "^%-?fish$", "Shell" },
  { "^%-?sh$", "Shell" },
  { "^%-?dash$", "Shell" },
  { "^%-?ksh$", "Shell" },
  { "^%-?tcsh$", "Shell" },
  { "^%-?nu$", "Shell" },
  { "^%-?xonsh$", "Shell" },
  { "^n?vim?$", "Vim" },
}

-- Programs from M.PROGRAMS that count as coding agents.
M.AGENTS = {
  Antigravity = true,
  Claude = true,
  Codex = true,
  Gemini = true,
  OpenCode = true,
  Aider = true,
  Goose = true,
  Copilot = true,
  Amp = true,
  Cursor = true,
  Crush = true,
  Qwen = true,
}

-- Priority order for tab state aggregation (lower index = busier / more telling).
M.STATE_ORDER = {
  working = 1,
  running = 2,
  blocked = 3,
  error = 4,
  idle = 5,
  done = 6,
  exited = 7,
}
M.DEFAULT_STATE_RANK = 8

function M.state_rank(state)
  return M.STATE_ORDER[state] or M.DEFAULT_STATE_RANK
end

function M.basename(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local trimmed = path:gsub("/+$", "")
  if trimmed == "" then
    return "/"
  end
  return trimmed:match("([^/]+)$") or trimmed
end

function M.dirname(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local trimmed = path:gsub("/+$", "")
  if trimmed == "" then
    return "/"
  end
  local dir = trimmed:match("^(.*)/[^/]+$")
  if not dir or dir == "" then
    return path:sub(1, 1) == "/" and "/" or "."
  end
  return dir
end

function M.is_interpreter(name)
  if type(name) ~= "string" or name == "" then
    return false
  end
  local base = M.basename(name):lower()
  return base == "node"
    or base == "nodejs"
    or base == "bun"
    or base == "deno"
    or base:match("^python[%d%.]*$") ~= nil
end

local function clean_candidate(s)
  if type(s) ~= "string" or s == "" then
    return nil
  end
  local base = M.basename(s):lower()
  base = base:gsub("%.exe$", "")
    :gsub("%.mjs$", "")
    :gsub("%.cjs$", "")
    :gsub("%.js$", "")
    :gsub("%.mts$", "")
    :gsub("%.ts$", "")
    :gsub("%.py$", "")
  return base ~= "" and base or nil
end

-- Classify a foreground process from name, argv0, and optional script candidates.
-- Iterates M.PROGRAMS in the outer loop so an agent launched via an interpreter
-- (e.g. `node .../codex.js` or `python3 -m aider`) classifies as the agent, not the interpreter.
function M.classify(name, argv0, ...)
  local candidates = {}
  local raw = { name, argv0, ... }
  for i = 1, select("#", ...) + 2 do
    local c = clean_candidate(raw[i])
    if c then
      candidates[#candidates + 1] = c
    end
  end
  for _, entry in ipairs(M.PROGRAMS) do
    local pattern, program = entry[1], entry[2]
    for _, c in ipairs(candidates) do
      if c:match(pattern) then
        return program
      end
    end
  end
  return type(name) == "string" and name or ""
end

local VALUE_OPTIONS = {
  node = {
    ["-r"] = true,
    ["--require"] = true,
    ["--import"] = true,
    ["--loader"] = true,
    ["--experimental-loader"] = true,
    ["-C"] = true,
    ["--conditions"] = true,
  },
  bun = {
    ["-r"] = true,
    ["--require"] = true,
    ["--import"] = true,
    ["--preload"] = true,
    ["--cwd"] = true,
    ["-c"] = true,
    ["--config"] = true,
  },
  deno = {
    ["-c"] = true,
    ["--config"] = true,
    ["--import-map"] = true,
  },
  python = {
    ["-W"] = true,
    ["-X"] = true,
  },
}

local INLINE_CODE_OPTIONS = {
  node = { ["-e"] = true, ["--eval"] = true, ["-p"] = true, ["--print"] = true },
  bun = { ["-e"] = true, ["--eval"] = true, ["-p"] = true, ["--print"] = true },
  deno = { ["-e"] = true, ["--eval"] = true },
  python = { ["-c"] = true },
}

-- Extract the script/module word executed by an interpreter command line.
function M.script_word(command, argv0)
  if type(command) ~= "string" or command == "" then
    return nil
  end
  local exe
  if type(argv0) == "string" and argv0 ~= "" and (command == argv0 or command:sub(1, #argv0 + 1) == argv0 .. " ") then
    exe = argv0
  else
    exe = command:match("^(%S+)") or ""
  end
  local base = M.basename(exe):lower()
  local kind = base
  if base:match("^python") then
    kind = "python"
  elseif base == "nodejs" then
    kind = "node"
  end

  local takes_value = VALUE_OPTIONS[kind] or {}
  local inline_code = INLINE_CODE_OPTIONS[kind] or {}
  local allow_sub = (kind == "bun" or kind == "deno")

  local rest = command:sub(#exe + 1)
  local words = {}
  for w in rest:gmatch("%S+") do
    words[#words + 1] = w
  end

  local i = 1
  while i <= #words do
    local w = words[i]
    if inline_code[w] then
      return nil
    elseif takes_value[w] then
      i = i + 2
    elseif w:sub(1, 1) == "-" then
      i = i + 1
    elseif allow_sub and (w == "run" or w == "x" or w == "exec") then
      allow_sub = false
      i = i + 1
    else
      return w
    end
  end
  return nil
end

local function record_app(r)
  if type(r) ~= "table" then
    return ""
  end
  if type(r.effective_app) == "string" and r.effective_app ~= "" then
    return r.effective_app
  end
  if type(r.app) == "string" and r.app ~= "" then
    return r.app
  end
  return ""
end

local function best_record(records)
  local best = records[1]
  local best_r = M.state_rank(best and best.state)
  for i = 2, #records do
    local r = records[i]
    local rk = M.state_rank(r.state)
    if rk < best_r then
      best = r
      best_r = rk
    end
  end
  return best
end

-- Determine a pane's agent identity and state from Rex program_status records,
-- foreground program classification, foreground PID, and CPU busy flag.
-- Matches record.owner.pid first so agents whose binary name differs from their
-- OSC 7577 app name (e.g. `agy` reporting `antigravity`) are tracked accurately.
function M.pane_agent(records, program, busy, fg_pid)
  local reported = {}
  if type(records) == "table" then
    for _, r in ipairs(records) do
      if record_app(r) ~= "" then
        reported[#reported + 1] = r
      end
    end
  end

  -- 1. Definitive ownership match via Rex's record.owner.pid.
  if fg_pid and #reported > 0 then
    local owned = {}
    for _, r in ipairs(reported) do
      if type(r.owner) == "table" and r.owner.pid == fg_pid then
        owned[#owned + 1] = r
      end
    end
    if #owned > 0 then
      local r = best_record(owned)
      return { agent = record_app(r), state = (r.state and r.state ~= "") and r.state or "unknown" }
    end
  end

  local function leftover()
    local r = best_record(reported)
    return { agent = record_app(r), state = "exited" }
  end

  local prog = type(program) == "string" and program:lower() or ""
  if prog == "" or program == "Shell" then
    return #reported > 0 and leftover() or nil
  end

  -- 2. Name match: exact match, or known agent name prefix ("claude-code" for "Claude").
  local function matches_program(app_name)
    local l = app_name:lower()
    if l == prog then
      return true
    end
    if M.AGENTS[program] and l:sub(1, #prog) == prog then
      local sep = l:sub(#prog + 1, #prog + 1)
      return sep == "-" or sep == "_" or sep == "." or sep == " "
    end
    return false
  end

  local mine = {}
  for _, r in ipairs(reported) do
    if matches_program(record_app(r)) then
      mine[#mine + 1] = r
    end
  end
  if #mine > 0 then
    local r = best_record(mine)
    return { agent = record_app(r), state = (r.state and r.state ~= "") and r.state or "unknown" }
  end

  -- 3. Known agent in front without its own status report: infer working/idle from CPU.
  if M.AGENTS[program] then
    return { agent = prog, state = busy and "working" or "idle" }
  end

  if #reported == 0 then
    return nil
  end

  -- 4. Unrecognized interpreter running in front with an active status report.
  if M.is_interpreter(prog) then
    local r = best_record(reported)
    return { agent = record_app(r), state = (r.state and r.state ~= "") and r.state or "unknown" }
  end

  return leftover()
end

-- Aggregate agent panes in a window into the busiest state + sorted unique agent list.
function M.space_state(panes)
  if type(panes) ~= "table" or #panes == 0 then
    return nil
  end
  local best = panes[1]
  local best_r = M.state_rank(best.state)
  local seen = {}
  local agents = {}
  for _, p in ipairs(panes) do
    local rk = M.state_rank(p.state)
    if rk < best_r then
      best = p
      best_r = rk
    end
    if p.agent and not seen[p.agent] then
      seen[p.agent] = true
      agents[#agents + 1] = p.agent
    end
  end
  table.sort(agents)
  return { agent = table.concat(agents, ","), state = best.state }
end

-- Match a Rex macOS window title "<prefix> - <session label>" against local sessions,
-- longest session label first.
function M.sessions_from_title(title, sessions)
  if type(title) ~= "string" or title == "" or type(sessions) ~= "table" then
    return {}
  end
  local matches = {}
  for _, s in ipairs(sessions) do
    if type(s.label) == "string" and s.label ~= "" then
      local suffix = " - " .. s.label
      if #title > #suffix and title:sub(-#suffix) == suffix then
        matches[#matches + 1] = {
          session = s,
          window = title:sub(1, #title - #suffix),
        }
      end
    end
  end
  table.sort(matches, function(a, b)
    return #a.session.label > #b.session.label
  end)
  return matches
end

local function path_exists(path)
  local f = io.open(path, "r")
  if f then
    f:close()
    return true
  end
  return false
end

-- Walk up from cwd (strictly below $HOME) looking for .git; fallback to basename(cwd).
function M.project(cwd, home, exists_fn)
  if type(cwd) ~= "string" or cwd == "" then
    return ""
  end
  local exists = exists_fn or path_exists
  local norm_home = (home or os.getenv("HOME") or ""):gsub("/+$", "")
  local norm_cwd = cwd:gsub("/+$", "")
  if norm_cwd == "" then
    norm_cwd = "/"
  end
  if norm_home ~= "" and norm_cwd == norm_home then
    return "~"
  end
  local dir = norm_cwd
  while dir ~= norm_home do
    if exists(dir .. "/.git") or exists(dir .. "/.git/HEAD") then
      return M.basename(dir)
    end
    local parent = M.dirname(dir)
    if parent == dir then
      break
    end
    dir = parent
  end
  return M.basename(norm_cwd)
end

-- Parse ps `time=` column ([[D-]H:]M:SS.ss or M:SS.ss) into CPU seconds.
function M.cpu_seconds(t)
  if type(t) ~= "string" or t == "" then
    return 0
  end
  local days_s, clock = t:match("^(%d+)%-(.+)$")
  local total = (tonumber(days_s) or 0) * 86400
  clock = clock or t
  local acc = 0
  for part in clock:gmatch("[^:]+") do
    local n = tonumber(part)
    if not n then
      return 0
    end
    acc = acc * 60 + n
  end
  return total + acc
end

-- Parse output of `ps -A -o pid=,ppid=,time=,command=` into a table + parent->children map.
function M.parse_ps(out)
  local table_map = {}
  local kids = {}
  if type(out) ~= "string" then
    return table_map, kids
  end
  for line in out:gmatch("[^\r\n]+") do
    local pid_s, ppid_s, time_s, cmd = line:match("^%s*(%d+)%s+(%d+)%s+(%S+)%s+(.*)$")
    if pid_s then
      local pid = tonumber(pid_s)
      local ppid = tonumber(ppid_s)
      table_map[pid] = { ppid = ppid, cpu = M.cpu_seconds(time_s), command = cmd }
      local list = kids[ppid]
      if not list then
        list = {}
        kids[ppid] = list
      end
      list[#list + 1] = pid
    end
  end
  return table_map, kids
end

-- Check whether a process and its descendants used >= busy_cpu_pct of one core since before_at.
function M.busy_since(proc_table, kids, pid, now_s, before, before_at, busy_cpu_pct)
  if not before or before[pid] == nil or not before_at or now_s <= before_at then
    return false
  end
  local used = 0
  local stack = { pid }
  local visited = {}
  while #stack > 0 do
    local p = stack[#stack]
    stack[#stack] = nil
    if not visited[p] then
      visited[p] = true
      local info = proc_table[p]
      local cpu = info and info.cpu or 0
      local was = before[p]
      if was == nil then
        used = used + cpu
      elseif cpu > was then
        used = used + (cpu - was)
      end
      local children = kids and kids[p]
      if children then
        for i = 1, #children do
          stack[#stack + 1] = children[i]
        end
      end
    end
  end
  return (used / (now_s - before_at)) * 100 >= (busy_cpu_pct or 2.5)
end

-- Shallow key-by-key equality for flat event data tables.
function M.same_data(a, b)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  for k, v in pairs(a) do
    if b[k] ~= v then
      return false
    end
  end
  for k, v in pairs(b) do
    if a[k] ~= v then
      return false
    end
  end
  return true
end

-- Advance open agent-space segments by one scan at timestamp `now_s`.
-- Returns a list of finished segments { start, end_s, data }.
function M.advance(open, scan, now_s, gap_s, segment_s)
  local seg_limit = segment_s or 300
  local done = {}
  local function finish(e, end_s)
    if end_s > e.start then
      done[#done + 1] = { start = e.start, end_s = end_s, data = e.data }
    end
  end

  local to_delete = {}
  for key, e in pairs(open) do
    if now_s >= e.seen then
      local gap = (now_s - e.seen) > gap_s
      if not scan or (scan.unsure and (scan.unsure[key] or scan.unsure[e.session_id])) then
        if gap then
          finish(e, e.seen)
          to_delete[#to_delete + 1] = key
        end
      else
        local seen = scan.current and scan.current[key]
        if seen and not gap and M.same_data(seen.data, e.data) then
          e.seen = now_s
          if (now_s - e.start) >= seg_limit then
            finish(e, now_s)
            e.start = now_s
          end
        else
          finish(e, (seen and not gap) and now_s or e.seen)
          to_delete[#to_delete + 1] = key
        end
      end
    end
  end
  for _, key in ipairs(to_delete) do
    open[key] = nil
  end

  if scan and scan.current then
    for key, entry in pairs(scan.current) do
      if not open[key] and not (scan.unsure and scan.unsure[key]) then
        open[key] = { start = now_s, seen = now_s, data = entry.data, session_id = entry.session_id }
      end
    end
  end
  return done
end

-- Format Unix epoch seconds (integer or fractional) as ISO-8601 UTC string.
function M.iso_utc(epoch_s)
  local whole = math.floor(epoch_s)
  local ms = math.floor(((epoch_s - whole) * 1000) + 0.5)
  if ms >= 1000 then
    whole = whole + 1
    ms = 0
  end
  if ms > 0 then
    return string.format("%s.%03dZ", os.date("!%Y-%m-%dT%H:%M:%S", whole), ms)
  end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", whole)
end

-- Parse ISO-8601 timestamp (Z or ±HH:MM, optional fractional seconds) into UTC epoch seconds.
function M.parse_iso(str)
  if type(str) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s, frac, tz =
    str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(%.?%d*)(.*)$")
  if not y then
    return nil
  end
  local local_t = os.time({
    year = tonumber(y),
    month = tonumber(mo),
    day = tonumber(d),
    hour = tonumber(h),
    min = tonumber(mi),
    sec = tonumber(s),
    isdst = false,
  })
  if not local_t then
    return nil
  end
  local utc_tbl = os.date("!*t", local_t)
  utc_tbl.isdst = false
  local tz_shift = os.difftime(local_t, os.time(utc_tbl))
  local epoch = local_t + tz_shift
  if frac and #frac > 1 then
    epoch = epoch + (tonumber("0" .. frac) or 0)
  end
  if tz and tz ~= "" and tz ~= "Z" and tz ~= "z" then
    local sign, tzh, tzm = tz:match("^([+-])(%d%d):?(%d%d)$")
    if sign then
      local off = (tonumber(tzh) * 3600) + (tonumber(tzm) * 60)
      if sign == "+" then
        epoch = epoch - off
      else
        epoch = epoch + off
      end
    end
  end
  return epoch
end

function M.url_encode(str)
  return (tostring(str):gsub("([^%w%-_%.~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

return M
