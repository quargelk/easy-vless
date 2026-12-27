#!/bin/bash
# Easy VLESS - repository static checks (run by CI; can be run locally from
# the repository root: bash tests/static-checks.sh).
#
# Checks: git whitespace (git diff --check), shell / Lua / JS syntax, JSON
# validity, translations (luci/po), prepared resources (presence, manifest, byte identity with the
# reference lists via tests/resources.sha256), screenshots, package metadata
# and a scan for local paths, credentials and development leftovers.
#
# Tools: git, sh (dash or ash), bash, luac5.1 or luac or lua, node, python3.

set -u
cd "$(git rev-parse --show-toplevel)" || exit 2

FAIL=0
ok()   { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }
tracked() { git ls-files -co --exclude-standard "$@"; }

echo "== git whitespace"
# New whitespace errors only: lines changed against STATIC_BASE (default HEAD,
# i.e. uncommitted changes; CI passes the previous commit). Code inherited
# from PassWall2 keeps its original whitespace to stay diffable with upstream.
BASE="${STATIC_BASE:-HEAD}"
if git rev-parse -q --verify "${BASE}^{commit}" >/dev/null; then
	if out=$(git diff --check "$BASE" -- . 2>&1); then ok "git diff --check against $BASE"; else bad "git diff --check against $BASE"; echo "$out" | head -20; fi
else
	echo "SKIP: git diff --check (base $BASE not available)"
fi

echo "== shell syntax"
SHELL_FILES=$( { tracked '*.sh'; tracked 'root/etc/init.d/*' 'root/etc/uci-defaults/*' 'root/etc/hotplug.d/*' 'luci/root/usr/libexec/rpcd/*'; } | sort -u)
for f in $SHELL_FILES; do
	[ -f "$f" ] || continue
	case "$(head -n1 "$f")" in
		*bash*) bash -n "$f" || bad "bash -n $f" ;;
		*) sh -n "$f" || bad "sh -n $f" ;;
	esac
done
ok "shell syntax ($(echo "$SHELL_FILES" | grep -c .) files)"

echo "== Lua syntax"
LUAC=$(command -v luac5.1 || command -v luac || true)
LUA_FILES=$(tracked '*.lua')
for f in $LUA_FILES; do
	if [ -n "$LUAC" ]; then "$LUAC" -p "$f" || bad "luac -p $f"
	elif command -v lua >/dev/null; then lua -e "assert(loadfile('$f'))" || bad "lua loadfile $f"
	else bad "no luac/lua available"; break; fi
done
ok "Lua syntax ($(echo "$LUA_FILES" | grep -c .) files)"

echo "== JS syntax"
JS_FILES=$(tracked '*.js')
for f in $JS_FILES; do
	# LuCI view/class files end in a top-level "return", so they are parsed
	# as a function body, the same way LuCI's loader evaluates them.
	node -e "new Function(require('fs').readFileSync(process.argv[1], 'utf8'))" "$f" || bad "JS syntax $f"
done
ok "JS syntax ($(echo "$JS_FILES" | grep -c .) files)"

echo "== translations"
# luci/po: template current, every string translated, same placeholders
# and HTML tags; every catalog compiles (scripts/po2lmo.py, as in the build)
if out=$(python3 scripts/i18n-sync.py --check 2>&1); then ok "i18n catalogs: $(echo "$out" | tr '\n' ' ')"; else bad "i18n catalogs"; echo "$out"; fi
# 0.8.0 interface strings: present in the template and really translated
# (not left identical to the English text) in every catalog
if python3 - <<'EOF'
import json, re, sys, glob
KEYS = ["Latency", "Test All", "Testing…", "Queued", "Passed", "Not tested", "Testing… %d of %d",
        "Sort:", "List order", "Last test", "Test result", "Search servers…", "Updating…",
        "%d nodes received", "No supported node in the answer", "existing nodes kept",
        "Auto (curl, then HAPP if needed)", "Subscription link", "VLESS link", "Load subscription",
        "Subscription options",
        "Automatic server selection", "Latency threshold (ms)", "Test address", "Custom URL", "♥ first"]
