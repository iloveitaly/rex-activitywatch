-- Unit tests for rex-activitywatch core logic.
-- Run with: rex do --autostart=false tests/core_test.lua

local src = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
local root_dir = src:match("^(.*)[/\\]tests[/\\][^/\\]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local core = require("rex-activitywatch.core")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, label)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", label or "assert_eq", tostring(expected), tostring(actual)), 2)
  end
end

local function assert_table_eq(actual, expected, label)
  if type(actual) ~= "table" or type(expected) ~= "table" then
    assert_eq(actual, expected, label)
    return
  end
  for k, v in pairs(expected) do
    if type(v) == "table" then
      assert_table_eq(actual[k], v, (label or "") .. "." .. tostring(k))
    else
      assert_eq(actual[k], v, (label or "") .. "." .. tostring(k))
    end
  end
  for k in pairs(actual) do
    if expected[k] == nil then
      error(string.format("%s: unexpected key %s=%s", label or "table", tostring(k), tostring(actual[k])), 2)
    end
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    io.stderr:write("FAIL: " .. name .. "\n  " .. tostring(err) .. "\n")
  end
end

test("classify maps process names, agents, and interpreter scripts", function()
  assert_eq(core.classify("agy"), "Antigravity")
  assert_eq(core.classify("claude.exe"), "Claude")
  assert_eq(core.classify("claude"), "Claude")
  assert_eq(core.classify("codex"), "Codex")
  assert_eq(core.classify("gemini"), "Gemini")
  assert_eq(core.classify("opencode"), "OpenCode")
  assert_eq(core.classify("Python"), "Python")
  assert_eq(core.classify("python3.13"), "Python")
  assert_eq(core.classify("ipython"), "Python")
  assert_eq(core.classify("zsh"), "Shell")
  assert_eq(core.classify("-bash"), "Shell")
  assert_eq(core.classify("fish"), "Shell")
  assert_eq(core.classify("nvim"), "Vim")
  assert_eq(core.classify("node", "/opt/tools/bin/codex"), "Codex")
  assert_eq(core.classify("node", "node", "/usr/lib/node_modules/@openai/codex/bin/codex.js"), "Codex")
  assert_eq(core.classify("python3.12", "/opt/homebrew/bin/aider"), "Aider")
  assert_eq(core.classify("htop"), "htop")
  assert_eq(core.classify(nil, nil), "")
end)

test("script_word extracts script/module and ignores inline code flags", function()
  assert_eq(
    core.script_word("node --no-warnings /opt/lib/codex/bin/codex.js exec claude"),
    "/opt/lib/codex/bin/codex.js"
  )
  assert_eq(core.script_word("bun run /opt/lib/codex.js", "bun"), "/opt/lib/codex.js")
  assert_eq(core.script_word("deno run -A /opt/lib/gemini.ts"), "/opt/lib/gemini.ts")
  assert_eq(core.script_word("deno run -r --config deno.json /opt/lib/gemini.ts"), "/opt/lib/gemini.ts")
  assert_eq(core.script_word("bun --preload /opt/claude.js server.js"), "server.js")
  assert_eq(core.script_word("node --require /opt/claude.js server.js"), "server.js")
  assert_eq(core.script_word("python3 -W ignore -m aider"), "aider")
  assert_eq(
    core.script_word(
      "/Users/me/Library/Application Support/x/bin/node /opt/codex.js",
      "/Users/me/Library/Application Support/x/bin/node"
    ),
    "/opt/codex.js"
  )
  -- Inline code must not be misclassified as a script name.
  assert_eq(core.script_word("python3 -c 'import claude'"), nil)
  assert_eq(core.script_word("node -e 'console.log(1)'"), nil)
  assert_eq(core.script_word("bun -e '1+1'"), nil)
end)

