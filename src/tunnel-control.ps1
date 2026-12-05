#requires -Version 5.1
<#
    CAD-V1 隧道管理器（多 SSH 并行）
    - 每个隧道是一个 profile：SSH 别名 + 本机端口 + 服务器端口
    - 多个 profile 可同时运行，各自独立 ssh 进程、日志与状态
    - 同一台服务器上不允许两个 profile 使用同一个服务器端口；本机端口可共享
    - 自带网页仅用于给桌面应用下发令牌，实际界面是 WPF 桌面应用
#>
[CmdletBinding()]
param(
    [ValidateSet('Run', 'Start', 'Stop', 'Status', 'Open', 'Install', 'Uninstall')]
    [string] $Action = 'Status',

    [ValidateRange(1024, 65535)]
    [int] $PanelPort = 17890,

    [string] $SshExecutable
)

$ErrorActionPreference = 'Stop'
$AppDir = if ($env:CADV1_TUNNEL_DIR) { $env:CADV1_TUNNEL_DIR } else { Join-Path $env:LOCALAPPDATA 'CadV1Tunnel' }
$ProfilesFile = Join-Path $AppDir 'profiles.json'
$LegacyState = Join-Path $AppDir 'state.json'
$PanelLog = Join-Path $AppDir 'panel.log'
$PortFile = Join-Path $AppDir 'panel.port'
$TaskName = 'CadV1-Tunnel-Panel'
$LegacyTask = ''   # 可选：旧版计划任务名，留空则不处理
$script:ScriptPath = $PSCommandPath
$script:PanelToken = ''
$script:ActualPanelPort = $PanelPort
$script:PanelPortConflict = $null
$script:Workers = @()
$script:Events = New-Object System.Collections.ArrayList
$script:Quit = $false
$script:Ssh = $null

