#!/usr/bin/lua
-- Easy VLESS 1.4.0: the Automatic Selection service (procd,
-- /etc/init.d/easy_vless_failover) and the actions behind its LuCI page.
-- Decisions: luci/easy_vless/failover_logic.lua, configuration changes:
-- luci/easy_vless/auto.lua.
--
--   failover.lua run              the service: checks, tests and switches
--   failover.lua status           settings, state, targets and event log (JSON)
--   failover.lua apply            give the running instance the configuration
--                                 that matches the saved settings
--   failover.lua enable [keys]    switch on; keys (comma separated targets,
--                                 "all" = every target that names a server)
--                                 are routed through Automatic
--   failover.lua targets <keys>   route more targets through Automatic
--   failover.lua disable restore|keep
--   failover.lua select <id>      use this server now (by hand)
--   failover.lua pause | resume
--   failover.lua command best|next   the buttons, run by the service
--
-- State and log live in /var/run (RAM); UCI is written only when the server is
-- switched or the user changes something. Servers are tested by test.sh, the
-- same way as Test and Test All; the main sing-box is not touched by a test.

local nixio = require "nixio"
local nfs = require "nixio.fs"
local jsonc = require "luci.jsonc"
local uci = require "uci"
local logic = require "luci.easy_vless.failover_logic"
local auto = require "luci.easy_vless.auto"

local CONFIG = "easy_vless"
local APP = "/usr/share/easy_vless/app.sh"
local TEST = "/usr/share/easy_vless/test.sh"
local TMP = "/tmp/etc/" .. CONFIG
local PID_FILE = "/var/run/" .. CONFIG .. ".pid"
local DIR = "/var/run/" .. CONFIG .. "_failover"
local RESULTS = "/var/run/" .. CONFIG .. "_test/r/"
local MAX_EVENTS = 50
local COMMAND = DIR .. "/command"