test("pane_agent matches owner.pid first (Antigravity agy -> antigravity)", function()
  local agy_rec = {
    state = "working",
    app = "antigravity",
    effective_app = "antigravity",
    owner = { pid = 82595, name = "agy" },
  }
  assert_table_eq(
    core.pane_agent({ agy_rec }, "Antigravity", false, 82595),
    { agent = "antigravity", state = "working" },
    "agy working"
  )
  local agy_done = {
    state = "done",
    app = "antigravity",
    effective_app = "antigravity",
    owner = { pid = 82595, name = "agy" },
  }
  assert_table_eq(
    core.pane_agent({ agy_done }, "Antigravity", false, 82595),
    { agent = "antigravity", state = "done" },
    "agy done"
  )
  -- Different binary name with matching owner.pid still matches.
  assert_table_eq(
    core.pane_agent({ agy_rec }, "custom-bin", false, 82595),
    { agent = "antigravity", state = "working" },
    "owner.pid match"
  )
  -- After agy exits to shell (new pid), record is leftover -> exited.
  assert_table_eq(
    core.pane_agent({ agy_rec }, "Shell", false, 1281),
    { agent = "antigravity", state = "exited" },
    "exited to shell"
  )
end)

test("pane_agent handles Claude, CPU-inferred agents, interpreters, and leftovers", function()
  local function rec(state, app)
    app = app or "claude-code"
    return { state = state, app = app, effective_app = app }
  end
  assert_table_eq(core.pane_agent({ rec("done"), rec("working") }, "Claude"), { agent = "claude-code", state = "working" })
  assert_table_eq(core.pane_agent({ rec("blocked") }, "Claude"), { agent = "claude-code", state = "blocked" })
  assert_table_eq(core.pane_agent({ rec("working") }, "Shell"), { agent = "claude-code", state = "exited" })
  assert_table_eq(core.pane_agent({ rec("done") }, "Codex", true), { agent = "codex", state = "working" })
  assert_table_eq(core.pane_agent({}, "Codex", false), { agent = "codex", state = "idle" })
  assert_table_eq(core.pane_agent({}, "Gemini", true), { agent = "gemini", state = "working" })
  assert_eq(core.pane_agent(nil, "Shell"), nil)
  assert_table_eq(core.pane_agent({ rec("working", "my-agent") }, "node"), { agent = "my-agent", state = "working" })
  assert_table_eq(core.pane_agent({ rec("working", "codex") }, "code"), { agent = "codex", state = "exited" })
  assert_table_eq(core.pane_agent({ rec("working") }, "Vim"), { agent = "claude-code", state = "exited" })
end)

test("space_state picks busiest pane and joins sorted unique agents", function()
  assert_eq(core.space_state({}), nil)
  assert_table_eq(
    core.space_state({
      { agent = "claude-code", state = "done" },
      { agent = "antigravity", state = "working" },
      { agent = "claude-code", state = "idle" },
    }),
    { agent = "antigravity,claude-code", state = "working" }
  )
end)