$remoteCleanupScript = @'
set -u
port=__PORT__
hexport=$(printf '%04X' "$port")
inode=$(awk -v p=":$hexport" '$4=="0A" && $2 ~ (p"$") {print $10; exit}' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
if [ -z "${inode:-}" ]; then echo "FREE"; exit 0; fi
pid=""
for d in /proc/[0-9]*; do
  for f in "$d"/fd/*; do
    if [ "$(readlink "$f" 2>/dev/null)" = "socket:[$inode]" ]; then pid=${d#/proc/}; break 2; fi
  done
done
if [ -z "${pid:-}" ]; then echo "NO_OWNER"; exit 0; fi
cmd=$(ps -o args= -p "$pid" 2>/dev/null || true)
case "$cmd" in
  sshd*) ;;
  *) echo "NOT_SSHD $pid $cmd"; exit 0 ;;
esac
stdin_link=$(readlink "/proc/$pid/fd/0" 2>/dev/null)
if [ "$stdin_link" != "/dev/null" ]; then echo "NOT_TUNNEL $pid"; exit 0; fi
ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
parent_cmd=$(ps -o args= -p "${ppid:-0}" 2>/dev/null || true)
case "$parent_cmd" in
  sshd*) ;;
  *) echo "NOT_SSHD_PARENT $pid $ppid"; exit 0 ;;
esac
peer_hex=""
for f in /proc/$pid/fd/*; do
  l=$(readlink "$f" 2>/dev/null) || continue
  case "$l" in
    socket:*) ;;
    *) continue ;;
  esac
  ino=${l#socket:[}
  ino=${ino%]}
  peer_hex=$(awk -v i="$ino" '$4=="01" && $10==i {print $3; exit}' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
  [ -n "$peer_hex" ] && break
done
client_ip=${SSH_CONNECTION%% *}
client_hex=""
case "$client_ip" in
  *.*.*.*) client_hex=$(printf '%s' "$client_ip" | awk -F. '{printf "%02X%02X%02X%02X", $4, $3, $2, $1}') ;;
esac
peer_ip=${peer_hex%%:*}
if [ -n "$peer_ip" ] && [ -n "$client_hex" ] && [ "$peer_ip" != "$client_hex" ]; then
  echo "OTHER_CLIENT $pid $peer_ip"
  exit 0
fi
kill -TERM "$pid" 2>/dev/null || { echo "KILL_FAILED $pid"; exit 0; }
i=0
while [ "$i" -lt 20 ]; do
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
  i=$((i + 1))
done
kill -KILL "$pid" 2>/dev/null
sleep 0.2
if awk -v p=":$hexport" '$4=="0A" && $2 ~ (p"$") {found=1} END {exit !found}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
  echo "STILL_LISTENING $pid"
else
  echo "KILLED $pid"
fi
# end of cleanup script
'@

$remoteInspectScript = @'
set -u
port=__PORT__
hexport=$(printf '%04X' "$port")
inode=$(awk -v p=":$hexport" '$4=="0A" && $2 ~ (p"$") {print $10; exit}' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
if [ -z "${inode:-}" ]; then echo "STATE=FREE"; exit 0; fi
pid=""
for d in /proc/[0-9]*; do
  for f in "$d"/fd/*; do
    if [ "$(readlink "$f" 2>/dev/null)" = "socket:[$inode]" ]; then pid=${d#/proc/}; break 2; fi
  done
done
if [ -z "${pid:-}" ]; then echo "STATE=NO_OWNER"; exit 0; fi
if [ ! -d "/proc/$pid" ]; then echo "STATE=ZOMBIE"; echo "PID=$pid"; exit 0; fi
cmd=$(ps -o args= -p "$pid" 2>/dev/null || true)
user=$(ps -o user= -p "$pid" 2>/dev/null || true)
ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
stdin_link=$(readlink "/proc/$pid/fd/0" 2>/dev/null || true)
peer_hex=""
for f in /proc/$pid/fd/*; do
  l=$(readlink "$f" 2>/dev/null) || continue
  case "$l" in
    socket:*) ;;
    *) continue ;;
  esac
  ino=${l#socket:[}
  ino=${ino%]}
  peer_hex=$(awk -v i="$ino" '$4=="01" && $10==i {print $3; exit}' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
  [ -n "$peer_hex" ] && break
done
client_ip=${SSH_CONNECTION%% *}
client_hex=""
case "$client_ip" in
  *.*.*.*) client_hex=$(printf '%s' "$client_ip" | awk -F. '{printf "%02X%02X%02X%02X", $4, $3, $2, $1}') ;;
esac
peer_ip=${peer_hex%%:*}
state=FOREIGN
case "$cmd" in
  sshd*) [ "$stdin_link" = "/dev/null" ] && state=SSHD ;;
esac
if [ "$state" = SSHD ]; then
  if [ -n "$peer_ip" ] && [ -n "$client_hex" ] && [ "$peer_ip" != "$client_hex" ]; then
    state=OTHER_CLIENT
  else
    state=OURS
  fi
fi
echo "STATE=$state"
echo "PID=$pid"
echo "USER=$user"
echo "CMD=$cmd"
echo "PEER=$peer_ip"
echo "PPID=$ppid"
# end of inspect script
'@

$remoteProbeScript = @'
set -u
port=__PORT__
hexport=$(printf '%04X' "$port")
if awk -v p=":$hexport" '$4=="0A" && $2 ~ (p"$") {found=1} END {exit !found}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
  echo "LISTEN=yes"
else
  echo "LISTEN=no"
fi
code=$(curl -sS -m 12 -x "http://127.0.0.1:$port" -o /dev/null -w '%{http_code}' https://www.gstatic.com/generate_204 2>/dev/null) || true
[ -n "${code:-}" ] || code=000
echo "HTTP=$code"
# end of probe script
'@

# 桌面应用只需要页面里的令牌，不再提供网页 UI
$panelHtml = @'
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>CAD-V1 隧道</title></head>
<body style="background:#000;color:#fff;font-family:Segoe UI,sans-serif">
<p>请使用桌面应用「隧道」。</p>
<script>var TOKEN="__TOKEN__";</script>
</body></html>
'@

function Ensure-AppDir {
    if (-not (Test-Path -LiteralPath $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
}

function Write-PanelLog([string] $Message) {
    try {
        Ensure-AppDir
        [System.IO.File]::AppendAllText($PanelLog, (('{0:o} {1}' -f (Get-Date), $Message) + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Add-Event([string] $Message) {
    try {
        $line = ('{0:HH:mm:ss} {1}' -f (Get-Date), $Message)
        [void]$script:Events.Add($line)
        while ($script:Events.Count -gt 80) { $script:Events.RemoveAt(0) }
    } catch { }
}

function Resolve-Ssh {
    if ($SshExecutable) { return (Resolve-Path -LiteralPath $SshExecutable).ProviderPath }
    return (Get-Command ssh.exe -CommandType Application -ErrorAction Stop).Source
}

function Get-SshAliases {
    $aliases = @()
    $config = Join-Path $env:USERPROFILE '.ssh\config'
    if (Test-Path -LiteralPath $config) {
        try {
            foreach ($line in Get-Content -LiteralPath $config) {
                if ($line -match '^\s*Host\s+(.+)$') {
                    foreach ($a in ($Matches[1] -split '\s+')) {
                        if ($a -and $a -notmatch '[*?!]') { $aliases += $a }
                    }
                }
            }
        } catch { }
    }
    return @($aliases | Select-Object -Unique | Sort-Object)
}

function Get-AliasEndpoint([string] $Alias) {
    try {
        $out = @(& $script:Ssh -G $Alias 2>$null)
        $hostName = ''
        $port = ''
        foreach ($line in $out) {
            if ($line -match '^hostname\s+(.+)$') { $hostName = $Matches[1].Trim() }
            elseif ($line -match '^port\s+(.+)$') { $port = $Matches[1].Trim() }
        }
        return @{ Host = $hostName; Port = $port }
    } catch {
        return @{ Host = ''; Port = '' }
    }
}

function Test-LocalTcp([int] $Port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try { $client.Connect('127.0.0.1', $Port); return $true } catch { return $false } finally { $client.Dispose() }
}

function Read-StateLegacy {
    $state = @{ desired = 'running'; localPort = 7890; remotePort = 10099 }
    if (Test-Path -LiteralPath $LegacyState) {
        try {
            $raw = Get-Content -LiteralPath $LegacyState -Raw | ConvertFrom-Json
            if ($raw.desired -in @('running', 'stopped')) { $state.desired = $raw.desired }
            if ($raw.localPort) { $state.localPort = [int] $raw.localPort }
            if ($raw.remotePort) { $state.remotePort = [int] $raw.remotePort }
        } catch { }
    }
    return $state
}

function New-Worker($p) {
    $w = @{
        Id         = [string] $p.id
        Alias      = [string] $p.alias
        LocalPort  = [int] $p.localPort
        RemotePort = [int] $p.remotePort
        Desired    = if ($p.desired -eq 'running') { 'running' } else { 'stopped' }
        Proc       = $null
        StartedAt  = $null
        NextAttempt = [DateTime]::MinValue
        Failures   = 0
        RemoteState = $null
        LastEvent  = ''
        LastTest   = $null
        ErrLog     = (Join-Path $AppDir ('ssh-' + $p.id + '.log'))
        OutLog     = (Join-Path $AppDir ('ssh-' + $p.id + '.out'))
    }
    return $w
}

function Load-Profiles {
    $list = @()
    if (Test-Path -LiteralPath $ProfilesFile) {
        try {
            $raw = Get-Content -LiteralPath $ProfilesFile -Raw | ConvertFrom-Json
            foreach ($p in @($raw.profiles)) {
                if ($p -and $p.alias) { $list += New-Worker $p }
            }
        } catch { }
    }
    if ($list.Count -eq 0) {
        $legacy = Read-StateLegacy
        $aliases = @(Get-SshAliases)
        $alias = if ($aliases.Count -gt 0) { $aliases[0] } else { '' }
        $list += New-Worker @{ id = ('p' + [guid]::NewGuid().ToString('N').Substring(0, 6)); alias = $alias; localPort = $legacy.localPort; remotePort = $legacy.remotePort; desired = $legacy.desired }
    }
    return @($list)
}

function Save-Profiles {
    try {
        Ensure-AppDir
        $data = @{ profiles = @($script:Workers | ForEach-Object {
            @{ id = $_.Id; alias = $_.Alias; localPort = $_.LocalPort; remotePort = $_.RemotePort; desired = $_.Desired }
        }) }
        $data | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ProfilesFile -Encoding UTF8
    } catch {
        Write-PanelLog "save profiles failed: $($_.Exception.Message)"
    }
}

function Get-TunnelArgs($w) {
    return @(
        '-n', '-N', '-T', '-S', 'none',
        '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
        '-o', 'ControlMaster=no', '-o', 'ClearAllForwardings=no',
        '-o', 'ForwardAgent=no', '-o', 'ForwardX11=no',
        '-o', 'PermitLocalCommand=no', '-o', 'ExitOnForwardFailure=yes',
        '-o', 'ConnectTimeout=10', '-o', 'ConnectionAttempts=1',
        '-o', 'ServerAliveInterval=20', '-o', 'ServerAliveCountMax=3',
        '-o', 'LogLevel=ERROR',
        '-R', ('127.0.0.1:{0}:127.0.0.1:{1}' -f $w.RemotePort, $w.LocalPort),
        $w.Alias
    )
}

function Start-Worker($w) {
    if ($w.Proc) {
        try { if (-not $w.Proc.HasExited) { return $true } } catch { }
    }
    try {
        $proc = Start-Process -FilePath $script:Ssh -ArgumentList (Get-TunnelArgs $w) -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $w.OutLog -RedirectStandardError $w.ErrLog
        $w.Proc = $proc
        $w.StartedAt = Get-Date
        $w.LastEvent = '正在连接…'
        Write-PanelLog ("[{0}] ssh start pid={1} local={2} remote={3}" -f $w.Alias, $proc.Id, $w.LocalPort, $w.RemotePort)
        Add-Event ("{0}: 启动，127.0.0.1:{1} → 127.0.0.1:{2}" -f $w.Alias, $w.LocalPort, $w.RemotePort)
        return $true
    } catch {
        $w.LastEvent = "启动失败: $($_.Exception.Message)"
        $w.NextAttempt = (Get-Date).AddSeconds(30)
        Add-Event ("{0}: 启动失败 {1}" -f $w.Alias, $_.Exception.Message)
        return $false
    }
}

function Stop-Worker($w, [string] $Reason) {
    if ($w.Proc) {
        try { if (-not $w.Proc.HasExited) { Stop-Process -Id $w.Proc.Id -Force -ErrorAction SilentlyContinue } } catch { }
    }
    $w.Proc = $null
    $w.StartedAt = $null
    $w.LastEvent = $Reason
}

function Invoke-RemoteScript([string] $Alias, [int] $Port, [string] $Script) {
    $text = $Script.Replace('__PORT__', [string] $Port)
    $opts = @('-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
        '-o', 'StrictHostKeyChecking=yes', '-o', 'ControlMaster=no',
        '-o', 'ClearAllForwardings=yes', '-o', 'LogLevel=ERROR')
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        return @($text | & $script:Ssh @opts $Alias 'bash -s' 2>&1 | ForEach-Object { ([string] $_).Trim() } | Where-Object { $_ })
    } catch {
        return @("ERROR $($_.Exception.Message)")
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Update-RemoteState($w, [switch] $CleanIfOurs) {
    $lines = @(Invoke-RemoteScript -Alias $w.Alias -Port $w.RemotePort -Script $remoteInspectScript)
    $data = @{}
    foreach ($line in $lines) { if ($line -match '^([A-Z_]+)=(.*)$') { $data[$Matches[1]] = $Matches[2] } }
    if (-not $data.ContainsKey('STATE')) { $data['STATE'] = 'UNKNOWN' }
    $w.RemoteState = @{ State = [string] $data['STATE']; Pid = [string] $data['PID']; User = [string] $data['USER']; Cmd = [string] $data['CMD']; Peer = [string] $data['PEER'] }
    if ($CleanIfOurs -and $w.RemoteState.State -eq 'OURS') {
        $cleanup = @(Invoke-RemoteScript -Alias $w.Alias -Port $w.RemotePort -Script $remoteCleanupScript)
        foreach ($line in $cleanup) { Write-PanelLog ("[{0}] cleanup: {1}" -f $w.Alias, $line) }
        if (@($cleanup | Where-Object { $_ -match '^KILLED\b' }).Count -gt 0) {
            $w.LastEvent = ("已清理服务器残留会话（PID {0}）" -f $data['PID'])
            $w.RemoteState = @{ State = 'FREE'; Pid = ''; User = ''; Cmd = ''; Peer = '' }
            Add-Event ("{0}: 已清理残留会话" -f $w.Alias)
        }
    }
}

function Update-Worker($w) {
    if ($w.Proc) {
        $exited = $false
        try { $exited = $w.Proc.HasExited } catch { $exited = $true }
        if ($exited) {
            $code = $null
            try { $code = $w.Proc.ExitCode } catch { }
            $detail = ''
            try { $detail = [System.IO.File]::ReadAllText($w.ErrLog) } catch { }
            $detail = (@($detail -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 }) -join ' | ')
            $w.Proc = $null
            $w.StartedAt = $null
            if ($w.Desired -eq 'running' -and $detail -match 'remote port forwarding failed') {
                $w.LastEvent = '服务器端口被占用，正在检查…'
                Update-RemoteState $w -CleanIfOurs
                if ($w.RemoteState.State -eq 'FREE' -or $w.RemoteState.State -eq 'OURS') {
                    $w.NextAttempt = (Get-Date).AddSeconds(2)
                } else {
                    $w.NextAttempt = (Get-Date).AddSeconds(30)
                }
                switch ($w.RemoteState.State) {
                    'OURS'   { $w.LastEvent = '服务器端口被本机旧会话占用，已尝试清理' }
                    'OTHER_CLIENT' { $w.LastEvent = ("服务器端口被其他客户端占用（{0}）" -f $w.RemoteState.Peer) }
                    'FOREIGN' { $w.LastEvent = ("服务器端口被非 ssh 进程占用（PID {0}）" -f $w.RemoteState.Pid) }
                    'ZOMBIE' { $w.LastEvent = ("服务器端口监听者 PID {0} 已消失（僵尸监听）" -f $w.RemoteState.Pid) }
                    'FREE'   { $w.LastEvent = '端口空闲，准备重连' }
                }
            } elseif ($w.Desired -eq 'running') {
                $w.Failures++
                $wait = [math]::Min(60, 5 * $w.Failures)
                $w.NextAttempt = (Get-Date).AddSeconds($wait)
                $w.LastEvent = ("SSH 已退出(code={0})，{1} 秒后重连" -f $code, $wait)
            }
            return
        }
    }

    if ($w.Desired -eq 'running' -and -not $w.Proc -and (Get-Date) -ge $w.NextAttempt) {
        if (-not (Test-LocalTcp -Port $w.LocalPort)) {
            $w.LastEvent = ("本机 {0} 未监听（代理没开？），稍后重试" -f $w.LocalPort)
            $w.NextAttempt = (Get-Date).AddSeconds(15)
            return
        }
        [void](Start-Worker $w)
    }
}

function Get-WorkerStatus($w) {
    $alive = $false
    $pidValue = $null
    $uptime = 0
    if ($w.Proc) {
        try {
            $alive = -not $w.Proc.HasExited
            if ($alive) {
                $pidValue = $w.Proc.Id
                if ($w.StartedAt) { $uptime = [int] ((Get-Date) - $w.StartedAt).TotalSeconds }
            }
        } catch { $alive = $false }
    }
    $state = if ($w.Desired -eq 'stopped') { 'stopped' } elseif ($alive) { 'running' } else { 'connecting' }

    $warnings = @()
    if (-not (Test-LocalTcp -Port $w.LocalPort)) {
        $warnings += ("本机代理 127.0.0.1:{0} 没有监听：代理软件可能没启动。" -f $w.LocalPort)
    }
    if ($w.RemoteState) {
        $rs = $w.RemoteState
        if ($rs.State -eq 'OTHER_CLIENT') { $warnings += ("服务器 {0} 被其他客户端的隧道占用（来自 {1}），不会自动清理。" -f $w.RemotePort, $rs.Peer) }
        elseif ($rs.State -eq 'FOREIGN') { $warnings += ("服务器 {0} 被非 ssh 进程占用：PID {1}（{2}）{3}。" -f $w.RemotePort, $rs.Pid, $rs.User, $rs.Cmd) }
        elseif ($rs.State -eq 'ZOMBIE') { $warnings += ("服务器 {0} 的监听者 PID {1} 已消失（僵尸监听）。" -f $w.RemotePort, $rs.Pid) }
    }

    return [ordered]@{
        id          = $w.Id
        alias       = $w.Alias
        localPort   = $w.LocalPort
        remotePort  = $w.RemotePort
        desired     = $w.Desired
        state       = $state
        sshAlive    = $alive
        sshPid      = $pidValue
        sshUptime   = $uptime
        lastEvent   = $w.LastEvent
        remoteState = $(if ($w.RemoteState) { $w.RemoteState.State } else { '' })
        lastTest    = $(if ($w.LastTest) { @{ text = $w.LastTest.text; time = $w.LastTest.time } } else { $null })
        warnings    = @($warnings)
        sshLog      = @(Get-LogTail -Path $w.ErrLog -Count 6)
    }
}

function Get-LogSlice([string] $Path, [long] $Offset) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        if ($Offset -gt $stream.Length) { $Offset = 0 }
        [void]$stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $reader = New-Object System.IO.StreamReader($stream)
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        return $text
    } catch { return '' } finally { if ($stream) { $stream.Dispose() } }
}

function Get-LogTail([string] $Path, [int] $Count) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $lines = @(Get-LogSlice -Path $Path -Offset 0) -split "`r?`n"
    $lines = @($lines | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -eq 0) { return @() }
    return @($lines | Select-Object -Last $Count)
}

function Rotate-Logs {
    foreach ($f in @(Get-ChildItem -LiteralPath $AppDir -Filter '*.log' -ErrorAction SilentlyContinue)) {
        try {
            if ($f.Length -ge 512KB) { Move-Item -LiteralPath $f.FullName -Destination ($f.FullName + '.old') -Force }
        } catch { }
    }
}

function Invoke-SelfTest($w) {
    try {
        $result = @(Invoke-RemoteScript -Alias $w.Alias -Port $w.RemotePort -Script $remoteProbeScript)
        $listen = (@($result | Where-Object { $_ -match '^LISTEN=' }) -replace '^LISTEN=', '')
        $http = (@($result | Where-Object { $_ -match '^HTTP=' }) -replace '^HTTP=', '')
        $listenText = if ($listen -eq 'yes') { '端口监听正常' } else { '端口未监听' }
        $httpText = if ($http -eq '204') { 'HTTP 204' } else { "HTTP $http" }
        $w.LastTest = @{ text = "$listenText · $httpText"; time = (Get-Date).ToString('HH:mm:ss') }
    } catch {
        $w.LastTest = @{ text = "自检失败: $($_.Exception.Message)"; time = (Get-Date).ToString('HH:mm:ss') }
    }
}

function Find-Worker([string] $Id) {
    foreach ($w in $script:Workers) { if ($w.Id -eq $Id) { return $w } }
    return $null
}

function Test-ProfileConflict([string] $Alias, [int] $LocalPort, [int] $RemotePort, [string] $ExcludeId) {
    if (-not $Alias) { return '请选择 SSH 主机。' }
    if ($LocalPort -lt 1 -or $LocalPort -gt 65535 -or $RemotePort -lt 1 -or $RemotePort -gt 65535) { return '端口必须是 1-65535。' }
    if ($LocalPort -eq $script:ActualPanelPort -or $RemotePort -eq $script:ActualPanelPort) { return "端口不能和面板端口 $($script:ActualPanelPort) 相同。" }
    $ep = Get-AliasEndpoint $Alias
    if (-not $ep.Host) { return "无法解析 SSH 别名 $Alias（检查 ~/.ssh/config）。" }
    foreach ($w in $script:Workers) {
        if ($w.Id -eq $ExcludeId) { continue }
        if ($w.RemotePort -eq $RemotePort) {
            $ep2 = Get-AliasEndpoint $w.Alias
            if ($ep2.Host -eq $ep.Host -and $ep2.Port -eq $ep.Port) {
                return ("服务器端口 {0} 已被 {1} 占用（同一台服务器 {2}:{3}）。" -f $RemotePort, $w.Alias, $ep.Host, $ep.Port)
            }
        }
    }
    return ''
}

function Invoke-KeepAwake([bool] $On) {
    try {
        if (-not ('NativeMethods.Power' -as [type])) {
            Add-Type -Namespace NativeMethods -Name Power -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
        }
        [void][NativeMethods.Power]::SetThreadExecutionState($(if ($On) { [uint32]0x80000001 } else { [uint32]0x80000000 }))
    } catch { }
}

function Send-HttpResponse($client, [string] $ContentType, [string] $Body, [int] $Status = 200) {
    $reason = 'OK'
    if ($Status -eq 400) { $reason = 'Bad Request' }
    if ($Status -eq 403) { $reason = 'Forbidden' }
    if ($Status -eq 404) { $reason = 'Not Found' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $head = "HTTP/1.1 $Status $reason`r`nContent-Type: $ContentType; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`nCache-Control: no-store`r`nX-Frame-Options: DENY`r`nX-Content-Type-Options: nosniff`r`nReferrer-Policy: no-referrer`r`nContent-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'`r`n`r`n"
    $stream = $client.GetStream()
    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($headBytes, 0, $headBytes.Length)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

function Get-RequestHeaders([string] $raw) {
    $headers = @{}
    $lines = $raw -split "`r`n"
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if (-not $line) { break }
        $idx = $line.IndexOf(':')
        if ($idx -gt 0) { $headers[$line.Substring(0, $idx).Trim().ToLowerInvariant()] = $line.Substring($idx + 1).Trim() }
    }
    return $headers
}

function Read-HttpRequest($client) {
    $stream = $client.GetStream()
    $client.ReceiveTimeout = 3000
    $buffer = New-Object byte[] 8192
    $sb = New-Object System.Text.StringBuilder
    $total = 0
    while ($total -lt 8192) {
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { break }
        [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($buffer, 0, $read))
        $total += $read
        if ($sb.ToString().Contains("`r`n`r`n")) { break }
    }
    return $sb.ToString()
}

function Get-StatusObject {
    $profiles = @()
    foreach ($w in $script:Workers) { $profiles += Get-WorkerStatus $w }
    $warnings = @()
    if ($script:PanelPortConflict) { $warnings += $script:PanelPortConflict.message }
    return [ordered]@{
        ok = $true
        panelPort = $script:ActualPanelPort
        panelPid = $PID
        autoStart = $true
        profiles = @($profiles)
        events = @($script:Events)
        globalWarnings = @($warnings)
    }
}

function Invoke-ProfileAction([string] $Path, [string] $Query) {
    $q = @{}
    if ($Query) { foreach ($pair in ($Query -split '&')) { if ($pair -match '^([^=]+)=(.*)$') { $q[[uri]::UnescapeDataString($Matches[1])] = [uri]::UnescapeDataString($Matches[2]) } } }

    switch ($Path) {
        '/api/profile/add' {
            $alias = [string] $q['alias']
            $local = 0; $remote = 0
            [void][int]::TryParse([string] $q['localPort'], [ref] $local)
            [void][int]::TryParse([string] $q['remotePort'], [ref] $remote)
            $err = Test-ProfileConflict -Alias $alias -LocalPort $local -RemotePort $remote -ExcludeId ''
            if ($err) { return @{ ok = $false; error = $err } }
            $p = @{ id = ('p' + [guid]::NewGuid().ToString('N').Substring(0, 6)); alias = $alias; localPort = $local; remotePort = $remote; desired = 'running' }
            $w = New-Worker $p
            $w.NextAttempt = Get-Date
            $script:Workers += $w
            Save-Profiles
            Add-Event ("新增 {0}: 127.0.0.1:{1} → 127.0.0.1:{2}" -f $alias, $local, $remote)
            return @{ ok = $true; id = $w.Id }
        }
        '/api/profile/update' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '配置不存在' } }
            $alias = [string] $q['alias']
            $local = 0; $remote = 0
            [void][int]::TryParse([string] $q['localPort'], [ref] $local)
            [void][int]::TryParse([string] $q['remotePort'], [ref] $remote)
            $err = Test-ProfileConflict -Alias $alias -LocalPort $local -RemotePort $remote -ExcludeId $w.Id
            if ($err) { return @{ ok = $false; error = $err } }
            $wasRunning = ($w.Desired -eq 'running')
            if ($wasRunning) { Stop-Worker $w '端口/主机已修改，正在重启…' }
            $w.Alias = $alias
            $w.LocalPort = $local
            $w.RemotePort = $remote
            $w.RemoteState = $null
            $w.LastTest = $null
            $w.LastEvent = '配置已更新'
            if ($wasRunning) { $w.Desired = 'running'; $w.NextAttempt = (Get-Date).AddSeconds(1) }
            Save-Profiles
            Add-Event ("更新 {0}: 127.0.0.1:{1} → 127.0.0.1:{2}" -f $alias, $local, $remote)
            return @{ ok = $true }
        }
        '/api/profile/delete' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '配置不存在' } }
            Stop-Worker $w '已删除'
            $script:Workers = @($script:Workers | Where-Object { $_.Id -ne $w.Id })
            Save-Profiles
            Add-Event ("删除 {0}" -f $w.Alias)
            return @{ ok = $true }
        }
        '/api/profile/start' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '配置不存在' } }
            $w.Desired = 'running'
            $w.Failures = 0
            $w.NextAttempt = Get-Date
            Save-Profiles
            return @{ ok = $true }
        }
        '/api/profile/stop' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '配置不存在' } }
            $w.Desired = 'stopped'
            Stop-Worker $w '已停止'
            Save-Profiles
            return @{ ok = $true }
        }
        '/api/profile/restart' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '配置不存在' } }
            $w.Desired = 'running'
            Stop-Worker $w '正在重启…'
            $w.Failures = 0
            $w.NextAttempt = (Get-Date).AddSeconds(1)
            Save-Profiles
            return @{ ok = $true }
        }
        '/api/profile/test' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '配置不存在' } }
            Update-RemoteState $w
            Invoke-SelfTest $w
            return @{ ok = $true; lastTest = $w.LastTest }
        }
        '/api/startall' {
            foreach ($w in $script:Workers) { $w.Desired = 'running'; $w.Failures = 0; $w.NextAttempt = Get-Date }
            Save-Profiles
            return @{ ok = $true }
        }
        '/api/stopall' {
            foreach ($w in $script:Workers) { $w.Desired = 'stopped'; Stop-Worker $w '已停止' }
            Save-Profiles
            return @{ ok = $true }
        }
        default { return @{ ok = $false; error = 'unknown action' } }
    }
}

function Handle-Client($client) {
    $raw = Read-HttpRequest -client $client
    if (-not $raw) { return }
    $first = ($raw -split "`r`n")[0]
    $parts = $first -split ' '
    $method = 'GET'
    $path = '/'
    $query = ''
    if ($parts.Count -ge 2) {
        $method = $parts[0].ToUpper()
        $qi = $parts[1].IndexOf('?')
        if ($qi -ge 0) { $path = $parts[1].Substring(0, $qi); $query = $parts[1].Substring($qi + 1) }
        else { $path = $parts[1] }
    }

    $headers = Get-RequestHeaders -raw $raw
    $hostHeader = ''
    if ($headers.ContainsKey('host')) { $hostHeader = [string] $headers['host'] }
    $allowedHosts = @(("127.0.0.1:{0}" -f $script:ActualPanelPort), ("localhost:{0}" -f $script:ActualPanelPort))
    if ($hostHeader -and ($allowedHosts -notcontains $hostHeader)) {
        Send-HttpResponse -client $client -ContentType 'text/plain' -Body 'forbidden' -Status 403
        return
    }
    if (($path -like '/api/*') -and $headers['x-tunnel-token'] -ne $script:PanelToken) {
        Send-HttpResponse -client $client -ContentType 'application/json' -Body '{"ok":false,"error":"forbidden"}' -Status 403
        return
    }

    if ($path -eq '/') {
        Send-HttpResponse -client $client -ContentType 'text/html' -Body ($panelHtml.Replace('__TOKEN__', $script:PanelToken))
        return
    }
    if ($path -eq '/api/status') {
        Send-HttpResponse -client $client -ContentType 'application/json' -Body ((Get-StatusObject) | ConvertTo-Json -Depth 6 -Compress)
        return
    }
    if ($path -eq '/api/aliases') {
        Send-HttpResponse -client $client -ContentType 'application/json' -Body (@{ ok = $true; aliases = @(Get-SshAliases) } | ConvertTo-Json -Depth 3 -Compress)
        return
    }
    if ($path -like '/api/profile/*' -or $path -eq '/api/startall' -or $path -eq '/api/stopall') {
        if ($method -ne 'POST') {
            Send-HttpResponse -client $client -ContentType 'application/json' -Body '{"ok":false,"error":"method not allowed"}' -Status 400
            return
        }
        $result = Invoke-ProfileAction -Path $path -Query $query
        if ($path -eq '/api/profile/test' -and $result.ok) {
            Send-HttpResponse -client $client -ContentType 'application/json' -Body ($result | ConvertTo-Json -Depth 4 -Compress)
        } else {
            Send-HttpResponse -client $client -ContentType 'application/json' -Body ($result | ConvertTo-Json -Depth 4 -Compress)
        }
        return
    }
    if ($path -eq '/api/quit') {
        $script:Quit = $true
        Send-HttpResponse -client $client -ContentType 'application/json' -Body '{"ok":true}'
        return
    }
    Send-HttpResponse -client $client -ContentType 'application/json' -Body '{"ok":false,"error":"not found"}' -Status 404
}

function Start-DaemonLoop {
    $mutex = New-Object System.Threading.Mutex($false, ('Local\CadV1TunnelPanel-{0}' -f $PanelPort))
    $owned = $false
    try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-PanelLog 'another panel instance is already running'; return }

    Ensure-AppDir
    $script:Ssh = Resolve-Ssh
    $script:Workers = @(Load-Profiles)
    if (-not (Test-Path -LiteralPath $ProfilesFile)) { Save-Profiles }
    $script:PanelToken = [guid]::NewGuid().ToString('N')
    Write-PanelLog ("panel start (pid={0}, port={1}, profiles={2})" -f $PID, $PanelPort, $script:Workers.Count)

    $listener = $null
    foreach ($candidatePort in @($PanelPort, 0)) {
        try {
            $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $candidatePort)
            $listener.Start()
            break
        } catch {
            Write-PanelLog ("cannot bind panel port {0}: {1}" -f $candidatePort, $_.Exception.Message)
            $listener = $null
        }
    }
    if (-not $listener) { Write-PanelLog 'no panel port available'; return }
    $script:ActualPanelPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    try { Set-Content -LiteralPath $PortFile -Value $script:ActualPanelPort -Encoding ASCII } catch { }
    Write-PanelLog ("panel listening on 127.0.0.1:{0}" -f $script:ActualPanelPort)

    if ($script:ActualPanelPort -ne $PanelPort) {
        $holderPid = $null
        $holderName = ''
        try {
            $conn = Get-NetTCPConnection -LocalPort $PanelPort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($conn) {
                $holderPid = [int] $conn.OwningProcess
                $proc = Get-Process -Id $holderPid -ErrorAction SilentlyContinue
                if ($proc) { $holderName = $proc.ProcessName } else { $holderName = '进程已不存在（僵尸监听）' }
            }
        } catch { }
        $detail = if ($holderName) { "PID $holderPid（$holderName）" } else { '未知' }
        $script:PanelPortConflict = @{ port = $PanelPort; pid = $holderPid; message = ("面板端口 {0} 被占用，已自动改用 {1}。占用者：{2}" -f $PanelPort, $script:ActualPanelPort, $detail) }
        Write-PanelLog $script:PanelPortConflict.message
    }

    foreach ($w in $script:Workers) {
        if ($w.Desired -eq 'running') { $w.NextAttempt = Get-Date }
    }

    $lastKeepAwake = [DateTime]::MinValue
    $lastRotate = [DateTime]::MinValue
    try {
        while (-not $script:Quit) {
            try {
                while ($listener.Pending()) {
                    $client = $listener.AcceptTcpClient()
                    try { Handle-Client -client $client } catch { } finally { $client.Close() }
                }
                foreach ($w in @($script:Workers)) { Update-Worker $w }
                if (((Get-Date) - $lastRotate).TotalSeconds -ge 30) { Rotate-Logs; $lastRotate = Get-Date }
                $anyRunning = @($script:Workers | Where-Object { $_.Desired -eq 'running' }).Count -gt 0
                if ($anyRunning -and ((Get-Date) - $lastKeepAwake).TotalSeconds -ge 30) { Invoke-KeepAwake -On $true; $lastKeepAwake = Get-Date }
                elseif (-not $anyRunning) { Invoke-KeepAwake -On $false }
                Start-Sleep -Milliseconds 150
            } catch {
                Write-PanelLog "loop error: $($_.Exception.Message)"
                Start-Sleep -Seconds 1
            }
        }
    } finally {
        try { $listener.Stop() } catch { }
        foreach ($w in $script:Workers) { Stop-Worker $w '面板退出，隧道已停止' }
        Write-PanelLog 'panel exit'
    }
}

function Get-PanelPortFromFile {
    if (Test-Path -LiteralPath $PortFile) {
        try { return [int]((Get-Content -LiteralPath $PortFile -Raw).Trim()) } catch { }
    }
    return $PanelPort
}

function Get-PanelTokenFor([int] $Port) {
    try {
        $page = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/" -f $Port) -TimeoutSec 3
        if ($page.Content -match 'TOKEN="([0-9a-f]{32})"') { return $Matches[1] }
    } catch { }
    return ''
}

function Resolve-PanelEndpoint {
    $candidates = @()
    if (Test-Path -LiteralPath $PortFile) {
        try { $candidates += [int]((Get-Content -LiteralPath $PortFile -Raw).Trim()) } catch { }
    }
    if ($PanelPort -gt 0) { $candidates += $PanelPort }
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if ($candidate -le 0) { continue }
        try {
            $page = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/" -f $candidate) -TimeoutSec 3
            $token = ''
            if ($page.Content -match 'TOKEN="([0-9a-f]{32})"') { $token = $Matches[1] }
            $resp = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/api/status" -f $candidate) -Headers @{ 'X-Tunnel-Token' = $token } -TimeoutSec 3
            return [pscustomobject]@{ Port = $candidate; Token = $token; Status = ($resp.Content | ConvertFrom-Json) }
        } catch { }
    }
    return $null
}

function Invoke-PanelPost([string] $Path) {
    $found = Resolve-PanelEndpoint
    if (-not $found) { throw '面板未运行。' }
    $resp = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}{1}" -f $found.Port, $Path) -Method Post -Headers @{ 'X-Tunnel-Token' = $found.Token } -TimeoutSec 40
    return ($resp.Content | ConvertFrom-Json)
}

function Start-Daemon {
    if (Resolve-PanelEndpoint) { return $true }
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action Run -PanelPort {1}' -f $script:ScriptPath, $PanelPort
    if ($SshExecutable) { $argLine += ' -SshExecutable "{0}"' -f $SshExecutable }
    Start-Process -FilePath $exe -ArgumentList $argLine -WindowStyle Hidden
    for ($i = 0; $i -lt 48; $i++) { Start-Sleep -Milliseconds 250; if (Resolve-PanelEndpoint) { return $true } }
    return $false
}

function Install-Panel {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw '安装需要管理员权限。' }

    Ensure-AppDir
    $target = Join-Path $AppDir 'tunnel-control.ps1'
    if ($PSCommandPath -ne $target) { Copy-Item -LiteralPath $PSCommandPath -Destination $target -Force }
    Unblock-File -LiteralPath $target -ErrorAction SilentlyContinue

    $appTarget = Join-Path $AppDir 'tunnel-app.ps1'
    $appSource = Join-Path (Split-Path -Parent $PSCommandPath) 'tunnel-app.ps1'
    if ((Test-Path -LiteralPath $appSource) -and ($appSource -ne $appTarget)) { Copy-Item -LiteralPath $appSource -Destination $appTarget -Force }
    Unblock-File -LiteralPath $appTarget -ErrorAction SilentlyContinue

    $legacy = Get-ScheduledTask -TaskName $LegacyTask -TaskPath '\' -ErrorAction SilentlyContinue
    if ($LegacyTask -and $legacy) {
        if ($legacy.State -eq 'Running') { Stop-ScheduledTask -TaskName $LegacyTask -TaskPath '\' -ErrorAction SilentlyContinue }
        Unregister-ScheduledTask -TaskName $LegacyTask -TaskPath '\' -Confirm:$false
    }

    $ssh = Resolve-Ssh
    $windowsUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

    $launcher = Join-Path $AppDir 'run-hidden.vbs'
    $vbs = 'Set shell = CreateObject("WScript.Shell")' + "`r`n" +
        ('code = shell.Run("powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{0}"" -Action Run -PanelPort {1} -SshExecutable ""{2}""", 0, True)' -f $target, $PanelPort, $ssh) + "`r`n" +
        'WScript.Quit code' + "`r`n"
    Set-Content -LiteralPath $launcher -Value $vbs -Encoding ASCII

    $appLauncher = Join-Path $AppDir 'run-app.vbs'
    $vbsApp = 'Set shell = CreateObject("WScript.Shell")' + "`r`n" +
        ('shell.Run "powershell.exe -Sta -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{0}""", 0, False' -f $appTarget) + "`r`n"
    Set-Content -LiteralPath $appLauncher -Value $vbsApp -Encoding ASCII

    $icoPath = Join-Path $AppDir 'app.ico'
    try {
        Add-Type -AssemblyName System.Drawing
        $bmp = New-Object System.Drawing.Bitmap 32, 32
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Black)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2)
        $g.DrawEllipse($pen, 8, 8, 16, 16)
        $g.DrawLine($pen, 16, 3, 16, 9)
        $g.Dispose()
        $icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
        $fs = [System.IO.File]::Create($icoPath)
        $icon.Save($fs)
        $fs.Close()
        $bmp.Dispose()
    } catch { }

    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue }
        Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
    }
    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') -Argument ('//nologo "{0}"' -f $launcher)
    $triggers = @((New-ScheduledTaskTrigger -AtLogOn -User $windowsUser), (New-ScheduledTaskTrigger -AtStartup))
    $principal = New-ScheduledTaskPrincipal -UserId $windowsUser -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action -Trigger $triggers -Principal $principal -Settings $settings `
        -Description 'CAD-V1 多 SSH 隧道管理器（桌面应用）' | Out-Null

    $shell = New-Object -ComObject WScript.Shell
    $desktop = [Environment]::GetFolderPath('Desktop')
    foreach ($oldName in @('隧道面板.lnk', '启动隧道.lnk', '停止隧道.lnk', '隧道.lnk')) {
        $oldPath = Join-Path $desktop $oldName
        if (Test-Path -LiteralPath $oldPath) { Remove-Item -LiteralPath $oldPath -Force }
    }
    $lnk = $shell.CreateShortcut((Join-Path $desktop '隧道.lnk'))
    $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $lnk.Arguments = ('//nologo "{0}"' -f $appLauncher)
    $lnk.WorkingDirectory = $AppDir
    if (Test-Path -LiteralPath $icoPath) { $lnk.IconLocation = "$icoPath,0" }
    $lnk.Description = 'CAD-V1 隧道'
    $lnk.Save()

    $running = Resolve-PanelEndpoint
    if ($running) {
        try { Invoke-PanelPost '/api/quit' | Out-Null } catch { }
        Start-Sleep -Milliseconds 800
    }
    Start-ScheduledTask -TaskName $TaskName -TaskPath '\'
    $found = $null
    for ($i = 0; $i -lt 60; $i++) { Start-Sleep -Milliseconds 250; $found = Resolve-PanelEndpoint; if ($found) { break } }
    if (-not $found) { throw '面板已安装，但没能启动。' }

    Write-Output '安装完成。'
    Write-Output ("网页面板（内部）: http://127.0.0.1:{0}/" -f $found.Port)
    Write-Output '桌面快捷方式: 隧道（桌面应用）'
    Write-Output ("当前配置: {0} 个" -f @($found.Status.profiles).Count)
}

if ($Action -eq 'Run') { Start-DaemonLoop; return }

try { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy } catch { }

switch ($Action) {
    'Start' {
        if (-not (Start-Daemon)) { throw '面板启动失败。' }
        $r = Invoke-PanelPost '/api/startall'
        if (-not $r.ok) { throw $r.error }
        Write-Output '已启动全部隧道。'
    }
    'Stop' {
        $found = Resolve-PanelEndpoint
        if ($found) {
            $r = Invoke-PanelPost '/api/stopall'
            if (-not $r.ok) { throw $r.error }
            Write-Output '已停止全部隧道。'
        } else { Write-Output '面板未运行。' }
    }
    'Status' {
        $found = Resolve-PanelEndpoint
        if (-not $found) { Write-Output '面板未运行。'; break }
        foreach ($p in @($found.Status.profiles)) {
            Write-Output ("[{0}] {1}  本机 {2} → 服务器 {3}  {4}" -f $p.state, $p.alias, $p.localPort, $p.remotePort, $p.lastEvent)
        }
    }
    'Open' {
        if (-not (Start-Daemon)) { throw '面板启动失败。' }
        $appLauncher = Join-Path $AppDir 'run-app.vbs'
        if (Test-Path -LiteralPath $appLauncher) {
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('//nologo "{0}"' -f $appLauncher) -WindowStyle Hidden
        }
    }
    'Install' { Install-Panel }
    'Uninstall' {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $isAdmin = (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $isAdmin) { throw '卸载需要管理员权限。' }
        $t = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
        if ($t) {
            if ($t.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue }
            Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
        }
        $found = Resolve-PanelEndpoint
        if ($found) { try { Invoke-PanelPost '/api/quit' | Out-Null } catch { } }
        $shell = New-Object -ComObject WScript.Shell
        $desktop = [Environment]::GetFolderPath('Desktop')
        foreach ($n in @('隧道.lnk', '隧道面板.lnk', '启动隧道.lnk', '停止隧道.lnk')) {
            $p = Join-Path $desktop $n
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
        }
        Write-Output '已卸载计划任务和桌面快捷方式。'
    }
}
