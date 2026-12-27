#!/usr/bin/lua
-- Easy VLESS 1.3.0: the Automatic Failover service (procd,
-- /etc/init.d/easy_vless_failover). Decisions: luci/easy_vless/failover_logic.lua.
--
--   failover.lua run      the service: checks the server in use and switches
--   failover.lua status   settings, state and event log as JSON (LuCI)
--   failover.lua apply    give the running instance the configuration that
--                         matches the saved settings (after "Save")
--
-- State and log live in /var/run (RAM); UCI is written only when the server is
-- switched or the user selects another one. Servers are tested by test.sh, the
-- same way as Test and Test All; the main sing-box is not touched by a test.

local nixio = require "nixio"
local nfs = require "nixio.fs"
local jsonc = require "luci.jsonc"
local uci = require "uci"
local logic = require "luci.easy_vless.failover_logic"

local CONFIG = "easy_vless"
local APP = "/usr/share/easy_vless/app.sh"
local TEST = "/usr/share/easy_vless/test.sh"
local TMP = "/tmp/etc/" .. CONFIG
local PID_FILE = "/var/run/" .. CONFIG .. ".pid"
local DIR = "/var/run/" .. CONFIG .. "_failover"
local RESULTS = "/var/run/" .. CONFIG .. "_test/r/"
local MAX_EVENTS = 50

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