local function readfile(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local d = f:read("*a")
	f:close()
	return d
end

local function writefile(path, data)
	local f = io.open(path .. ".tmp", "w")
	if not f then return false end
	f:write(data)
	f:close()
	return os.rename(path .. ".tmp", path)
end

local function uptime()
	local info = nixio.sysinfo()
	return info and info.uptime or os.time()
end

local function q(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function sh(cmd)
	local p = io.popen(cmd .. " 2>/dev/null")
	if not p then return "" end
	local out = p:read("*a") or ""
	p:close()
	return out
end

-- exit status 0?
local function ok_call(cmd)
	local a = os.execute(cmd .. " >/dev/null 2>&1")
	return a == true or a == 0
end

local function valid_id(id)
	return type(id) == "string" and id:match("^[%w_]+$") ~= nil
end

-- ---------------------------------------------------------------- router state

-- A fresh read of the configuration.
local function read_config()
	return auto.state(auto.sections(uci.cursor()))
end

-- Apply a plan of auto.lua.
local function change(make)
	local c = uci.cursor()
	local p = make(auto.sections(c))
	if not p then return false end
	return auto.execute(c, p), p
end

local function set_failover(option, value)
	return change(function(sections)
		return { add = auto.plan_ensure(sections).add, set = { { "failover", option, value } } }
	end)
end

local function main_pid()
	local pid = (readfile(PID_FILE) or ""):match("^%s*(%d+)")
	if pid and nfs.access("/proc/" .. pid) then return pid end
	return nil
end

-- a start, stop or restart of the service is in progress
-- (the lock file of the init script exists only while it is held; it must not
-- be created here, stop() waits for it)
local function service_busy()
	local lock = "/var/lock/" .. CONFIG .. ".lock"
	return nfs.access(lock) and not ok_call("flock -n " .. lock .. " true")
end

local function subscribe_busy()
	local pid = (readfile("/var/lock/" .. CONFIG .. "_subscribe.lock") or ""):match("^%s*(%d+)")
	return pid ~= nil and nfs.access("/proc/" .. pid)
end

local function cache_var(key)
	return (readfile(TMP .. "/var") or ""):match("\n?" .. key .. '="([^"\n]*)"')
end

-- The selector of the running configuration: { selector, members = { id ->
-- outbound tag } }, or nil (started before Automatic Failover was enabled).
local function selector_info()
	local path = cache_var("easy_vless_main_config")
	local meta = path and jsonc.parse(readfile(path .. ".meta") or "")
	if type(meta) == "table" and type(meta.failover) == "table" and type(meta.failover.members) == "table" then
		return meta.failover
	end
	return nil
end

-- ---------------------------------------------------------------- Clash API

local function clash(method, path, body)
	local port, secret = (readfile(TMP .. "/clash_api") or ""):match("^(%d+)%s+(%x+)")
	if not port then return nil end
	local cmd = "curl -s -m 10 -w '\\n%{http_code}' -X " .. method .. " -H " .. q("Authorization: Bearer " .. secret)
	if body then
		cmd = cmd .. " -H 'Content-Type: application/json' -d " .. q(jsonc.stringify(body))
	end
	local out = sh(cmd .. " " .. q("http://127.0.0.1:" .. port .. path))
	local data, code = out:match("^(.*)\n(%d+)%s*$")
	return tonumber(code), data and jsonc.parse(data) or nil
end

local function urlencode(s)
	return (tostring(s):gsub("[^%w%-%._~]", function(c)
		return string.format("%%%02X", c:byte())
	end))
end

local function select_member(info, tag)
	if clash("PUT", "/proxies/" .. urlencode(info.selector), { name = tag }) ~= 204 then return false end
	local code, proxy = clash("GET", "/proxies/" .. urlencode(info.selector))
	return code == 200 and type(proxy) == "table" and proxy.now == tag
end

-- Connections that still go through a server that failed: close them, so the
-- programs open new ones through the server in use now. (A planned change
-- leaves open connections where they are.)
local function close_connections(tag)
	local code, data = clash("GET", "/connections")
	if code ~= 200 or type(data) ~= "table" then return end
	local n = 0
	for _, conn in ipairs(data.connections or {}) do
		for _, chain in ipairs(conn.chains or {}) do
			if chain == tag and n < 500 then
				n = n + 1
				clash("DELETE", "/connections/" .. urlencode(conn.id))
				break
			end
		end
	end
end

local function test_url()
	local c = uci.cursor()
	local mode = c:get(CONFIG, "global_test", "url_mode")
	if mode == "cloudflare" then return "https://cp.cloudflare.com/generate_204" end
	if mode == "custom" then
		local url = c:get(CONFIG, "global_test", "url_custom") or ""
		if url:match("^https?://[%w%.%-%[%]:]+[%w%._~:/?#@!$&()*+,;=%%-]*$") then return url end
	end
	return "https://www.gstatic.com/generate_204"
end

-- ---------------------------------------------------------------- environment

local env = {}

function env.now()
	return uptime()
end

function env.probe(ids)
	local list = {}
	for _, id in ipairs(ids) do
		if valid_id(id) then list[#list + 1] = id end
	end
	if #list == 0 then return {} end
	local pid, started = main_pid(), os.time()
	if not pid or service_busy() then return nil end
	os.execute(TEST .. " probe " .. table.concat(list, " ") .. " >/dev/null 2>&1")
	-- the service was restarted or stopped meanwhile: these results say
	-- nothing about the instance that runs now
	if main_pid() ~= pid or service_busy() then return nil end
	local results, fresh = {}, 0
	for _, id in ipairs(list) do
		local r = jsonc.parse(readfile(RESULTS .. id .. ".json") or "")
		if type(r) == "table" and (tonumber(r.time) or 0) >= started - 1 then
			-- no statement about the server
			if r.error_kind ~= "busy" and r.error_kind ~= "url" and r.error_kind ~= "no_backend" then
				results[id] = { ok = r.ok and true or false, delay = tonumber(r.delay) }
				fresh = fresh + 1
			end
		end
	end
	if fresh == 0 then return nil end
	return results
end

function env.wall()
	return os.time()
end

function env.random(n)
	return math.random(n)
end

function env.persist(manual, active)
	local cfg = read_config()
	if cfg.manual ~= manual then set_failover("manual_node", manual ~= "" and manual or nil) end
	if cfg.current ~= active then set_failover("active_node", active ~= "" and active or nil) end
end

-- Does the server that was just selected work? Asked of the running instance
-- (Clash API delay test of its outbound). sing-box only tests https URLs
-- there, so another test URL is checked with a temporary instance.
local function verify(id, tag)
	local url = test_url()
	if url:match("^https://") then
		local code, data = clash("GET", "/proxies/" .. urlencode(tag) .. "/delay?timeout=5000&url=" .. urlencode(url))
		return code == 200 and type(data) == "table" and tonumber(data.delay) ~= nil
	end
	local results = env.probe({ id })
	return results == nil or (results[id] ~= nil and results[id].ok)
end

-- Reload the main instance (app.sh reload: only sing-box is replaced, the
-- firewall rules stay, so nothing goes around the proxy meanwhile).
local function reload()
	return ok_call(APP .. " reload")
end

local function selected(info)
	local code, proxy = clash("GET", "/proxies/" .. urlencode(info.selector))
	if code == 200 and type(proxy) == "table" then return proxy.now end
	return nil
end

function env.switch(id, from, reason)
	local cfg = read_config()
	-- the user may have changed something while the servers were tested
	if not cfg.enabled or cfg.paused or not cfg.service_enabled or not cfg.used
		or cfg.current ~= from or not cfg.servers[id] then
		return "aborted"
	end
	if service_busy() or subscribe_busy() or not main_pid() then return "aborted" end

	local function store(value)
		return set_failover("active_node", value ~= "" and value or nil)
	end
	local failed_server = reason == "unavailable" or reason == "removed"

	local info = selector_info()
	if info and info.members[id] then
		-- the server is part of the running configuration: select it there,
		-- without a restart, and save it only once it has proved to work (a
		-- failed attempt writes nothing to flash)
		local previous = selected(info)
		local result = "failed"
		if select_member(info, info.members[id]) and verify(id, info.members[id]) then
			if read_config().current ~= from then
				result = "aborted"
			elseif store(id) then
				if failed_server and previous and previous ~= info.members[id] then close_connections(previous) end
				return "ok"
			end
		end
		if previous then select_member(info, previous) end
		return result
	end

	-- a server added since the last start: load it (app.sh reload checks
	-- the new configuration first and keeps the old instance if it fails)
	if not store(id) then return "failed" end
	if reload() then
		info = selector_info()
		if not info or not info.members[id] or verify(id, info.members[id]) then
			return "ok"
		end
	end
	store(from)
	reload()
	return "failed"
end

-- The server that is checked must be the one in use: a selection saved but not
-- applied yet is selected in the running instance when it is part of it.
local function sync_selector(cfg)
	local info = selector_info()
	local tag = info and info.members[cfg.current]
	if not tag then return end
	local now = selected(info)
	if now and now ~= tag then select_member(info, tag) end
end

-- ---------------------------------------------------------------- log, status

local events = {}

local function load_events()
	local t = jsonc.parse(readfile(DIR .. "/events.json") or "")
	events = type(t) == "table" and t or {}
end

function env.log(e)
	local cfg = read_config()
	local function name(id)
		return id and id ~= "" and (cfg.names[id] or id) or nil
	end
	local entry = {
		time = os.time(), reason = e.reason, result = e.result, error = e.error, delay = e.delay,
		from = e.from, to = e.to, from_name = name(e.from), to_name = name(e.to),
	}
	events[#events + 1] = entry
	while #events > MAX_EVENTS do table.remove(events, 1) end
	writefile(DIR .. "/events.json", jsonc.stringify(events))
	-- the system log: names and reasons only, no connection settings
	local msg = string.format("Automatic Selection: %s (%s)", e.reason, e.result)
	if e.from then msg = msg .. ", from [" .. tostring(name(e.from)) .. "]" end
	if e.to then msg = msg .. " to [" .. tostring(name(e.to)) .. "]" end
	if e.delay then msg = msg .. ", " .. e.delay .. " ms" end
	os.execute("logger -t easy_vless " .. q(msg:gsub("%c", " ")))
end

local function write_status(c, cfg, delay)
	local now, wall = uptime(), os.time()
	local function at(t)
		return t and math.floor(wall + (t - now)) or nil
	end
	local last = c.last
	local up, tested = c:counts(cfg.candidates)
	local switch = c.last_switch
	if switch then
		switch = { from = switch.from, to = switch.to, delay = switch.delay, reason = switch.reason, time = switch.time,
			from_name = cfg.names[switch.from], to_name = cfg.names[switch.to] }
	end
	writefile(DIR .. "/status.json", jsonc.stringify({
		state = c.status,
		fails = c.fails,
		available = up,
		tested = tested,
		testing = c.job ~= nil,
		clock_unset = c.clock_unset and true or false,
		last = last and { id = last.id, ok = last.ok, delay = last.delay, time = at(last.time) } or nil,
		last_switch = switch,
		next_check = c.check_at and at(c.check_at) or (delay > 0 and wall + delay or nil),
		next_scan = c.scan_at and at(c.scan_at) or nil,
		next_schedule = c.next_schedule,
		cooldown_until = (c.cooldown_until and c.cooldown_until > now) and at(c.cooldown_until) or nil,
	}))
end

-- ---------------------------------------------------------------- service

local function file_state(path)
	local st = nfs.stat(path)
	return st and (st.mtime .. ":" .. st.size .. ":" .. st.ino) or "-"
end

local function run()
	nfs.mkdirr(DIR)
	local lock = nixio.open(DIR .. "/daemon.lock", "w")
	if not lock or not lock:lock("tlock") then
		io.stderr:write("Easy VLESS: Automatic Selection is already running\n")
		os.exit(1)
	end
	load_events()
	os.remove(COMMAND)
	math.randomseed(os.time() + uptime())
	local c = logic.new(env)

	local cfg, seen
	local function load()
		seen = file_state("/etc/config/" .. CONFIG)
		cfg = read_config()
	end
	load()
	while true do
		local running = cfg.service_enabled and main_pid() ~= nil
		if running and cfg.enabled and cfg.used and not service_busy() then sync_selector(cfg) end
		local command = (readfile(COMMAND) or ""):match("^(%a+)")
		os.remove(COMMAND)
		local snap = {
			enabled = cfg.enabled, running = running, paused = cfg.paused, used = cfg.used,
			settings = cfg.settings, servers = cfg.servers, candidates = cfg.candidates,
			current = cfg.current, manual = cfg.manual, command = command,
		}
		local ok, delay = pcall(c.step, c, snap)
		if not ok then
			os.execute("logger -t easy_vless " .. q("Automatic Selection: " .. tostring(delay):sub(1, 300)))
			c.job = nil
			delay = logic.RETRY
		end
		delay = math.max(0, delay)
		load()
		write_status(c, cfg, delay)
		-- until then, or until something changes: the configuration, a
		-- button, or the service started / stopped
		local due, pid = uptime() + delay, main_pid()
		if delay == 0 then nixio.nanosleep(0, 200000000) end
		while uptime() < due do
			nixio.nanosleep(2)
			if nfs.access(COMMAND) or main_pid() ~= pid or file_state("/etc/config/" .. CONFIG) ~= seen then break end
		end
		if file_state("/etc/config/" .. CONFIG) ~= seen then load() end
	end
end

local function daemon_alive()
	return ok_call("busybox pgrep -f " .. q("failover\\.lua run"))
end

local function status()
	local cfg = read_config()
	local state = jsonc.parse(readfile(DIR .. "/status.json") or "")
	local t = jsonc.parse(readfile(DIR .. "/events.json") or "")
	local alive = daemon_alive()
	local targets = {}
	for _, x in ipairs(cfg.targets) do
		targets[#targets + 1] = { key = x.key, name = x.name, value = x.value, kind = x.kind }
	end
	local previous = {}
	for _, entry in ipairs(cfg.previous) do previous[#previous + 1] = entry end
	print(jsonc.stringify({
		ok = true,
		enabled = cfg.enabled,
		paused = cfg.paused,
		service_enabled = cfg.service_enabled,
		service_running = main_pid() ~= nil,
		running = alive,
		settings = {
			mode = cfg.settings.mode, source = cfg.settings.source, threshold = cfg.settings.threshold,
			interval = cfg.settings.interval, tolerance = cfg.settings.tolerance,
			scan_interval = cfg.settings.scan_interval,
		},
		features = logic.features(cfg.settings),
		current = cfg.current,
		current_name = cfg.names[cfg.current],
		manual = cfg.manual,
		candidates = #cfg.candidates,
		servers = #cfg.list,
		favorites = #logic.candidates(cfg.list, "favorites"),
		subscription_name = cfg.subscription_name,
		targets = targets,
		previous = previous,
		status = alive and type(state) == "table" and state or nil,
		events = type(t) == "table" and t or {},
		now = os.time(),
	}))
end

-- Give the running instance the configuration that matches the saved
-- settings. force: the targets changed, always reload.
local function apply(force)
	local cfg = read_config()
	if not cfg.service_enabled or not main_pid() then return end
	local info = selector_info()
	local stale = force
	if cfg.used and not info then stale = true end
	if cfg.used and info and cfg.current ~= "" and not info.members[cfg.current] then stale = true end
	if not cfg.used and info then stale = true end
	if stale then
		reload()
	elseif cfg.used then
		sync_selector(cfg)
	end
end

local function service(action)
	if nfs.access("/etc/init.d/easy_vless_failover") then
		ok_call("/etc/init.d/easy_vless_failover " .. action)
	end
end

local function reply(ok, err, extra)
	local t = extra or {}
	t.ok = ok and true or false
	t.error = err
	print(jsonc.stringify(t))
end

local function keys_of(value)
	if value == "all" then return nil end
	local keys = {}
	for k in tostring(value or ""):gmatch("[%w_]+") do keys[#keys + 1] = k end
	return keys
end

local actions = {}

function actions.enable(value)
	local keys = keys_of(value)
	local ok, p = change(function(sections)
		local plan = auto.plan_apply(sections, keys)
		plan.set[#plan.set + 1] = { "failover", "enabled", "1" }
		plan.set[#plan.set + 1] = { "failover", "paused", nil }
		return plan
	end)
	if not ok then return reply(false, "commit") end
	apply(p.changed > 0)
	service("restart")
	reply(true, nil, { changed = p.changed })
end

function actions.targets(value)
	local keys = keys_of(value)
	local ok, p = change(function(sections) return auto.plan_apply(sections, keys) end)
	if not ok then return reply(false, "commit") end
	if p.changed > 0 then apply(true) end
	reply(true, nil, { changed = p.changed })
end

function actions.disable(value)
	if value ~= "restore" and value ~= "keep" then return reply(false, "action") end
	local ok = change(function(sections) return auto.plan_disable(sections, value == "restore") end)
	if not ok then return reply(false, "commit") end
	service("restart")
	os.remove(DIR .. "/status.json")
	apply(true)
	reply(true)
end

function actions.select(id)
	if not valid_id(id) then return reply(false, "unknown") end
	local ok = change(function(sections) return auto.plan_select(sections, id) end)
	if not ok then return reply(false, "unknown") end
	apply(false)
	reply(true)
end

function actions.pause()
	reply(set_failover("paused", "1"))
end

function actions.resume()
	change(function(sections)
		return { add = auto.plan_ensure(sections).add, set = { { "failover", "paused", nil }, { "failover", "manual_node", nil } } }
	end)
	reply(true)
end

function actions.command(value)
	if value ~= "best" and value ~= "next" then return reply(false, "action") end
	local cfg = read_config()
	if not (cfg.enabled and cfg.used and daemon_alive() and main_pid()) then return reply(false, "not_running") end
	nfs.mkdirr(DIR)
	reply(writefile(COMMAND, value .. "\n"))
end

local cmd = arg[1]
if cmd == "run" then
	run()
elseif cmd == "status" then
	status()
elseif cmd == "apply" then
	apply()
elseif actions[cmd] then
	actions[cmd](arg[2])
else
	io.stderr:write("usage: failover.lua run | status | apply | enable | targets | disable | select | pause | resume | command\n")
	os.exit(1)
end