test("sessions_from_title returns candidates longest session label first", function()
  local sessions = {
    { session_id = "s1", label = "api" },
    { session_id = "s2", label = "web - staging" },
    { session_id = "s3", label = "staging" },
    { session_id = "s4", label = "" },
  }
  local m1 = core.sessions_from_title("server - api", sessions)
  assert_eq(#m1, 1)
  assert_eq(m1[1].session.session_id, "s1")
  assert_eq(m1[1].window, "server")

  local m2 = core.sessions_from_title("logs - web - staging", sessions)
  assert_eq(#m2, 2)
  assert_eq(m2[1].session.session_id, "s2")
  assert_eq(m2[1].window, "logs")
  assert_eq(m2[2].session.session_id, "s3")
  assert_eq(m2[2].window, "logs - web")

  assert_eq(#core.sessions_from_title("Settings", sessions), 0)
end)

test("project resolves git root strictly below HOME", function()
  local existing = {
    ["/Users/me/.git"] = true,
    ["/Users/me/src/myrepo/.git"] = true,
  }
  local exists = function(p)
    return existing[p] == true
  end
  assert_eq(core.project("/Users/me/src/myrepo/pkg/sub", "/Users/me", exists), "myrepo")
  assert_eq(core.project("/Users/me/notes", "/Users/me", exists), "notes")
  assert_eq(core.project("/Users/me", "/Users/me", exists), "~")
  assert_eq(core.project("/Users/me/", "/Users/me", exists), "~")
  assert_eq(core.project("", "/Users/me", exists), "")
end)

test("parse_ps and busy_since compute descendant CPU usage", function()
  local out = table.concat({
    "  100     1   0:10.00 /usr/local/bin/codex",
    "  101   100   0:20.00 /usr/bin/clang",
  }, "\n")
  local tbl, kids = core.parse_ps(out)
  assert_eq(tbl[100].cpu, 10)
  assert_eq(tbl[101].cpu, 20)
  assert_eq(kids[100][1], 101)

  -- First sight: false.
  assert_eq(core.busy_since(tbl, kids, 100, 100, {}, 0, 2.5), false)
  -- Child exited; parent used 3s over 30s (10% >= 2.5%) -> true.
  local t1, k1 = core.parse_ps("  100     1   0:13.00 /usr/local/bin/codex")
  assert_eq(core.busy_since(t1, k1, 100, 130, { [100] = 10, [101] = 20 }, 100, 2.5), true)
  -- Idle: 0.1s over 30s (0.33% < 2.5%) -> false.
  local t2, k2 = core.parse_ps("  100     1   0:13.10 /usr/local/bin/codex")
  assert_eq(core.busy_since(t2, k2, 100, 160, { [100] = 13 }, 130, 2.5), false)
end)

test("advance splits on change, close, gap, and segment limit", function()
  local function data(state)
    return { session = "s", window = "w", window_id = "w1", agent = "antigravity", state = state, cwd = "", project = "" }
  end
  local function look(state, unsure)
    local cur = {}
    if state then
      cur["w1"] = { data = data(state), session_id = "s1" }
    end
    return { current = cur, unsure = unsure or {} }
  end

  local open = {}
  local gap = 90
  assert_eq(#core.advance(open, look("working"), 0, gap, 300), 0)
  assert_eq(#core.advance(open, look("working"), 30, gap, 300), 0)

  local d1 = core.advance(open, look("done"), 60, gap, 300)
  assert_eq(#d1, 1)
  assert_eq(d1[1].start, 0)
  assert_eq(d1[1].end_s, 60)
  assert_eq(d1[1].data.state, "working")

  -- Rex unreadable briefly -> stays open.
  assert_eq(#core.advance(open, nil, 90, gap, 300), 0)
  -- Closed -> ends at last seen (60), which == start (60) so 0-duration omitted; check after seen update:
  assert_eq(#core.advance(open, look("done"), 120, gap, 300), 0)
  local d2 = core.advance(open, look(nil), 150, gap, 300)
  assert_eq(#d2, 1)
  assert_eq(d2[1].start, 60)
  assert_eq(d2[1].end_s, 120)
  assert_eq(d2[1].data.state, "done")

  -- Unchanged for 5 minutes (segment_s = 300) -> flushes segment and keeps open.
  core.advance(open, look("working"), 1000, gap, 300)
  local flushed = {}
  for t = 1030, 1300, 30 do
    local f = core.advance(open, look("working"), t, gap, 300)
    for _, item in ipairs(f) do
      flushed[#flushed + 1] = item
    end
  end
  assert_eq(#flushed, 1)
  assert_eq(flushed[1].start, 1000)
  assert_eq(flushed[1].end_s, 1300)
end)

test("iso_utc and parse_iso round-trip UTC and offset timestamps", function()
  local now = os.time()
  local iso = core.iso_utc(now)
  assert_eq(core.parse_iso(iso), now, "round-trip UTC")
  local frac = core.parse_iso("2026-12-26T20:18:36.250Z")
  local base = core.parse_iso("2026-12-26T20:18:36Z")
  assert_eq(math.floor(((frac - base) * 1000) + 0.5), 250, "fractional ms")
  local with_off = core.parse_iso("2026-12-26T13:18:36-07:00")
  assert_eq(with_off, base, "timezone offset")
end)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
  rex.stop(1)
end
