#!/bin/sh
# Easy VLESS: install from your computer (Linux, macOS).
#
#   curl -fsSL https://raw.githubusercontent.com/quargelk/easy-vless/main/scripts/install-remote.sh | sh
#
# The computer downloads the release files and checks their SHA256, copies
# them to the router with scp and runs the release's own install.sh there with
# --local, so the router itself does not have to reach GitHub. The root
# password is asked by ssh, and ssh checks the router's host key as usual;
# nothing is stored.

REPO=https://github.com/quargelk/easy-vless
DEFAULT_ROUTER=192.168.1.1
RDIR=
TMP=
CTL=

say() { printf '[easy-vless] %s\n' "$*"; }
die() { printf '[easy-vless] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<'EOF'
Easy VLESS: install on an OpenWrt router from this computer.

Usage: sh install-remote.sh [options]
  (piped: curl -fsSL <url> | sh -s -- [options])

  --router ADDR   router address (asked when omitted, default 192.168.1.1)
  --port N        SSH port (default 22)
  --version X     install this release, for example 1.4.0 (default: latest)
  --check         copy the files and run the checks only; install nothing
  --yes           replace dnsmasq with dnsmasq-full without asking
  -h, --help      show this help
EOF
}

# fetch URL FILE: HTTPS only, three attempts; FILE appears only when complete
fetch() {
	n=1
	while :; do
		curl -fL --silent --show-error --proto '=https' --proto-redir '=https' \
			--connect-timeout 15 --max-time 300 --speed-limit 1024 --speed-time 30 \
			-o "$2.part" "$1" && [ -s "$2.part" ] && break
		rm -f "$2.part"
		[ "$n" -lt 3 ] || die "cannot download $1 (see the curl message above). Check that this release exists and that this computer is online, then run the command again"
		n=$((n + 1))
		say "download interrupted, attempt $n of 3 ..."
		sleep 3
	done
	mv "$2.part" "$2"
}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{ print $1 }'
}

# one SSH connection for every step: the password is entered once
router_ssh() {
	ssh -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=12 \
		-o ControlMaster=auto -o "ControlPath=$CTL/s" -o ControlPersist=900 \
		-p "$PORT" "$@"
}

# shellcheck disable=SC2329  # called by the EXIT trap
cleanup() {
	trap - EXIT
	if [ -n "$RDIR" ]; then
		router_ssh "root@$ROUTER" "rm -rf '$RDIR'" </dev/null >/dev/null 2>&1
	fi
	if [ -n "$CTL" ]; then
		router_ssh -O exit "root@$ROUTER" </dev/null >/dev/null 2>&1
		rm -rf "$CTL"
	fi
	[ -n "$TMP" ] && rm -rf "$TMP"
}

