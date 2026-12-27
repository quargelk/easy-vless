#!/bin/sh
# Ported from PassWall2 25.5.15-1 (test.sh) for Easy VLESS.
#
# Server testing (1.3.0): one mechanism for Test, Test All, the setup wizard
# and Automatic Failover. A temporary sing-box instance has one local SOCKS
# inbound per tested server, routed to that server's outbound and nowhere else
# (util_sing-box.lua gen_probe_config), and curl measures a request to the
# configured test URL through it. A server that does not work can never
# "pass" over a direct connection, and the running instance is not touched.

. /usr/share/libubox/jshn.sh
. /usr/share/easy_vless/utils.sh

# Results and the test queue. tmpfs: the last result of every server survives
# page changes and service restarts, not a reboot; nothing is written to flash.
#   r/<node>.json   last result of a server
#   queue           node ids waiting for the runner
#   current         "<start time> <node>..." of the running batch
#   runner.pid      the queue runner (test.sh run_queue)
#   total, done     progress of the current Test All
EV_TEST_DIR=/var/run/${CONFIG}_test
EV_TEST_QLOCK=${EV_TEST_DIR}/.lock
# temporary instance: its path must not contain "easy_vless/" (app.sh stop)
EV_PROBE_DIR=/var/run/${CONFIG}_probe
EV_PROBE_LOCK=/var/lock/${CONFIG}_probe.lock
# servers per temporary instance, and requests running at the same time
EV_PROBE_BATCH=8
EV_PROBE_PARALLEL=4
EV_PROBE_PORT=48900

URL_GOOGLE=https://www.gstatic.com/generate_204
URL_CLOUDFLARE=https://cp.cloudflare.com/generate_204

# ---------- test URL ----------

# A custom test URL: http(s), a host, and only characters that need no
# quoting anywhere; one line.
valid_test_url() {
	local nl='
'
	case "$1" in
		*"$nl"*) return 1 ;;
	esac
	[ "${#1}" -le 512 ] || return 1
	printf '%s' "$1" | grep -Eq '^https?://([A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?([/?#][A-Za-z0-9._~:/?#@!$&()*+,;=%-]*)?$'
}

# Sets TEST_URL and TEST_URL_MODE from the configuration (global_test):
# google (default), cloudflare or custom. An invalid custom URL leaves
# TEST_URL empty: every test then fails with error_kind "url".
load_test_url() {
	TEST_URL_MODE=$(uci -q get ${CONFIG}.global_test.url_mode)
	case "$TEST_URL_MODE" in
		cloudflare) TEST_URL=$URL_CLOUDFLARE ;;
		custom)
			TEST_URL=$(uci -q get ${CONFIG}.global_test.url_custom)
			valid_test_url "$TEST_URL" || TEST_URL=
		;;
		*) TEST_URL_MODE=google; TEST_URL=$URL_GOOGLE ;;
	esac
}

# ---------- temporary instance ----------

probe_lock() {
	local waited=0 marker="${EV_PROBE_LOCK}.wait.$$"
	exec 6>>"$EV_PROBE_LOCK"
	while ! flock -xn 6; do
		# the queue runner lets a waiting single test or failover check go
		# first between its batches
		touch "$marker"
		if [ "$waited" -ge 90 ]; then
			rm -f "$marker"
			exec 6>&-
			return 1
		fi
		sleep 1
		waited=$((waited + 1))
	done
	rm -f "$marker"
}

probe_unlock() {
	flock -u 6
	exec 6>&-
}

probe_cleanup() {
	[ -n "$PROBE_PID" ] && kill "$PROBE_PID" >/dev/null 2>&1
	[ -n "$PROBE_PID" ] && wait "$PROBE_PID" 2>/dev/null
	PROBE_PID=
	rm -rf "$EV_PROBE_DIR"
}

# Ports for the SOCKS inbounds: the first free ones from EV_PROBE_PORT on.
free_ports() {
	local count="$1" used p=$EV_PROBE_PORT out=
	used=" $(netstat -tuln 2>/dev/null | awk '{ n = split($4, a, ":"); print a[n] }' | tr '\n' ' ') "
	while [ "$count" -gt 0 ] && [ "$p" -lt 49900 ]; do
		case "$used" in
			*" $p "*) ;;
			*) out="$out $p"; count=$((count - 1)) ;;
		esac
		p=$((p + 1))
	done
	echo $out
}

