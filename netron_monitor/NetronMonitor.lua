--[[
===========================================================
Netron Monitor  //  v1.0.1
Discover Obsidian NETRON Ethernet-DMX nodes (EN2/EN4/EN6/EN12 ...) on the show
network and set each port's mode, protocol and output universe from grandMA3.
===========================================================
HOW IT TALKS TO THE NODE (read from the node's own web UI, firmware V3.0.1):
  GET  /Setting.json      DeviceName, DeviceType, PortNumber, UniverseMode
  GET  /index.json        FirmwareVer, MACAddress, RDMUID
  GET  /DMXPorts.json     per-port config (ptMode, ptProtocol, ptUniverse ...)
  GET  /DMXPortsGet.json  per-port live status (gtPortStatus)
  POST /save_dmx_port     form-urlencoded, one port per post (idx is 1-based)

DISCOVERY:
  1. Art-Net ArtPoll broadcast; every node that replies is probed over HTTP.
     (Needs UDP 6454. If MA's own Art-Net holds that port, this step is skipped.)
  2. Non-blocking TCP sweep of port 80 across the /24 of each console interface
     (plus the /24 of nodes already in the list); hosts that answer are probed.
  A host is a Netron when /Setting.json has a DeviceType starting with "NETRON".

GUIDING PRINCIPLE: the node is the source of truth. After a write the cell
shows orange until the node's own DMXPorts.json reports the new value.
===========================================================
--]]

local pluginName    = select(1, ...)
local componentName = select(2, ...)
local signalTable   = select(3, ...)
local my_handle     = select(4, ...)

local socket_lib = (function()
  local ok, m = pcall(require, "socket")
  if ok then return m end
  return nil
end)()

-- ============================================================
-- CONFIG
-- ============================================================
local YIELD_S          = 0.05   -- main loop tick
local POLL_SEL_TICKS   = 30     -- ~1.5 s: poll the selected node
local POLL_OTHER_TICKS = 200    -- ~10 s: poll the other nodes (online/offline only)
local REQ_TICKS        = 60     -- ~3 s: deadline for one HTTP request
local FAILS_OFFLINE    = 2      -- consecutive failed polls before a node shows offline
local PENDING_TICKS    = 120    -- ~6 s: how long a write may stay unconfirmed
local SCAN_INFLIGHT    = 64     -- concurrent half-open sweep connects
local SCAN_CONN_TICKS  = 10     -- ~0.5 s per sweep connect
local PROBE_INFLIGHT   = 16     -- concurrent HTTP probes
local PROBE_TICKS      = 30     -- ~1.5 s: deadline for one discovery probe
local ARTPOLL_TICKS    = 50     -- ~2.5 s listening for ArtPollReply
local ARTNET_PORT      = 6454

local TAG = "[Netron] "
local function L(fmt, ...)
  local ok, s = pcall(string.format, fmt, ...)
  if not ok then s = tostring(fmt) end
  Printf("%s", TAG .. s)
end

local function sget(f)
  local ok, v = pcall(f)
  if ok then return v end
  return nil
end

-- ============================================================
-- COLOURS
-- ============================================================
local C_ON    = "Global.SuccessText"
local C_ERR   = "Global.AlertText"
local C_PEND  = "Global.ErrorText"     -- orange: waiting for the node to confirm
local C_OFF   = "Global.Default"
local C_DEAD  = "Global.Background"
local C_TRANS = "Global.Transparent"
local C_IDLE  = "Global.ErrorText"

local function setup_colors()
  local cg = sget(function() return Root().ColorTheme.ColorGroups.Global end)
  if not cg then return end
  local function acq(rgba, fallback)
    local ok, c = pcall(function() return cg:Acquire() end)
    if not ok or not c then return fallback end
    pcall(function() c:Set("rgba", rgba) end)
    return c
  end
  C_ON   = acq("008000FF", C_ON)
  C_ERR  = acq("800000FF", C_ERR)
  C_DEAD = acq("181818FF", C_DEAD)
  C_IDLE = acq("6A5300FF", C_IDLE)   -- dim amber: port enabled but no data
end

-- ============================================================
-- SMALL JSON DECODER (objects, arrays, strings, numbers, bools, null)
-- ============================================================
local json_decode
do
  local function skip(s, i)
    local _, e = s:find("^[ \n\r\t]*", i)
    return e + 1
  end
  local parse
  local esc = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
  local function pstring(s, i)            -- s:sub(i,i) == '"'
    local out, j = {}, i + 1
    while true do
      local c = s:sub(j, j)
      if c == "" then error("unterminated string") end
      if c == '"' then return table.concat(out), j + 1 end
      if c == "\\" then
        local n = s:sub(j + 1, j + 1)
        if n == "u" then
          local cp = tonumber(s:sub(j + 2, j + 5), 16) or 63
          out[#out + 1] = (cp < 128) and string.char(cp) or utf8.char(cp)
          j = j + 6
        else
          out[#out + 1] = esc[n] or n
          j = j + 2
        end
      else
        out[#out + 1] = c
        j = j + 1
      end
    end
  end
  parse = function(s, i)
    i = skip(s, i)
    local c = s:sub(i, i)
    if c == "{" then
      local t = {}
      i = skip(s, i + 1)
      if s:sub(i, i) == "}" then return t, i + 1 end
      while true do
        i = skip(s, i)
        if s:sub(i, i) ~= '"' then error("expected key at " .. i) end
        local k
        k, i = pstring(s, i)
        i = skip(s, i)
        if s:sub(i, i) ~= ":" then error("expected : at " .. i) end
        t[k], i = parse(s, i + 1)
        i = skip(s, i)
        local d = s:sub(i, i)
        if d == "}" then return t, i + 1 end
        if d ~= "," then error("expected , at " .. i) end
        i = i + 1
      end
    elseif c == "[" then
      local t = {}
      i = skip(s, i + 1)
      if s:sub(i, i) == "]" then return t, i + 1 end
      while true do
        t[#t + 1], i = parse(s, i)
        i = skip(s, i)
        local d = s:sub(i, i)
        if d == "]" then return t, i + 1 end
        if d ~= "," then error("expected , at " .. i) end
        i = i + 1
      end
    elseif c == '"' then
      return pstring(s, i)
    elseif s:sub(i, i + 3) == "true" then return true, i + 4
    elseif s:sub(i, i + 4) == "false" then return false, i + 5
    elseif s:sub(i, i + 3) == "null" then return nil, i + 4
    else
      local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
      if not num or num == "" then error("bad value at " .. i) end
      return tonumber(num), i + #num
    end
  end
  json_decode = function(s)
    if type(s) ~= "string" then return nil end
    local ok, v = pcall(parse, s, 1)
    if ok then return v end
    return nil
  end
end

-- ============================================================
-- IP HELPERS
-- ============================================================
local function ip_to_int(s)
  if type(s) ~= "string" then return nil end
  local a, b, c, d = s:match("^%s*(%d+)%.(%d+)%.(%d+)%.(%d+)%s*$")
  if not a then return nil end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function int_to_ip(n)
  return string.format("%d.%d.%d.%d", (n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255)
end

-- Normalise "192.168.000.088" (how the Netron writes it) to "192.168.0.88".
local function norm_ip(s)
  local n = ip_to_int(s)
  return n and int_to_ip(n) or nil
end

-- Interfaces MA allows for DMX: { name, ip, mask }. Empty on some onPC setups.
local function list_interfaces()
  local out = {}
  local ifs = sget(function() return Root().Interfaces end)
  local n = ifs and sget(function() return ifs:Count() end) or 0
  for i = 1, n do
    local itf = sget(function() return ifs:Ptr(i) end)
    if itf and sget(function() return itf.AllowedForDMX end) ~= false then
      local name = sget(function() return itf.Name end) or ("If" .. i)
      local m = sget(function() return itf:Count() end) or 0
      for j = 1, m do
        local e  = sget(function() return itf:Ptr(j) end)
        local ip = e and sget(function() return e.IP end)
        if type(ip) == "string" and ip_to_int(ip) and ip ~= "0.0.0.0" and not ip:match("^127%.") then
          out[#out + 1] = { name = name, ip = ip, mask = sget(function() return e.Mask end) or "255.255.255.0" }
        end
      end
    end
  end
  return out
end

-- ============================================================
-- PERSISTENCE (device list only; port settings always come from the node)
-- ============================================================
local function cfg_path()
  local ok, rdir = false, nil
  if type(GetPath) == "function" then ok, rdir = pcall(GetPath, "resource") end
  local base = (ok and type(rdir) == "string" and rdir) or "."
  return base .. "/netron_devices.lua"
end

local function save_devices(devs)
  local t = { "return {\n" }
  for _, d in ipairs(devs) do
    t[#t + 1] = string.format("  { ip=%q, name=%q },\n", d.ip, d.name or d.ip)
  end
  t[#t + 1] = "}\n"
  local f, e = io.open(cfg_path(), "w")
  if not f then L("cannot save device list: %s", tostring(e)); return end
  f:write(table.concat(t)); f:close()
end

local function new_device(ip, name)
  return {
    ip = ip, name = name or ip, online = false, fails = 0, seen = false,
    settings = nil, info = nil, ports = nil, status = nil,
    q = {}, req = nil, since = 10000, pending = {},
  }
end

local function load_devices()
  local f = io.open(cfg_path(), "r")
  if not f then return {} end
  local src = f:read("*a"); f:close()
  local fn = load(src, "netron_devices", "t", {})
  local ok, data = pcall(fn or function() return nil end)
  local out = {}
  if ok and type(data) == "table" then
    for _, r in ipairs(data) do
      if type(r) == "table" and norm_ip(r.ip) then out[#out + 1] = new_device(norm_ip(r.ip), r.name) end
    end
  end
  L("loaded %d node(s) from %s", #out, cfg_path())
  return out
end

-- ============================================================
-- NON-BLOCKING HTTP
-- A request is a small state machine advanced once per tick: it never waits on
-- the network, so the console stays responsive even if a node vanishes.
-- ============================================================
local function http_new(ip, method, path, body, sock, max_ticks)
  local req = {
    ip = ip, state = "connect", buf = {}, ticks = 0, sock = sock, max_ticks = max_ticks or REQ_TICKS,
    data = string.format("%s %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n", method, path, ip),
  }
  if body then
    req.data = req.data .. "Content-Type: application/x-www-form-urlencoded; charset=UTF-8\r\n" ..
               "X-Requested-With: XMLHttpRequest\r\n" ..
               "Content-Length: " .. #body .. "\r\n\r\n" .. body
  else
    req.data = req.data .. "\r\n"
  end
  req.sent = 0
  if not sock then
    if not socket_lib then req.state = "fail"; req.err = "no socket library"; return req end
    local s = socket_lib.tcp()
    if not s then req.state = "fail"; req.err = "tcp() failed"; return req end
    s:settimeout(0)
    pcall(function() s:connect(ip, 80) end)
    req.sock = s
  else
    req.state = "send"
  end
  return req
end

local function http_close(req)
  if req and req.sock then pcall(function() req.sock:close() end); req.sock = nil end
end

local function http_finish(req)
  local raw = table.concat(req.buf)
  local status = tonumber(raw:match("^HTTP/%d%.%d%s+(%d+)"))
  local hdr_end = raw:find("\r\n\r\n", 1, true)
  req.status = status
  req.body = hdr_end and raw:sub(hdr_end + 4) or ""
  req.state = (status == 200) and "done" or "fail"
  if req.state == "fail" then req.err = "HTTP " .. tostring(status) end
  http_close(req)
end

-- Returns true when the request has finished (req.state = "done" | "fail").
local function http_step(req)
  if req.state == "done" or req.state == "fail" then return true end
  req.ticks = req.ticks + 1
  if req.ticks > req.max_ticks then
    req.err = "timeout (" .. req.state .. ")"; req.state = "fail"; http_close(req); return true
  end
  local s = req.sock
  if req.state == "connect" then
    local ok, peer = pcall(function() return s:getpeername() end)
    if ok and peer then req.state = "send" else return false end
  end
  if req.state == "send" then
    local i, e, partial = s:send(req.data, req.sent + 1)
    local n = i or partial or req.sent
    req.sent = n
    if e and e ~= "timeout" then req.state = "fail"; req.err = "send: " .. e; http_close(req); return true end
    if req.sent >= #req.data then req.state = "recv" else return false end
  end
  if req.state == "recv" then
    for _ = 1, 16 do
      local chunk, e, partial = s:receive(8192)
      local got = chunk or partial
      if got and #got > 0 then req.buf[#req.buf + 1] = got end
      if e == "closed" then http_finish(req); return true end
      if e == "timeout" or not chunk then break end
    end
    -- Finish early once Content-Length is satisfied (some servers keep the socket open).
    local raw = table.concat(req.buf)
    local he = raw:find("\r\n\r\n", 1, true)
    if he then
      local cl = tonumber(raw:sub(1, he):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
      if cl and #raw - (he + 3) >= cl then req.buf = { raw }; http_finish(req); return true end
    end
  end
  return false
end

-- jQuery-style form encoding (space -> +), keeping the field order of the web UI.
local function urlenc(v)
  v = tostring(v)
  v = v:gsub("[^%w%-_%.~ ]", function(c) return string.format("%%%02X", c:byte()) end)
  v = v:gsub(" ", "+")
  return v
end

local PORT_FIELDS = {
  "ptLabel", "ptMode", "ptUniverse", "ptSendValue", "ptProtocol", "ptFramerate", "ptRDM",
  "ptMergeMode", "ptMergeUniverse", "ptResendUniverse", "ptResendProtocol", "ptClonePort",
  "ptRangeFrom", "ptRangeTo", "ptOffsetAddr", "ptPriority", "ptSignallossAct",
}

local function port_form(idx, p)
  local parts = { "idx=" .. idx }
  for _, k in ipairs(PORT_FIELDS) do
    parts[#parts + 1] = k .. "=" .. urlenc(p[k] == nil and "" or p[k])
  end
  if p.ptEmergencyMode ~= nil then
    parts[#parts + 1] = "ptEmergencyMode=" .. urlenc(p.ptEmergencyMode)
    parts[#parts + 1] = "ptEmergencyLevel=" .. urlenc(p.ptEmergencyLevel or 0)
  end
  parts[#parts + 1] = "EndFlag=1"
  return table.concat(parts, "&")
end

-- ============================================================
-- NETRON MODEL HELPERS
-- ============================================================
local MODE_NAMES  = { [0] = "Disable", [1] = "Input", [2] = "Output", [3] = "Send Value" }
local PROTO_NAMES = { [0] = "Art-Net", [1] = "sACN", [2] = "None" }
local STATUS_NAMES = {
  [0] = "Disabled", [1] = "DMX Out", [2] = "RDM", [3] = "Idle",
  [4] = "DMX In", [5] = "In Idle", [6] = "Send Val", [7] = "Sig Loss",
}

local function is_clone(p) return ((tonumber(p.ptClonePort) or 0) & 0x80) ~= 0 end

-- The web UI shows Art-Net universes +1 when UniverseMode is 0 (1-based numbering).
local function artnet_offset(dev, proto)
  local um = dev.settings and tonumber(dev.settings.UniverseMode) or 0
  return (um == 0 and tonumber(proto) == 0) and 1 or 0
end
local function universe_ui(dev, p)
  return (tonumber(p.ptUniverse) or 0) + artnet_offset(dev, p.ptProtocol)
end

local function universe_shown(dev, p)
  local mode = tonumber(p.ptMode)
  if is_clone(p) or mode == 0 or mode == 3 then return nil end
  return universe_ui(dev, p)
end

-- ============================================================
-- DEVICE NETWORK QUEUE (one request at a time per node)
-- ============================================================
local dash, app       -- forward

local function enqueue(dev, method, path, body, on_done)
  dev.q[#dev.q + 1] = { method = method, path = path, body = body, cb = on_done }
end

local function on_ports(dev, req)
  local t = json_decode(req.body)
  if type(t) == "table" and #t > 0 then
    dev.ports = t
    -- Clear pending writes the node has now confirmed.
    for idx, pend in pairs(dev.pending) do
      local p = t[idx]
      if p then
        local match = true
        for k, v in pairs(pend.want) do
          if tostring(p[k]) ~= tostring(v) then match = false end
        end
        if match then dev.pending[idx] = nil; L("%s port %d confirmed by node", dev.name, idx) end
      end
    end
    dash.dirty = true
  end
end

local function poll(dev, full)
  if not dev.settings or full then
    enqueue(dev, "GET", "/Setting.json", nil, function(d, r)
      local t = json_decode(r.body)
      if type(t) == "table" then
        d.settings = t
        if (d.name == d.ip or d.name == "") and t.DeviceName then d.name = t.DeviceName end
        dash.dirty = true
      end
    end)
    enqueue(dev, "GET", "/index.json", nil, function(d, r)
      local t = json_decode(r.body)
      if type(t) == "table" then d.info = t; dash.dirty = true end
    end)
  end
  enqueue(dev, "GET", "/DMXPorts.json", nil, on_ports)
  enqueue(dev, "GET", "/DMXPortsGet.json", nil, function(d, r)
    local t = json_decode(r.body)
    if type(t) == "table" then d.status = t; dash.dirty = true end
  end)
end

local function set_online(dev, on)
  if dev.online ~= on then
    dev.online = on
    L("%s (%s) is %s", dev.name, dev.ip, on and "ONLINE" or "OFFLINE")
    dash.dirty = true; dash.list_dirty = true
  end
end

local function dev_tick(dev, is_sel)
  dev.since = dev.since + 1
  -- expire unconfirmed writes
  for idx, pend in pairs(dev.pending) do
    pend.ticks = pend.ticks + 1
    if pend.ticks > PENDING_TICKS then
      dev.pending[idx] = nil
      dash.dirty = true
      app.warn = { title = "Not confirmed",
                   msg = string.format("%s did not confirm the change on port %d.\nThe display shows what the node reports.", dev.name, idx) }
    end
  end
  if dev.req then
    if http_step(dev.req) then
      local req, job = dev.req, dev.job
      dev.req, dev.job = nil, nil
      if req.state == "done" then
        dev.fails = 0; dev.seen = true
        set_online(dev, true)
        if job.cb then pcall(job.cb, dev, req) end
      else
        dev.fails = dev.fails + 1
        L("%s %s %s failed: %s", dev.ip, job.method, job.path, tostring(req.err))
        if job.method == "POST" then
          app.warn = { title = "Write failed", msg = string.format("%s %s\n%s", dev.ip, job.path, tostring(req.err)) }
        end
        if dev.fails >= FAILS_OFFLINE then set_online(dev, false) end
        -- drop the remaining GETs of this poll round; keep queued writes
        local keep = {}
        for _, j in ipairs(dev.q) do if j.method == "POST" then keep[#keep + 1] = j end end
        dev.q = keep
      end
    end
    return
  end
  if #dev.q > 0 then
    local job = table.remove(dev.q, 1)
    dev.job = job
    dev.req = http_new(dev.ip, job.method, job.path, job.body)
    return
  end
  local every = is_sel and POLL_SEL_TICKS or POLL_OTHER_TICKS
  if dev.since >= every then
    dev.since = 0
    poll(dev, false)
  end
end

-- Queue a write of one port. `changes` = { ptUniverse=.., ptProtocol=.., ... } (device values).
local function write_port(dev, idx, changes)
  local p = dev.ports and dev.ports[idx]
  if not p then return end
  local np = {}
  for k, v in pairs(p) do np[k] = v end
  for k, v in pairs(changes) do np[k] = v end
  local body = port_form(idx, np)
  L("%s port %d write: %s", dev.name, idx, body)
  dev.pending[idx] = { want = changes, ticks = 0 }
  enqueue(dev, "POST", "/save_dmx_port", body, nil)
  enqueue(dev, "GET", "/DMXPorts.json", nil, on_ports)
  dash.dirty = true
end

-- ============================================================
-- DISCOVERY
-- ============================================================
local function artpoll_packet()
  -- "Art-Net\0", OpPoll 0x2000 (LE), ProtVer 14 (BE), Flags (reply on change), DiagPriority
  return "Art-Net\0" .. string.pack("<I2", 0x2000) .. string.pack(">I2", 14) .. string.char(0x02, 0x00)
end

local function parse_artpoll_reply(d)
  if #d < 44 or d:sub(1, 8) ~= "Art-Net\0" then return nil end
  if string.unpack("<I2", d, 9) ~= 0x2100 then return nil end
  local ip = string.format("%d.%d.%d.%d", d:byte(11), d:byte(12), d:byte(13), d:byte(14))
  local long = (#d >= 107) and d:sub(45, 108):match("^[^%z]*") or ""
  return ip, long
end

local function scan_hosts()
  local seen, hosts, seeds, bcast = {}, {}, {}, {}
  for _, itf in ipairs(list_interfaces()) do
    seeds[#seeds + 1] = itf.ip
    local ii, mi = ip_to_int(itf.ip), ip_to_int(itf.mask)
    if ii and mi then bcast[int_to_ip((ii & mi) | (~mi & 0xFFFFFFFF))] = true end
  end
  for _, d in ipairs(dash.devices) do seeds[#seeds + 1] = d.ip end
  if socket_lib and socket_lib.dns then
    local h = sget(function() return socket_lib.dns.gethostname() end)
    local ip = h and sget(function() return socket_lib.dns.toip(h) end)
    if ip and ip_to_int(ip) and not ip:match("^127%.") then seeds[#seeds + 1] = ip end
  end
  local self_ip = {}
  for _, itf in ipairs(list_interfaces()) do self_ip[itf.ip] = true end
  for _, s in ipairs(seeds) do
    local base = ip_to_int(s) & 0xFFFFFF00
    for h = 1, 254 do
      local ip = int_to_ip(base + h)
      if not seen[ip] and not self_ip[ip] then seen[ip] = true; hosts[#hosts + 1] = ip end
    end
  end
  return hosts, bcast
end

local function scan_start()
  if not socket_lib then app.warn = { title = "No network", msg = "require('socket') failed on this console." }; return end
  local hosts, bcast = scan_hosts()
  local sc = {
    hosts = hosts, next_host = 1, total = #hosts, conns = {}, probes = {}, probe_q = {},
    queued = {}, found = {}, ticks = 0, udp = nil, art_count = 0,
  }
  -- ArtPoll
  local udp = socket_lib.udp()
  if udp then
    pcall(function() udp:setoption("reuseaddr", true) end)
    pcall(function() udp:setoption("reuseport", true) end)
    pcall(function() udp:setoption("broadcast", true) end)
    local ok, e = udp:setsockname("*", ARTNET_PORT)
    if ok then
      udp:settimeout(0)
      sc.udp = udp
      local pkt = artpoll_packet()
      bcast["255.255.255.255"] = true
      bcast["2.255.255.255"] = true
      bcast["10.255.255.255"] = true
      for ip in pairs(bcast) do pcall(function() udp:sendto(pkt, ip, ARTNET_PORT) end) end
      for _, d in ipairs(dash.devices) do pcall(function() udp:sendto(pkt, d.ip, ARTNET_PORT) end) end
      L("scan: ArtPoll sent")
    else
      L("scan: UDP %d busy (%s) - MA's Art-Net probably owns it; using HTTP sweep only", ARTNET_PORT, tostring(e))
      pcall(function() udp:close() end)
    end
  end
  L("scan: sweeping %d host(s) on port 80", #hosts)
  app.scan = sc
  dash.dirty = true
end

local function scan_queue_probe(sc, ip, sock)
  if sc.queued[ip] then if sock then pcall(function() sock:close() end) end; return end
  sc.queued[ip] = true
  sc.probe_q[#sc.probe_q + 1] = { ip = ip, sock = sock }
end

local function scan_close(sc)
  for _, c in ipairs(sc.conns) do pcall(function() c.sock:close() end) end
  for _, p in ipairs(sc.probes) do http_close(p) end
  for _, p in ipairs(sc.probe_q) do if p.sock then pcall(function() p.sock:close() end) end end
  if sc.udp then pcall(function() sc.udp:close() end) end
  sc.conns, sc.probes, sc.probe_q, sc.udp = {}, {}, {}, nil
end

local function scan_tick()
  local sc = app.scan
  if not sc then return end
  sc.ticks = sc.ticks + 1
  -- 1. ArtPollReply
  if sc.udp then
    for _ = 1, 64 do
      local d, ip = sc.udp:receivefrom()
      if not d then break end
      local node_ip, long = parse_artpoll_reply(d)
      if node_ip then
        node_ip = (node_ip ~= "0.0.0.0") and node_ip or ip
        if not sc.queued[node_ip] then
          sc.art_count = sc.art_count + 1
          L("scan: Art-Net node %s '%s'", node_ip, long or "")
        end
        scan_queue_probe(sc, node_ip, nil)
      end
    end
    if sc.ticks > ARTPOLL_TICKS then pcall(function() sc.udp:close() end); sc.udp = nil end
  end
  -- 2. sweep: open new connects
  while #sc.conns < SCAN_INFLIGHT and sc.next_host <= sc.total do
    local ip = sc.hosts[sc.next_host]; sc.next_host = sc.next_host + 1
    if not sc.queued[ip] then
      local s = socket_lib.tcp()
      if s then
        s:settimeout(0)
        pcall(function() s:connect(ip, 80) end)
        sc.conns[#sc.conns + 1] = { ip = ip, sock = s, ticks = 0 }
      end
    end
  end
  -- 3. sweep: check connects
  local keep = {}
  for _, c in ipairs(sc.conns) do
    c.ticks = c.ticks + 1
    local ok, peer = pcall(function() return c.sock:getpeername() end)
    if ok and peer then
      scan_queue_probe(sc, c.ip, c.sock)         -- reuse the open socket for the probe
    elseif c.ticks > SCAN_CONN_TICKS then
      pcall(function() c.sock:close() end)
    else
      keep[#keep + 1] = c
    end
  end
  sc.conns = keep
  -- 4. probes: GET /Setting.json, then GET /DMXPorts.json to be sure the node
  --    has configurable DMX ports (NETRON switches like the NS8 answer Setting.json too).
  while #sc.probes < PROBE_INFLIGHT and #sc.probe_q > 0 do
    local p = table.remove(sc.probe_q, 1)
    if p.stage2 then
      local r = http_new(p.ip, "GET", "/DMXPorts.json", nil, nil, PROBE_TICKS)
      r.stage2 = p.stage2
      sc.probes[#sc.probes + 1] = r
    else
      sc.probes[#sc.probes + 1] = http_new(p.ip, "GET", "/Setting.json", nil, p.sock, PROBE_TICKS)
    end
  end
  local pk = {}
  for _, r in ipairs(sc.probes) do
    if http_step(r) then
      local t = (r.state == "done") and json_decode(r.body) or nil
      if r.stage2 then
        local st = r.stage2
        if type(t) == "table" and #t > 0 and type(t[1]) == "table" and t[1].ptUniverse ~= nil then
          sc.found[#sc.found + 1] = { ip = r.ip, name = st.DeviceName or st.DeviceType, settings = st }
          L("scan: found %s '%s' at %s (%d ports)", st.DeviceType, tostring(st.DeviceName), r.ip, #t)
        else
          L("scan: %s at %s has no DMX port table - skipped", tostring(st.DeviceType), r.ip)
        end
      elseif type(t) == "table" and type(t.DeviceType) == "string" and t.DeviceType:upper():find("^NETRON") then
        sc.probe_q[#sc.probe_q + 1] = { ip = r.ip, stage2 = t }
      end
    else
      pk[#pk + 1] = r
    end
  end
  sc.probes = pk
  -- progress
  local pct = sc.total > 0 and math.floor((sc.next_host - 1) * 100 / sc.total) or 100
  if #sc.probes > 0 or #sc.probe_q > 0 then pct = math.min(pct, 99) end
  if pct ~= sc.pct then sc.pct = pct; dash.scan_dirty = true end
  -- done?
  if sc.next_host > sc.total and #sc.conns == 0 and #sc.probes == 0 and #sc.probe_q == 0 and not sc.udp then
    scan_close(sc)
    local added = 0
    for _, f in ipairs(sc.found) do
      local have = false
      for _, d in ipairs(dash.devices) do if d.ip == f.ip then have = true end end
      if not have then
        local d = new_device(f.ip, f.name)
        d.settings = f.settings
        dash.devices[#dash.devices + 1] = d
        added = added + 1
      end
    end
    if added > 0 then save_devices(dash.devices) end
    L("scan: done - %d Netron node(s), %d new (%d Art-Net replies)", #sc.found, added, sc.art_count)
    app.scan = nil
    app.warn = { title = "Discover",
                 msg = string.format("Found %d Netron node(s), %d new.", #sc.found, added) }
    dash.list_dirty = true; dash.dirty = true; dash.scan_dirty = true
    if dash.sel == 0 and #dash.devices > 0 then dash.sel = 1 end
  end
end

local function scan_cancel()
  if app.scan then scan_close(app.scan); app.scan = nil; L("scan: cancelled") end
  dash.scan_dirty = true
end

-- ============================================================
-- LAYOUT
-- ============================================================
local WIN_W, WIN_H = 1000, 626
local INNER_H = WIN_H - 60
local BTN_H, LBL_H = 40, 26
local LEFT_W = 168
local RX = 200                 -- right panel x
local RW = WIN_W - RX - 50     -- right panel width (750); 50 px clears the DialogFrame padding
local SB_DISC_Y = INNER_H - 30 - BTN_H
local SB_ADD_Y  = SB_DISC_Y - BTN_H - 8
local LIST_Y    = 10
local DEV_ROW   = 46
local DEV_PER_PAGE = math.floor((SB_ADD_Y - 8 - LIST_Y) / DEV_ROW)

-- table columns (x relative to RX)
local COLS = {
  { key = "port",  title = "Port",     x = 0,   w = 70  },
  { key = "label", title = "Label",    x = 76,  w = 170 },
  { key = "mode",  title = "Mode",     x = 252, w = 120 },
  { key = "proto", title = "Protocol", x = 378, w = 120 },
  { key = "univ",  title = "Universe", x = 504, w = 120 },
  { key = "stat",  title = "Status",   x = 630, w = RW - 630 },
}
local TABLE_Y = 132

dash = {
  devices = {}, sel = 0, page = 0,
  base = nil, left = nil, right = nil,
  dev_of = {}, act_of = {}, cells = {},
  dirty = false, list_dirty = false, scan_dirty = false,
}
app = { done = false, actions = {}, scan = nil, warn = nil }

local function add(parent, class, cfg)
  local child
  local ok, e = pcall(function()
    child = parent:Append(class)
    if cfg then cfg(child) end
  end)
  if not ok then L("append %s failed: %s", class, tostring(e)) end
  return child
end

local function label(host, x, y, w, h, text, color, bg)
  return add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = x, y, w, h or LBL_H
    o.Text = text or ""
    pcall(function() o.BackColor = bg or C_TRANS; o.Interactive = false end)
    if color then pcall(function() o.TextColor = color end) end
  end)
end

-- Button that dispatches through dash.act_of[tostring(btn)] -> action table.
local function button(host, x, y, w, h, text, action, bg)
  local b = add(host, "Button", function(o)
    o.X, o.Y, o.W, o.H = x, y, w, h or BTN_H
    o.Text = text or ""
    o.PluginComponent = my_handle
    o.Clicked = "OnAction"
    if bg then pcall(function() o.BackColor = bg end) end
  end)
  if b and action then dash.act_of[tostring(b)] = action end
  return b
end

local function set_cell(o, text, bg, fg)
  if not o then return end
  pcall(function()
    if o.Text ~= text then o.Text = text end
    o.BackColor = bg or C_OFF
    o.TextColor = fg or "Global.Text"
  end)
end

-- ---------- left panel ----------
local function build_left()
  local lh = dash.left
  if not lh then return end
  pcall(function() lh:ClearUIChildren() end)
  dash.dev_of = {}
  local n = #dash.devices
  local pages = math.max(1, math.ceil(n / DEV_PER_PAGE))
  dash.page = math.min(math.max(0, dash.page), pages - 1)
  local first = dash.page * DEV_PER_PAGE + 1
  local last = math.min(n, first + DEV_PER_PAGE - 1)
  for i = first, last do
    local d = dash.devices[i]
    local y = LIST_Y + (i - first) * DEV_ROW
    label(lh, 12, y, 8, BTN_H, "", nil, d.online and C_ON or C_ERR)
    local b = button(lh, 24, y, LEFT_W - 12, BTN_H, d.name .. "\n" .. d.ip, { kind = "select", i = i },
                     i == dash.sel and C_OFF or C_DEAD)
    if b and not d.online then pcall(function() b.TextColor = "Global.LabelText" end) end
  end
  if pages > 1 then
    local py = SB_ADD_Y - BTN_H - 8
    button(lh, 12, py, 54, BTN_H, "<", { kind = "page", d = -1 })
    label(lh, 66, py + 7, 60, LBL_H, string.format("%d/%d", dash.page + 1, pages))
    button(lh, 126, py, 54, BTN_H, ">", { kind = "page", d = 1 })
  end
  dash.list_dirty = false
end

local function scan_text()
  local sc = app.scan
  if sc then return string.format("Scanning %d%%  (tap to stop)", sc.pct or 0) end
  return "Discover"
end

local function update_scan_button()
  if dash.scan_btn then pcall(function() dash.scan_btn.Text = scan_text() end) end
  if dash.scan_fill then
    local pct = app.scan and (app.scan.pct or 0) or 0
    pcall(function() dash.scan_fill.W = math.max(0, math.floor(pct / 100 * LEFT_W)) end)
  end
  dash.scan_dirty = false
end

-- ---------- right panel ----------
local function port_cells(dev, idx)
  local p = dev.ports and dev.ports[idx]
  local st = dev.status and dev.status[idx]
  local pend = dev.pending[idx]
  local c = {}
  if not p then return nil end
  local mode = tonumber(p.ptMode) or 0
  local clone = is_clone(p)
  c.port  = { "Port " .. idx }
  c.label = { tostring(p.ptLabel or "") }
  if clone then
    c.mode = { "Clone P" .. (((tonumber(p.ptClonePort) or 0) & 0x7F) + 1) }
  else
    c.mode = { MODE_NAMES[mode] or ("Mode " .. mode) }
  end
  if clone or mode == 0 or mode == 3 then
    c.proto = { "-", C_DEAD }
    c.univ  = { mode == 3 and ("Val " .. tostring(p.ptSendValue)) or "-", C_DEAD }
  else
    c.proto = { PROTO_NAMES[tonumber(p.ptProtocol)] or tostring(p.ptProtocol) }
    c.univ  = { tostring(universe_shown(dev, p)) }
  end
  if pend then
    for _, k in ipairs({ "mode", "proto", "univ", "label" }) do
      local field = ({ mode = "ptMode", proto = "ptProtocol", univ = "ptUniverse", label = "ptLabel" })[k]
      if pend.want[field] ~= nil then c[k][2] = C_PEND; c[k][3] = "Global.Background" end
    end
  end
  local s = st and tonumber(st.gtPortStatus)
  local stxt = s and (STATUS_NAMES[s] or ("Status " .. s)) or "?"
  if st and tonumber(st.gtPortDeviceCount) and tonumber(st.gtPortDeviceCount) > 0 then
    stxt = stxt .. "  RDM:" .. st.gtPortDeviceCount
  end
  local sbg = C_DEAD
  if s == 1 or s == 2 or s == 4 or s == 6 then sbg = C_ON
  elseif s == 3 or s == 5 then sbg = C_IDLE
  elseif s == 7 then sbg = C_ERR end
  if not dev.online then sbg = C_DEAD end
  c.stat = { stxt, sbg }
  return c
end

local function header_text(dev)
  local s, i = dev.settings or {}, dev.info or {}
  local parts = { dev.ip }
  if s.DeviceType then table.insert(parts, 1, s.DeviceType) end
  if i.FirmwareVer then parts[#parts + 1] = "FW " .. i.FirmwareVer end
  if i.MACAddress then parts[#parts + 1] = i.MACAddress end
  return table.concat(parts, "   |   ")
end

local function build_right()
  local rh = dash.right
  if not rh then return end
  pcall(function() rh:ClearUIChildren() end)
  dash.cells = {}
  local dev = dash.devices[dash.sel]
  if not dev then
    label(rh, RX, 200, RW, LBL_H, "No Netron nodes yet - tap Discover, or + to add one by IP.", "Global.LabelText")
    dash.shape = nil
    return
  end
  dash.hdr_name = label(rh, RX, 10, RW - 150, 32, dev.name)
  dash.hdr_state = label(rh, RX + RW - 140, 10, 140, 32, dev.online and "ONLINE" or "OFFLINE", nil,
                         dev.online and C_ON or C_ERR)
  dash.hdr_info = label(rh, RX, 46, RW, LBL_H, header_text(dev), "Global.LabelText")
  local bw = math.floor((RW - 3 * 8) / 4)
  button(rh, RX,                  80, bw, BTN_H, "Fill Universes...", { kind = "fill" })
  button(rh, RX + (bw + 8),       80, bw, BTN_H, "Rename",            { kind = "rename" })
  button(rh, RX + 2 * (bw + 8),   80, bw, BTN_H, "Change IP...",      { kind = "ip" })
  button(rh, RX + 3 * (bw + 8),   80, bw, BTN_H, "Refresh",           { kind = "refresh" })
  for _, col in ipairs(COLS) do
    label(rh, RX + col.x, TABLE_Y, col.w, LBL_H, col.title, "Global.LabelText")
  end
  local n = dev.ports and #dev.ports or 0
  if n == 0 then
    label(rh, RX, TABLE_Y + 40, RW, LBL_H,
          dev.online and "Reading ports..." or "Waiting for the node to answer on " .. dev.ip .. " ...",
          "Global.LabelText")
    dash.shape = dev.ip .. "|0"
    return
  end
  local avail = INNER_H - 30 - (TABLE_Y + 32)
  local row = math.min(BTN_H + 6, math.floor(avail / n))
  local h = math.max(24, row - 6)
  for idx = 1, n do
    local y = TABLE_Y + 32 + (idx - 1) * row
    local c = port_cells(dev, idx)
    local cells = {}
    for _, col in ipairs(COLS) do
      local v = c[col.key]
      local editable = (col.key == "label" or col.key == "mode" or
                        ((col.key == "proto" or col.key == "univ") and v[2] ~= C_DEAD))
      local o
      if editable then
        o = button(rh, RX + col.x, y, col.w, h, v[1], { kind = col.key, idx = idx }, v[2] or C_OFF)
      else
        o = label(rh, RX + col.x, y, col.w, h, v[1], nil, v[2] or C_DEAD)
      end
      set_cell(o, v[1], v[2] or (editable and C_OFF or C_DEAD), v[3])
      cells[col.key] = { obj = o, editable = editable }
    end
    dash.cells[idx] = cells
  end
  dash.shape = dev.ip .. "|" .. n
end

-- Update texts/colours in place; full rebuild only when the table shape changes.
local function refresh_right()
  local dev = dash.devices[dash.sel]
  local n = dev and dev.ports and #dev.ports or 0
  local shape = dev and (dev.ip .. "|" .. n) or nil
  if shape ~= dash.shape then build_right(); dash.dirty = false; return end
  if not dev then dash.dirty = false; return end
  pcall(function()
    dash.hdr_name.Text = dev.name
    dash.hdr_state.Text = dev.online and "ONLINE" or "OFFLINE"
    dash.hdr_state.BackColor = dev.online and C_ON or C_ERR
    dash.hdr_info.Text = header_text(dev)
  end)
  for idx = 1, n do
    local c = port_cells(dev, idx)
    local cells = dash.cells[idx]
    if c and cells then
      for _, col in ipairs(COLS) do
        local v, cell = c[col.key], cells[col.key]
        local editable_now = (col.key == "label" or col.key == "mode" or
                              ((col.key == "proto" or col.key == "univ") and v[2] ~= C_DEAD))
        if editable_now ~= cell.editable then build_right(); dash.dirty = false; return end
        set_cell(cell.obj, v[1], v[2] or (cell.editable and C_OFF or C_DEAD), v[3])
      end
    end
  end
  dash.dirty = false
end

local function base_alive()
  local ok, v = pcall(function() return dash.base.W end)
  return ok and v ~= nil
end

local function build(display)
  local overlay = display.ScreenOverlay
  if not overlay then L("no ScreenOverlay"); return false end
  pcall(function() overlay:ClearUIChildren() end)
  dash.act_of = {}
  local base = overlay:Append("BaseInput")
  if not base then return false end
  dash.base = base
  base.W, base.H = WIN_W, WIN_H
  pcall(function() base.Columns = 1; base.Rows = 2 end)
  pcall(function() base[1][1].SizePolicy = "Fixed"; base[1][1].Size = "60" end)
  pcall(function() base[1][2].SizePolicy = "Stretch" end)
  pcall(function() base.AutoClose = false; base.AlignmentH = "Center"; base.AlignmentV = "Center" end)
  add(base, "TitleBar", function(tb)
    tb.Anchors = "0,0"
    pcall(function() tb.Columns = 2; tb.Rows = 1 end)
    pcall(function() tb[2][2].SizePolicy = "Fixed"; tb[2][2].Size = "50" end)
    local t = tb:Append("TitleButton")
    pcall(function() t.Anchors = "0,0" end)
    t.Text = "Netron Monitor"
    local x = tb:Append("CloseButton")
    pcall(function() x.Anchors = "1,0" end)
  end)
  local frame = add(base, "DialogFrame", function(f)
    pcall(function() f.Anchors = "0,1"; f.W = "100%"; f.H = "100%" end)
  end)
  local host = frame or base

  dash.left = add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 0, 0, RX - 10, INNER_H
    pcall(function() o.BackColor = C_TRANS; o.Interactive = false end)
  end)
  local half = math.floor((LEFT_W - 4) / 2)
  local rm = button(host, 12, SB_ADD_Y, half, BTN_H, "", { kind = "remove" })
  add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 12 + math.floor((half - 28) / 2), SB_ADD_Y + 6, 28, 28
    pcall(function() o.BackColor = C_ERR; o.Texture = "minus"; o.Interactive = false end)
  end)
  button(host, 12 + half + 4, SB_ADD_Y, half, BTN_H, "", { kind = "add" })
  add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 12 + half + 4 + math.floor((half - 28) / 2), SB_ADD_Y + 6, 28, 28
    pcall(function() o.BackColor = C_ON; o.Texture = "plus"; o.Interactive = false end)
  end)
  label(host, 12, SB_DISC_Y, LEFT_W, BTN_H, "", nil, C_OFF)
  dash.scan_fill = label(host, 12, SB_DISC_Y, 0, BTN_H, "", nil, C_ON)
  dash.scan_btn = button(host, 12, SB_DISC_Y, LEFT_W, BTN_H, scan_text(), { kind = "scan" }, C_TRANS)

  dash.right = add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 0, 0, WIN_W, INNER_H
    pcall(function() o.BackColor = C_TRANS; o.Interactive = false end)
  end)
  build_left()
  build_right()
  update_scan_button()
  pcall(function() base:WaitInit() end)
  return true
end

-- ============================================================
-- SIGNALS (handlers only record the click; the main loop does the work so
-- dialogs run in the plugin's own coroutine)
-- ============================================================
signalTable.OnAction = function(caller)
  local a = dash.act_of[tostring(caller)]
  if a then app.actions[#app.actions + 1] = a end
end

-- ============================================================
-- ACTIONS
-- ============================================================
local function popup(display, title, items)
  local ok, idx, val = pcall(PopupInput, { title = title, caller = display, items = items })
  if not ok then L("PopupInput failed: %s", tostring(idx)); return nil end
  if type(val) == "string" and val ~= "" then return val end
  if type(idx) == "number" then return items[idx] end
  return nil
end

local function confirm(title, msg)
  if type(Confirm) == "function" then return Confirm(title, msg) end
  return true
end

-- The node's own web UI accepts 1-32767 for both protocols.
local function universe_limits(dev, proto)
  return 1, 32767
end

local function do_action(display, a)
  local k = a.kind
  if k == "select" then
    dash.sel = a.i; dash.devices[a.i].since = 10000
    build_left(); build_right(); return
  elseif k == "page" then
    dash.page = dash.page + a.d; build_left(); return
  elseif k == "scan" then
    if app.scan then scan_cancel() else scan_start() end
    update_scan_button(); return
  elseif k == "add" then
    local res = TextInput("Add Netron by IP address", "192.168.0.")
    local ip = norm_ip(res)
    if not ip then if res and res ~= "" then app.warn = { title = "Add", msg = "Not a valid IP: " .. res } end; return end
    for i, d in ipairs(dash.devices) do if d.ip == ip then dash.sel = i; build_left(); build_right(); return end end
    dash.devices[#dash.devices + 1] = new_device(ip)
    dash.sel = #dash.devices
    save_devices(dash.devices)
    build_left(); build_right(); return
  elseif k == "remove" then
    local d = dash.devices[dash.sel]
    if not d then return end
    if not confirm("Remove node", "Remove " .. d.name .. " (" .. d.ip .. ") from this list?\nThe node itself is not changed.") then return end
    if d.req then http_close(d.req) end
    table.remove(dash.devices, dash.sel)
    dash.sel = math.min(dash.sel, #dash.devices)
    save_devices(dash.devices)
    build_left(); build_right(); return
  end

  local dev = dash.devices[dash.sel]
  if not dev then return end
  if k == "refresh" then
    dev.settings = nil; dev.since = 0; poll(dev, true); return
  elseif k == "rename" then
    local res = TextInput("List name for " .. dev.ip, dev.name)
    if res and res ~= "" then dev.name = res; save_devices(dash.devices); build_left(); dash.dirty = true end
    return
  elseif k == "ip" then
    local res = TextInput("Node IP (list only - set the node's own IP on the node)", dev.ip)
    local ip = norm_ip(res)
    if ip and ip ~= dev.ip then
      if dev.req then http_close(dev.req); dev.req = nil end
      dev.ip = ip; dev.online = false; dev.ports = nil; dev.settings = nil; dev.q = {}; dev.since = 10000
      save_devices(dash.devices); build_left(); build_right()
    end
    return
  end

  if not dev.online or not dev.ports then
    app.warn = { title = "Offline", msg = dev.name .. " is not answering - can't change ports." }
    return
  end

  if k == "fill" then
    local first = nil
    for _, p in ipairs(dev.ports) do
      if tonumber(p.ptMode) == 2 and not is_clone(p) then first = universe_ui(dev, p); break end
    end
    local res = TextInput("Start universe for output ports 1.." .. #dev.ports .. " (consecutive)", tostring(first or 1))
    local start = tonumber(res)
    if not start then return end
    start = math.floor(start)
    local n = 0
    for idx, p in ipairs(dev.ports) do
      if tonumber(p.ptMode) == 2 and not is_clone(p) then
        local ui = start + n
        local lo, hi = universe_limits(dev, p.ptProtocol)
        if ui < lo or ui > hi then
          app.warn = { title = "Fill", msg = string.format("Universe %d is out of range (%d-%d) for port %d.", ui, lo, hi, idx) }
          return
        end
        local raw = ui - artnet_offset(dev, p.ptProtocol)
        if raw ~= tonumber(p.ptUniverse) then write_port(dev, idx, { ptUniverse = raw }) end
        n = n + 1
      end
    end
    L("%s: fill from %d over %d output port(s)", dev.name, start, n)
    return
  end

  local idx = a.idx
  local p = dev.ports[idx]
  if not p then return end
  if k == "univ" then
    local cur = universe_ui(dev, p)
    local lo, hi = universe_limits(dev, p.ptProtocol)
    local res = TextInput(string.format("%s  Port %d  %s universe (%d-%d)", dev.name, idx,
                          PROTO_NAMES[tonumber(p.ptProtocol)] or "", lo, hi), tostring(cur))
    local ui = tonumber(res)
    if not ui then return end
    ui = math.floor(ui)
    if ui < lo or ui > hi then
      app.warn = { title = "Universe", msg = string.format("%d is out of range (%d-%d).", ui, lo, hi) }
      return
    end
    if ui ~= cur then write_port(dev, idx, { ptUniverse = ui - artnet_offset(dev, p.ptProtocol) }) end
  elseif k == "proto" then
    local v = popup(display, string.format("%s  Port %d  protocol", dev.name, idx), { "sACN", "Art-Net" })
    local np = (v == "sACN") and 1 or (v == "Art-Net") and 0 or nil
    if np == nil or np == tonumber(p.ptProtocol) then return end
    -- keep the universe number the user sees the same across the protocol change
    local ui = universe_ui(dev, p)
    local lo, hi = universe_limits(dev, np)
    ui = math.max(lo, math.min(hi, ui))
    write_port(dev, idx, { ptProtocol = np, ptUniverse = ui - artnet_offset(dev, np) })
  elseif k == "mode" then
    local v = popup(display, string.format("%s  Port %d  mode", dev.name, idx), { "Output", "Input", "Disable" })
    local nm = ({ Output = 2, Input = 1, Disable = 0 })[v or ""]
    if nm == nil then return end
    if nm == tonumber(p.ptMode) and not is_clone(p) then return end
    local ch = { ptMode = nm }
    if is_clone(p) then ch.ptClonePort = idx - 1 end   -- leave clone mode: point at itself
    write_port(dev, idx, ch)
  elseif k == "label" then
    local res = TextInput(string.format("%s  Port %d  label", dev.name, idx), tostring(p.ptLabel or ""))
    if not res or res == tostring(p.ptLabel) then return end
    if #res < 1 or #res > 12 or not res:match("^[%w%-_ ]+$") then
      app.warn = { title = "Label", msg = "1-12 characters: letters, numbers, space, - and _ only." }
      return
    end
    write_port(dev, idx, { ptLabel = res })
  end
end

local function show_warn(w)
  L("%s: %s", w.title, w.msg)
  pcall(function()
    MessageBox({ title = w.title, message = w.msg, commands = { { value = 1, name = "OK" } }, timeout = 4000 })
  end)
end

-- ============================================================
-- MAIN
-- ============================================================
local function close_all()
  if app.scan then scan_close(app.scan); app.scan = nil end
  for _, d in ipairs(dash.devices) do
    if d.req then http_close(d.req); d.req = nil end
    d.q = {}
  end
end

local function Main(display_handle)
  L("start")
  if not socket_lib then L("WARNING: require('socket') failed - networking disabled") end
  setup_colors()
  local display = display_handle or (GetFocusDisplay and GetFocusDisplay())
  if not display then L("no display"); return end

  dash.devices = load_devices()
  dash.sel = (#dash.devices > 0) and 1 or 0
  dash.page = 0
  app.done, app.actions, app.scan, app.warn = false, {}, nil, nil
  if not build(display) then return end
  if #dash.devices == 0 then scan_start(); update_scan_button() end

  while not app.done do
    coroutine.yield(YIELD_S)
    if not base_alive() then L("window closed"); break end

    if app.warn then local w = app.warn; app.warn = nil; show_warn(w) end
    if #app.actions > 0 then
      local a = table.remove(app.actions, 1)
      local ok, e = pcall(do_action, display, a)
      if not ok then L("action %s failed: %s", tostring(a.kind), tostring(e)) end
    end

    if app.scan then scan_tick() end
    for i, d in ipairs(dash.devices) do dev_tick(d, i == dash.sel) end

    if dash.list_dirty then build_left() end
    if dash.dirty then refresh_right() end
    if dash.scan_dirty then update_scan_button() end
  end
  close_all()
  pcall(function() CloseAllOverlays() end)
  L("end")
end

local function Cleanup()
  close_all()
  if type(CloseAllOverlays) == "function" then pcall(CloseAllOverlays) end
end

return Main, Cleanup