pot = open("luci/po/templates/easy-vless.pot", encoding="utf-8").read()
bad = [k for k in KEYS if ('msgid %s' % json.dumps(k, ensure_ascii=False)) not in pot]
for po in glob.glob("luci/po/*/easy-vless.po"):
    ents = {json.loads(i): json.loads(s) for c, i, s in re.findall(r'(?:^msgctxt (".*")\n)?^msgid (".*")\nmsgstr (".*")$', open(po, encoding="utf-8").read(), re.M) if not c}
    bad += ["%s: %s" % (po, k) for k in KEYS if not ents.get(k) or ents.get(k) == k]
print("missing or untranslated: " + "; ".join(bad) if bad else "%d keys" % len(KEYS))
sys.exit(1 if bad else 0)
EOF
then ok "0.8.0 interface strings translated"; else bad "0.8.0 interface strings"; fi
for po in luci/po/*/easy-vless.po; do
	lmo=$(mktemp)
	if python3 scripts/po2lmo.py "$po" "$lmo" && [ -s "$lmo" ]; then ok "po2lmo $po ($(wc -c < "$lmo") bytes)"; else bad "po2lmo $po"; fi
	rm -f "$lmo"
done

echo "== JSON"
JSON_FILES=$(tracked '*.json')
for f in $JSON_FILES; do
	python3 -m json.tool "$f" >/dev/null 2>&1 || bad "invalid JSON: $f"
done
ok "JSON ($(echo "$JSON_FILES" | grep -c .) files)"

echo "== prepared resources"
RES=root/usr/share/easy_vless/resources
for f in "$RES/manifest.json" "$RES/domains/proxy.txt" "$RES/domains/russia.txt"; do
	[ -s "$f" ] && ok "present: $f" || bad "missing or empty: $f"
done
if python3 - "$RES" <<'EOF'
import json, os, sys
res = sys.argv[1]
m = json.load(open(os.path.join(res, "manifest.json")))
ids = set()
for r in m.get("resources", []):
    p = os.path.join(res, r["path"])
    assert os.path.isfile(p), "manifest resource %s -> missing file %s" % (r["id"], p)
    ids.add(r["id"])
for t in m.get("rule_templates", []):
    for rid in t.get("domain_resource", []):
        assert rid in ids, "rule template %s uses unknown resource %s" % (t["id"], rid)
EOF
then ok "manifest references existing resources"; else bad "manifest consistency"; fi
if sha256sum -c tests/resources.sha256 >/dev/null 2>&1; then
	ok "reference/domains and packaged lists match tests/resources.sha256"
else
	bad "resource lists differ from tests/resources.sha256"; sha256sum -c tests/resources.sha256
fi
for f in proxy.txt russia.txt; do
	cmp -s "reference/domains/$f" "$RES/domains/$f" \
		&& ok "$RES/domains/$f byte-identical to reference/domains/$f" \
		|| bad "$RES/domains/$f differs from reference/domains/$f"
done

echo "== screenshots"
# the screenshots of the current release must be shown in README.md, and
# every image README.md shows must exist and be a PNG
for img in main-14 node-list-14 connection-diagnostics-14; do
	grep -qF "(docs/images/${img}.png)" README.md || bad "README.md does not show docs/images/${img}.png"
done
for f in $(grep -oE '\(docs/images/[^)]+\)' README.md | tr -d '()' | sort -u); do
	if [ -s "$f" ] && [ "$(head -c 8 "$f" | od -An -tx1 | tr -d ' \n')" = "89504e470d0a1a0a" ]; then
		ok "screenshot $f"
	else
		bad "screenshot missing or not a PNG: $f"
	fi
done
# images of earlier versions that README.md no longer shows are only listed
for f in $(tracked 'docs/images/*'); do
	grep -qF "($f)" README.md || echo "NOTE: docs/images file not shown in README.md: $f"
done

echo "== README, documentation and LICENSE"
[ -s README.md ] && ok "README.md present" || bad "README.md missing"
[ -s docs/technical.md ] && ok "docs/technical.md present" || bad "docs/technical.md missing"
# relative links, images and #anchors (also into other .md files), code fences
out=$(python3 tests/doc-links.py README.md docs/technical.md); rc=$?
echo "$out"
FAIL=$((FAIL + rc))
grep -q 'GNU GENERAL PUBLIC LICENSE' LICENSE 2>/dev/null && grep -q 'Version 3, 29 June 2007' LICENSE && [ "$(wc -l < LICENSE)" -gt 600 ] \
	&& ok "LICENSE: full GPL-3.0 text" || bad "LICENSE missing or not the full GPL-3.0 text"

echo "== tests"
[ -s tests/subscription-formats-test.sh ] && [ -d tests/subscription ] && ok "subscription format test and fixtures present" || bad "subscription format test/fixtures missing"
# (needs an OpenWrt runtime; CI runs it in the runtime-tests job)
if sh tests/dnsmasq-nftset-test.sh >/dev/null 2>&1; then ok "dnsmasq nftset regression test"; else bad "dnsmasq nftset regression test"; sh tests/dnsmasq-nftset-test.sh; fi
# Node List latency state and sorting (common.js, no browser needed)
if out=$(node tests/node-list-sort-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Node List sorting test"; echo "$out" | grep -v '^PASS'; fi

# Node List "Use": rule targets follow the selected server, not only Default
if out=$(node tests/use-server-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Use server regression test"; echo "$out" | grep -v '^PASS'; fi
# Rule Manage checks (rulecheck.js): shadowed / conflicting / impossible rules, targets
if out=$(node tests/rule-check-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Rule Manage checks test"; echo "$out" | grep -v '^PASS'; fi
# Diagnostics page: Route Explain rows, a text for every result code of the router
if out=$(node tests/diagnostics-view-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Diagnostics view test"; echo "$out" | grep -v '^PASS'; fi
# update mechanism (update.sh) with a fake release server and package database:
# integrity, compatibility, failed update -> rollback
if out=$(sh tests/update-test.sh 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "update test"; echo "$out" | grep -v '^PASS'; fi
# values of the configuration (node names of a subscription, settings of a
# restored backup) never run as shell code: app_acl.lua, eval_set_val
if out=$(sh tests/shell-safety-test.sh 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "shell safety test"; echo "$out" | grep -v '^PASS'; fi
# names and router output are shown as text, never inserted as HTML
if out=$(node tests/html-safety-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "HTML safety test"; echo "$out" | grep -v '^PASS'; fi
# Maintenance page: a text for every refusal of backup / import / update
if out=$(node tests/maintenance-view-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Maintenance view test"; echo "$out" | grep -v '^PASS'; fi
# Automatic Failover (failover_logic.lua): when and to which favorite to switch
LUA51=$(command -v lua5.1 || command -v lua || true)
if [ -z "$LUA51" ]; then bad "no lua5.1/lua available for tests/failover-test.lua"
elif out=$(TZ=UTC "$LUA51" tests/failover-test.lua 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "failover test"; echo "$out" | grep -v '^PASS'; fi
if [ -z "$LUA51" ]; then bad "no lua5.1/lua available for tests/auto-test.lua"
elif out=$("$LUA51" tests/auto-test.lua 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "automatic target test"; echo "$out" | grep -v '^PASS'; fi
# node list state (nodes.lua): deleted subscription nodes, update merge, Delete all nodes
LUA51=$(command -v lua5.1 || command -v lua || true)
if [ -z "$LUA51" ]; then bad "no lua5.1/lua available for tests/nodes-test.lua"
elif out=$("$LUA51" tests/nodes-test.lua 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "node list state test"; echo "$out" | grep -v '^PASS'; fi
# Route Explain (explain.lua) and diagnostics (diagnose.lua): rule selection,
# targets, DNS, forwarding, the connection panel
for t in explain diagnose transfer; do
	[ -n "$LUA51" ] || break
	if out=$("$LUA51" "tests/${t}-test.lua" 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "${t} test"; echo "$out" | grep -v '^PASS'; fi
done
# Trojan (1.1): link / subscription parsers, the sing-box outbound, node
# identity (trojan-test.lua); Node List, Use, the trojan:// URL, the wizard
# link check (trojan-view-test.js)
if [ -n "$LUA51" ]; then
	if out=$("$LUA51" tests/trojan-test.lua 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Trojan test"; echo "$out" | grep -v '^PASS'; fi
fi
if out=$(node tests/trojan-view-test.js 2>&1); then ok "$(echo "$out" | tail -n 1 | tr -d '=')"; else bad "Trojan view test"; echo "$out" | grep -v '^PASS'; fi

echo "== package metadata"
PV=$(sed -n 's/^PKG_VERSION:=//p' Makefile); PR=$(sed -n 's/^PKG_RELEASE:=//p' Makefile)
[ -n "$PV" ] && [ -n "$PR" ] && ok "version ${PV}-r${PR}" || bad "PKG_VERSION/PKG_RELEASE missing"
[ -n "$(sed -n 's/^PKG_MAINTAINER:=//p' Makefile)" ] && ok "PKG_MAINTAINER set" || bad "PKG_MAINTAINER empty"
[ -n "$(sed -n 's/^PKG_LICENSE:=//p' Makefile)" ] && ok "PKG_LICENSE set" || bad "PKG_LICENSE empty"
if grep -qE '^[[:space:]]*URL:=[[:space:]]*$' Makefile; then bad "a package has an empty URL:="; else ok "package URLs set"; fi
for pkg in easy-vless easy-vless-sing-box easy-vless-xray easy-vless-geodata luci-app-easy-vless; do
	grep -q "^define Package/${pkg}\$" Makefile && grep -q "BuildPackage,${pkg})" Makefile \
		&& ok "package ${pkg} defined and built" || bad "package ${pkg} not defined/built"
done
IV=$(sed -n 's/^EV_VERSION="\(.*\)"$/\1/p' scripts/install.sh)
IT=$(sed -n 's/^EV_TAG="\(.*\)"$/\1/p' scripts/install.sh)
[ "$IV" = "${PV}-r${PR}" ] && ok "install.sh EV_VERSION = ${IV}" || bad "install.sh EV_VERSION '${IV}' != ${PV}-r${PR}"
case "$IT" in "v${PV}"|"v${PV}-r${PR}") ok "install.sh EV_TAG = ${IT}" ;; *) bad "install.sh EV_TAG '${IT}' does not match ${PV}" ;; esac
# EV_MIN_DATE: the installer refuses a clock before this date, so it must be
# a valid date that is not in the future
MD=$(sed -n 's/^EV_MIN_DATE="\(.*\)"$/\1/p' scripts/install.sh)
if echo "$MD" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' && MDE=$(date -u -d "$MD" +%s 2>/dev/null) && [ "$MDE" -le "$(date -u +%s)" ]; then
	ok "install.sh EV_MIN_DATE = ${MD}"
else
	bad "install.sh EV_MIN_DATE '${MD}' is not a valid past date"
fi
grep -qF "releases/download/${IT}/install.sh" scripts/install.sh && ok "install.sh header URL uses ${IT}" || bad "install.sh header URL does not use ${IT}"
# The README describes a published release. The code of a branch may be ahead of
# it (a release that is being prepared) or behind it (its code is not merged
# yet); the README must then be consistent in itself.
DV=$(sed -n 's/.*\*\*Текущая версия: \([0-9][0-9.]*-r[0-9]*\)\*\*.*/\1/p' README.md | head -n 1)
if [ -n "$DV" ] && [ "$DV" != "$IV" ]; then
	echo "NOTE: README.md describes ${DV}, the code in this branch is ${IV}"