# store_result <node> <ok 0|1> <delay ms> <http code> <error kind> <detail>:
# keep the result of one server with the time and the server address it was
# made for (LuCI ignores a result whose server changed since).
store_result() {
	local node="$1" ok="$2" delay="$3" code="$4" kind="$5" detail="$6" msg=
	case "$kind" in
		"") ;;
		busy) msg="Not tested: another Easy VLESS operation is still running." ;;
		no_backend) msg="The sing-box backend is not installed (easy-vless-sing-box and a sing-box package are required)." ;;
		unsupported) msg="This server cannot be tested with sing-box (unsupported protocol or transport)." ;;
		invalid) msg="sing-box rejected the settings of this server. Run Check config for details." ;;
		url) msg="The custom test URL is invalid." ;;
		no_instance) msg="The temporary sing-box instance did not start. Run Check config for details." ;;
		dns) msg="The server name could not be resolved." ;;
		timeout) msg="Connection timeout (${detail:-no response within 5 s})." ;;
		tls) msg="TLS handshake through the server connection failed: the server is unreachable, rejected the connection, or the test site is blocked behind it." ;;
		no_answer) msg="No answer through the server connection: the server is unreachable or rejected the connection." ;;
		probe) msg="Probe failed (HTTP ${code:-none})." ;;
		*) msg="${detail:-failed}" ;;
	esac
	[ -n "$detail" ] && [ "$kind" != timeout ] && msg="$msg ($detail)"
	json_init
	json_add_boolean "ok" "$ok"
	if [ "$ok" = 1 ]; then
		json_add_int "delay" "$delay"
	else
		json_add_string "error" "$msg"
		json_add_string "error_kind" "$kind"
		json_add_string "error_detail" "$detail"
	fi
	json_add_string "http_code" "$code"
	json_add_string "url" "$TEST_URL"
	json_add_int "time" "$(date +%s)"
	json_add_string "address" "$(uci -q get ${CONFIG}.${node}.address)"
	json_add_string "port" "$(uci -q get ${CONFIG}.${node}.port)"
	json_add_string "remarks" "$(uci -q get ${CONFIG}.${node}.remarks)"
	mkdir -p "${EV_TEST_DIR}/r"
	json_dump > "${EV_TEST_DIR}/r/${node}.json.$$" && mv -f "${EV_TEST_DIR}/r/${node}.json.$$" "${EV_TEST_DIR}/r/${node}.json"
}

# Result of one server from the "<code>:<seconds>:<curl exit>:<curl error>"
# line of its request.
evaluate() {
	local node="$1" raw="$2" code t rest exitcode errmsg kind= ok=0 ms=0 address
	code=${raw%%:*}; rest=${raw#*:}
	t=${rest%%:*}; rest=${rest#*:}
	exitcode=${rest%%:*}; errmsg=${rest#*:}
	[ "$errmsg" = "$rest" ] && errmsg=
	if [ "$exitcode" = 0 ]; then
		# the fixed check addresses answer 204; a custom URL any success
		case "$TEST_URL_MODE:$code" in
			google:200|google:204|cloudflare:200|cloudflare:204|custom:2??|custom:3??) ok=1 ;;
		esac
	fi
	if [ "$ok" = 1 ]; then
		ms=$(awk -v t="$t" 'BEGIN { printf "%d", t * 1000 }')
		store_result "$node" 1 "$ms" "$code" "" ""
		return
	fi
	case "$exitcode" in
		0) kind=probe; errmsg= ;;
		6) kind=dns ;;
		7) kind=no_instance ;;
		28) kind=timeout ;;
		35) kind=tls ;;
		52|56|97) kind=no_answer ;;
		*) kind=other ;;
	esac
	# sing-box only reports a closed connection: say so when the server name
	# does not resolve at all
	address=$(uci -q get ${CONFIG}.${node}.address)
	case "$kind" in
		timeout|tls|no_answer|other)
			case "$address" in
				*:*) ;;
				*[A-Za-z]*) nslookup "$address" >/dev/null 2>&1 || { kind=dns; errmsg=; } ;;
			esac
		;;
	esac
	[ "$kind" = probe ] && [ -z "$code" ] && code=000
	store_result "$node" 0 0 "$code" "$kind" "$errmsg"
}

