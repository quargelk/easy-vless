-- Easy VLESS 1.4.0: decisions of Automatic Selection (failover, best latency,
-- scheduled and hybrid).
--
-- Pure: no UCI, no shell; time and tests come from the environment
-- (tests/failover-test.lua). The daemon (/usr/share/easy_vless/failover.lua)
-- calls step() with what it read from the router:
--   env.now()           seconds, monotonic (timers)
--   env.wall()          seconds since the epoch (the schedule)
--   env.probe(ids)      test these servers now: { [id] = { ok, delay } }, or
--                       nil when no valid result is possible right now (the
--                       service restarted meanwhile, another operation runs)
--   env.switch(id, from, reason) make id the server of the Automatic target and verify
--                       it: "ok", "failed" (the previous server is in place
--                       again) or "aborted" (the user changed something)
--   env.persist(manual, active)  remember a manually selected server outside
--                       the candidates ("" = none) and the server in use
--   env.log(event)      { reason, result, from, to, delay, error }
--   env.random(n)       an integer 1..n
--
-- Only candidate servers are ever switched to, and nothing is ever replaced by
-- Direct.

local M = {}

M.DEFAULTS = {
	mode = "failover", source = "favorites",
	threshold = 800, interval = 60, reconnect_delay = 5, failures = 2, cooldown = 60,
	tolerance = 50, scan_interval = 300,
	hybrid_monitor = true, hybrid_optimize = false, schedule_enabled = false,
	schedule_type = "daily", schedule_every = 6, schedule_action = "fastest", schedule_force = false,
}
M.RANGES = {
	threshold = { 100, 10000 },     -- ms
	interval = { 15, 3600 },        -- s
	reconnect_delay = { 0, 600 },   -- s
	failures = { 1, 10 },
	cooldown = { 0, 3600 },         -- s
	tolerance = { 0, 5000 },        -- ms
	scan_interval = { 60, 86400 },  -- s
	schedule_every = { 1, 1440 },   -- minutes or hours
}
M.CHOICES = {
	mode = { failover = true, latency = true, scheduled = true, hybrid = true },
	source = { favorites = true, all = true, custom = true, subscription = true },
	schedule_type = { daily = true, weekdays = true, minutes = true, hours = true },
	schedule_action = { fastest = true, random = true, next = true },
}
M.RETRY = 10                        -- s: a check that could not run
M.BATCH = 8                         -- servers tested in one step
M.RECHECK = 10 -- s between a failed check and the next one
M.GRACE = 600                       -- s: a scheduled time older than this is missed
M.CLOCK_MIN = 1767225600            -- 2026-01-01: before it the clock is not set