else
	DV=$IV
fi
DT="v${DV%-r*}"
[ "${DV##*-r}" = 1 ] || DT="v${DV}"
grep -qF "releases/download/${DT}/install.sh" README.md && ok "README installer URL uses ${DT}" || bad "README installer URL does not use ${DT}"
grep -qF "easy-vless_${DV}_all.ipk" README.md && ok "README package names use ${DV}" || bad "README package names do not use ${DV}"
# 1.2.0: the .apk packages for OpenWrt 25.12 (name-version.apk)
grep -qF "easy-vless-${DV}.apk" README.md && grep -qF "luci-app-easy-vless-${DV}.apk" README.md && ok "README .apk names use ${DV}" || bad "README .apk names do not use ${DV}"
stale=$(grep -hoE 'releases/download/v[0-9][^/ )]*|(easy-vless|easy-vless-sing-box|luci-app-easy-vless)_[0-9][^_ ]*_all\.ipk|(easy-vless|easy-vless-sing-box|luci-app-easy-vless)-[0-9][^ `]*\.apk' README.md docs/technical.md \
	| grep -vF -e "releases/download/${DT}" -e "_${DV}_all.ipk" -e "-${DV}.apk" | sort -u)
[ -z "$stale" ] && ok "README and docs/technical.md have no other release versions" || bad "README or docs/technical.md mention other release versions: $(echo "$stale" | tr '\n' ' ')"
grep -qF "**Текущая версия: ${DV}**" README.md && ok "README current version ${DV}" || bad "README current version is not ${DV}"