fail_all() {
	local kind="$1" node
	shift
	for node in "$@"; do store_result "$node" 0 0 000 "$kind" ""; done
}

# probe_batch <node>...: test up to EV_PROBE_BATCH servers with one temporary
# instance and store their results. Runs in a subshell (its own traps), and
# keeps running to its own cleanup even when the caller is killed.
probe_batch() (
	PROBE_PID=
	bin= count=$# n=0 ports= node= i=0 pids= running=0 listening=0 skip= raw=
	probe_lock || { fail_all busy "$@"; exit 1; }
	trap 'probe_cleanup; op_unlock; probe_unlock' EXIT
	trap 'exit 1' INT TERM HUP
	# left over from a test that was killed
	busybox pgrep -f "run -c ${EV_PROBE_DIR}/" | xargs -r kill -9 >/dev/null 2>&1
	rm -rf "$EV_PROBE_DIR"
	mkdir -p "$EV_PROBE_DIR"
	chmod 700 "$EV_PROBE_DIR"

	ports=$(free_ports "$count")
	# the generator must not run while the service is stopped or started
	# (stop() kills it): only this part holds the operation lock
	if ! op_lock "the server test" 2>/dev/null; then
		fail_all busy "$@"
		exit 1
	fi
	bin=$(/usr/share/${CONFIG}/app.sh probe_config "$EV_PROBE_DIR" "$*" "$ports" 6>&- 2>"${EV_PROBE_DIR}/error.log")
	status=$?
	op_unlock

	if [ "$status" != 0 ] || [ -z "$bin" ]; then
		# one broken server must not fail the others: test them one by one
		if [ "$count" -gt 1 ]; then
			probe_cleanup
			probe_unlock
			trap - EXIT
			for node in "$@"; do probe_batch "$node"; done
			exit 0
		fi
		case "$status" in
			3) fail_all no_backend "$@" ;;
			*) skip=$(jsonfilter -i "${EV_PROBE_DIR}/meta.json" -e "@.skipped['$1']" 2>/dev/null)
			   fail_all "${skip:-invalid}" "$@" ;;
		esac
		exit 0
	fi

	if [ -s "${EV_PROBE_DIR}/config.json" ]; then
		"$bin" run -c "${EV_PROBE_DIR}/config.json" </dev/null >"${EV_PROBE_DIR}/run.log" 2>&1 6>&- 7>&- 8>&- &
		PROBE_PID=$!
		# ready when every inbound listens (at most 10 s)
		n=$(jsonfilter -i "${EV_PROBE_DIR}/meta.json" -e '@.ports.*' | grep -c .)
		while [ "$i" -lt 10 ]; do
			sleep 1
			listening=0
			for p in $ports; do
				netstat -tln 2>/dev/null | grep -q "127\.0\.0\.1:$p " && listening=$((listening + 1))
			done
			[ "$listening" -ge "$n" ] && break
			kill -0 "$PROBE_PID" 2>/dev/null || break
			i=$((i + 1))
		done
		if ! kill -0 "$PROBE_PID" 2>/dev/null && [ "$count" -gt 1 ]; then
			probe_cleanup
			probe_unlock
			trap - EXIT
			for node in "$@"; do probe_batch "$node"; done
			exit 0
		fi
	fi

	for node in "$@"; do
		port=$(jsonfilter -i "${EV_PROBE_DIR}/meta.json" -e "@.ports['$node']" 2>/dev/null)
		[ -n "$port" ] || continue
		# HEAD request through this server only; time to the first byte of
		# the answer; names are resolved at the far end (socks5h)
		curl --connect-timeout 3 --max-time 5 -g -s -k -I -L -o /dev/null \
			-w "%{http_code}:%{time_starttransfer}:%{exitcode}:%{errormsg}" \
			-x "socks5h://127.0.0.1:${port}" "$TEST_URL" >"${EV_PROBE_DIR}/${node}.out" 2>/dev/null 6>&- &
		pids="$pids $!"
		running=$((running + 1))
		if [ "$running" -ge "$EV_PROBE_PARALLEL" ]; then
			wait $pids
			pids= running=0
		fi
	done
	[ -n "$pids" ] && wait $pids

	for node in "$@"; do
		if [ -f "${EV_PROBE_DIR}/${node}.out" ]; then
			raw=$(head -n 1 "${EV_PROBE_DIR}/${node}.out")
			evaluate "$node" "$raw"
		else
			skip=$(jsonfilter -i "${EV_PROBE_DIR}/meta.json" -e "@.skipped['$node']" 2>/dev/null)
			fail_all "${skip:-invalid}" "$node"
		fi
	done
)