local function list_of(v)
	if type(v) == "table" then return v end
	if type(v) ~= "string" then return {} end
	local out = {}
	for part in v:gmatch("%S+") do out[#out + 1] = part end
	return out
end

-- "HH:MM" list in minutes of the day, sorted; unreadable values are dropped.
function M.times(v)
	local seen, out = {}, {}
	for _, t in ipairs(list_of(v)) do
		local h, m = tostring(t):match("^(%d%d?):(%d%d)$")
		h, m = tonumber(h), tonumber(m)
		if h and h < 24 and m < 60 and not seen[h * 60 + m] then
			seen[h * 60 + m] = true
			out[#out + 1] = h * 60 + m
		end
	end
	table.sort(out)
	return out
end

-- Days of the week, 1 = Monday ... 7 = Sunday.
function M.days(v)
	local set = {}
	for _, d in ipairs(list_of(v)) do
		d = tonumber(d)
		if d and d >= 1 and d <= 7 and d == math.floor(d) then set[d] = true end
	end
	return set
end

-- The settings in effect: a missing or unreadable value is the default, a
-- value outside its range the nearest limit.
function M.settings(raw)
	raw = raw or {}
	local out = {}
	for key, default in pairs(M.DEFAULTS) do
		local v = raw[key]
		if M.RANGES[key] then
			v = tonumber(v)
			if not v or v ~= v then v = default end
			v = math.floor(v)
			local min, max = M.RANGES[key][1], M.RANGES[key][2]
			v = (v < min and min) or (v > max and max) or v
		elseif M.CHOICES[key] then
			if not M.CHOICES[key][v] then v = default end
		else
			if v == nil or v == "" then v = default else v = (v == true or v == "1") end
		end
		out[key] = v
	end
	out.times = M.times(raw.schedule_time)
	if #out.times == 0 then out.times = { 120 } end
	out.days = M.days(raw.schedule_days)
	if not next(out.days) then
		for d = 1, 7 do out.days[d] = true end
	end
	return out
end

-- What a mode does.
function M.features(s)
	local m = s.mode
	return {
		-- check the server in use every interval
		monitor = m == "failover" or m == "latency" or (m == "hybrid" and s.hybrid_monitor),
		-- ... and treat one above the latency threshold as failed
		threshold = m == "failover" or (m == "hybrid" and s.hybrid_monitor),
		-- look for a faster server every scan_interval
		optimize = m == "latency" or (m == "hybrid" and s.hybrid_optimize),
		schedule = m == "scheduled" or (m == "hybrid" and s.schedule_enabled),
	}
end

-- The candidates of the selection, in list order.
--   servers  { { id, favorite, custom, group, subscribed }, ... } in list order
--   source   settings.source
--   group    remark of the selected subscription
function M.candidates(servers, source, group)
	local out = {}
	group = (group or ""):lower()
	for _, n in ipairs(servers) do
		local take
		if source == "all" then take = true
		elseif source == "custom" then take = n.custom
		elseif source == "subscription" then take = group ~= "" and n.subscribed and (n.group or ""):lower() == group
		else take = n.favorite end
		if take then out[#out + 1] = n.id end
	end
	return out
end

-- The first scheduled time after `after` (epoch), for the calendar types.
function M.next_calendar(s, after)
	local d = os.date("*t", after)
	for offset = 0, 8 do
		-- noon of that day names its weekday, also across a DST change
		local noon = os.date("*t", os.time({ year = d.year, month = d.month, day = d.day + offset, hour = 12 }))
		local weekday = (noon.wday + 5) % 7 + 1
		if s.schedule_type ~= "weekdays" or s.days[weekday] then
			for _, minute in ipairs(s.times) do
				local t = os.time({ year = noon.year, month = noon.month, day = noon.day,
					hour = math.floor(minute / 60), min = minute % 60, sec = 0 })
				if t > after then return t end
			end
		end
	end
	return nil
end

local function periodic(s)
	if s.schedule_type == "minutes" then return s.schedule_every * 60 end
	if s.schedule_type == "hours" then return s.schedule_every * 3600 end
	return nil
end

local Controller = {}
Controller.__index = Controller

function M.new(env)
	local c = setmetatable({ env = env }, Controller)
	c:reset()
	c.status = "starting"
	c.available = {}
	return c
end

-- Forget counters and pending work (not the cooldown of a switch).
function Controller:reset()
	self.fails = 0
	self.phase = "monitoring"       -- monitoring | confirming | searching
	self.confirm_at = nil
	self.check_at = nil
	self.job = nil                  -- a test of several servers, batch by batch
	self.outage = false             -- a failure was reported in the log
	self.removed = false            -- the server in use was deleted
end

local function good(r, threshold)
	return r ~= nil and r.ok and r.delay ~= nil and (not threshold or r.delay <= threshold)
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
	self.scan_at = nil
	self.next_schedule = nil
	self.schedule_key = nil
end

function Controller:report(reason, result, from, to, delay, err)
	self.env.log({ reason = reason, result = result, from = from, to = to, delay = delay, error = err })
end

local function note(self, id, r)
	self.available[id] = r.ok and true or false
	self.known = self.known or {}
	if r.ok then self.known[id] = r.delay end
end

-- How many candidates answered at their last test, and how many were tested.
function Controller:counts(candidates)
	local up, tested = 0, 0
	for _, id in ipairs(candidates) do
		if self.available[id] ~= nil then
			tested = tested + 1
			if self.available[id] then up = up + 1 end
		end
	end
	return up, tested
end

-- Switch to the first of the candidates that can be taken over.
function Controller:try(list, from, reason, snap)
	for _, c in ipairs(list) do
		local res = self.env.switch(c.id, from, reason)
		if res == "ok" then
			self:report(reason, "switched", from, c.id, c.delay)
			self.env.persist("", c.id)
			local now = self.env.now()
			self:reset()
			self.seen = c.id
			self.status = "ok"
			self.cooldown_until = now + snap.settings.cooldown
			self.last = { id = c.id, ok = true, delay = c.delay, time = now }
			self.last_switch = { from = from, to = c.id, delay = c.delay, reason = reason, time = self.env.wall() }
			self.check_at = now + snap.settings.interval
			return "switched"
		elseif res == "aborted" then
			self:reset()
			return "aborted"
		end
		self:report("switch_failed", "kept", from, c.id, c.delay, "switching to the server failed")
	end
	return nil
end

-- A job tests servers in batches, so the server in use is still checked in
-- between. The ones that were fastest last time go first.
function Controller:start_job(kind, snap, opts)
	local queue, order = {}, {}
	for i, id in ipairs(snap.candidates) do
		if not (opts.exclude_current and id == snap.current) then
			queue[#queue + 1] = id
			order[id] = i
		end
	end
	local known = self.known or {}
	table.sort(queue, function(a, b)
		if (a == snap.current) ~= (b == snap.current) then return a == snap.current end
		local x, y = known[a] or math.huge, known[b] or math.huge
		if x ~= y then return x < y end
		return order[a] < order[b]
	end)
	self.job = { kind = kind, queue = queue, results = {}, pos = 1, reason = opts.reason, action = opts.action, force = opts.force }
end

-- The servers of a finished (or early finished) job that may be used.
local function job_choice(self, job, snap)
	local s, f = snap.settings, M.features(snap.settings)
	local current = snap.current
	if job.kind == "search" then
		local list = {}
		for _, c in ipairs(M.rank(snap.candidates, job.results, f.threshold and s.threshold)) do
			if c.id ~= current then list[#list + 1] = c end
		end
		return list
	end

	local ranked = M.rank(snap.candidates, job.results, nil)
	-- while the latency is watched, do not pick a server that would be
	-- replaced right away
	if f.threshold then
		local under = M.rank(snap.candidates, job.results, s.threshold)
		if #under > 0 then ranked = under end
	end
	local now_r = job.results[current]

	if job.kind == "optimize" then
		local best = ranked[1]
		if not best or best.id == current then return {} end
		if good(now_r) and not (now_r.delay - best.delay > s.tolerance) then return {} end
		return { best }
	end

	-- a schedule or a button
	local others = {}
	for _, c in ipairs(ranked) do
		if c.id ~= current then others[#others + 1] = c end
	end
	if job.action == "random" then
		if #others == 0 then return {} end
		return { table.remove(others, self.env.random(#others)) }
	end
	if job.action == "next" then
		local at = 0
		for i, id in ipairs(snap.candidates) do
			if id == current then at = i end
		end
		local n = #snap.candidates
		for step = 1, n do
			local id = snap.candidates[(at + step - 1) % n + 1]
			for _, c in ipairs(others) do
				if c.id == id then return { c } end
			end
		end
		return {}
	end
	-- fastest
	if job.force then return others end
	local best = ranked[1]
	if not best or best.id == current then return {} end
	if good(now_r) and best.delay >= now_r.delay then return {} end
	return { best }
end

-- One batch of the running job. Returns the delay until the next step.
function Controller:work(snap)
	local job, s = self.job, snap.settings
	local batch = {}
	while job.pos <= #job.queue and #batch < M.BATCH do
		local id = job.queue[job.pos]
		job.pos = job.pos + 1
		if snap.servers[id] then batch[#batch + 1] = id end
	end
	if #batch > 0 then
		local results = self.env.probe(batch)
		if not results then
			job.pos = job.pos - #batch
			return M.RETRY
		end
		for id, r in pairs(results) do
			job.results[id] = r
			note(self, id, r)
		end
	end
	local done = job.pos > #job.queue
	if not done and job.kind ~= "search" then return 0 end

	-- an outage is ended by the first acceptable server, not after the last one
	local choice = job_choice(self, job, snap)
	if #choice == 0 and not done then return 0 end

	local from = snap.current
	local res = #choice > 0 and self:try(choice, from, job.reason, snap) or nil
	if res then
		if job.kind ~= "search" then self.scan_at = self.env.now() + s.scan_interval end
		return s.interval
	end
	if not done then return 0 end
	self.job = nil
	-- the interval starts when the comparison is over: with hundreds of
	-- servers one takes minutes
	if job.kind ~= "search" and self.scan_at then self.scan_at = self.env.now() + s.scan_interval end

	if job.kind == "search" then
		self.phase = "searching"
		self.status = "no_candidates"
		self.check_at = self.env.now() + s.interval
		if not self.outage then
			self.outage = true
			self:report("no_candidates", "kept", from, nil, nil)
		end
	elseif job.kind ~= "optimize" then
		self:report(job.reason, "kept", from, nil, job.results[from] and job.results[from].delay)
	end
	return 0
end

-- Check the server in use. Returns the delay, or nil when a search was started.
function Controller:check(snap, f)
	local s, now = snap.settings, self.env.now()
	local current = snap.current
	local results = self.env.probe({ current })
	if not results then return M.RETRY end
	local r = results[current] or { ok = false }
	note(self, current, r)
	self.last = { id = current, ok = r.ok and true or false, delay = r.ok and r.delay or nil, time = now }
	local limit = f.threshold and s.threshold or nil

	if good(r, limit) then
		if self.outage or self.phase ~= "monitoring" then
			self:report("restored", "kept", current, nil, r.delay)
		end
		self.fails, self.phase, self.confirm_at, self.outage = 0, "monitoring", nil, false
		if self.job and self.job.kind == "search" then self.job = nil end
		self.status = "ok"
		self.check_at = now + s.interval
		return nil
	end

	self.fails = self.fails + 1
	local reason = r.ok and "latency" or "unavailable"
	self.check_at = now + s.interval
	if self.phase == "monitoring" then
		if self.fails < s.failures then
			self.status = "degraded"
			-- confirm a failure soon: waiting a whole interval for every one
			-- of them would leave the traffic without a server for minutes
			local soon = math.min(s.interval, M.RECHECK)
			self.check_at = now + soon
			return soon
		end
		self.phase = "confirming"
		self.confirm_at = now + s.reconnect_delay
		if s.reconnect_delay > 0 then
			self.status = "confirming"
			self.check_at = self.confirm_at
			return s.reconnect_delay
		end
	end

	-- after a switch only a server that does not answer at all is replaced
	-- before the cooldown ends
	if r.ok and self.cooldown_until and now < self.cooldown_until then
		self.phase = "searching"
		self.status = "cooldown"
		self.check_at = math.min(now + s.interval, self.cooldown_until)
		return self.check_at - now
	end

	if not (self.job and self.job.kind == "search") then
		self:start_job("search", snap, { reason = reason, exclude_current = true })
	end
	return nil
end

-- The next scheduled time (self.next_schedule, epoch). Returns true when one
-- is due now.
function Controller:schedule(snap)
	local s, now, wall = snap.settings, self.env.now(), self.env.wall()
	local every = periodic(s)
	local key = table.concat({ s.schedule_type, s.schedule_every, table.concat(s.times, ","),
		(function() local d = {} for i = 1, 7 do d[i] = s.days[i] and "1" or "0" end return table.concat(d) end)() }, "|")
	if key ~= self.schedule_key then
		self.schedule_key = key
		self.next_schedule, self.every_at, self.last_slot = nil, nil, nil
	end

	if every then
		if not self.every_at then self.every_at = now + every end
		self.next_schedule = math.floor(wall + (self.every_at - now))
		if now < self.every_at then return false end
		self.every_at = now + every
		self.next_schedule = math.floor(wall + every)
		return true
	end

	if wall < M.CLOCK_MIN then
		self.next_schedule = nil
		self.clock_unset = true
		return false
	end
	self.clock_unset = false
	-- the clock was set (NTP, by hand): plan again from the new time
	local offset = wall - now
	if self.offset and math.abs(offset - self.offset) > 90 then self.next_schedule = nil end
	self.offset = offset

	local function plan()
		local t = M.next_calendar(s, wall)
		-- a time that already ran does not run again after the clock went back
		if t and self.last_slot and t <= self.last_slot and self.last_slot - wall < 86400 then
			t = M.next_calendar(s, self.last_slot)
		end
		return t
	end
	if not self.next_schedule then self.next_schedule = plan() end
	if not self.next_schedule or wall < self.next_schedule then return false end
	local slot = self.next_schedule
	local due = wall - slot <= M.GRACE
	self.last_slot = slot
	self.next_schedule = plan()
	return due
end

-- One step. snap:
--   enabled, running, paused    the feature, the service, the Pause button
--   used                        something is routed to the Automatic target
--   settings                    M.settings()
--   servers                     { [id] = true } every server that exists
--   candidates                  ids of the selection, in list order
--   current                     the server of the Automatic target ("" = none)
--   manual                      a server selected by hand outside the candidates
--   command                     "best" | "next" (the buttons), or nil
-- Returns the seconds to the next step.
function Controller:step(snap)
	local s, now = snap.settings, self.env.now()
	if not snap.enabled then self:idle("disabled") return M.RETRY end
	if not snap.running then self:idle("stopped") return M.RETRY end
	if snap.paused then self:idle("paused") return s.interval end
	if not snap.used then self:idle("unused") return s.interval end

	local current = snap.current or ""
	local exists = snap.servers[current] ~= nil
	local candidate = {}
	for _, id in ipairs(snap.candidates) do candidate[id] = true end

	-- somebody else changed the server in use since the last step
	local manual = snap.manual or ""
	if self.seen and self.seen ~= "" and self.seen ~= current then
		local from = self.seen
		self:reset()
		if exists and snap.servers[from] then
			-- selected by hand: a server outside the candidates stays
			manual = candidate[current] and "" or current
			self:report("manual", "selected", from, current, nil)
			self.env.persist(manual, current)
		else
			self.removed = true
		end
	end
	self.seen = current

	if manual ~= "" and (manual ~= current or candidate[current]) then
		manual = ""
		self.env.persist("", current)
	end
	if manual ~= "" and not snap.command then
		self:idle("manual")
		self.seen = current
		return s.interval
	end

	if #snap.candidates == 0 then
		local logged = self.status == "no_servers"
		self:idle("no_servers")
		self.seen = current
		if not logged then self:report("no_candidates", "kept", current, nil, nil, "no servers to choose from") end
		return s.interval
	end

	local f = M.features(s)
	if snap.command then
		self:start_job("command", snap, { reason = "button", action = snap.command == "next" and "next" or "fastest",
			force = false })
	end

	-- the server in use is gone, or is not one of the candidates
	if not exists or (not candidate[current] and manual == "") then
		if not (self.job and self.job.kind == "search") then
			if self.check_at and now < self.check_at and self.status == "no_candidates" then
				return self.check_at - now
			end
			self:start_job("search", snap, { reason = (not exists or self.removed) and "removed" or "not_candidate",
				exclude_current = true })
		end
	elseif f.monitor and (not self.check_at or now >= self.check_at) then
		local delay = self:check(snap, f)
		if delay then return delay end
	elseif not f.monitor then
		self.status = "ok"
		self.fails, self.phase = 0, "monitoring"
		self.check_at = nil
	end

	local scheduled = false
	if f.schedule then scheduled = self:schedule(snap) else self.next_schedule, self.schedule_key = nil, nil end

	if f.optimize then
		if not self.scan_at then self.scan_at = now + math.min(s.scan_interval, 15) end
	else
		self.scan_at = nil
	end

	local free = not self.job and self.phase == "monitoring"
	if scheduled and self.phase == "monitoring" and not (self.job and self.job.kind ~= "optimize") then
		self:start_job("schedule", snap, { reason = "schedule", action = s.schedule_action, force = s.schedule_force,
			exclude_current = s.schedule_force and #snap.candidates > 1 })
		if self.scan_at then self.scan_at = now + s.scan_interval end
	elseif free and self.scan_at and now >= self.scan_at then
		self.scan_at = now + s.scan_interval
		if not (self.cooldown_until and now < self.cooldown_until) then
			self:start_job("optimize", snap, { reason = "faster" })
		end
	end

	if self.job then
		local delay = self:work(snap)
		if self.job then return delay end
	end

	-- until the next thing that is due
	local wait = s.interval
	local function sooner(t)
		if t then wait = math.min(wait, t - self.env.now()) end
	end
	sooner(self.check_at)
	sooner(self.scan_at)
	if self.next_schedule then wait = math.min(wait, self.next_schedule - self.env.wall()) end
	return math.max(1, wait)
end

return M