main() {
	ROUTER=
	PORT=22
	VERSION=
	CHECK_ONLY=0
	ASSUME_YES=0
	while [ $# -gt 0 ]; do
		case "$1" in
			--router) [ $# -ge 2 ] || die "--router needs an address"; ROUTER=$2; shift ;;
			--port) [ $# -ge 2 ] || die "--port needs a number"; PORT=$2; shift ;;
			--version) [ $# -ge 2 ] || die "--version needs a version"; VERSION=$2; shift ;;
			--check) CHECK_ONLY=1 ;;
			--yes|-y) ASSUME_YES=1 ;;
			-h|--help) usage; return 0 ;;
			*) die "unknown option: $1 (see --help)" ;;
		esac
		shift
	done

	for tool in ssh scp curl awk mktemp; do
		command -v "$tool" >/dev/null 2>&1 || die "'$tool' is not installed on this computer (OpenSSH client and curl are required)"
	done
	command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || die "neither sha256sum nor shasum is installed"

	# "curl ... | sh": answers and the password are read from the terminal
	if [ ! -t 0 ] && (: </dev/tty) 2>/dev/null; then exec </dev/tty; fi

	if [ -z "$ROUTER" ]; then
		if [ -t 0 ]; then
			printf '[easy-vless] Router address [%s]: ' "$DEFAULT_ROUTER"
			read -r ROUTER
		fi
		[ -n "$ROUTER" ] || ROUTER=$DEFAULT_ROUTER
	fi
	case "$ROUTER" in -*|*[!A-Za-z0-9._:-]*) die "not a router address: $ROUTER" ;; esac
	case "$PORT" in ''|*[!0-9]*) die "not a port number: $PORT" ;; esac
	case "$ROUTER" in *:*) SCP_HOST="[$ROUTER]" ;; *) SCP_HOST=$ROUTER ;; esac

	TMP=$(mktemp -d "${TMPDIR:-/tmp}/easy-vless.XXXXXX") || die "cannot create a temporary directory"
	# short path: the ssh control socket name is length limited
	CTL=$(mktemp -d /tmp/evssh.XXXXXX) || die "cannot create a temporary directory"
	trap cleanup EXIT
	trap 'exit 130' INT TERM HUP
	mkdir "$TMP/files"

	say "connecting to root@$ROUTER (ssh asks for the router password) ..."
	# shellcheck disable=SC2016
	router_ssh "root@$ROUTER" '. /etc/openwrt_release 2>/dev/null
		echo "release=$DISTRIB_RELEASE"
		if command -v apk >/dev/null 2>&1; then echo pm=apk; elif command -v opkg >/dev/null 2>&1; then echo pm=opkg; fi
		echo "dir=$(mktemp -d /tmp/easy-vless-remote.XXXXXX)"' >"$TMP/info" ||
		die "cannot log in to root@$ROUTER over SSH. Check the address, the password and that SSH is enabled. If ssh reports a changed host key after a reset of the router: ssh-keygen -R $ROUTER"
	RELEASE=$(sed -n 's/^release=//p' "$TMP/info")
	PM=$(sed -n 's/^pm=//p' "$TMP/info")
	RDIR=$(sed -n 's/^dir=//p' "$TMP/info")
	case "$RDIR" in /tmp/easy-vless-remote.??????) ;; *) RDIR=; die "cannot create a temporary directory on the router" ;; esac
	[ -n "$RELEASE" ] || die "$ROUTER does not look like an OpenWrt router (no /etc/openwrt_release)"
	case "$PM" in apk|opkg) ;; *) die "neither apk nor opkg found on the router" ;; esac
	say "router: OpenWrt $RELEASE, package manager $PM"

	if [ -z "$VERSION" ]; then
		latest=$(curl -fsS --proto '=https' --connect-timeout 15 --max-time 30 -o /dev/null \
			-w '%{redirect_url}' "$REPO/releases/latest") || die "cannot reach github.com from this computer"
		case "$latest" in */releases/tag/v*) TAG=${latest##*/} ;; *) die "cannot find the latest release at $REPO/releases" ;; esac
	else
		TAG=v${VERSION#v}
	fi
	case "${TAG#v}" in ''|*[!0-9.r-]*) die "not a release version: $TAG" ;; esac
	say "release $TAG: downloading on this computer ..."

	base=$REPO/releases/download/$TAG
	fetch "$base/SHA256SUMS" "$TMP/files/SHA256SUMS"
	if [ "$PM" = apk ]; then
		patterns='^easy-vless-[0-9][^/]*[.]apk$ ^easy-vless-sing-box-[0-9][^/]*[.]apk$ ^luci-app-easy-vless-[0-9][^/]*[.]apk$'
	else
		patterns='^easy-vless_[0-9][^/]*[.]ipk$ ^easy-vless-sing-box_[0-9][^/]*[.]ipk$ ^luci-app-easy-vless_[0-9][^/]*[.]ipk$'
	fi
	names=install.sh
	set -f
	for re in $patterns; do
		name=$(awk -v re="$re" '$2 ~ re { print $2; exit }' "$TMP/files/SHA256SUMS")
		[ -n "$name" ] || die "release $TAG has no package for $PM"
		names="$names $name"
	done
	set +f
	: >"$TMP/files/SUMS"
	for name in $names; do
		fetch "$base/$name" "$TMP/files/$name"
		want=$(awk -v f="$name" '$2 == f { print $1; exit }' "$TMP/files/SHA256SUMS")
		[ -n "$want" ] && [ "$(sha256_of "$TMP/files/$name")" = "$want" ] ||
			die "SHA256 of $name does not match SHA256SUMS of $TAG; nothing was installed. Run the command again"
		printf '%s  %s\n' "$want" "$name" >>"$TMP/files/SUMS"
		say "  $name: SHA256 OK"
	done
	# easy-vless-1.3.0-r1.apk -> 1.3.0-r1, easy-vless_1.3.0-r1_all.ipk -> 1.3.0-r1
	for name in $names; do
		case "$name" in
			easy-vless-[0-9]*.apk) VER=${name#easy-vless-}; VER=${VER%.apk} ;;
			easy-vless_*.ipk) VER=${name#easy-vless_}; VER=${VER%_all.ipk} ;;
		esac
	done

	OPTS=
	[ "$ASSUME_YES" = 1 ] && OPTS=--yes
	{
		echo '#!/bin/sh'
		echo "D='$RDIR' PM='$PM' VER='$VER' CHECK_ONLY='$CHECK_ONLY' OPTS='$OPTS'"
		cat <<'EOF'
# written by install-remote; removes its own directory when it ends
trap 'rm -rf "$D"' EXIT
trap 'exit 130' INT TERM
cd "$D" || exit 1
say() { echo "[easy-vless] $*"; }
fail() { echo "[easy-vless] ERROR: $*" >&2; exit 1; }
say 'router: verifying the copied files ...'
sha256sum -c SUMS || fail 'the files were damaged while copying; run the command again'
say 'router: install.sh --check ...'
sh install.sh --local "$D" --check $OPTS || fail 'the checks did not pass, nothing was installed'
[ "$CHECK_ONLY" = 1 ] && exit 0
# a dropped connection does not stop a running package installation
trap '' HUP
say 'router: installing ...'
sh install.sh --local "$D" $OPTS || fail 'installation failed, see the messages above'
for p in easy-vless easy-vless-sing-box luci-app-easy-vless; do
	if [ "$PM" = apk ]; then
		apk list --installed 2>/dev/null | grep -q "^$p-$VER "
	else
		[ "$(opkg list-installed "$p" | awk '{ print $3 }')" = "$VER" ]
	fi || fail "$p $VER is not installed"
done
/etc/init.d/easy_vless enabled || fail 'the service is not enabled at boot'
[ -f /usr/share/luci/menu.d/luci-app-easy-vless.json ] || fail 'the web interface files are missing'
say "router: verified, three packages of version $VER are installed"
EOF
	} >"$TMP/files/remote-run.sh"

	say "copying the files to the router ..."
	# -O (legacy SCP protocol): OpenWrt has no SFTP server. Old clients do
	# not know the option and use that protocol anyway.
	legacy=-O
	scp -O 2>&1 | grep -qiE 'unknown option|illegal option' && legacy=
	(
		cd "$TMP/files" || exit 1
		# shellcheck disable=SC2086
		scp $legacy -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ControlMaster=auto \
			-o "ControlPath=$CTL/s" -o ControlPersist=900 -P "$PORT" \
			$names SHA256SUMS SUMS remote-run.sh "root@$SCP_HOST:$RDIR/"
	) || die "copying to the router failed; nothing was installed"

	tty=
	[ -t 0 ] && tty=-t
	rc=0
	# shellcheck disable=SC2086
	router_ssh $tty "root@$ROUTER" "sh '$RDIR/remote-run.sh'" || rc=$?
	[ "$rc" = 255 ] && die "the SSH connection was lost. Wait a minute and run the command again: it is safe to repeat"
	[ "$rc" = 0 ] || die "see the messages above"
	if [ "$CHECK_ONLY" = 1 ]; then
		say "checks passed; nothing was installed (run again without --check)"
	else
		say "done: Easy VLESS $VER is installed"
		say "open http://$SCP_HOST/cgi-bin/luci/admin/services/easy_vless (LuCI -> Services -> Easy VLESS)"
	fi
}

main "$@"; exit $?