-- A fresh read of the configuration: what the logic needs, plus where the
-- server in use is stored.
local function read_config()
	local c = uci.cursor()
	local all = c:get_all(CONFIG) or {}
	local global, failover = {}, all.failover or {}
	local servers, order = {}, {}
	for name, s in pairs(all) do
		if s[".type"] == "global" then global = s end
		if s[".type"] == "nodes" and (s.protocol == "vless" or s.protocol == "trojan") then
			servers[name] = { favorite = s.favorite == "1", name = s.remarks or name }
			order[#order + 1] = { id = name, index = s[".index"] or 0 }
		end
	end
	table.sort(order, function(a, b) return a.index < b.index end)
	local favorites = {}
	for _, o in ipairs(order) do
		if servers[o.id].favorite then favorites[#favorites + 1] = o.id end
	end

	local main = global.node and all[global.node]
	local section, option, current = global[".name"], "node", global.node
	if main and main.protocol == "_shunt" then
		section, option, current = global.node, "default_node", main.default_node
	end
	current = current or ""
	return {
		enabled = failover.enabled == "1",
		service_enabled = global.enabled == "1",
		settings = logic.settings(failover),
		servers = servers,
		favorites = favorites,
		current = current,
		-- a section that exists but is not a single server (URL Test group)
		other = all[current] ~= nil and servers[current] == nil,
		manual = failover.manual_node,
		active = failover.active_node,
		section = section,
		option = option,
	}
end

local function set_option(section, option, value)
	local c = uci.cursor()
	if value == nil or value == "" then
		c:delete(CONFIG, section, option)
	else
		c:set(CONFIG, section, option, value)
	end
	return c:commit(CONFIG)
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

function env.persist(manual, active)
	local cfg = read_config()
	if (cfg.manual or "") ~= manual then set_option("failover", "manual_node", manual) end
	if (cfg.active or "") ~= active then set_option("failover", "active_node", active) end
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

function env.switch(id, from)
	local cfg = read_config()
	-- the user may have changed something while the servers were tested
	if not cfg.enabled or not cfg.service_enabled or cfg.current ~= from
		or not cfg.servers[id] or not cfg.servers[id].favorite or not cfg.section then
		return "aborted"
	end
	if service_busy() or subscribe_busy() or not main_pid() then return "aborted" end

	local function store(value)
		return set_option(cfg.section, cfg.option, value)
	end

	local info = selector_info()
	if info and info.members[id] then
		-- the server is part of the running configuration: select it there,
		-- without a restart, and save it only once it has proved to work (a
		-- failed attempt writes nothing to flash)
		local previous
		local code, proxy = clash("GET", "/proxies/" .. urlencode(info.selector))
		if code == 200 and type(proxy) == "table" then previous = proxy.now end
		local result = "failed"
		if select_member(info, info.members[id]) and verify(id, info.members[id]) then
			if read_config().current ~= from then
				result = "aborted"
			elseif store(id) then
				return "ok"
			end
		end
		if previous then select_member(info, previous) end
		return result
	end

	-- a favorite added since the last start: load it (app.sh reload checks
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
	local code, proxy = clash("GET", "/proxies/" .. urlencode(info.selector))
	if code == 200 and type(proxy) == "table" and proxy.now ~= tag then select_member(info, tag) end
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
		return id and cfg.servers[id] and cfg.servers[id].name or id
	end
	local entry = {
		time = os.time(), reason = e.reason, result = e.result, error = e.error, delay = e.delay,
		from = e.from, to = e.to, from_name = name(e.from), to_name = name(e.to),
	}
	events[#events + 1] = entry
	while #events > MAX_EVENTS do table.remove(events, 1) end
	writefile(DIR .. "/events.json", jsonc.stringify(events))
	-- the system log: names and reasons only, no connection settings
	local msg = string.format("Automatic Failover: %s (%s)", e.reason, e.result)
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
	if c.last_switch and not c.last_switch.time then c.last_switch.time = wall end
	writefile(DIR .. "/status.json", jsonc.stringify({
		state = c.status,
		current = cfg.current,
		current_name = cfg.servers[cfg.current] and cfg.servers[cfg.current].name or nil,
		favorites = #cfg.favorites,
		fails = c.fails,
		last = last and { id = last.id, ok = last.ok, delay = last.delay, time = at(last.time) } or nil,
		last_switch = c.last_switch,
		next_check = wall + delay,
		cooldown_until = (c.cooldown_until and c.cooldown_until > now) and at(c.cooldown_until) or nil,
	}))
end

-- ---------------------------------------------------------------- service

local function run()
	nfs.mkdirr(DIR)
	local lock = nixio.open(DIR .. "/daemon.lock", "w")
	if not lock or not lock:lock("tlock") then
		io.stderr:write("Easy VLESS: Automatic Failover is already running\n")
		os.exit(1)
	end
	load_events()
	local c = logic.new(env)
	-- what makes the next check due at once. A change of the favorite list
	-- alone does not, while the server in use is being watched: it would count
	-- as another check of that server.
	local function signature(cfg)
		local server = cfg.servers[cfg.current]
		local watching = c.status == "ok" or c.status == "degraded" or c.status == "confirming"
		return table.concat({ tostring(cfg.enabled), tostring(cfg.service_enabled), cfg.current,
			cfg.manual or "", tostring(server and server.favorite), jsonc.stringify(cfg.settings),
			watching and "" or table.concat(cfg.favorites, " ") }, "|")
	end
	while true do
		local cfg = read_config()
		cfg.running = cfg.service_enabled and main_pid() ~= nil
		if cfg.running and cfg.enabled and not service_busy() then sync_selector(cfg) end
		local ok, delay = pcall(c.step, c, cfg)
		if not ok then
			os.execute("logger -t easy_vless " .. q("Automatic Failover: " .. tostring(delay):sub(1, 300)))
			delay = logic.RETRY
		end
		cfg = read_config()
		delay = math.max(1, delay)
		write_status(c, cfg, delay)
		local seen, due = signature(cfg), uptime() + delay
		-- states in which the step has stored the server in use: another one
		-- now was selected meanwhile (also while servers were being tested)
		local tracking = c.status ~= "stopped" and c.status ~= "disabled" and c.status ~= "not_applicable"
		while uptime() < due do
			nixio.nanosleep(2)
			local fresh = read_config()
			if signature(fresh) ~= seen or (tracking and fresh.active and fresh.active ~= fresh.current) then break end
		end
	end
end

local function status()
	local cfg = read_config()
	local state = jsonc.parse(readfile(DIR .. "/status.json") or "")
	local t = jsonc.parse(readfile(DIR .. "/events.json") or "")
	local alive = ok_call("busybox pgrep -f " .. q("failover\\.lua run"))
	print(jsonc.stringify({
		ok = true,
		enabled = cfg.enabled,
		service_enabled = cfg.service_enabled,
		running = alive,
		settings = cfg.settings,
		current = cfg.current,
		manual = cfg.manual,
		favorites = #cfg.favorites,
		status = alive and type(state) == "table" and state or nil,
		events = type(t) == "table" and t or {},
		now = os.time(),
	}))
end

local function apply()
	local cfg = read_config()
	if not cfg.service_enabled or not main_pid() then return end
	local info = selector_info()
	local wanted = cfg.enabled and cfg.servers[cfg.current] ~= nil
	-- only when the running configuration does not match
	local stale = (wanted and not info) or (not wanted and info)
	if wanted and info then
		for _, id in ipairs(cfg.favorites) do
			if not info.members[id] then stale = true end
		end
	end
	if stale then reload() end
end

local cmd = arg[1]
if cmd == "run" then
	run()
elseif cmd == "status" then
	status()
elseif cmd == "apply" then
	apply()
else
	io.stderr:write("usage: failover.lua run | status | apply\n")
	os.exit(1)
end