# probe <node>...: test servers now (any number, in batches).
probe() {
	local batch= n=0 node
	load_test_url
	if [ -z "$TEST_URL" ]; then
		fail_all url "$@"
		return
	fi
	for node in "$@"; do
		batch="$batch $node"
		n=$((n + 1))
		if [ "$n" -ge "$EV_PROBE_BATCH" ]; then
			probe_batch $batch
			batch= n=0
		fi
	done
	[ -n "$batch" ] && probe_batch $batch
}

is_server() {
	[ "$(uci -q get ${CONFIG}.$1)" = "nodes" ] || return 1
	case "$(uci -q get ${CONFIG}.$1.protocol)" in
		vless|trojan) return 0 ;;
	esac
	return 1
}

# url_test_json <node> [url]: test one server now and print its result
# (rpcd urltest_node); url: test against this URL instead of the configured
# one (any HTTP answer of 2xx/3xx counts).
url_test_json() {
	local node="$1" url="$2"
	case "$node" in ""|*[!A-Za-z0-9_]*) node= ;; esac
	if [ -z "$node" ] || ! is_server "$node"; then
		json_init
		json_add_boolean "ok" 0
		json_add_string "error" "Unknown server."
		json_add_string "error_kind" "unknown_node"
		json_dump
		return
	fi
	load_test_url
	if [ -n "$url" ]; then
		TEST_URL_MODE=custom
		TEST_URL=$url
		valid_test_url "$url" || TEST_URL=
	fi
	if [ -z "$TEST_URL" ]; then
		fail_all url "$node"
	else
		probe_batch "$node"
	fi
	cat "${EV_TEST_DIR}/r/${node}.json" 2>/dev/null
}

# ---------- test queue ----------
# One runner (test.sh run_queue) works through the queue, one batch at a
# time. A service start/stop/check or a single test that waits goes first.

q_lock() {
	mkdir -p "$EV_TEST_DIR"
	exec 8>>"$EV_TEST_QLOCK"
	flock -x 8
}

q_unlock() {
	flock -u 8
	exec 8>&-
}

runner_alive() {
	local pid
	pid=$(cat "${EV_TEST_DIR}/runner.pid" 2>/dev/null)
	# "test.sh": run_queue, or the child of queue_add just before its exec
	[ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ] && tr '\0' ' ' < "/proc/$pid/cmdline" | grep -q "test\.sh"
}

counter() { # counter <name>: value of a progress counter (0 when missing)
	local v
	v=$(cat "${EV_TEST_DIR}/$1" 2>/dev/null)
	case "$v" in ""|*[!0-9]*) v=0 ;; esac
	echo "$v"
}

# Under q_lock: a queue without a live runner is left over from a runner that
# was killed: drop it, nothing is testing. The progress counters of the last
# run stay (done / total of a finished Test All).
q_clean_stale() {
	runner_alive && return 0
	rm -f "${EV_TEST_DIR}/queue" "${EV_TEST_DIR}/current" "${EV_TEST_DIR}/runner.pid"
}

