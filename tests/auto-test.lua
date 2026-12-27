-- Easy VLESS - the "Automatic" target (1.4.0): unit test of the configuration
-- changes in root/usr/lib/lua/luci/easy_vless/auto.lua with a stock Lua 5.1.
--
--   lua5.1 tests/auto-test.lua      (static checks, CI "checks" job)

package.path = "root/usr/lib/lua/?.lua;" .. package.path
local A = require "luci.easy_vless.auto"

local pass, fail = 0, 0
local function check(msg, cond)
	if cond then pass = pass + 1 print("PASS: " .. msg)
	else fail = fail + 1 print("FAIL: " .. msg) end
end

local function sec(name, type_, t)
	t = t or {}
	t[".name"], t[".type"] = name, type_
	return t
end

-- A router: servers A (in use), B, C (not a favorite) and twin of A by name,
-- a URL Test group and the rules of a typical setup.
local function router()
	local main = sec("main_router", "nodes", { protocol = "_shunt", default_node = "a",
		RUSSIA = "_direct", PROXY = "a", QUIC = "b", UDP = "_default", ADS = "_blackhole", MEDIA = "grp" })
	local s = {
		sec("cfg01", "global", { enabled = "1", node = "main_router" }),
		main,
		sec("a", "nodes", { protocol = "vless", remarks = "Germany", favorite = "1", add_mode = "2", group = "Work" }),
		sec("b", "nodes", { protocol = "trojan", remarks = "Netherlands", favorite = "1" }),
		sec("c", "nodes", { protocol = "vless", remarks = "Germany", auto_candidate = "1" }),
		sec("grp", "nodes", { protocol = "_urltest", urltest_node = { "a", "b" } }),
		sec("sub_1", "subscribe_list", { remark = "work" }),
		sec("failover", "failover", { enabled = "0" }),
	}
	for _, r in ipairs({ "RUSSIA", "PROXY", "QUIC", "UDP", "ADS", "MEDIA", "UNSET" }) do
		s[#s + 1] = sec(r, "shunt_rules", { remarks = r })
	end
	return s
end

local function find(s, name)
	for _, x in ipairs(s) do
		if x[".name"] == name then return x end
	end
end

-- what execute() does, on the list of sections
local function apply(s, plan)
	for _, a in ipairs(plan.add) do
		local n = sec(a[1], a[2])
		for k, v in pairs(a[3]) do n[k] = v end
		s[#s + 1] = n
	end
	for _, c in ipairs(plan.set) do find(s, c[1])[c[2]] = c[3] end
	return s
end

local function targets(s)
	local m = find(s, "main_router")
	return table.concat({ tostring(m.default_node), tostring(m.RUSSIA), tostring(m.PROXY), tostring(m.QUIC),
		tostring(m.UDP), tostring(m.ADS), tostring(m.MEDIA), tostring(m.UNSET) }, " ")
end
local ORIGINAL = "a _direct a b _default _blackhole grp nil"

local s = router()
local st = A.state(s)
check("state: servers only, in order, nothing used yet", #st.list == 3 and not st.used and st.current == "")
check("state: favorites are the default candidates", table.concat(st.candidates, " ") == "a b")
local kinds = {}
for _, t in ipairs(st.targets) do kinds[t.key] = t.kind end
check("state: kinds of the targets", kinds.default == "server" and kinds.RUSSIA == "direct" and kinds.PROXY == "server"
	and kinds.UDP == "default" and kinds.ADS == "block" and kinds.MEDIA == "group" and kinds.UNSET == "none")

local p = A.plan_apply(s, nil)
apply(s, p)
check("apply to all: Default and every rule with a server, whatever server it is", targets(s) == "automatic _direct automatic automatic _default _blackhole grp nil")
check("apply to all: three targets changed", p.changed == 3)
check("apply to all: Automatic continues with the server of Default", find(s, "failover").active_node == "a")
check("apply to all: the virtual node exists", find(s, "automatic").protocol == "_auto")
check("apply to all: previous targets are saved", table.concat(find(s, "failover").previous, " ") == "default=a PROXY=a QUIC=b")
st = A.state(s)
check("state: Automatic is in use; it is not a server and not a candidate", st.used and #st.list == 3 and table.concat(st.candidates, " ") == "a b")
check("apply again: nothing changes", A.plan_apply(s, nil).changed == 0)

apply(s, A.plan_disable(s, true))
check("disable and restore: every target as before", targets(s) == ORIGINAL)
check("disable: feature off, nothing remembered", find(s, "failover").enabled == "0" and find(s, "failover").previous == nil)

s = router()
apply(s, A.plan_apply(s, { "PROXY", "MEDIA", "RUSSIA", "ADS" }))
check("chosen rules only: a URL Test group when asked, never Direct or Block", targets(s) == "a _direct automatic b _default _blackhole automatic nil")
find(s, "failover").active_node = "b"
apply(s, A.plan_disable(s, false))
check("disable and keep: the server in use stays on those rules", targets(s) == "a _direct b b _default _blackhole b nil")

s = router()
apply(s, A.plan_apply(s, nil))
for i, x in ipairs(s) do
	if x[".name"] == "b" then table.remove(s, i) break end
end
find(s, "failover").active_node = "a"
apply(s, A.plan_disable(s, true))
check("restore: a previous server that is gone is replaced by the one in use", find(s, "main_router").QUIC == "a")

s = router()
find(s, "main_router").PROXY = "automatic"  -- picked in the rule list by hand
apply(s, A.plan_disable(s, true))
check("restore: Automatic picked by hand gets a server", find(s, "main_router").PROXY == "a")

s = { sec("cfg01", "global", { node = "main_router" }),
	sec("main_router", "nodes", { protocol = "_shunt", default_node = "automatic" }),
	sec("failover", "failover", { enabled = "1" }) }
apply(s, A.plan_disable(s, false))
check("disable with no server left: blocked, never direct", find(s, "main_router").default_node == "_blackhole")

-- single server without routing
s = { sec("cfg01", "global", { node = "a" }), sec("a", "nodes", { protocol = "vless", favorite = "1" }) }
apply(s, A.plan_apply(s, nil))
check("main node without routing: moved to Automatic", find(s, "cfg01").node == "automatic" and find(s, "failover").active_node == "a")
apply(s, A.plan_disable(s, true))
check("... and back", find(s, "cfg01").node == "a")

-- selection by hand
s = router()
apply(s, A.plan_apply(s, nil))
apply(s, A.plan_select(s, "c"))
check("a server outside the candidates chosen by hand is remembered as manual", find(s, "failover").active_node == "c" and find(s, "failover").manual_node == "c")
apply(s, A.plan_select(s, "b"))
check("choosing a candidate ends that", find(s, "failover").manual_node == nil and find(s, "failover").active_node == "b")
check("a group or unknown id cannot be selected", A.plan_select(s, "grp") == nil and A.plan_select(s, "zz") == nil)

-- sources
s = router()
local f = find(s, "failover")
f.source = "all"
check("source all: favorites and the others", table.concat(A.state(s).candidates, " ") == "a b c")
f.source = "custom"
check("source custom: the marked ones", table.concat(A.state(s).candidates, " ") == "c")
f.source, f.subscription = "subscription", "sub_1"
check("source subscription: its servers only", table.concat(A.state(s).candidates, " ") == "a")
f.subscription = "gone"
check("a removed subscription gives no candidates", #A.state(s).candidates == 0)

print(string.format("\n===== automatic target: %d passed, %d failed =====", pass, fail))
os.exit(fail == 0 and 0 or 1)
