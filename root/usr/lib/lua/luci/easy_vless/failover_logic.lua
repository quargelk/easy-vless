-- Easy VLESS 1.3.0: decisions of the latency based Automatic Failover.
--
-- Pure: no UCI, no shell, no clock of its own (tests/failover-test.lua). The
-- daemon (/usr/share/easy_vless/failover.lua) calls step() with what it read
-- from the router and gives it an environment:
--   env.now()           seconds, monotonic
--   env.probe(ids)      test these servers now: { [id] = { ok, delay } }, or
--                       nil when no valid result is possible right now (the
--                       service restarted meanwhile, another operation runs)
--   env.switch(id, from) make id the server of Main Router -> Default and
--                       verify it: "ok", "failed" (the previous server is
--                       in place again) or "aborted" (the user changed
--                       something meanwhile)
--   env.persist(manual, active)  remember the manually selected non-favorite
--                       server ("" = none) and the server in use
--   env.log(event)      { reason, result, from, to, delay, error }
--
-- Only favorite servers are ever switched to. Direct and Block are never used
-- instead of a server, and a working server is never replaced only because
-- another one answers faster.

local M = {}

M.DEFAULTS = { threshold = 800, interval = 60, reconnect_delay = 10, failures = 2, cooldown = 60 }
M.RANGES = {
	threshold = { 100, 10000 },     -- ms
	interval = { 15, 3600 },        -- s
	reconnect_delay = { 0, 600 },   -- s
	failures = { 1, 10 },
	cooldown = { 0, 3600 },         -- s
}
M.RETRY = 10                        -- s: a check that could not run

-- The settings in effect: a missing or unreadable value is the default, a
-- value outside its range the nearest limit.
function M.settings(raw)
	local out = {}
	for key, default in pairs(M.DEFAULTS) do
		local v = tonumber(raw and raw[key])
		if not v or v ~= v then v = default end
		v = math.floor(v)
		local min, max = M.RANGES[key][1], M.RANGES[key][2]
		out[key] = (v < min and min) or (v > max and max) or v
	end
	return out
end

local Controller = {}
Controller.__index = Controller

function M.new(env)
	local c = setmetatable({ env = env }, Controller)
	c:reset()
	c.status = "starting"
	return c
end

-- Forget counters and pending work (not the cooldown of a switch).
function Controller:reset()
	self.fails = 0
	self.phase = "monitoring"       -- monitoring | confirming | searching
	self.confirm_at = nil
	self.outage = false             -- a failure was reported in the log
	self.removed = false            -- the server in use was deleted
end

local function good(r, threshold)
	return r ~= nil and r.ok and r.delay ~= nil and r.delay <= threshold
end