# queue_add <node>...: queue tests; a server that is already queued or being
# tested is not added again. Starts the runner if needed.
queue_add() {
	local node added=0 cur
	q_lock
	q_clean_stale
	# no runner: a new batch starts, its progress from 0
	if ! runner_alive; then
		echo 0 > "${EV_TEST_DIR}/total"
		echo 0 > "${EV_TEST_DIR}/done"
	fi
	cur=" $(cut -s -d' ' -f2- "${EV_TEST_DIR}/current" 2>/dev/null) "
	for node in "$@"; do
		case "$node" in ""|*[!A-Za-z0-9_]*) continue ;; esac
		is_server "$node" || continue
		case "$cur" in *" $node "*) continue ;; esac
		grep -qx "$node" "${EV_TEST_DIR}/queue" 2>/dev/null && continue
		echo "$node" >> "${EV_TEST_DIR}/queue"
		added=$((added + 1))
	done
	echo "$(( $(counter total) + added ))" > "${EV_TEST_DIR}/total"
	if [ -s "${EV_TEST_DIR}/queue" ] && ! runner_alive; then
		# detached, without the queue lock (fd 8) and the rpcd pipes
		/usr/share/${CONFIG}/test.sh run_queue </dev/null >/dev/null 2>&1 8>&- &
		echo $! > "${EV_TEST_DIR}/runner.pid"
	fi
	q_unlock
	queue_state
}

# queue_cancel: drop the queued tests (the running batch finishes).
queue_cancel() {
	q_lock
	rm -f "${EV_TEST_DIR}/queue"
	q_unlock
	queue_state
}

