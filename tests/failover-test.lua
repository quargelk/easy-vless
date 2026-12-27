-- Easy VLESS - Automatic Failover (1.3.0): unit test of the decisions in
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
-- favorites: ids in list order; every other server of latency is not a favorite.
local function world(latency, favorites, current, settings)
	local w = {
		clock = 1000, latency = latency, favorites = favorites, current = current,
		enabled = true, running = true, manual = "", active = "",
		settings = F.settings(settings), events = {}, probes = {}, switches = {},
		broken = {},        -- id -> switching to it fails
	}
	w.controller = F.new({
		now = function() return w.clock end,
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
			w.switches[#w.switches + 1] = { to = id, from = from, at = w.clock }
			if w.broken[id] then return "failed" end
			w.current, w.active = id, id
			return "ok"
		end,
		persist = function(manual, active) w.manual, w.active = manual, active end,
		log = function(e) w.events[#w.events + 1] = e end,
	})
	function w.snap()
		local servers, fav = {}, {}
		for _, id in ipairs(w.favorites) do fav[id] = true end
		for id in pairs(w.latency) do servers[id] = { favorite = fav[id] or false } end
		local list = {}
		for _, id in ipairs(w.favorites) do
			if w.latency[id] ~= nil then list[#list + 1] = id end
		end
		return {
			enabled = w.enabled, running = w.running, settings = w.settings,
			current = w.current, servers = servers, favorites = list,
			manual = w.manual, active = w.active, other = w.other,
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
			w.step()
			n = n + 1
			assert(n < 10000, "the controller loops without waiting")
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
check("defaults: 800 ms, 60 s, 10 s, 2 failures, 60 s", s.threshold == 800 and s.interval == 60 and s.reconnect_delay == 10 and s.failures == 2 and s.cooldown == 60)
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
check("7: no favorites: nothing is tested or switched", #w.switches == 0 and #w.probes == 0 and w.controller.status == "no_favorites")
check("7: no favorites: reported once, not at every step", #w.events == 1 and w.events[1].error == "no favorite servers")

w = world({ a = 900, b = 100 }, { "a", "b" }, "a")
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
check("3 failures, then the delay, then the switch", w.current == "b" and w.switches[1].at == 1000 + 60 + 60 + 30)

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
w.current = "c"                  -- not a favorite, selected by hand
w.step()
check("a selected non-favorite pauses the automatic switching", w.controller.status == "paused" and w.manual == "c" and w.last_event().reason == "manual")
w.latency.c = false
w.run(300)
check("paused: nothing is switched, also when that server fails", w.current == "c" and #w.switches == 0)
w.current = "b"                  -- a favorite, selected by hand
w.step()
check("selecting a favorite resumes monitoring", w.manual == "" and w.controller.status == "ok")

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

w = world({ a = 100 }, { "a" }, "_direct")
w.other = true
w.run(100)
check("Default is Direct: not applicable, never changed", w.current == "_direct" and #w.probes == 0 and w.controller.status == "not_applicable")

-- ---------------------------------------------------------------- changes of the list
w = world({ a = 100, b = 100, c = 50 }, { "a", "b" }, "a")
w.run(70)
w.favorites = { "b" }            -- the heart of the server in use is removed
w.run(70)
check("the server in use is no favorite any more: a favorite is used", w.current == "b" and w.last_event().reason == "not_favorite")

w = world({ a = 100, b = 100, c = 50 }, { "a", "b" }, "a")
w.run(70)
w.latency.a = nil                -- removed by a subscription update
w.current = "a"
w.run(70)
check("the server in use was removed: an available favorite is used", w.current == "b" and w.last_event().reason == "removed")

-- ---------------------------------------------------------------- a check that cannot run
w = world({ a = 100, b = 100 }, { "a", "b" }, "a")
w.probe_hook = function() return false end
w.run(300)
check("no valid result (another operation): not counted as a failure", w.controller.fails == 0 and #w.switches == 0 and w.wait == F.RETRY)

-- ---------------------------------------------------------------- ranking
local r = F.rank({ "x", "y", "z", "q" }, { x = { ok = true, delay = 50 }, y = { ok = false }, z = { ok = true, delay = 50 }, q = { ok = true, delay = 10 } }, 800)
check("rank: fastest first, equal latency in list order, failed left out", #r == 3 and r[1].id == "q" and r[2].id == "x" and r[3].id == "z")

print(string.format("\n===== failover: %d passed, %d failed =====", pass, fail))
os.exit(fail == 0 and 0 or 1)