-- The acceptable servers of a probe, fastest first (equal: list order).
function M.rank(ids, results, threshold)
	local list = {}
	for i, id in ipairs(ids) do
		local r = results[id]
		if good(r, threshold) then list[#list + 1] = { id = id, delay = r.delay, i = i } end
	end
	table.sort(list, function(a, b)
		if a.delay ~= b.delay then return a.delay < b.delay end
		return a.i < b.i
	end)
	return list
end

function Controller:idle(status)
	self:reset()
	self.status = status
	self.last = nil
end

function Controller:report(reason, result, from, to, delay, err)
	self.env.log({ reason = reason, result = result, from = from, to = to, delay = delay, error = err })
end

-- Try the candidates, fastest first. Returns true when switched.
function Controller:try(candidates, from, reason, snap)
	for _, c in ipairs(candidates) do
		local res = self.env.switch(c.id, from)
		if res == "ok" then
			self:report(reason, "switched", from, c.id, c.delay)
			self.env.persist("", c.id)
			self:reset()
			self.status = "ok"
			self.cooldown_until = self.env.now() + snap.settings.cooldown
			self.last = { id = c.id, ok = true, delay = c.delay, time = self.env.now() }
			self.last_switch = { from = from, to = c.id, delay = c.delay, reason = reason }
			return true
		elseif res == "aborted" then
			self:reset()
			return true
		end
		self:report("switch_failed", "kept", from, c.id, c.delay, "switching to the server failed")
	end
	return false
end

-- Look for a favorite to use instead of the current one.
function Controller:search(snap, ids, reason)
	local from = snap.current
	if #ids > 0 then
		local results = self.env.probe(ids)
		if not results then return M.RETRY end
		local candidates = M.rank(ids, results, snap.settings.threshold)
		if #candidates > 0 and self:try(candidates, from, reason, snap) then
			return snap.settings.interval
		end
	end
	self.phase = "searching"
	self.status = "no_candidates"
	if not self.outage then
		self.outage = true
		self:report("no_candidates", "kept", from, nil, nil)
	end
	return snap.settings.interval
end

-- One check. snap:
--   enabled, running        the switch of the feature and of the service
--   settings                M.settings()
--   current                 Main Router -> Default (or the main server)
--   servers                 { [id] = { favorite = bool } }
--   favorites               ids, in list order
--   manual, active          env.persist()ed values
-- Returns the seconds to the next step.
function Controller:step(snap)
	local s, now = snap.settings, self.env.now()
	if not snap.enabled then self:idle("disabled") return M.RETRY end
	if not snap.running then self:idle("stopped") return M.RETRY end

	local current = snap.current or ""
	-- Direct, Block, a URL Test group, ... : not one server to watch
	local missing = false
	if not snap.servers[current] then
		if current == "" or current:sub(1, 1) == "_" or snap.other then
			self:idle("not_applicable")
			return s.interval
		end
		missing = true
	end

	-- somebody else changed the server in use since the last step
	local manual, active = snap.manual or "", snap.active or ""
	if active ~= "" and current ~= active then
		self:reset()
		if snap.servers[active] and not missing then
			manual = snap.servers[current].favorite and "" or current
			self:report("manual", "selected", active, current, nil)
		else
			manual = ""
			self.removed = true
		end
		self.env.persist(manual, current)
	elseif active == "" then
		self.env.persist(manual, current)
	end
	if manual ~= "" and (manual ~= current or (snap.servers[current] and snap.servers[current].favorite)) then
		manual = ""
		self.env.persist(manual, current)
	end
	if manual ~= "" then
		self:idle("paused")
		return s.interval
	end

	if #snap.favorites == 0 then
		local logged = self.status == "no_favorites"
		self:idle("no_favorites")
		if not logged then self:report("no_candidates", "kept", current, nil, nil, "no favorite servers") end
		return s.interval
	end

	local others = {}
	for _, id in ipairs(snap.favorites) do
		if id ~= current then others[#others + 1] = id end
	end

	-- the server in use is not a favorite (never selected by hand): use one
	if missing or not snap.servers[current].favorite then
		return self:search(snap, others, (missing or self.removed) and "removed" or "not_favorite")
	end

	if self.phase == "confirming" and now < self.confirm_at then
		return self.confirm_at - now
	end

	local results = self.env.probe({ current })
	if not results then return M.RETRY end
	local r = results[current] or { ok = false }
	self.last = { id = current, ok = r.ok and true or false, delay = r.ok and r.delay or nil, time = now }

	if good(r, s.threshold) then
		if self.outage or self.phase ~= "monitoring" then
			self:report("restored", "kept", current, nil, r.delay)
		end
		self:reset()
		self.status = "ok"
		return s.interval
	end

	self.fails = self.fails + 1
	local reason = r.ok and "latency" or "unavailable"
	if self.phase == "monitoring" then
		if self.fails < s.failures then
			self.status = "degraded"
			return s.interval
		end
		self.phase = "confirming"
		self.confirm_at = now + s.reconnect_delay
		if s.reconnect_delay > 0 then
			self.status = "confirming"
			return s.reconnect_delay
		end
	end

	if #others == 0 then return self:search(snap, others, reason) end

	-- after a switch only a server that does not answer at all is replaced
	-- before the cooldown ends
	if r.ok and self.cooldown_until and now < self.cooldown_until then
		self.phase = "searching"
		self.status = "cooldown"
		return math.min(s.interval, self.cooldown_until - now)
	end

	return self:search(snap, others, reason)
end

return M