echo "== local paths, credentials, development leftovers"
# Text files only; this script is excluded because it contains the patterns.
SCAN_FILES=$(tracked | grep -v -e '^tests/static-checks.sh$' -e '\.png$' -e '\.ipk$')
scan() { # scan DESCRIPTION ERE EXCLUDE_ERE [grep options]
	local desc="$1" re="$2" excl="$3" files; shift 3
	files=$(echo "$SCAN_FILES" | grep -vE "$excl")
	# shellcheck disable=SC2086
	hits=$(grep -nE "$@" -e "$re" $files 2>/dev/null | head -10)
	if [ -n "$hits" ]; then bad "$desc"; echo "$hits"; else ok "no $desc"; fi
}
scan "Windows user/project paths" '[A-Za-z]:(\\){1,2}(Users|Projects)(\\|/)' '^tests/subscription/'
scan "home directory paths" '(/home/[a-z][a-z0-9_-]*/|/Users/[A-Za-z][A-Za-z0-9_-]*/)' '^$'
scan "private keys" '-----BEGIN [A-Z ]*PRIVATE KEY-----' '^$'
scan "hard-coded passwords/secrets" '(password|passwd|secret|token)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"'][^"'"'"'[:space:]]{6,}["'"'"']' '^$' -i
scan "access tokens" '(ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,})' '^$'
# UUIDs: only the documentation/test UUIDs 00000000-0000-4000-8000-00000000000x are allowed
UUIDS=$(grep -ohE '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' $SCAN_FILES 2>/dev/null | grep -vE '^00000000-0000-4000-8000-00000000000[0-9a-f]$' | sort -u)
if [ -n "$UUIDS" ]; then bad "non-test UUIDs: $UUIDS"; else ok "no real-looking UUIDs"; fi
scan "subscription-like URLs" 'https?://[^[:space:]"]+/(sub|subscribe|api/v1/client/subscribe)([/?][^[:space:]"]*)?\b' '^$' -i
scan "AI / assistant references" '\b(claude|chatgpt|openai|anthropic|gemini|copilot|llm|ai-generated|ai-assisted|assistant|prompt)\b' '^(root/usr/share/easy_vless/resources/domains/|reference/domains/|LICENSE$)' -i

echo
if [ "$FAIL" -eq 0 ]; then echo "===== static checks: all passed ====="; else echo "===== static checks: $FAIL FAILED ====="; fi
[ "$FAIL" -eq 0 ]
