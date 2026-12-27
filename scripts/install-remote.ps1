# Easy VLESS: install from your computer (Windows PowerShell 5.1 and 7).
#
#   irm https://raw.githubusercontent.com/quargelk/easy-vless/main/scripts/install-remote.ps1 | iex
#
# The computer downloads the release files and checks their SHA256, copies
# them to the router with scp and runs the release's own install.sh there with
# --local, so the router itself does not have to reach GitHub. The root
# password is asked by ssh, and ssh checks the router's host key as usual;
# nothing is stored.
#
# Options, when saved to a file: -Router ADDR, -Port N, -Version X, -Check, -Yes.
# With "irm | iex" set $env:EV_ROUTER / $env:EV_VERSION before the command.

function Install-EasyVlessRemote {
    [CmdletBinding()]
    param(
        [string]$Router = $env:EV_ROUTER,
        [int]$Port = 22,
        [string]$Version = $env:EV_VERSION,
        [switch]$Check,
        [switch]$Yes
    )
    $ErrorActionPreference = 'Stop'
    $repo = 'https://github.com/quargelk/easy-vless'

    function Say([string]$Text) { Write-Host "[easy-vless] $Text" }
    function Find-Tool([string[]]$Names) {
        foreach ($n in $Names) {
            $c = Get-Command $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($c) { return $c.Source }
        }
        throw "'$($Names[0])' is not installed. Windows: Settings > Apps > Optional features > OpenSSH Client (curl.exe is part of Windows 10 1803 and newer)."
    }
    $ssh = Find-Tool @('ssh.exe', 'ssh')
    $scp = Find-Tool @('scp.exe', 'scp')
    # curl.exe, not the "curl" alias of Windows PowerShell
    $curl = Find-Tool @('curl.exe', 'curl')

    # HTTPS only, three attempts; the file appears only when complete
    function Get-ReleaseFile([string]$Url, [string]$Path) {
        for ($n = 1; $n -le 3; $n++) {
            & $curl -fL --silent --show-error --proto '=https' --proto-redir '=https' `
                --connect-timeout 15 --max-time 300 --speed-limit 1024 --speed-time 30 -o "$Path.part" $Url
            if ($LASTEXITCODE -eq 0 -and (Test-Path "$Path.part") -and (Get-Item "$Path.part").Length -gt 0) {
                Move-Item -Force "$Path.part" $Path
                return
            }
            Remove-Item -Force "$Path.part" -ErrorAction SilentlyContinue
            if ($n -lt 3) { Say "download interrupted, attempt $($n + 1) of 3 ..."; Start-Sleep 3 }
        }
        throw "cannot download $Url. Check that this release exists and that this computer is online, then run the command again."
    }

    if (-not $Router) {
        $Router = Read-Host '[easy-vless] Router address [192.168.1.1]'
        if (-not $Router) { $Router = '192.168.1.1' }
    }
    if ($Router -notmatch '^[A-Za-z0-9._:][A-Za-z0-9._:-]*$') { throw "not a router address: $Router" }
    $scpHost = $Router
    if ($Router.Contains(':')) { $scpHost = "[$Router]" }
    $common = @('-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=12')

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('easy-vless-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $rdir = $null
    $cleaned = $false
    try {
        Say "connecting to root@$Router (ssh asks for the router password at each of 3 steps) ..."
        # no double quotes here: Windows PowerShell 5.1 does not pass them on
        $detect = '. /etc/openwrt_release 2>/dev/null; echo release=$DISTRIB_RELEASE; ' +
            'if command -v apk >/dev/null 2>&1; then echo pm=apk; elif command -v opkg >/dev/null 2>&1; then echo pm=opkg; fi; ' +
            'echo dir=$(mktemp -d /tmp/easy-vless-remote.XXXXXX)'
        $info = @(& $ssh @common -p $Port "root@$Router" $detect)
        if ($LASTEXITCODE -ne 0) {
            throw "cannot log in to root@$Router over SSH. Check the address, the password and that SSH is enabled. If ssh reports a changed host key after a reset of the router: ssh-keygen -R $Router"
        }
        $release = ($info -match '^release=' | Select-Object -First 1) -replace '^release=', ''
        $pm = ($info -match '^pm=' | Select-Object -First 1) -replace '^pm=', ''
        $rdir = ($info -match '^dir=' | Select-Object -First 1) -replace '^dir=', ''
        if ($rdir -notmatch '^/tmp/easy-vless-remote\.[A-Za-z0-9]{6}$') { $rdir = $null; throw 'cannot create a temporary directory on the router' }
        if (-not $release) { throw "$Router does not look like an OpenWrt router (no /etc/openwrt_release)" }
        if ($pm -ne 'apk' -and $pm -ne 'opkg') { throw 'neither apk nor opkg found on the router' }
        Say "router: OpenWrt $release, package manager $pm (step 1 of 3 done)"

        if ($Version) {
            $tag = 'v' + ($Version -replace '^v', '')
        } else {
            $latest = & $curl -fsS --proto '=https' --connect-timeout 15 --max-time 30 -o ([IO.Path]::Combine($tmp, 'latest')) -w '%{redirect_url}' "$repo/releases/latest"
            if ($LASTEXITCODE -ne 0) { throw 'cannot reach github.com from this computer' }
            if ("$latest" -notmatch '/releases/tag/(v[^/]+)$') { throw "cannot find the latest release at $repo/releases" }
            $tag = $Matches[1]
        }
        if ($tag -notmatch '^v[0-9][0-9.r-]*$') { throw "not a release version: $tag" }
        Say "release ${tag}: downloading on this computer ..."

        $base = "$repo/releases/download/$tag"
        Get-ReleaseFile "$base/SHA256SUMS" (Join-Path $tmp 'SHA256SUMS')
        $sums = @{}
        foreach ($line in Get-Content (Join-Path $tmp 'SHA256SUMS')) {
            $parts = $line.Trim() -split '\s+'
            if ($parts.Count -eq 2) { $sums[$parts[1]] = $parts[0] }
        }
        if ($pm -eq 'apk') {
            $patterns = '^easy-vless-[0-9][^/]*\.apk$', '^easy-vless-sing-box-[0-9][^/]*\.apk$', '^luci-app-easy-vless-[0-9][^/]*\.apk$'
        } else {
            $patterns = '^easy-vless_[0-9][^/]*\.ipk$', '^easy-vless-sing-box_[0-9][^/]*\.ipk$', '^luci-app-easy-vless_[0-9][^/]*\.ipk$'
        }
        $names = @('install.sh')
        foreach ($re in $patterns) {
            $name = $sums.Keys | Where-Object { $_ -match $re } | Select-Object -First 1
            if (-not $name) { throw "release $tag has no package for $pm" }
            $names += $name
        }
        $checked = ''
        foreach ($name in $names) {
            $path = Join-Path $tmp $name
            Get-ReleaseFile "$base/$name" $path
            if (-not $sums[$name] -or (Get-FileHash -Algorithm SHA256 $path).Hash.ToLower() -ne $sums[$name].ToLower()) {
                throw "SHA256 of $name does not match SHA256SUMS of $tag; nothing was installed. Run the command again"
            }
            $checked += $sums[$name] + '  ' + $name + "`n"
            Say "  ${name}: SHA256 OK"
        }
        # easy-vless-1.3.0-r1.apk -> 1.3.0-r1, easy-vless_1.3.0-r1_all.ipk -> 1.3.0-r1
        $ver = $names[1] -replace '^easy-vless[-_]', '' -replace '(_all\.ipk|\.apk)$', ''

        $checkOnly = 0
        if ($Check) { $checkOnly = 1 }
        $opts = ''
        if ($Yes) { $opts = '--yes' }
        $runner = @'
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
'@
        $runner = "#!/bin/sh`nD='$rdir' PM='$pm' VER='$ver' CHECK_ONLY='$checkOnly' OPTS='$opts'`n" + $runner + "`n"
        $ascii = New-Object Text.ASCIIEncoding
        [IO.File]::WriteAllText((Join-Path $tmp 'remote-run.sh'), $runner.Replace("`r`n", "`n"), $ascii)
        [IO.File]::WriteAllText((Join-Path $tmp 'SUMS'), $checked, $ascii)

        Say 'copying the files to the router (step 2 of 3) ...'
        # -O (legacy SCP protocol): OpenWrt has no SFTP server. Old clients
        # (Windows 10 ships OpenSSH 8.1) do not know the option and use that
        # protocol anyway.
        $legacy = @('-O')
        $probe = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        if ((& $scp -O 2>&1 | Out-String) -match '(unknown|illegal) option') { $legacy = @() }
        $ErrorActionPreference = $probe
        Push-Location $tmp
        try {
            & $scp @legacy @common -P $Port @names SHA256SUMS SUMS remote-run.sh "root@${scpHost}:$rdir/"
            if ($LASTEXITCODE -ne 0) { throw 'copying to the router failed; nothing was installed' }
        } finally { Pop-Location }

        Say 'running the installer on the router (step 3 of 3) ...'
        & $ssh -t @common -p $Port "root@$Router" "sh '$rdir/remote-run.sh'"
        $rc = $LASTEXITCODE
        if ($rc -eq 255) { throw 'the SSH connection was lost. Wait a minute and run the command again: it is safe to repeat' }
        # the runner has removed its directory itself
        $cleaned = $true
        if ($rc -ne 0) { throw 'see the messages above' }
        if ($Check) {
            Say 'checks passed; nothing was installed (run again without -Check)'
        } else {
            Say "done: Easy VLESS $ver is installed"
            Say "open http://$scpHost/cgi-bin/luci/admin/services/easy_vless (LuCI -> Services -> Easy VLESS)"
        }
    } finally {
        if ($rdir -and -not $cleaned) {
            Say 'removing the temporary files from the router ...'
            & $ssh @common -p $Port "root@$Router" "rm -rf '$rdir'"
        }
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}

try {
    Install-EasyVlessRemote @args
} catch {
    Write-Host "[easy-vless] ERROR: $($_.Exception.Message)" -ForegroundColor Red
    # "exit" would close the window of "irm | iex": only when run as a file
    if ($PSCommandPath) { exit 1 }
}