# Waiting for the operation lock or the probe lock (marker files of live
# processes other than this one).
others_waiting() {
	local f pid
	for f in "${EV_OP_LOCK_FILE}".wait.* "${EV_PROBE_LOCK}".wait.*; do
		[ -e "$f" ] || continue
		pid=${f##*.}
		[ "$pid" = "$$" ] && continue
		[ -d "/proc/$pid" ] && return 0
		rm -f "$f"
	done
	return 1
}

run_queue() {
	local batch node n i
	trap 'q_lock; [ "$(cat "${EV_TEST_DIR}/runner.pid" 2>/dev/null)" = "$$" ] && rm -f "${EV_TEST_DIR}/runner.pid" "${EV_TEST_DIR}/current"; q_unlock' EXIT
	while :; do
		q_lock
		batch=$(head -n "$EV_PROBE_BATCH" "${EV_TEST_DIR}/queue" 2>/dev/null | tr '\n' ' ')
		if [ -z "$batch" ]; then
			rm -f "${EV_TEST_DIR}/queue" "${EV_TEST_DIR}/current" "${EV_TEST_DIR}/runner.pid"
			q_unlock
			trap - EXIT
			return 0
		fi
		sed -i "1,${EV_PROBE_BATCH}d" "${EV_TEST_DIR}/queue"
		echo "$(date +%s) ${batch% }" > "${EV_TEST_DIR}/current"
		q_unlock
		# let a waiting start / stop / check / single test go first
		i=0
		while others_waiting && [ "$i" -lt 120 ]; do sleep 1; i=$((i + 1)); done
		n=0
		set --
		for node in $batch; do
			n=$((n + 1))
			is_server "$node" && set -- "$@" "$node"
		done
		[ "$#" -gt 0 ] && probe "$@"
		q_lock
		rm -f "${EV_TEST_DIR}/current"
		echo "$(( $(counter done) + n ))" > "${EV_TEST_DIR}/done"
		q_unlock
	done
}

# result_carry <result file of a deleted server>: move it to the only server
# with the same address and port that has no result; prints the new file, or
# removes it (no such server, or several) and fails.
result_carry() {
	local f="$1" addr port ids id name
	addr=$(jsonfilter -i "$f" -e '@.address' 2>/dev/null)
	port=$(jsonfilter -i "$f" -e '@.port' 2>/dev/null)
	if [ -n "$addr" ] && [ -n "$port" ]; then
		ids=$(uci -q show ${CONFIG} | awk -F"[.=]" -v a="'$addr'" -v p="'$port'" -v c="$CONFIG" '
			$1 == c && NF >= 3 { v = substr($0, index($0, "=") + 1) }
			$1 == c && $3 == "address" && v == a { ad[$2] = 1 }
			$1 == c && $3 == "port" && v == p { po[$2] = 1 }
			$1 == c && $3 == "protocol" && (v == "'"'"'vless'"'"'" || v == "'"'"'trojan'"'"'") { vl[$2] = 1 }
			END { for (i in ad) if (po[i] && vl[i]) print i }')
		set --
		for id in $ids; do
			[ -e "${EV_TEST_DIR}/r/${id}.json" ] || set -- "$@" "$id"
		done
		# several: the one with the same name
		if [ "$#" -gt 1 ]; then
			name=$(jsonfilter -i "$f" -e '@.remarks' 2>/dev/null)
			ids="$*"
			set --
			for id in $ids; do
				[ -n "$name" ] && [ "$(uci -q get ${CONFIG}.${id}.remarks)" = "$name" ] && set -- "$@" "$id"
			done
		fi
		if [ "$#" = 1 ]; then
			mv -f "$f" "${EV_TEST_DIR}/r/$1.json" && { echo "${EV_TEST_DIR}/r/$1.json"; return 0; }
		fi
	fi
	rm -f "$f"
	return 1
}

# queue_state [error]: queue, running batch, progress and the stored results
# of all servers (results of deleted servers are removed here).
queue_state() {
	local err="$1" running=false cur since first f node nodes id
	q_lock
	q_clean_stale
	runner_alive && running=true
	nodes=" $(uci -q show ${CONFIG} | sed -n "s/^${CONFIG}\.\([^.=]*\)=nodes$/\1/p" | tr '\n' ' ') "
	printf '{"ok":%s' "$([ -n "$err" ] && echo false || echo true)"
	[ -n "$err" ] && printf ',"error":"%s"' "$err"
	printf ',"now":%s,"running":%s,"total":%s,"done":%s' "$(date +%s)" "$running" "$(counter total)" "$(counter done)"
	cur=$(cat "${EV_TEST_DIR}/current" 2>/dev/null)
	if [ -n "$cur" ]; then
		since=${cur%% *}
		printf ',"current":{"since":%s,"nodes":[' "${since:-0}"
		first=1
		for id in ${cur#* }; do
			[ "$first" = 1 ] || printf ','
			first=0
			printf '"%s"' "$id"
		done
		printf ']}'
	fi
	printf ',"queue":['
	first=1
	for id in $(cat "${EV_TEST_DIR}/queue" 2>/dev/null); do
		[ "$first" = 1 ] || printf ','
		first=0
		printf '{"node":"%s"}' "$id"
	done
	printf '],"results":['
	first=1
	for f in "${EV_TEST_DIR}"/r/*.json; do
		[ -s "$f" ] || continue
		node=${f##*/}; node=${node%.json}
		# results of Easy VLESS before 1.3.0 (<node>.<kind>.json)
		case "$node" in *.*) rm -f "$f"; continue ;; esac
		case "$nodes" in
			*" $node "*) ;;
			*)
				# the server is gone - a subscription update re-creates its
				# servers with new ids: the result moves to the one new server
				# with the same address and port (without a result yet)
				f=$(result_carry "$f") || continue
				node=${f##*/}; node=${node%.json}
			;;
		esac
		[ "$first" = 1 ] || printf ','
		first=0
		printf '{"node":"%s","result":%s}' "$node" "$(cat "$f")"
	done
	printf ']}\n'
	q_unlock
}

# result_clear <node>...: forget the stored results (the server was edited)
result_clear() {
	local node
	for node in "$@"; do
		case "$node" in ""|*[!A-Za-z0-9_]*) continue ;; esac
		rm -f "${EV_TEST_DIR}/r/${node}.json"
	done
	queue_state
}

arg1=$1
shift
case $arg1 in
url_test_json)
	url_test_json "$@"
	;;
probe)
	probe "$@"
	;;
run_queue)
	run_queue
	;;
queue_add)
	queue_add "$@"
	;;
queue_cancel)
	queue_cancel
	;;
queue_state)
	queue_state
	;;
result_clear)
	result_clear "$@"
	;;
esac
