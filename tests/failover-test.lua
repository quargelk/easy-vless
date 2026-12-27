-- Easy VLESS - Automatic Selection (1.4.0): unit test of the decisions in
-- root/usr/lib/lua/luci/easy_vless/failover_logic.lua with a stock Lua 5.1:
-- no router, a simulated clock and simulated servers.
--
--   lua5.1 tests/failover-test.lua      (static checks, CI "checks" job)

package.path = "root/usr/lib/lua/?.lua;" .. package.path
local F = require "luci.easy_vless.failover_logic"

local pass, fail = 0, 0
local function check(msg, cond)
	if cond then pass = pass + 1 print("PASS: " .. msg)
	else fail = fail + 1 print("FAIL: " .. msg) end
end

-- A simulated router. latency[id]: ms, or false = does not answer.
-- favorites: the candidate ids in list order; every other server of latency is
-- not a candidate.
local function world(latency, favorites, current, settings)
	local w = {
		clock = 1000, latency = latency, favorites = favorites, current = current,
		enabled = true, running = true, manual = "", used = true,
		settings = F.settings(settings), events = {}, probes = {}, switches = {},
		broken = {},        -- id -> switching to it fails
		-- a Monday, 12:00 local time
		epoch = os.time({ year = 2027, month = 1, day = 4, hour = 12 }) - 1000,
		seed = 1,
	}
	w.controller = F.new({
		now = function() return w.clock end,
		wall = function() return w.epoch + w.clock end,
		random = function(n) w.seed = w.seed + 1 return (w.seed % n) + 1 end,
		probe = function(ids)
			w.probes[#w.probes + 1] = { at = w.clock, ids = ids }
			if w.probe_hook then
				local answer = w.probe_hook(ids)
				if answer ~= nil then return answer or nil end
			end
			local out = {}
			for _, id in ipairs(ids) do
				local d = w.latency[id]
				out[id] = d and { ok = true, delay = d } or { ok = false }
			end
			return out
		end,
		switch = function(id, from)
			w.switches[#w.switches + 1] = { to = id, from = from, at = w.clock, wall = w.epoch + w.clock }
			if w.broken[id] then return "failed" end
			w.current = id
			return "ok"
		end,
		persist = function(manual, active) w.manual, w.current = manual, active end,
		log = function(e) w.events[#w.events + 1] = e end,
	})
	function w.snap()
		local servers, list = {}, {}
		for id in pairs(w.latency) do servers[id] = true end
		for _, id in ipairs(w.favorites) do
			if w.latency[id] ~= nil then list[#list + 1] = id end
		end
		local command = w.command
		w.command = nil
		return {
			enabled = w.enabled, running = w.running, paused = w.paused, used = w.used,
			settings = w.settings, current = w.current, servers = servers, candidates = list,
			manual = w.manual, command = command,
		}
	end
	function w.step()
		local wait = w.controller:step(w.snap())
		w.wait = wait
		w.clock = w.clock + wait
		return wait
	end
	-- steps until this much simulated time passed
	function w.run(seconds)
		local stop, n = w.clock + seconds, 0
		while w.clock < stop do
			-- like the daemon: never sleep past the end of the run
			local wait = w.controller:step(w.snap())
			w.wait = wait
			w.clock = math.min(stop, w.clock + wait)
			n = n + 1
			assert(n < 20000, "the controller loops without waiting")
		end
	end
	function w.last_event() return w.events[#w.events] end
	function w.count(reason)
		local n = 0
		for _, e in ipairs(w.events) do if e.reason == reason then n = n + 1 end end
		return n
	end
	function w.probed(id)
		for _, p in ipairs(w.probes) do
			for _, x in ipairs(p.ids) do if x == id then return true end end
		end
		return false
	end
	return w
end

-- ---------------------------------------------------------------- settings
local s = F.settings(nil)
check("defaults: 800 ms, 60 s, 5 s, 2 failures, 60 s, tolerance 50 ms, favorites, failover, no schedule", s.threshold == 800 and s.interval == 60 and s.reconnect_delay == 5 and s.failures == 2 and s.cooldown == 60 and s.tolerance == 50 and s.source == "favorites" and s.mode == "failover" and s.schedule_enabled == false and s.times[1] == 120)
s = F.settings({ threshold = "1", interval = "999999", reconnect_delay = "-5", failures = "0", cooldown = "abc" })
check("values outside the range are limited, unreadable ones are the default",
	s.threshold == 100 and s.interval == 3600 and s.reconnect_delay == 0 and s.failures == 1 and s.cooldown == 60)

-- ---------------------------------------------------------------- the scenarios of the specification
local w = world({ a = 950, b = 120, c = 80, d = 160 }, { "a", "b", "d" }, "a")
w.run(200)
check("1: A above the threshold -> B, the fastest favorite", w.current == "b" and #w.switches == 1)
check("1: the faster server that is not a favorite is never used or tested", not w.probed("c"))
check("1: reason 'latency', result 'switched'", w.events[1].reason == "latency" and w.events[1].result == "switched" and w.events[1].from == "a" and w.events[1].to == "b")

w = world({ a = 400, b = 70 }, { "a", "b" }, "a")
w.run(600)
check("2: a working server is not replaced for a lower latency", w.current == "a" and #w.switches == 0)
check("2: only the server in use is tested while it works", not w.probed("b"))

w = world({ a = false, b = 150, c = 40 }, { "a", "b" }, "a")
w.run(200)
check("3: A does not answer -> B, not the faster non-favorite C", w.current == "b" and #w.switches == 1 and w.events[1].reason == "unavailable")

w = world({ a = false, b = false, c = 40 }, { "a", "b" }, "a")
w.run(600)
check("4: all favorites down: nothing is switched", w.current == "a" and #w.switches == 0)
check("4: all favorites down: state 'no_candidates', reported once", w.controller.status == "no_candidates" and w.count("no_candidates") == 1)
w.latency.b = 200
w.run(120)
check("4: monitoring goes on and reconnects when a favorite is back", w.current == "b")

w = world({ a = 800, b = 100 }, { "a", "b" }, "a")
w.run(600)
check("5: exactly the threshold is acceptable", w.current == "a" and #w.switches == 0 and w.controller.status == "ok")

w = world({ a = 2000 }, { "a" }, "a")
w.run(600)
check("6: a single favorite is monitored, never switched", w.current == "a" and #w.switches == 0 and #w.probes > 5)

w = world({ a = false, b = 100 }, {}, "a")
w.run(600)
check("7: no favorites: nothing is tested or switched", #w.switches == 0 and #w.probes == 0 and w.controller.status == "no_servers")
check("7: no favorites: reported once, not at every step", #w.events == 1 and w.events[1].error == "no servers to choose from")

w = world({ a = 900, b = 100 }, { "a", "b" }, "a", { reconnect_delay = 10 })
w.step()                        -- first failure
w.step()                        -- second: confirming, wait 10 s
check("8: the second failure starts the reconnect delay", w.controller.status == "confirming" and w.wait == 10)
w.latency.a = 300
w.step()
check("8: recovered before the reconnect: nothing is switched", w.current == "a" and #w.switches == 0 and w.controller.status == "ok")
check("8: the failure counter is reset", w.controller.fails == 0 and w.last_event().reason == "restored")

-- ---------------------------------------------------------------- counters and timing
w = world({ a = 100, b = 100 }, { "a", "b" }, "a")
w.run(120)
w.latency.a = false
w.step()
check("one failed check does not switch", #w.switches == 0 and w.controller.status == "degraded")
w.latency.a = 100
w.step()
w.latency.a = false
w.step()
check("a success resets the counter: failures must be consecutive", w.controller.fails == 1 and #w.switches == 0)

w = world({ a = false, b = 100 }, { "a", "b" }, "a", { reconnect_delay = 0, failures = 1 })
w.step()
check("failures = 1 and no delay: switched at the first failed check", w.current == "b")

w = world({ a = false, b = 100 }, { "a", "b" }, "a", { failures = 3, reconnect_delay = 30, interval = 60 })
w.run(200)
check("3 failures 10 s apart, then the delay, then the switch", w.current == "b" and w.switches[1].at == 1000 + 10 + 10 + 30)
w = world({ a = false, b = 100 }, { "a", "b" }, "a", { interval = 60 })
w.run(100)
check("defaults: switched 15 s after the first failed check", w.current == "b" and w.switches[1].at == 1000 + 10 + 5)

-- ---------------------------------------------------------------- fastest acceptable candidate
w = world({ a = false, b = 500, c = 300, d = 801 }, { "a", "b", "c", "d" }, "a")
w.run(200)
check("the fastest favorite within the threshold wins", w.current == "c")
w = world({ a = false, b = 801, c = 900 }, { "a", "b", "c" }, "a")
w.run(200)
check("no favorite within the threshold: the server is kept", w.current == "a" and #w.switches == 0)

-- ---------------------------------------------------------------- failed switch
w = world({ a = false, b = 100, c = 200 }, { "a", "b", "c" }, "a")
w.broken.b = true
w.run(200)
check("a failed switch is logged and the next candidate used", w.current == "c" and w.count("switch_failed") == 1)
w = world({ a = false, b = 100, c = 200 }, { "a", "b", "c" }, "a")
w.broken.b, w.broken.c = true, true
w.run(75)
check("every switch fails: each candidate is tried once per check, no loop", w.current == "a" and #w.switches == 2)

-- ---------------------------------------------------------------- cooldown, no flapping
w = world({ a = 900, b = 100 }, { "a", "b" }, "a", { cooldown = 600 })
w.run(75)
check("switched to B", w.current == "b")
w.latency.a, w.latency.b = 100, 900
w.run(300)
check("cooldown: a slow server is not replaced again right away", w.current == "b" and #w.switches == 1 and w.controller.status == "cooldown")
w.run(400)
check("after the cooldown it is", w.current == "a" and #w.switches == 2)
w = world({ a = 900, b = 100 }, { "a", "b" }, "a", { cooldown = 3600 })
w.run(75)
w.latency.a, w.latency.b = 100, false
w.run(150)
check("cooldown: a server that does not answer at all is still replaced", w.current == "a" and #w.switches == 2)

w = world({ a = 900, b = 900 }, { "a", "b" }, "a")
w.run(1200)
check("all favorites slow: no cyclic switching", #w.switches == 0)

-- ---------------------------------------------------------------- the user
w = world({ a = 100, b = 100, c = 100 }, { "a", "b" }, "a")
w.run(70)
w.current = "c"                  -- not a candidate, selected by hand
w.step()
check("a server selected by hand outside the candidates stops the automatic switching", w.controller.status == "manual" and w.manual == "c" and w.events[1].reason == "manual")
w.latency.c = false
w.run(300)
check("selected by hand: nothing is switched, also when that server fails", w.current == "c" and #w.switches == 0)
w.current = "b"                  -- a candidate, selected by hand
w.step()
check("selecting a candidate resumes monitoring", w.manual == "" and w.controller.status == "ok")

w = world({ a = 900, b = 100, c = 100 }, { "a", "b", "c" }, "a")
w.step()
w.step()
w.current, w.clock = "c", w.clock + 1
w.step()
check("a manual selection resets the counters and the pending switch", w.current == "c" and #w.switches == 0 and w.controller.fails == 0)

w = world({ a = 900, b = 100 }, { "a", "b" }, "a")
w.step()
w.step()
w.enabled = false
w.run(100)
check("disabled during the delay: the pending switch is cancelled", #w.switches == 0 and w.controller.status == "disabled" and w.controller.fails == 0)

w = world({ a = false, b = 100 }, { "a", "b" }, "a")
w.running = false
w.run(300)
check("Easy VLESS stopped: nothing is tested or switched", #w.probes == 0 and #w.switches == 0 and w.controller.status == "stopped")

w = world({ a = false, b = 100 }, { "a", "b" }, "a")
w.used = false
w.run(300)
check("nothing is routed to Automatic: nothing is tested or switched", #w.probes == 0 and #w.switches == 0 and w.controller.status == "unused")

w = world({ a = false, b = 100 }, { "a", "b" }, "a")
w.paused = true
w.run(300)
check("paused: nothing is tested or switched", #w.probes == 0 and w.controller.status == "paused")
w.paused = false
w.run(200)
check("resumed: the failed server is replaced", w.current == "b")

-- ---------------------------------------------------------------- changes of the list
w = world({ a = 100, b = 100, c = 50 }, { "a", "b" }, "a")
w.run(70)
w.favorites = { "b" }            -- the heart of the server in use is removed
w.run(70)
check("the server in use is no candidate any more: a candidate is used", w.current == "b" and w.last_event().reason == "not_candidate")

w = world({ a = 100, b = 100, c = 50 }, { "a", "b" }, "a")
w.run(70)
w.latency.a = nil                -- removed by a subscription update
w.run(70)
check("the server in use was removed: an available candidate is used", w.current == "b" and w.last_event().reason == "removed")

-- ---------------------------------------------------------------- a check that cannot run
w = world({ a = 100, b = 100 }, { "a", "b" }, "a")
w.probe_hook = function() return false end
w.run(300)
check("no valid result (another operation): not counted as a failure", w.controller.fails == 0 and #w.switches == 0 and w.wait == F.RETRY)

-- ---------------------------------------------------------------- best latency
local function latency_world(a, b, tolerance)
	local w = world({ a = a, b = b }, { "a", "b" }, "a", { mode = "latency", tolerance = tolerance, scan_interval = 300 })
	w.run(400)
	return w
end
w = latency_world(150, 130, 50)
check("latency: 150 -> 130 ms with tolerance 50: kept", w.current == "a" and #w.switches == 0 and w.probed("b"))
w = latency_world(150, 70, 50)
check("latency: 150 -> 70 ms with tolerance 50: switched", w.current == "b" and #w.switches == 1 and w.events[1].reason == "faster")
w = latency_world(150, 100, 50)
check("latency: a difference equal to the tolerance is not enough", w.current == "a")
w = latency_world(150, 149, 0)
check("latency: tolerance 0 takes any strictly faster server", w.current == "b")
w = latency_world(150, 150, 0)
check("latency: equal results keep the current server", w.current == "a" and #w.switches == 0)
w = latency_world(2000, 1900, 50)
check("latency: the threshold does not fail a server in this mode", w.current == "b" and w.count("latency") == 0)
w = latency_world(false, 3000, 50)
check("latency: a server that does not answer is replaced at once", w.current == "b" and w.switches[1].at < 1300 and w.events[1].reason == "unavailable")
w = world({ a = 200, b = 100 }, { "a", "b" }, "a", { mode = "latency", scan_interval = 300 })
w.run(30)
check("latency: the first scan runs shortly after the start", w.current == "b")
w.latency.a = 10
w.run(200)
check("latency: the next one only after the scan interval", w.current == "b")
w.run(200)
check("latency: ... and then it follows", w.current == "a" and #w.switches == 2)

-- many servers: tested in batches, the server in use is checked in between
local many, ids = {}, {}
for i = 1, 300 do
	local id = string.format("s%03d", i)
	many[id], ids[i] = 200, id
end
many.s250 = 40
w = world(many, ids, "s001", { mode = "latency", scan_interval = 3600 })
w.run(30)
local biggest = 0
for _, p in ipairs(w.probes) do biggest = math.max(biggest, #p.ids) end
check("300 servers: never more than one batch at once", biggest == F.BATCH and w.current == "s250")
local up, tested = w.controller:counts(ids)
check("300 servers: all of them counted as available", up == 300 and tested == 300)
for id in pairs(many) do many[id] = false end
many.s123 = 90
w.probes = {}
w.run(300)
check("300 servers, only one answers: found and used", w.current == "s123")

-- a comparison that takes long: the interval starts when it is over
w = world(many, ids, "s123", { mode = "latency", scan_interval = 60 })
local starts = {}
w.probe_hook = function(batch)
	if #batch == F.BATCH then
		if not starts.open then starts[#starts + 1] = { from = w.clock } starts.open = true end
		w.clock = w.clock + 5
		starts[#starts].to = w.clock
	elseif #batch < F.BATCH and #batch > 1 then
		starts.open = false
	end
	return nil
end
w.run(600)
check("300 servers, slow tests: a pause of the whole interval between comparisons",
	#starts >= 2 and starts[2].from - starts[1].to >= 55)

-- ---------------------------------------------------------------- scheduled
local function sched(settings, latency, current)
	settings.mode = "scheduled"
	return world(latency or { a = 100, b = 80, c = 120 }, { "a", "b", "c" }, current or "a", settings)
end
w = sched({ schedule_time = "12:05" })
w.run(240)
check("scheduled: nothing is tested before the time", #w.probes == 0 and #w.switches == 0)
check("scheduled: the next time is shown", w.controller.next_schedule == os.time({ year = 2027, month = 1, day = 4, hour = 12, min = 5 }))
w.run(120)
check("scheduled: the fastest server at the time", w.current == "b" and #w.switches == 1 and w.events[1].reason == "schedule")
check("scheduled: the next one is tomorrow", w.controller.next_schedule == os.time({ year = 2027, month = 1, day = 5, hour = 12, min = 5 }))
w.run(3600)
check("scheduled: the same time never runs twice", #w.switches == 1)
w.epoch = w.epoch - 3900         -- the clock is set back over the time that ran
w.run(3600)
check("scheduled: a clock set back does not run it again", #w.switches == 1)

w = sched({ schedule_time = "12:01 12:02" })
w.latency = { a = 100, b = 80, c = 120 }
w.step()
w.epoch = w.epoch + 3600         -- NTP moves the clock far past both times
w.run(120)
check("scheduled: times that passed while the clock was wrong are skipped", #w.switches == 0)

w = sched({ schedule_time = "12:05" })
w.epoch = -w.clock + 1000        -- 1970: no time yet
w.run(600)
check("scheduled: no time, nothing runs", #w.switches == 0 and w.controller.clock_unset and w.controller.next_schedule == nil)

w = sched({ schedule_time = "12:00 18:30", schedule_type = "weekdays", schedule_days = "3 7" })
w.run(60)
check("scheduled: chosen weekdays (Monday -> Wednesday)", w.controller.next_schedule == os.time({ year = 2027, month = 1, day = 6, hour = 12 }))

w = sched({ schedule_type = "minutes", schedule_every = 5, schedule_action = "next", schedule_force = "1" })
w.run(299)
check("every 5 minutes: not before", #w.switches == 0)
w.run(10)
check("every 5 minutes: the next server of the list", w.current == "b")
w.run(300)
check("every 5 minutes: ... and the next one", w.current == "c")
w.run(300)
check("every 5 minutes: ... around to the first", w.current == "a" and #w.switches == 3)

w = sched({ schedule_type = "hours", schedule_every = 1, schedule_action = "random" })
for _ = 1, 5 do
	local before = w.current
	w.run(3605)
	assert(w.current ~= before)
end
check("random: always another available server", #w.switches == 5)

w = sched({ schedule_time = "12:01" }, { a = 50, b = 80, c = 120 })
w.run(120)
check("fastest: the current server is kept when it is the fastest", w.current == "a" and #w.switches == 0 and w.events[1].result == "kept")
w = sched({ schedule_time = "12:01", schedule_force = "1" }, { a = 50, b = 80, c = 120 })
w.run(120)
check("fastest, must change: the best other server", w.current == "b")
w = sched({ schedule_time = "12:01", schedule_force = "1" }, { a = 50, b = false, c = false })
w.run(120)
check("must change, no alternative: the current server stays", w.current == "a" and #w.switches == 0)
w = sched({ schedule_time = "23:00" }, { a = false, b = 80, c = 120 })
w.run(600)
check("scheduled mode does not watch the server in between", #w.probes == 0)

-- ---------------------------------------------------------------- hybrid
w = world({ a = 900, b = 100, c = 200 }, { "a", "b", "c" }, "a", { mode = "hybrid", schedule_enabled = "1", schedule_time = "12:30" })
w.run(100)
check("hybrid: the threshold still switches", w.current == "b" and w.events[1].reason == "latency")
w.latency = { a = 40, b = 100, c = 200 }
w.run(600)
check("hybrid without optimization: a faster server is not taken", w.current == "b")
w.run(1500)
check("hybrid: the schedule takes it", w.current == "a" and w.last_event().reason == "schedule")

w = world({ a = false, b = 100, c = 50 }, { "a", "b", "c" }, "a", { mode = "hybrid", schedule_enabled = "1", schedule_time = "12:01", schedule_force = "1", schedule_action = "next", failures = 1, reconnect_delay = 60, interval = 60 })
w.run(200)
check("hybrid: an outage and a scheduled time together give one switch", #w.switches == 1 and w.events[1].reason == "unavailable")

w = world({ a = 200, b = 100 }, { "a", "b" }, "a", { mode = "hybrid", hybrid_optimize = "1", hybrid_monitor = "0", scan_interval = 60 })
w.run(30)
check("hybrid: optimization alone", w.current == "b")

-- ---------------------------------------------------------------- the buttons
w = world({ a = 100, b = 60, c = 80 }, { "a", "b", "c" }, "a")
w.run(70)
w.command = "best"
w.run(5)
check("Choose best now: the fastest server", w.current == "b" and w.last_event().reason == "button")
w.command = "next"
w.run(5)
check("Change server now: the next available one", w.current == "c")

-- ---------------------------------------------------------------- sources
local list = {
	{ id = "m", favorite = true },
	{ id = "s1", subscribed = true, group = "Work" },
	{ id = "s2", subscribed = true, group = "home", custom = true },
	{ id = "s3", subscribed = true, group = "work", favorite = true },
}
local function cand(source, group) return table.concat(F.candidates(list, source, group), " ") end
check("sources: favorites", cand("favorites") == "m s3")
check("sources: all", cand("all") == "m s1 s2 s3")
check("sources: custom", cand("custom") == "s2")
check("sources: one subscription (names without case)", cand("subscription", "work") == "s1 s3")
check("sources: no subscription chosen, no servers", cand("subscription", "") == "")

-- ---------------------------------------------------------------- ranking
local r = F.rank({ "x", "y", "z", "q" }, { x = { ok = true, delay = 50 }, y = { ok = false }, z = { ok = true, delay = 50 }, q = { ok = true, delay = 10 } }, 800)
check("rank: fastest first, equal latency in list order, failed left out", #r == 3 and r[1].id == "q" and r[2].id == "x" and r[3].id == "z")

print(string.format("\n===== failover: %d passed, %d failed =====", pass, fail))
os.exit(fail == 0 and 0 or 1)
