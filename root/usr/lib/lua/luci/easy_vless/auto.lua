-- Easy VLESS 1.4.0: the "Automatic" routing target and what Automatic
-- Selection does to the configuration.
--
-- "Automatic" is one virtual node (config nodes 'automatic', protocol
-- "_auto"). Main Router -> Default, any rule, or the main node can point to
-- it; util_sing-box.lua generates one sing-box selector for it, so a change of
-- the server changes every one of them at once without rewriting a target.
--
-- Pure like nodes.lua: the functions read a list of sections (tables with
-- ".name" and ".type", in file order) and return a plan
--   { add = { { name, type, options } }, set = { { section, option, value } } }
-- (value nil = delete the option); execute() writes it with a UCI cursor.

local logic = require "luci.easy_vless.failover_logic"

local M = {}

M.ID = "automatic"
M.CONFIG = "easy_vless"

local function find(sections, name)
	for _, s in ipairs(sections) do
		if s[".name"] == name then return s end
	end
end

local function is_server(s)
	return s ~= nil and s[".type"] == "nodes" and (s.protocol == "vless" or s.protocol == "trojan")
end
M.is_server = is_server

local function as_list(v)
	if type(v) == "table" then return v end
	if v == nil or v == "" then return {} end
	return { v }
end

-- The sections of a UCI cursor in file order.
function M.sections(cursor)
	local list = {}
	for _, s in pairs(cursor:get_all(M.CONFIG) or {}) do list[#list + 1] = s end
	table.sort(list, function(a, b) return (a[".index"] or 0) < (b[".index"] or 0) end)
	return list
end

-- What a target value is.
function M.kind(sections, value)
	if value == nil or value == "" then return "none" end
	if value == "_direct" then return "direct" end
	if value == "_blackhole" then return "block" end
	if value == "_default" then return "default" end
	if value == M.ID then return "automatic" end
	local s = find(sections, value)
	if is_server(s) then return "server" end
	if s and s.protocol == "_urltest" then return "group" end
	return "other"
end

local function global_of(sections)
	for _, s in ipairs(sections) do
		if s[".type"] == "global" then return s end
	end
	return {}
end

-- The places that name a server: Default and the rules of Main Router, or the
-- main node when no routing is used.
--   { key, section, option, value, kind, name }
function M.targets(sections)
	local global = global_of(sections)
	local main = global.node and find(sections, global.node)
	local out = {}
	local function add(key, section, option, value, name)
		out[#out + 1] = { key = key, section = section, option = option, value = value or "",
			kind = M.kind(sections, value), name = name }
	end
	if main and main.protocol == "_shunt" then
		add("default", main[".name"], "default_node", main.default_node or "_direct")
		for _, r in ipairs(sections) do
			if r[".type"] == "shunt_rules" and (main.shunt_group or "") == (r.group or "") then
				add(r[".name"], main[".name"], r[".name"], main[r[".name"]], r.remarks or r[".name"])
			end
		end
	elseif global[".name"] then
		add("node", global[".name"], "node", global.node)
	end
	return out
end

-- Everything Automatic Selection needs to know about the configuration.
function M.state(sections)
	local failover = find(sections, "failover") or {}
	local settings = logic.settings(failover)
	local list, servers, names = {}, {}, {}
	for _, s in ipairs(sections) do
		if is_server(s) then
			list[#list + 1] = { id = s[".name"], favorite = s.favorite == "1", custom = s.auto_candidate == "1",
				group = s.group, subscribed = s.add_mode == "2" }
			servers[s[".name"]] = true
			names[s[".name"]] = s.remarks or s[".name"]
		end
	end
	local sub = failover.subscription and find(sections, failover.subscription)
	local group = sub and sub[".type"] == "subscribe_list" and sub.remark or ""
	local targets = M.targets(sections)
	local used = false
	for _, t in ipairs(targets) do
		if t.kind == "automatic" then used = true end
	end
	return {
		enabled = failover.enabled == "1",
		paused = failover.paused == "1",
		service_enabled = global_of(sections).enabled == "1",
		settings = settings,
		list = list,
		servers = servers,
		names = names,
		subscription = failover.subscription,
		subscription_name = group,
		candidates = logic.candidates(list, settings.source, group),
		targets = targets,
		used = used,
		current = failover.active_node or "",
		manual = failover.manual_node or "",
		previous = as_list(failover.previous),
	}
end

local function plan() return { add = {}, set = {} } end

local function set(p, section, option, value)
	p.set[#p.set + 1] = { section, option, value }
end

local function ensure(sections, p)
	if not find(sections, M.ID) then
		p.add[#p.add + 1] = { M.ID, "nodes", { remarks = "Automatic", type = "sing-box", protocol = "_auto" } }
	end
	if not find(sections, "failover") then
		p.add[#p.add + 1] = { "failover", "failover", { enabled = "0" } }
	end
end

function M.plan_ensure(sections)
	local p = plan()
	ensure(sections, p)
	return p
end

local function previous_map(list)
	local map, order = {}, {}
	for _, entry in ipairs(list) do
		local key, value = entry:match("^([%w_]+)=([%w_]+)$")
		if key then
			if map[key] == nil then order[#order + 1] = key end
			map[key] = value
		end
	end
	return map, order
end

local function previous_list(map, order)
	local out = {}
	for _, key in ipairs(order) do
		if map[key] then out[#out + 1] = key .. "=" .. map[key] end
	end
	return #out > 0 and out or nil
end

-- Route the given targets (keys; nil = every target that names a server)
-- through Automatic. Direct, Block, "as Default" and unset rules are never
-- changed; a URL Test group only when its key is listed.
function M.plan_apply(sections, keys)
	local p = plan()
	ensure(sections, p)
	local state = M.state(sections)
	local wanted
	if keys then
		wanted = {}
		for _, k in ipairs(keys) do wanted[k] = true end
	end
	local map, order = previous_map(state.previous)
	local changed, active = 0, nil
	for _, t in ipairs(state.targets) do
		local take
		if wanted then
			take = wanted[t.key] and (t.kind == "server" or t.kind == "group")
		else
			take = t.kind == "server"
		end
		if take then
			if map[t.key] == nil then order[#order + 1] = t.key end
			map[t.key] = t.value
			set(p, t.section, t.option, M.ID)
			changed = changed + 1
			-- continue with the server that carried the main connection
			if t.kind == "server" and (not active or t.key == "default" or t.key == "node") then
				active = t.value
			end
		end
	end
	if changed > 0 then
		set(p, "failover", "previous", previous_list(map, order))
		if not state.servers[state.current] and active then
			set(p, "failover", "active_node", active)
		end
	end
	p.changed = changed
	return p
end

-- Switch Automatic Selection off. restore = true: the targets it took over get
-- their previous value back; every other use of Automatic (and all of them
-- when restore is false) gets the server that is in use now, so nothing points
-- to Automatic afterwards and nothing goes direct that did not before.
function M.plan_disable(sections, restore)
	local p = plan()
	local state = M.state(sections)
	local map = previous_map(state.previous)
	local fallback = state.servers[state.current] and state.current or state.candidates[1] or (state.list[1] and state.list[1].id)
	for _, t in ipairs(state.targets) do
		if t.kind == "automatic" then
			local value = restore and map[t.key] or nil
			local kind = value and M.kind(sections, value)
			if kind ~= "server" and kind ~= "group" then value = fallback end
			-- no server left at all: block, never direct
			set(p, t.section, t.option, value or "_blackhole")
		end
	end
	ensure(sections, p)
	set(p, "failover", "enabled", "0")
	set(p, "failover", "previous", nil)
	set(p, "failover", "paused", nil)
	set(p, "failover", "manual_node", nil)
	return p
end

-- A server chosen by hand while Automatic is in use.
function M.plan_select(sections, id)
	local state = M.state(sections)
	if not state.servers[id] then return nil end
	local p = plan()
	ensure(sections, p)
	local candidate = false
	for _, c in ipairs(state.candidates) do
		if c == id then candidate = true end
	end
	set(p, "failover", "active_node", id)
	set(p, "failover", "manual_node", (not candidate) and id or nil)
	return p
end

function M.execute(cursor, p)
	for _, a in ipairs(p.add) do
		cursor:set(M.CONFIG, a[1], a[2])
		for k, v in pairs(a[3]) do cursor:set(M.CONFIG, a[1], k, v) end
	end
	for _, c in ipairs(p.set) do
		if c[3] == nil then
			cursor:delete(M.CONFIG, c[1], c[2])
		else
			cursor:set(M.CONFIG, c[1], c[2], c[3])
		end
	end
	if #p.add == 0 and #p.set == 0 then return true end
	return cursor:commit(M.CONFIG)
end

return M
