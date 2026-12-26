-- ActivityWatch HTTP API client using curl via rex.exec.
-- Never places JSON payloads in argv (passes via stdin / --data-binary @-).

local M = {}

function M.new(opts)
  local core = assert(opts.core, "aw.new requires core")
  local server = (opts.server or "http://localhost:5600"):gsub("/+$", "")
  local hostname = assert(opts.hostname, "aw.new requires hostname")
  local timeout = opts.timeout or 5
  local client_name = opts.client or "rex-activitywatch"

  local self = {
    server = server,
    hostname = hostname,
    timeout = timeout,
    client_name = client_name,
    window_bucket = nil,
    buckets_ready = {},
  }

  function self.request(method, path, payload)
    local url = self.server .. "/api/0" .. path
    local argv = {
      "curl",
      "-sS",
      "--max-time",
      tostring(self.timeout),
      "-X",
      method,
      "-w",
      "\n%{http_code}",
    }
    local stdin
    if payload ~= nil then
      local encoded, enc_err = rex.json.encode(payload)
      if not encoded then
        return nil, "json encode failed: " .. tostring(enc_err), 0
      end
      stdin = encoded
      argv[#argv + 1] = "-H"
      argv[#argv + 1] = "Content-Type: application/json"
      argv[#argv + 1] = "--data-binary"
      argv[#argv + 1] = "@-"
    end
    argv[#argv + 1] = url

    local r, exec_err = rex.exec(argv, { stdin = stdin, timeout = self.timeout + 2 })
    if not r then
      return nil, "curl failed: " .. tostring(exec_err), 0
    end
    if not r.ok then
      local msg = (r.stderr and r.stderr ~= "") and r.stderr:match("^%s*(.-)%s*$") or ("exit " .. tostring(r.code))
      return nil, "AW " .. path:gsub("%?.*$", "") .. ": " .. msg, 0
    end

    local body, code_s = (r.stdout or ""):match("^(.*)\n(%d+)$")
    local status = tonumber(code_s) or 0
    if status == 304 then
      return nil, nil, 304
    end
    if status < 200 or status >= 300 then
      local snippet = (body or ""):sub(1, 200):gsub("%s+", " ")
      return nil, string.format("AW %s: HTTP %d %s", path:gsub("%?.*$", ""), status, snippet), status
    end
    if not body or body == "" then
      return nil, nil, status
    end
    local ok, decoded = pcall(rex.json.decode, body)
    if not ok then
      return nil, nil, status
    end
    return decoded, nil, status
  end

  function self.ensure_bucket(bucket_id, event_type)
    if self.buckets_ready[bucket_id] then
      return true, nil, 200
    end
    local _, err, status = self.request("POST", "/buckets/" .. core.url_encode(bucket_id), {
      client = self.client_name,
      type = event_type,
      hostname = self.hostname,
    })
    if err then
      return false, err, status
    end
    self.buckets_ready[bucket_id] = true
    return true, nil, status
  end

  function self.reset_bucket(bucket_id)
    self.buckets_ready[bucket_id] = nil
  end

  function self.heartbeat(bucket_id, event_type, timestamp_iso, data, pulsetime)
    local ok, err, status = self.ensure_bucket(bucket_id, event_type)
    if not ok then
      return false, err, status
    end
    local path = string.format(
      "/buckets/%s/heartbeat?pulsetime=%s",
      core.url_encode(bucket_id),
      tostring(pulsetime)
    )
    local _, herr, hstatus = self.request("POST", path, {
      timestamp = timestamp_iso,
      duration = 0,
      data = data,
    })
    if herr then
      self.buckets_ready[bucket_id] = nil
      return false, herr, hstatus
    end
    return true, nil, hstatus
  end

  function self.post_event(bucket_id, event_type, start_s, end_s, data)
    local ok, err, status = self.ensure_bucket(bucket_id, event_type)
    if not ok then
      return false, err, status
    end
    local path = "/buckets/" .. core.url_encode(bucket_id) .. "/events"
    local _, perr, pstatus = self.request("POST", path, {
      {
        timestamp = core.iso_utc(start_s),
        duration = end_s - start_s,
        data = data,
      },
    })
    if perr then
      self.buckets_ready[bucket_id] = nil
      return false, perr, pstatus
    end
    return true, nil, pstatus
  end

  function self.event_exists(bucket_id, start_s, end_s, data)
    local path = string.format(
      "/buckets/%s/events?start=%s&end=%s",
      core.url_encode(bucket_id),
      core.url_encode(core.iso_utc(start_s - 1)),
      core.url_encode(core.iso_utc(end_s + 1))
    )
    local events, err, status = self.request("GET", path)
    if err then
      return nil, err, status
    end
    if type(events) ~= "table" then
      return false, nil, status
    end
    local target_dur = end_s - start_s
    for _, ev in ipairs(events) do
      local ts = core.parse_iso(ev.timestamp)
      if ts and math.abs(ts - start_s) < 1 and math.abs((ev.duration or 0) - target_dur) < 1 then
        if core.same_data(ev.data, data) then
          return true, nil, status
        end
      end
    end
    return false, nil, status
  end

  local function is_fresh(ev, now_s, poll_s)
    if type(ev) ~= "table" or type(ev.timestamp) ~= "string" then
      return false
    end
    local ts = core.parse_iso(ev.timestamp)
    if not ts then
      return false
    end
    local end_s = ts + (tonumber(ev.duration) or 0)
    local age = now_s - end_s
    local max_age = math.max(30, poll_s * 3)
    return age <= max_age and age >= -30
  end

  local function latest_event(bucket_id)
    local events, err = self.request("GET", "/buckets/" .. core.url_encode(bucket_id) .. "/events?limit=1")
    if err then
      return nil, err
    end
    if type(events) == "table" and events[1] then
      return events[1], nil
    end
    return nil, nil
  end

  -- Return { app, title } from this host's active aw-watcher-window bucket, or nil if stale.
  function self.front_window(now_s, poll_s)
    if self.window_bucket then
      local ev, err = latest_event(self.window_bucket)
      if err then
        self.window_bucket = nil
        return nil, err
      end
      if is_fresh(ev, now_s, poll_s) then
        return ev.data, nil
      end
      self.window_bucket = nil
    end

    local buckets, err = self.request("GET", "/buckets/")
    if err then
      return nil, err
    end
    if type(buckets) ~= "table" then
      return nil, "unexpected /buckets/ response"
    end

    local ids = {}
    for id, b in pairs(buckets) do
      if type(b) == "table" and b.type == "currentwindow" and b.hostname == self.hostname then
        ids[#ids + 1] = b.id or id
      end
    end
    table.sort(ids)
    if #ids == 0 then
      return nil,
        string.format(
          "no aw-watcher-window bucket for host %s (set AW_REX_HOSTNAME if its hostname differs)",
          self.hostname
        )
    end
    for _, id in ipairs(ids) do
      local ev, lerr = latest_event(id)
      if lerr then
        return nil, lerr
      end
      if is_fresh(ev, now_s, poll_s) then
        self.window_bucket = id
        return ev.data, nil
      end
    end
    return nil, nil
  end

  return self
end

return M
