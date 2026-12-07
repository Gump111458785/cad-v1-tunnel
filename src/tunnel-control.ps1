#requires -Version 5.1
<#
    CAD-V1 隧道管理器 · 守护进程与命令行
    - 每个隧道是一个 profile：SSH 别名 + 本机端口 + 服务器端口
    - 多个 profile 可同时运行，各自独立 ssh 进程、日志与状态
    - 同一台服务器上不允许两个 profile 使用同一个服务器端口；本机端口可共享
    - 只监听 127.0.0.1，仅供桌面应用「隧道」调用；访问令牌保存在用户目录的 panel.token 中

    用法：
      tunnel-control.ps1 -Action Install        安装（无需管理员）
      tunnel-control.ps1 -Action Uninstall [-Purge]
      tunnel-control.ps1 -Action Start|Stop|Restart|Status|Open
#>
[CmdletBinding()]
param(
    [ValidateSet('Run', 'Start', 'Stop', 'Restart', 'Status', 'Open', 'Install', 'Uninstall')]
    [string] $Action = 'Status',

    [ValidateRange(1024, 65535)]
    [int] $PanelPort = 17890,

    [string] $SshExecutable,

    [switch] $Purge
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$AppVersion = '1.1.0'
$AppDir = if ($env:CADV1_TUNNEL_DIR) { $env:CADV1_TUNNEL_DIR } else { Join-Path $env:LOCALAPPDATA 'CadV1Tunnel' }
$ProfilesFile = Join-Path $AppDir 'profiles.json'
$LegacyState = Join-Path $AppDir 'state.json'
$PanelLog = Join-Path $AppDir 'panel.log'
$PortFile = Join-Path $AppDir 'panel.port'
$TokenFile = Join-Path $AppDir 'panel.token'
$PidFile = Join-Path $AppDir 'ssh-pids.txt'
$TaskName = 'CadV1-Tunnel-Panel'
$ShortcutName = '隧道.lnk'
$OldShortcutNames = @('隧道面板.lnk', '启动隧道.lnk', '停止隧道.lnk')

$script:ScriptPath = $PSCommandPath
$script:PanelToken = ''
$script:ActualPanelPort = $PanelPort
$script:PanelPortConflict = $null
$script:Workers = @()
$script:Events = New-Object System.Collections.ArrayList
$script:Quit = $false
$script:Ssh = $null
$script:Clock = [System.Diagnostics.Stopwatch]::StartNew()
$script:EndpointCache = @{}
$script:LocalProbes = @{}
$script:CanQueryTcp = $false
$script:KeepAwakeOn = $null
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# SSH 别名只允许常见安全字符：不能以 - 开头，不能含空格/引号，避免被当成 ssh 选项或拆成多个参数
$AliasPattern = '^[A-Za-z0-9_][A-Za-z0-9._@+:-]{0,127}$'

# ---------------------------------------------------------------------------------------------
# 远程辅助脚本（POSIX sh，不依赖 bash）。MODE：
#   inspect  只识别服务器端口的占用者
#   clean    识别后，只有确认是「本机遗留的同用户 sshd 隧道会话」才结束它
#   probe    识别 + 检查监听 + 通过隧道做一次联网测试
# 判定为 OURS 必须同时满足：sshd 进程、无终端（stdin=/dev/null）、父进程是 sshd、
# 进程属于当前登录用户、该会话对端 IPv4 与本次检查连接的来源 IP 一致。任何一项无法确认都不清理。
# ---------------------------------------------------------------------------------------------
# __TARGET_USER__：通过 root 别名清理普通用户残留会话时填入原隧道用户名；
# 为空时以当前登录用户为准。无论哪种方式，inspect() 都要求 user == 该用户名才允许清理。
$remoteScript = @'
set -u
port=__PORT__
mode=__MODE__
target_user='__TARGET_USER__'
STATE=UNKNOWN
pid=''
user=''
cmd=''
peer=''
client=''
sport=''
result=''
if [ -n "$target_user" ]; then
  me=$target_user
else
  me=$(id -un 2>/dev/null || echo '?')
fi
hexport=$(printf '%04X' "$port")

conn=${SSH_CONNECTION:-}
if [ -n "$conn" ]; then
  set -- $conn
  client=${1:-}
  if [ -n "${4:-}" ]; then sport=$(printf '%04X' "$4"); fi
fi
client=${client#::ffff:}
client=${client#::FFFF:}

listen_inode() {
  awk -v p=":$hexport" '$4 == "0A" && substr($2, length($2) - 4) == p { print $10; exit }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

find_owner() {
  ino=$1
  hit=''
  if find /proc/self/fd -maxdepth 1 -lname 'x' >/dev/null 2>&1; then
    hit=$(find /proc/[0-9]*/fd -maxdepth 1 -lname "socket:\[$ino\]" 2>/dev/null | head -n 1)
  else
    for d in /proc/[0-9]*; do
      for f in "$d"/fd/*; do
        if [ "$(readlink "$f" 2>/dev/null)" = "socket:[$ino]" ]; then hit=$f; break 2; fi
      done
    done
  fi
  [ -n "$hit" ] || return 1
  hit=${hit#/proc/}
  echo "${hit%%/*}"
}

hex2ip() {
  h=$1
  if [ ${#h} -eq 32 ]; then
    case $h in
      0000000000000000FFFF0000*) h=$(printf '%s' "$h" | cut -c25-32) ;;
      *) printf 'v6:%s' "$h"; return 0 ;;
    esac
  fi
  if [ ${#h} -ne 8 ]; then printf '?'; return 0; fi
  printf '%d.%d.%d.%d' "0x$(printf '%s' "$h" | cut -c7-8)" "0x$(printf '%s' "$h" | cut -c5-6)" "0x$(printf '%s' "$h" | cut -c3-4)" "0x$(printf '%s' "$h" | cut -c1-2)"
}

peer_of() {
  want=$1
  target=$2
  for f in /proc/"$target"/fd/*; do
    l=$(readlink "$f" 2>/dev/null) || continue
    case $l in socket:*) ;; *) continue ;; esac
    ino=$(printf '%s' "$l" | tr -cd '0-9')
    ph=$(awk -v i="$ino" -v sp="$want" '$4 == "01" && $10 == i && (sp == "" || substr($2, length($2) - 4) == ":" sp) { print $3; exit }' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
    if [ -n "$ph" ]; then echo "${ph%:*}"; return 0; fi
  done
  return 1
}

inspect() {
  ino=$(listen_inode)
  if [ -z "$ino" ]; then STATE=FREE; return 0; fi
  pid=$(find_owner "$ino") || pid=''
  if [ -z "$pid" ]; then STATE=NO_OWNER; return 0; fi
  cmd=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline")
  user=$(stat -c %U "/proc/$pid" 2>/dev/null)
  ppid=$(awk '/^PPid:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)
  pcmd=$(tr '\0' ' ' 2>/dev/null < "/proc/${ppid:-0}/cmdline")
  stdin=$(readlink "/proc/$pid/fd/0" 2>/dev/null)
  case $cmd in sshd*) ;; *) STATE=FOREIGN; return 0 ;; esac
  if [ "$stdin" != /dev/null ]; then STATE=FOREIGN; return 0; fi
  case $pcmd in sshd*) ;; *) STATE=FOREIGN; return 0 ;; esac
  if [ "$user" != "$me" ]; then STATE=OTHER_USER; return 0; fi
  ph=$(peer_of "$sport" "$pid") || ph=''
  if [ -z "$ph" ]; then ph=$(peer_of '' "$pid") || ph=''; fi
  if [ -n "$ph" ]; then peer=$(hex2ip "$ph"); fi
  if [ -z "$peer" ] || [ -z "$client" ]; then STATE=UNVERIFIED; return 0; fi
  case "$peer$client" in *:*|*'?'*) STATE=UNVERIFIED; return 0 ;; esac
  if [ "$peer" != "$client" ]; then STATE=OTHER_CLIENT; return 0; fi
  STATE=OURS
}

inspect

if [ "$mode" = clean ] && [ "$STATE" = OURS ]; then
  if kill -TERM "$pid" 2>/dev/null; then
    i=0
    while [ "$i" -lt 20 ] && kill -0 "$pid" 2>/dev/null; do
      sleep 0.1 2>/dev/null || sleep 1
      i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null; fi
    sleep 1
    if [ -n "$(listen_inode)" ]; then result=STILL_LISTENING; else result=KILLED; fi
  else
    result=KILL_FAILED
  fi
fi

echo "STATE=$STATE"
echo "PID=$pid"
echo "USER=$user"
echo "ME=$me"
echo "CMD=$cmd"
echo "PEER=$peer"
echo "CLIENT=$client"
if [ -n "$result" ]; then echo "RESULT=$result"; fi

if [ "$mode" = probe ]; then
  if [ -n "$(listen_inode)" ]; then echo "LISTEN=yes"; else echo "LISTEN=no"; fi
  url=https://www.gstatic.com/generate_204
  if command -v curl >/dev/null 2>&1; then
    r=$(curl -sS -m 12 -x "http://127.0.0.1:$port" -o /dev/null -w '%{http_code} %{time_total}' "$url" 2>/dev/null) || true
    echo "TOOL=curl"
    echo "HTTP=${r%% *}"
    case $r in *' '*) echo "TIME=${r#* }" ;; esac
  elif command -v wget >/dev/null 2>&1; then
    echo "TOOL=wget"
    if http_proxy="http://127.0.0.1:$port" https_proxy="http://127.0.0.1:$port" wget -q -T 12 -O /dev/null "$url" >/dev/null 2>&1; then
      echo "HTTP=204"
    else
      echo "HTTP=000"
    fi
  else
    echo "TOOL=none"
  fi
fi
echo "END=1"
'@

# 桌面应用通过 panel.token 文件拿令牌，网页不再下发任何敏感信息
$panelHtml = @'
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>CAD-V1 隧道</title></head>
<body style="background:#0b0b0c;color:#f2f2f3;font-family:Segoe UI,Microsoft YaHei UI,sans-serif;padding:24px">
<p>CAD-V1 隧道守护进程正在运行。请使用桌面应用「隧道」管理。</p>
</body></html>
'@

# =============================================================================================
# 通用工具
# =============================================================================================

function Get-Mono { return $script:Clock.Elapsed.TotalSeconds }

function Ensure-AppDir {
    if (-not (Test-Path -LiteralPath $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
}

function Write-PanelLog([string] $Message) {
    try {
        Ensure-AppDir
        [System.IO.File]::AppendAllText($PanelLog, (('{0:yyyy-MM-dd HH:mm:ss.fff} {1}' -f (Get-Date), $Message) + "`r`n"), $script:Utf8NoBom)
    } catch { }
}

function Add-Event([string] $Message) {
    try {
        [void]$script:Events.Add(('{0:HH:mm:ss}  {1}' -f (Get-Date), $Message))
        while ($script:Events.Count -gt 120) { $script:Events.RemoveAt(0) }
    } catch { }
}

function Write-TextAtomic([string] $Path, [string] $Text) {
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $Text, $script:Utf8NoBom)
    try {
        if (Test-Path -LiteralPath $Path) {
            [System.IO.File]::Replace($tmp, $Path, ($Path + '.bak'))
        } else {
            [System.IO.File]::Move($tmp, $Path)
        }
    } catch {
        # 目标文件被其他程序（如杀毒软件）短暂占用时退回直接写入
        [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ProcAlive($Proc) {
    if (-not $Proc) { return $false }
    try { return (-not $Proc.HasExited) } catch { return $false }
}

function Resolve-Ssh {
    if ($SshExecutable) { return (Resolve-Path -LiteralPath $SshExecutable).ProviderPath }
    $sys = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
    $cmd = Get-Command ssh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    if (Test-Path -LiteralPath $sys) { return $sys }
    throw '找不到 ssh.exe：请在「设置 → 应用 → 可选功能」中安装 OpenSSH 客户端。'
}

function Invoke-Native([string] $Exe, [string[]] $Arguments) {
    # PowerShell 5.1 在 ErrorActionPreference=Stop 时，原生命令的 stderr 会被当成终止性错误，这里临时放宽
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        return @(& $Exe @Arguments 2>$null | ForEach-Object { [string] $_ })
    } catch {
        return @()
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Get-LogTail([string] $Path, [int] $Count, [int] $MaxBytes = 65536) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        $start = [math]::Max([long]0, $stream.Length - $MaxBytes)
        [void]$stream.Seek($start, [System.IO.SeekOrigin]::Begin)
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $stream = $null
        $lines = @($text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
        if ($start -gt 0 -and $lines.Count -gt 1) { $lines = @($lines | Select-Object -Skip 1) }
        return @($lines | Select-Object -Last $Count)
    } catch {
        return @()
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Read-AllShared([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $stream = $null
        return $text
    } catch {
        return ''
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Rotate-Logs {
    foreach ($f in @(Get-ChildItem -LiteralPath $AppDir -Filter '*.log' -ErrorAction SilentlyContinue)) {
        try {
            if ($f.Length -ge 512KB) { Move-Item -LiteralPath $f.FullName -Destination ($f.FullName + '.old') -Force }
        } catch { }
    }
}

# =============================================================================================
# SSH 配置
# =============================================================================================

function Read-SshConfigHosts([string] $Path, [int] $Depth, $Acc, [string] $BaseDir) {
    if ($Depth -gt 4 -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    foreach ($line in @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        $t = ([string] $line).Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        if ($t -match '^Host(?:\s+|\s*=\s*)(.+)$') {
            foreach ($a in ($Matches[1] -split '\s+')) {
                $a = $a.Trim('"')
                if ($a -and $a -notmatch '[*?!]' -and $a -match $AliasPattern) { [void]$Acc.Add($a) }
            }
        } elseif ($t -match '^Include(?:\s+|\s*=\s*)(.+)$') {
            foreach ($pat in ($Matches[1] -split '\s+')) {
                try {
                    $p = $pat.Trim('"')
                    if (-not $p -or $p -eq '~') { continue }
                    if ($p.StartsWith('~')) { $p = $env:USERPROFILE + '\' + $p.Substring(1).TrimStart('/', '\') }
                    elseif (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $BaseDir $p }
                    foreach ($f in @(Get-ChildItem -Path $p -File -ErrorAction SilentlyContinue)) {
                        Read-SshConfigHosts -Path $f.FullName -Depth ($Depth + 1) -Acc $Acc -BaseDir $BaseDir
                    }
                } catch { }
            }
        }
    }
}

function Get-SshAliases {
    $acc = New-Object System.Collections.ArrayList
    try { Read-SshConfigHosts -Path (Join-Path $env:USERPROFILE '.ssh\config') -Depth 0 -Acc $acc -BaseDir (Join-Path $env:USERPROFILE '.ssh') } catch { }
    if ($env:ProgramData) {
        $sys = Join-Path $env:ProgramData 'ssh'
        try { Read-SshConfigHosts -Path (Join-Path $sys 'ssh_config') -Depth 0 -Acc $acc -BaseDir $sys } catch { }
    }
    return @($acc | Select-Object -Unique | Sort-Object)
}

function Get-AliasEndpoint([string] $Alias, [switch] $Fresh) {
    $now = Get-Mono
    $cached = $script:EndpointCache[$Alias]
    if (-not $Fresh -and $cached -and ($now - $cached.At) -lt 120) { return $cached }
    $ep = @{ Host = ''; Port = ''; User = ''; At = $now }
    if ($Alias -match $AliasPattern -and $script:Ssh) {
        foreach ($line in (Invoke-Native $script:Ssh @('-G', $Alias))) {
            if ($line -match '^hostname\s+(.+)$') { $ep.Host = $Matches[1].Trim() }
            elseif ($line -match '^port\s+(.+)$') { $ep.Port = $Matches[1].Trim() }
            elseif ($line -match '^user\s+(.+)$') { $ep.User = $Matches[1].Trim() }
        }
    }
    $script:EndpointCache[$Alias] = $ep
    return $ep
}

function Format-Endpoint($Ep) {
    if (-not $Ep -or -not $Ep.Host) { return '' }
    $s = $Ep.Host
    if ($Ep.User) { $s = $Ep.User + '@' + $s }
    if ($Ep.Port -and $Ep.Port -ne '22') { $s = $s + ':' + $Ep.Port }
    return $s
}

function Get-SshErrorHint([string] $Text) {
    if (-not $Text) { return @{ Text = ''; Fatal = $false } }
    $rules = @(
        @('REMOTE HOST IDENTIFICATION HAS CHANGED', '服务器指纹已变化：确认安全后用 ssh-keygen -R 删除旧指纹再连接', $true),
        @('Host key verification failed', '主机指纹未确认：请先在终端手动执行一次 ssh <别名> 并确认指纹', $true),
        @('Permission denied', '认证失败：请检查密钥（后台模式不支持密码登录）', $true),
        @('Could not resolve hostname', '无法解析主机名：检查 HostName 或本机网络/DNS', $true),
        @('Bad owner or permissions', 'SSH 配置或密钥文件权限不正确', $true),
        @('no such identity|not accessible', '找不到 IdentityFile 指定的密钥文件', $true),
        @('Bad configuration option|bad port|Unsupported option', '~/.ssh/config 有无法识别的配置项', $true),
        @('administratively prohibited', '服务器禁止了端口转发（sshd_config: AllowTcpForwarding）', $true),
        @('remote port forwarding failed', '服务器拒绝了端口转发（端口被占用或被禁止）', $false),
        @('Connection refused', '连接被拒绝：服务器 SSH 端口未开放', $false),
        @('Network is unreachable|No route to host', '网络不可达', $false),
        @('server not responding|Broken pipe|Connection reset', '与服务器的连接中断（网络波动或心跳超时）', $false),
        @('timed out', '连接超时：服务器不可达或被防火墙拦截', $false),
        @('Connection closed by|kex_exchange_identification', '连接被服务器关闭', $false)
    )
    foreach ($r in $rules) {
        if ($Text -match $r[0]) { return @{ Text = $r[1]; Fatal = $r[2] } }
    }
    $first = (@($Text -split "`r?`n|\s\|\s" | Where-Object { $_.Trim() }) | Select-Object -First 1)
    if ($first.Length -gt 140) { $first = $first.Substring(0, 140) + '…' }
    return @{ Text = $first; Fatal = $false }
}

# =============================================================================================
# 子进程管理：Job Object（守护进程退出/崩溃时 ssh 一起结束）+ PID 文件兜底清理
# =============================================================================================

function Initialize-ChildJob {
    try {
        if (-not ('CadV1.ChildJob' -as [type])) {
            Add-Type -IgnoreWarnings -TypeDefinition @'
#pragma warning disable 0169, 0649
using System;
using System.Runtime.InteropServices;
namespace CadV1 {
    public static class ChildJob {
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimit {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount, ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct ExtendedLimit {
            public BasicLimit Basic;
            public IoCounters Io;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimit info, uint length);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        static IntPtr handle = IntPtr.Zero;
        public static bool Init() {
            if (handle != IntPtr.Zero) return true;
            IntPtr h = CreateJobObject(IntPtr.Zero, null);
            if (h == IntPtr.Zero) return false;
            ExtendedLimit info = new ExtendedLimit();
            info.Basic.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(h, 9, ref info, (uint)Marshal.SizeOf(typeof(ExtendedLimit)))) return false;
            handle = h;
            return true;
        }
        public static bool Add(IntPtr process) {
            return handle != IntPtr.Zero && AssignProcessToJobObject(handle, process);
        }
    }
}
'@
        }
        return [CadV1.ChildJob]::Init()
    } catch {
        Write-PanelLog "job object unavailable: $($_.Exception.Message)"
        return $false
    }
}

function Register-Child($Proc) {
    try { if ('CadV1.ChildJob' -as [type]) { [void][CadV1.ChildJob]::Add($Proc.Handle) } } catch { }
}

function Save-ChildPids {
    $lines = New-Object System.Collections.ArrayList
    foreach ($w in $script:Workers) {
        foreach ($p in @($w.Proc, $(if ($w.Job) { $w.Job.Proc } else { $null }), $(if ($w.LockJob) { $w.LockJob.Proc } else { $null }))) {
            if (Test-ProcAlive $p) {
                try { [void]$lines.Add(('{0},{1}' -f $p.Id, $p.StartTime.ToUniversalTime().Ticks)) } catch { }
            }
        }
    }
    try { [System.IO.File]::WriteAllText($PidFile, ($lines -join "`r`n"), $script:Utf8NoBom) } catch { }
}

function Stop-OrphanSsh {
    if (-not (Test-Path -LiteralPath $PidFile)) { return }
    foreach ($line in @(Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue)) {
        if ($line -notmatch '^(\d+),(\d+)$') { continue }
        $procId = [int] $Matches[1]
        $ticks = [long] $Matches[2]
        try {
            $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -eq 'ssh' -and [math]::Abs($p.StartTime.ToUniversalTime().Ticks - $ticks) -lt 20000000) {
                Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
                Write-PanelLog "killed orphan ssh pid=$procId"
                Add-Event "已清理上次遗留的 ssh 进程（PID $procId）"
            }
        } catch { }
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
}

# =============================================================================================
# 本机端口探测（异步，不阻塞主循环）
# =============================================================================================

function Update-LocalProbes {
    $now = Get-Mono
    $ports = @($script:Workers | ForEach-Object { $_.LocalPort } | Select-Object -Unique)
    foreach ($port in $ports) {
        $pr = $script:LocalProbes[$port]
        if (-not $pr) { $pr = @{ Up = $null; At = -999; Client = $null; Ar = $null; Started = 0 }; $script:LocalProbes[$port] = $pr }
        if ($pr.Client) {
            if ($pr.Ar.IsCompleted) {
                $up = $false
                try { $pr.Client.EndConnect($pr.Ar); $up = $true } catch { $up = $false }
                try { $pr.Client.Close() } catch { }
                $pr.Client = $null; $pr.Up = $up; $pr.At = $now
            } elseif (($now - $pr.Started) -gt 1.5) {
                try { $pr.Client.Close() } catch { }
                $pr.Client = $null; $pr.Up = $false; $pr.At = $now
            }
        } elseif (($now - $pr.At) -ge 3) {
            try {
                $c = New-Object System.Net.Sockets.TcpClient
                $pr.Ar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
                $pr.Client = $c
                $pr.Started = $now
            } catch { $pr.Up = $false; $pr.At = $now }
        }
    }
    foreach ($k in @($script:LocalProbes.Keys)) {
        if ($ports -notcontains $k) {
            $pr = $script:LocalProbes[$k]
            if ($pr.Client) { try { $pr.Client.Close() } catch { } }
            $script:LocalProbes.Remove($k)
        }
    }
}

function Get-LocalUp([int] $Port) {
    $pr = $script:LocalProbes[$Port]
    if ($pr) { return $pr.Up }
    return $null
}

# =============================================================================================
# Profile / Worker
# =============================================================================================

function New-Id { return ('p' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }

function New-Worker($p) {
    $id = [string] $p.id
    if ($id -notmatch '^[A-Za-z0-9]{1,32}$') { $id = New-Id }
    return @{
        Id             = $id
        Alias          = [string] $p.alias
        LocalPort      = [int] $p.localPort
        RemotePort     = [int] $p.remotePort
        Desired        = $(if ($p.desired -eq 'running') { 'running' } else { 'stopped' })
        Proc           = $null
        StartedMono    = 0
        Established    = $false
        ConnectedMono  = 0
        NextEstCheck   = 0
        NextAttempt    = 0
        Failures       = 0
        ConflictCount  = 0
        Connects       = 0
        RemoteState    = $null
        LastEvent      = ''
        LastError      = ''
        LastErrorFatal = $false
        LastTest       = $null
        Lock           = [bool] $p.lock
        LockUser       = [string] $p.lockUser
        LockUid        = $(if ($p.lockUid) { [long] $p.lockUid } else { 0 })
        LockMachine    = [string] $p.lockMachine
        LockAdmin      = [string] $p.lockAdmin
        LockJob        = $null
        LockNote       = $null
        LockNoteUntil  = 0
        Job            = $null
        ErrLog         = (Join-Path $AppDir ('ssh-' + $id + '.log'))
        OutLog         = (Join-Path $AppDir ('ssh-' + $id + '.out'))
    }
}

function Read-LegacyState {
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

function Load-Profiles {
    $list = @()
    if (Test-Path -LiteralPath $ProfilesFile) {
        $raw = $null
        try {
            $text = [System.IO.File]::ReadAllText($ProfilesFile)
            if (-not $text.Trim()) { throw '文件为空' }
            $raw = $text | ConvertFrom-Json
            if (-not $raw) { throw '内容无效' }
        } catch {
            # 配置损坏：保留原文件用于排查，并尝试使用上一次的备份，绝不静默覆盖
            $bad = $ProfilesFile + '.bad-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
            try { Copy-Item -LiteralPath $ProfilesFile -Destination $bad -Force } catch { }
            Write-PanelLog "profiles.json 解析失败，已备份到 $bad：$($_.Exception.Message)"
            Add-Event '配置文件损坏，已备份并尝试从 profiles.json.bak 恢复'
            $bak = $ProfilesFile + '.bak'
            if (Test-Path -LiteralPath $bak) {
                try { $raw = [System.IO.File]::ReadAllText($bak) | ConvertFrom-Json } catch { $raw = $null }
            }
        }
        if ($raw) {
            foreach ($p in @($raw.profiles)) {
                if (-not $p -or -not $p.alias) { continue }
                if ([string] $p.alias -notmatch $AliasPattern) {
                    Write-PanelLog "跳过非法 SSH 别名：$($p.alias)"
                    Add-Event "跳过非法的 SSH 别名配置：$($p.alias)"
                    continue
                }
                $list += New-Worker $p
            }
        }
        return @($list)
    }

    # 首次运行：从旧版 state.json 迁移（仅当 profiles.json 从未存在过）
    if (Test-Path -LiteralPath $LegacyState) {
        $legacy = Read-LegacyState
        $alias = @(Get-SshAliases) | Select-Object -First 1
        if ($alias) {
            $list += New-Worker @{ id = (New-Id); alias = $alias; localPort = $legacy.localPort; remotePort = $legacy.remotePort; desired = $legacy.desired }
        }
    }
    return @($list)
}

function Save-Profiles {
    try {
        Ensure-AppDir
        $data = [ordered]@{
            version  = 2
            profiles = @($script:Workers | ForEach-Object {
                [ordered]@{ id = $_.Id; alias = $_.Alias; localPort = $_.LocalPort; remotePort = $_.RemotePort; desired = $_.Desired; lock = [bool] $_.Lock; lockUser = $_.LockUser; lockUid = [long] $_.LockUid; lockMachine = $_.LockMachine; lockAdmin = $_.LockAdmin }
            })
        }
        Write-TextAtomic -Path $ProfilesFile -Text ($data | ConvertTo-Json -Depth 5)
    } catch {
        Write-PanelLog "save profiles failed: $($_.Exception.Message)"
    }
}

function Get-TunnelArgs($w) {
    return @(
        '-n', '-N', '-T',
        '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
        '-o', 'ControlMaster=no', '-o', 'ControlPath=none', '-o', 'ClearAllForwardings=no',
        '-o', 'ForwardAgent=no', '-o', 'ForwardX11=no',
        '-o', 'PermitLocalCommand=no', '-o', 'ExitOnForwardFailure=yes',
        '-o', 'ConnectTimeout=10', '-o', 'ConnectionAttempts=1',
        '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3', '-o', 'TCPKeepAlive=yes',
        '-o', 'LogLevel=ERROR',
        '-R', ('127.0.0.1:{0}:127.0.0.1:{1}' -f $w.RemotePort, $w.LocalPort),
        $w.Alias
    )
}

function Get-RemoteSshArgs([string] $Alias) {
    return @(
        '-T',
        '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
        '-o', 'ControlMaster=no', '-o', 'ControlPath=none', '-o', 'ClearAllForwardings=yes',
        '-o', 'ForwardAgent=no', '-o', 'ForwardX11=no', '-o', 'PermitLocalCommand=no',
        '-o', 'ConnectTimeout=10', '-o', 'ConnectionAttempts=1',
        '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=2',
        '-o', 'LogLevel=ERROR',
        $Alias, 'sh', '-s'
    )
}

function Start-Worker($w) {
    if (Test-ProcAlive $w.Proc) { return $true }
    if ($w.Alias -notmatch $AliasPattern) {
        $w.LastEvent = 'SSH 别名不合法，已拒绝启动'
        $w.NextAttempt = (Get-Mono) + 3600
        return $false
    }
    try {
        # 参数全部经过校验、不含空格，这里显式拼接，避免 PowerShell 5.1 对数组参数不加引号的问题
        $argLine = (Get-TunnelArgs $w) -join ' '
        $proc = Start-Process -FilePath $script:Ssh -ArgumentList $argLine -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $w.OutLog -RedirectStandardError $w.ErrLog
        Register-Child $proc
        $w.Proc = $proc
        $w.StartedMono = Get-Mono
        $w.Established = $false
        $w.NextEstCheck = 0
        $w.LastEvent = '正在连接…'
        Save-ChildPids
        Write-PanelLog ("[{0}] ssh start pid={1} local={2} remote={3}" -f $w.Alias, $proc.Id, $w.LocalPort, $w.RemotePort)
        return $true
    } catch {
        $w.LastEvent = "启动 ssh 失败：$($_.Exception.Message)"
        $w.LastError = $w.LastEvent
        $w.NextAttempt = (Get-Mono) + 30
        Add-Event ("{0}: {1}" -f $w.Alias, $w.LastEvent)
        return $false
    }
}

function Stop-Worker($w, [string] $Reason) {
    if (Test-ProcAlive $w.Proc) {
        try { Stop-Process -Id $w.Proc.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    $w.Proc = $null
    $w.StartedMono = 0
    $w.Established = $false
    if ($Reason) { $w.LastEvent = $Reason }
    Save-ChildPids
}

function Test-WorkerEstablished($w) {
    $now = Get-Mono
    $age = $now - $w.StartedMono
    if ($age -lt 3 -or $now -lt $w.NextEstCheck) { return }
    $w.NextEstCheck = $now + 2
    $ok = $false
    if ($script:CanQueryTcp) {
        try {
            $ok = @(Get-NetTCPConnection -OwningProcess $w.Proc.Id -State Established -ErrorAction SilentlyContinue).Count -gt 0
        } catch { $ok = $false }
    }
    # 使用 ProxyJump/ProxyCommand 时 ssh 自己没有 TCP 连接；存活足够久且未因转发失败退出，也视为已建立
    if (-not $ok -and $age -ge 15) { $ok = $true }
    if (-not $ok) { return }

    $w.Established = $true
    $w.ConnectedMono = $now
    $w.Connects++
    $w.LastError = ''
    $w.LastErrorFatal = $false
    $w.ConflictCount = 0
    $w.RemoteState = $null
    $w.LastEvent = $(if ($w.Connects -gt 1) { '已重新连接' } else { '已连接' })
    Add-Event ("{0}: 隧道已建立 本机 {1} → 服务器 {2}" -f $w.Alias, $w.LocalPort, $w.RemotePort)
}

function Complete-WorkerExit($w) {
    $code = $null
    try { $code = $w.Proc.ExitCode } catch { }
    $detail = (@((Read-AllShared $w.ErrLog) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' | ')
    $wasUp = $w.Established
    $w.Proc = $null
    $w.StartedMono = 0
    $w.Established = $false
    Save-ChildPids
    Write-PanelLog ("[{0}] ssh exit code={1} detail={2}" -f $w.Alias, $code, $detail)
    if ($w.Desired -ne 'running') { return }

    $now = Get-Mono
    if ($detail -match 'remote port forwarding failed') {
        $w.ConflictCount++
        if ($w.ConflictCount -le 3) {
            $w.LastEvent = '服务器拒绝了端口转发，正在检查端口占用…'
            $w.NextAttempt = $now + 3600
            if (-not (Start-RemoteJob $w 'clean' 'conflict')) {
                $w.LastEvent = '服务器拒绝了端口转发，30 秒后重试'
                $w.NextAttempt = $now + 30
            }
        } else {
            $w.LastEvent = '服务器端口多次转发失败，60 秒后再试'
            $w.NextAttempt = $now + 60
            if ($w.ConflictCount -ge 6) { $w.ConflictCount = 0 }
        }
        Add-Event ("{0}: {1}" -f $w.Alias, $w.LastEvent)
        return
    }

    $w.Failures++
    $hint = Get-SshErrorHint $detail
    $wait = [math]::Min(60, 5 * $w.Failures) + (Get-Random -Minimum 0 -Maximum 3)
    if ($hint.Fatal) { $wait = [math]::Max($wait, 30) }
    $w.NextAttempt = $now + $wait
    $w.LastError = [string] $hint.Text
    $w.LastErrorFatal = [bool] $hint.Fatal
    $why = $(if ($hint.Text) { '：' + $hint.Text } else { "（code=$code）" })
    if ($wasUp) { $w.LastEvent = ("连接断开{0}，{1} 秒后重连" -f $why, $wait) }
    else { $w.LastEvent = ("连接失败{0}，{1} 秒后重试" -f $why, $wait) }
    Add-Event ("{0}: {1}" -f $w.Alias, $w.LastEvent)
}

function Update-Worker($w) {
    if ($w.Job) { Update-RemoteJob $w }
    if ($w.LockJob) { Update-LockJob $w }
    if ($w.LockNote -and -not $w.LockJob -and $w.LockNoteUntil -gt 0 -and (Get-Mono) -ge $w.LockNoteUntil) {
        $w.LockNote = $null
        $w.LockNoteUntil = 0
    }
    $now = Get-Mono
    if ($w.Proc) {
        if (Test-ProcAlive $w.Proc) {
            if (-not $w.Established) { Test-WorkerEstablished $w }
            elseif ($w.Failures -gt 0 -and ($now - $w.ConnectedMono) -ge 60) { $w.Failures = 0 }
            return
        }
        Complete-WorkerExit $w
        return
    }
    if ($w.Desired -ne 'running' -or $now -lt $w.NextAttempt) { return }
    if ($w.Job -and $w.Job.Purpose -eq 'conflict') { return }
    if ((Get-LocalUp $w.LocalPort) -eq $false) {
        $w.LastEvent = ("本机 127.0.0.1:{0} 没有服务在监听（代理软件没开？），5 秒后再试" -f $w.LocalPort)
        $w.NextAttempt = $now + 5
        return
    }
    [void](Start-Worker $w)
}

# =============================================================================================
# 远程检查（异步：ssh 子进程 + 文件重定向，主循环轮询结果，不再阻塞面板）
# =============================================================================================

function Start-RemoteJob($w, [string] $Mode, [string] $Purpose, [string] $SshAlias = '', [string] $TargetUser = '', [switch] $ViaRoot) {
    if ($w.Job) { return $false }
    if ($w.Alias -notmatch $AliasPattern) { return $false }
    if (-not $SshAlias) { $SshAlias = $w.Alias }
    if ($SshAlias -notmatch $AliasPattern) { return $false }
    if ($TargetUser -and $TargetUser -notmatch '^[A-Za-z0-9._@-]{1,64}$') { return $false }
    $viaRoot = [bool] $ViaRoot
    if ($SshAlias -ne $w.Alias) { $viaRoot = $true }
    $base = Join-Path $AppDir ('job-' + $w.Id)
    $job = @{
        Mode = $Mode; Purpose = $Purpose; Proc = $null
        In = "$base.in"; Out = "$base.out"; Err = "$base.err"
        Deadline = (Get-Mono) + 45; Alias = $w.Alias; SshAlias = $SshAlias; TargetUser = $TargetUser; ViaRoot = $viaRoot; Port = $w.RemotePort
    }
    try {
        # 统一换行为 LF：Windows 上 git 可能把脚本检出成 CRLF，bash/sh 遇到 \r 会出错
        $text = $remoteScript.Replace("`r", '').Replace('__PORT__', [string] [int] $w.RemotePort).Replace('__MODE__', $Mode).Replace('__TARGET_USER__', $TargetUser)
        [System.IO.File]::WriteAllText($job.In, $text, $script:Utf8NoBom)
        $proc = Start-Process -FilePath $script:Ssh -ArgumentList ((Get-RemoteSshArgs $SshAlias) -join ' ') -PassThru -WindowStyle Hidden `
            -RedirectStandardInput $job.In -RedirectStandardOutput $job.Out -RedirectStandardError $job.Err
        Register-Child $proc
        $job.Proc = $proc
        $w.Job = $job
        Save-ChildPids
        return $true
    } catch {
        Write-PanelLog ("[{0}] remote job start failed: {1}" -f $w.Alias, $_.Exception.Message)
        return $false
    }
}

function Stop-RemoteJob($w) {
    $job = $w.Job
    if (-not $job) { return }
    if (Test-ProcAlive $job.Proc) { try { Stop-Process -Id $job.Proc.Id -Force -ErrorAction SilentlyContinue } catch { } }
    $w.Job = $null
    foreach ($f in @($job.In, $job.Out, $job.Err)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

function Update-RemoteJob($w) {
    $job = $w.Job
    if (-not $job) { return }
    $timedOut = $false
    if (Test-ProcAlive $job.Proc) {
        if ((Get-Mono) -lt $job.Deadline) { return }
        try { Stop-Process -Id $job.Proc.Id -Force -ErrorAction SilentlyContinue } catch { }
        $timedOut = $true
    }
    $w.Job = $null
    Save-ChildPids

    $data = @{}
    if ($timedOut) {
        $data['ERROR'] = '远程检查超时'
    } else {
        foreach ($line in ((Read-AllShared $job.Out) -split "`r?`n")) {
            if ($line -match '^([A-Z_]+)=(.*)$') { $data[$Matches[1]] = $Matches[2].Trim() }
        }
        if (-not $data.ContainsKey('END')) {
            $err = (Read-AllShared $job.Err).Trim()
            if (-not $err) { $err = '远程脚本没有返回完整结果' }
            $data['ERROR'] = $err
        }
    }
    foreach ($f in @($job.In, $job.Out, $job.Err)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    # 检查期间配置被修改：结果作废
    if ($job.Alias -ne $w.Alias -or $job.Port -ne $w.RemotePort) {
        if ($job.Purpose -eq 'conflict') { $w.NextAttempt = Get-Mono }
        return
    }
    Complete-RemoteJob $w $job $data
}

function Get-RemoteStateText($w) {
    $rs = $w.RemoteState
    if (-not $rs) { return '' }
    switch ($rs.State) {
        'OTHER_CLIENT' { return ("服务器端口 {0} 正被另一台机器（{1}）的隧道使用，不会自动清理。" -f $w.RemotePort, $rs.Peer) }
        'OTHER_USER'   { return ("服务器端口 {0} 正被用户 {1} 的 SSH 会话使用，不会自动清理。" -f $w.RemotePort, $rs.User) }
        'FOREIGN'      { return ("服务器端口 {0} 被其他程序占用：PID {1}（{2}）{3}" -f $w.RemotePort, $rs.Pid, $rs.User, $rs.Cmd) }
        'NO_OWNER'     { return ("服务器端口 {0} 被占用，但无法识别占用进程（普通用户读不到 sshd 的 /proc/pid/fd；有同服务器的 root 别名时会自动复查）。" -f $w.RemotePort) }
        'UNVERIFIED'   { return ("服务器端口 {0} 被你自己的 SSH 会话占用，但无法确认来自本机（IPv6 或读不到对端地址），为安全起见不自动清理。" -f $w.RemotePort) }
    }
    return ''
}

function Complete-RemoteJob($w, $job, $data) {
    $now = Get-Mono
    $state = $(if ($data.ContainsKey('STATE')) { [string] $data['STATE'] } else { 'ERROR' })
    $w.RemoteState = @{
        State = $state; Pid = [string] $data['PID']; User = [string] $data['USER']
        Cmd = [string] $data['CMD']; Peer = [string] $data['PEER']; Client = [string] $data['CLIENT']
    }
    $errText = ''
    if ($data.ContainsKey('ERROR')) {
        $errText = [string] (Get-SshErrorHint ([string] $data['ERROR'])).Text
        $w.RemoteState = $null
    }
    Write-PanelLog ("[{0}] remote {1}: state={2} result={3} err={4} viaRoot={5} ssh={6}" -f $w.Alias, $job.Mode, $state, $data['RESULT'], $data['ERROR'], [bool] $job.ViaRoot, [string] $job.SshAlias)

    if ($job.Purpose -eq 'test') {
        $time = (Get-Date).ToString('HH:mm:ss')
        if ($errText) {
            $w.LastTest = @{ ok = $false; text = "自检失败：$errText"; time = $time }
            Add-Event ("{0}: 自检失败 {1}" -f $w.Alias, $errText)
            return
        }
        $listen = ([string] $data['LISTEN']) -eq 'yes'
        $http = [string] $data['HTTP']
        if (-not $http) { $http = '000' }
        $tool = [string] $data['TOOL']
        $parts = @()
        $parts += $(if ($listen) { '服务器端口监听正常' } else { '服务器端口未监听' })
        if ($tool -eq 'none') {
            $parts += '服务器上没有 curl/wget，跳过联网测试'
        } elseif ($http -eq '204') {
            $latency = ''
            if ($data['TIME']) {
                try { $latency = (' · {0:N2}s' -f [double]::Parse([string] $data['TIME'], [System.Globalization.CultureInfo]::InvariantCulture)) } catch { }
            }
            $parts += "联网正常（HTTP 204$latency）"
        } else {
            $parts += "联网失败（HTTP $http）"
        }
        $ok = $listen -and ($http -eq '204' -or $tool -eq 'none')
        $w.LastTest = @{ ok = $ok; text = ($parts -join ' · '); time = $time }
        if ($state -in @('OURS', 'FREE') -or ($w.Established -and ($ok -or $state -eq 'NO_OWNER'))) { $w.RemoteState = $null }
        Add-Event ("{0}: 自检 {1}" -f $w.Alias, $w.LastTest.text)
        return
    }

    # Purpose = conflict：隧道因「远程端口转发失败」退出后的检查与清理
    if ($errText) {
        $w.LastEvent = "检查服务器端口失败：$errText，30 秒后重试"
        $w.NextAttempt = $now + 30
        return
    }
    # 普通用户读不到 sshd 的 /proc/<pid>/fd（PR_SET_DUMPABLE=0），会得到 NO_OWNER。
    # 若有同服务器的 root 别名，则以原隧道用户名再复查一次；root 脚本仍按 user == 原用户校验。
    if ($state -eq 'NO_OWNER' -and -not $job.ViaRoot) {
        $admin = Find-RootAlias $w.Alias
        $origUser = [string] (Get-AliasEndpoint $w.Alias).User
        if ($admin -and $origUser -match '^[A-Za-z0-9._@-]{1,64}$') {
            if (Start-RemoteJob $w 'clean' 'conflict' -SshAlias $admin -TargetUser $origUser -ViaRoot) {
                $w.RemoteState = $null
                $w.LastEvent = ("普通用户权限不足，正改用 {0} 以 {1} 身份复查服务器会话…" -f $admin, $origUser)
                Add-Event ("{0}: {1}" -f $w.Alias, $w.LastEvent)
                return
            }
        }
    }
    switch ($state) {
        'OURS' {
            $r = [string] $data['RESULT']
            if ($r -eq 'KILLED') {
                $w.LastEvent = ("已清理服务器上本机遗留的旧会话（PID {0}），正在重连" -f $data['PID'])
                $w.RemoteState = $null
                $w.NextAttempt = $now + 1
            } elseif ($r -eq 'STILL_LISTENING') {
                $w.LastEvent = '已结束旧会话，但端口仍在监听，30 秒后重试'
                $w.NextAttempt = $now + 30
            } else {
                $w.LastEvent = ("无法结束服务器上的旧会话（PID {0}），30 秒后重试" -f $data['PID'])
                $w.NextAttempt = $now + 30
            }
        }
        'FREE' {
            $w.RemoteState = $null
            if ($w.ConflictCount -ge 2) {
                $w.LastEvent = '服务器端口空闲但转发仍被拒绝：服务器可能禁用了端口转发（检查 sshd_config 中的 AllowTcpForwarding / PermitListen）'
                $w.LastError = $w.LastEvent
                $w.LastErrorFatal = $true
                $w.NextAttempt = $now + 60
            } else {
                $w.LastEvent = '服务器端口已空闲，正在重连'
                $w.NextAttempt = $now + 2
            }
        }
        default {
            $text = Get-RemoteStateText $w
            if (-not $text) { $text = "服务器端口检查结果未知（$state）" }
            $w.LastEvent = $text + ' 30 秒后重试。'
            $w.NextAttempt = $now + 30
        }
    }
    Add-Event ("{0}: {1}" -f $w.Alias, $w.LastEvent)
}

# =============================================================================================
# 状态与 API
# =============================================================================================

function Get-WorkerStatus($w) {
    $now = Get-Mono
    $alive = Test-ProcAlive $w.Proc
    $checking = [bool] ($w.Job -and $w.Job.Purpose -eq 'conflict')
    $testing = [bool] ($w.Job -and $w.Job.Purpose -eq 'test')
    $state = 'retrying'
    if ($w.Desired -ne 'running') { $state = 'stopped' }
    elseif ($alive -and $w.Established) { $state = 'running' }
    elseif ($alive) { $state = 'connecting' }

    $retryIn = 0
    if ($state -eq 'retrying' -and -not $checking) { $retryIn = [int] [math]::Max(0, [math]::Ceiling($w.NextAttempt - $now)) }
    $uptime = 0
    if ($state -eq 'running') { $uptime = [int] ($now - $w.ConnectedMono) }
    $pidValue = $null
    if ($alive) { try { $pidValue = $w.Proc.Id } catch { } }

    $localUp = Get-LocalUp $w.LocalPort
    $warnings = @()
    if ($localUp -eq $false) {
        $warnings += ("本机 127.0.0.1:{0} 没有服务在监听：代理软件可能没启动，服务器上的请求会失败。" -f $w.LocalPort)
    }
    $rsText = Get-RemoteStateText $w
    if ($rsText) { $warnings += $rsText }

    $level = 'warn'
    switch ($state) {
        'stopped'    { $level = 'idle' }
        'running'    { $level = $(if ($warnings.Count -gt 0) { 'warn' } else { 'ok' }) }
        'connecting' { $level = 'warn' }
        default      { $level = $(if ($w.LastErrorFatal -or $w.Failures -ge 3) { 'error' } else { 'warn' }) }
    }

    return [ordered]@{
        id         = $w.Id
        alias      = $w.Alias
        host       = (Format-Endpoint (Get-AliasEndpoint $w.Alias))
        localPort  = $w.LocalPort
        remotePort = $w.RemotePort
        desired    = $w.Desired
        state      = $state
        level      = $level
        checking   = $checking
        testing    = $testing
        sshPid     = $pidValue
        uptime     = $uptime
        retryIn    = $retryIn
        connects   = $w.Connects
        failures   = $w.Failures
        localUp    = $localUp
        lastEvent  = $w.LastEvent
        lastError  = $w.LastError
        lastTest   = $(if ($w.LastTest) { [ordered]@{ ok = [bool] $w.LastTest.ok; text = $w.LastTest.text; time = $w.LastTest.time } } else { $null })
        lock       = [bool] $w.Lock
        lockUser   = [string] $w.LockUser
        lockUid    = [long] $w.LockUid
        locking    = [bool] $w.LockJob
        lockNote   = $(if ($w.LockNote) { [ordered]@{ ok = [bool] $w.LockNote.ok; text = $w.LockNote.text; time = $w.LockNote.time } } else { $null })
        warnings   = @($warnings)
    }
}

function Get-StatusObject {
    $profiles = @()
    foreach ($w in $script:Workers) { $profiles += Get-WorkerStatus $w }
    $warnings = @()
    if ($script:PanelPortConflict) { $warnings += $script:PanelPortConflict.message }
    return [ordered]@{
        ok             = $true
        version        = $AppVersion
        panelPort      = $script:ActualPanelPort
        panelPid       = $PID
        profiles       = @($profiles)
        events         = @($script:Events)
        globalWarnings = @($warnings)
    }
}

function Find-Worker([string] $Id) {
    foreach ($w in $script:Workers) { if ($w.Id -eq $Id) { return $w } }
    return $null
}

function Test-ProfileInput([string] $Alias, [int] $LocalPort, [int] $RemotePort, [string] $ExcludeId) {
    if (-not $Alias) { return '请选择 SSH 主机。' }
    if ($Alias -notmatch $AliasPattern) { return 'SSH 别名包含不支持的字符。' }
    if (@(Get-SshAliases) -notcontains $Alias) { return "~/.ssh/config 中找不到主机 $Alias，请先配置或刷新主机列表。" }
    if ($LocalPort -lt 1 -or $LocalPort -gt 65535) { return '本机端口必须是 1-65535。' }
    if ($RemotePort -lt 1 -or $RemotePort -gt 65535) { return '服务器端口必须是 1-65535。' }
    if ($LocalPort -eq $script:ActualPanelPort) { return "本机端口不能和守护进程端口 $($script:ActualPanelPort) 相同。" }
    $ep = Get-AliasEndpoint $Alias -Fresh
    if (-not $ep.Host) { return "无法解析 SSH 别名 $Alias（检查 ~/.ssh/config）。" }
    foreach ($w in $script:Workers) {
        if ($w.Id -eq $ExcludeId) { continue }
        if ($w.RemotePort -ne $RemotePort) { continue }
        $ep2 = Get-AliasEndpoint $w.Alias
        if ($ep2.Host -eq $ep.Host -and $ep2.Port -eq $ep.Port) {
            return ("服务器端口 {0} 已被隧道 {1} 使用（同一台服务器 {2}:{3}）。" -f $RemotePort, $w.Alias, $ep.Host, $ep.Port)
        }
    }
    return ''
}

function Invoke-KeepAwake([bool] $On) {
    if ($script:KeepAwakeOn -eq $On) { return }
    try {
        if (-not ('CadV1.Power' -as [type])) {
            Add-Type -Namespace CadV1 -Name Power -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
        }
        # ES_CONTINUOUS | ES_SYSTEM_REQUIRED：阻止系统睡眠（不阻止关屏）
        [void][CadV1.Power]::SetThreadExecutionState($(if ($On) { [uint32] 2147483649 } else { [uint32] 2147483648 }))
        $script:KeepAwakeOn = $On
    } catch { }
}

function Get-QueryMap([string] $Query) {
    $q = @{}
    if ($Query) {
        foreach ($pair in ($Query -split '&')) {
            if ($pair -match '^([^=]+)=(.*)$') {
                try { $q[[uri]::UnescapeDataString($Matches[1])] = [uri]::UnescapeDataString($Matches[2]) } catch { }
            }
        }
    }
    return $q
}

function Find-RootAlias([string] $Alias) {
    $ep = Get-AliasEndpoint $Alias
    if (-not $ep.Host) { return '' }
    if ($ep.User -eq 'root') { return $Alias }
    foreach ($a in @(Get-SshAliases)) {
        if ($a -eq $Alias) { continue }
        $e2 = Get-AliasEndpoint $a
        if ($e2.Host -eq $ep.Host -and $e2.Port -eq $ep.Port -and $e2.User -eq 'root') { return $a }
    }
    return ''
}

# ---------------------------------------------------------------------------------------------
# 限本身份：两步异步执行，不阻塞守护进程主循环
#   1. ident：以隧道别名登录，读取 UID / 用户名 / 机器标识（普通权限）
#   2. apply：以同一台服务器的 root 别名执行 lock-enable.sh / lock-disable.sh
# 第 1 步的输出来自权限较低的账户，进入第 2 步（root）之前必须严格校验，防止注入。
# ---------------------------------------------------------------------------------------------
$lockIdentScript = @'
echo "CADV1_UID=$(id -u)"
echo "CADV1_USER=$(id -un)"
m=$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)
[ -n "$m" ] || m="boot:$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
echo "CADV1_MACHINE=$m"
echo "CADV1_END=1"
'@

function Get-LockScript([string] $Name, [hashtable] $Values) {
    $file = Join-Path $PSScriptRoot $Name
    if (-not (Test-Path -LiteralPath $file)) { throw ('缺少服务端脚本：' + $file + '（请重新运行安装）') }
    $text = [System.IO.File]::ReadAllText($file).Replace("`r", '')
    foreach ($k in $Values.Keys) { $text = $text.Replace([string] $k, [string] $Values[$k]) }
    return $text
}

function Set-LockNote($w, [bool] $Ok, [string] $Text, [switch] $Quiet) {
    $w.LockNote = @{ ok = $Ok; text = $Text; time = (Get-Date).ToString('HH:mm:ss') }
    $w.LockNoteUntil = (Get-Mono) + 7
    if (-not $Quiet) {
        Add-Event ("{0}: {1}" -f $w.Alias, $Text)
        Write-PanelLog ("[{0}] lock: {1}" -f $w.Alias, $Text)
    }
}

function Start-LockStep($w, [string] $Alias, [string] $Text, [string] $Phase, $Ctx) {
    if ($Alias -notmatch $AliasPattern) { return $false }
    $base = Join-Path $AppDir ('lock-' + $w.Id)
    $job = @{ Phase = $Phase; Alias = $Alias; Ctx = $Ctx; Proc = $null; In = "$base.in"; Out = "$base.out"; Err = "$base.err"; Deadline = (Get-Mono) + 60 }
    try {
        [System.IO.File]::WriteAllText($job.In, $Text.Replace("`r", ''), $script:Utf8NoBom)
        $proc = Start-Process -FilePath $script:Ssh -ArgumentList ((Get-RemoteSshArgs $Alias) -join ' ') -PassThru -WindowStyle Hidden `
            -RedirectStandardInput $job.In -RedirectStandardOutput $job.Out -RedirectStandardError $job.Err
        Register-Child $proc
        $job.Proc = $proc
        $w.LockJob = $job
        Save-ChildPids
        return $true
    } catch {
        Write-PanelLog ("[{0}] lock step start failed: {1}" -f $w.Alias, $_.Exception.Message)
        return $false
    }
}

function Stop-LockJob($w) {
    $job = $w.LockJob
    if (-not $job) { return }
    if (Test-ProcAlive $job.Proc) { try { Stop-Process -Id $job.Proc.Id -Force -ErrorAction SilentlyContinue } catch { } }
    $w.LockJob = $null
    foreach ($f in @($job.In, $job.Out, $job.Err)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

function Update-LockJob($w) {
    $job = $w.LockJob
    if (-not $job) { return }
    $timedOut = $false
    if (Test-ProcAlive $job.Proc) {
        if ((Get-Mono) -lt $job.Deadline) { return }
        try { Stop-Process -Id $job.Proc.Id -Force -ErrorAction SilentlyContinue } catch { }
        $timedOut = $true
    }
    $w.LockJob = $null
    Save-ChildPids
    $data = @{}
    $errText = ''
    if (-not $timedOut) {
        foreach ($line in ((Read-AllShared $job.Out) -split "`r?`n")) {
            if ($line -match '^CADV1_([A-Z_]+)=(.*)$') { $data[$Matches[1]] = $Matches[2].Trim() }
        }
        $errText = (Read-AllShared $job.Err).Trim()
    }
    foreach ($f in @($job.In, $job.Out, $job.Err)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    try { Complete-LockStep $w $job $data $timedOut $errText }
    catch { Set-LockNote $w $false ('处理结果时出错：' + $_.Exception.Message) }
}

function Complete-LockStep($w, $job, $data, [bool] $TimedOut, [string] $ErrText) {
    $ctx = $job.Ctx
    $verb = $(if ($ctx.Enable) { '限制访问' } else { '解除限制' })
    $unchanged = $(if ($job.Phase -eq 'ident') { '服务器未做任何修改' } else { '结果未知，可以再点一次（操作可重复执行）' })
    if ($TimedOut) {
        Set-LockNote $w $false ("{0}失败：{1} 响应超时，{2}。" -f $verb, $job.Alias, $unchanged)
        return
    }
    if (-not $data.ContainsKey('END')) {
        $hint = [string] (Get-SshErrorHint $ErrText).Text
        if (-not $hint) { $hint = '没有返回结果' }
        Set-LockNote $w $false ("{0}失败：无法通过 {1} 执行（{2}），{3}。" -f $verb, $job.Alias, $hint, $unchanged)
        return
    }

    if ($job.Phase -eq 'ident') {
        $uidText = [string] $data['UID']
        $user = [string] $data['USER']
        $machine = [string] $data['MACHINE']
        if ($uidText -notmatch '^\d{1,10}$') {
            Set-LockNote $w $false ("{0}失败：无法读取 {1} 的 UID，服务器未做任何修改。" -f $verb, $job.Alias)
            return
        }
        if ($machine -notmatch '^(boot:)?[0-9A-Fa-f-]{16,64}$') {
            Set-LockNote $w $false ("{0}失败：无法读取服务器的机器标识（/etc/machine-id），无法确认 root 别名连到的是同一台机器，服务器未做任何修改。" -f $verb)
            return
        }
        if ($user -notmatch '^[A-Za-z0-9._@-]{1,64}$') { $user = 'uid ' + $uidText }
        $ctx.Uid = [long] $uidText
        $ctx.User = $user
        $ctx.Machine = $machine
        try {
            $text = Get-LockScript 'lock-enable.sh' @{ '__PORT__' = [int] $ctx.Port; '__UID__' = $uidText; '__MACHINE__' = $machine }
        } catch {
            Set-LockNote $w $false ("{0}失败：{1}" -f $verb, $_.Exception.Message)
            return
        }
        if (-not (Start-LockStep $w $ctx.Admin $text 'apply' $ctx)) {
            Set-LockNote $w $false ("{0}失败：无法启动 ssh，服务器未做任何修改。" -f $verb)
            return
        }
        Set-LockNote $w $true ("已确认身份 {0}（UID {1}），正在通过 {2} 安装规则…" -f $user, $uidText, $ctx.Admin) -Quiet
        return
    }

    # Phase = apply
    $r = [string] $data['RESULT']
    $legacy = [string] $data['LEGACY']
    if ($r -ceq 'OK') {
        if ($ctx.Enable) {
            $w.Lock = $true
            $w.LockUser = [string] $ctx.User
            $w.LockUid = [long] $ctx.Uid
            # boot_id 每次开机都会变，不能用于之后解除时的核对
            $w.LockMachine = $(if (([string] $ctx.Machine).StartsWith('boot:')) { '' } else { [string] $ctx.Machine })
            $w.LockAdmin = [string] $ctx.Admin
            $text = ("已限制：服务器 127.0.0.1:{0} 仅 {1}（UID {2}）可用，其他用户无法连接或抢占该端口；规则由 {3} 安装，每 20 秒自检、开机自动恢复。" -f $ctx.Port, $ctx.User, $ctx.Uid, $ctx.Admin)
        } else {
            $w.Lock = $false
            $w.LockUser = ''
            $w.LockUid = 0
            $w.LockMachine = ''
            $w.LockAdmin = ''
            $text = ("已解除限制：服务器 127.0.0.1:{0} 恢复为所有本机用户可用。" -f $ctx.Port)
        }
        if ($legacy) { $text += (" 注意：服务器上还有 FgyTunnel 遗留的 nft 表（{0}），它不受本开关控制，可能继续拦截端口；确认不再需要后可执行 nft delete table {0}。" -f $legacy) }
        Save-Profiles
        Set-LockNote $w $true $text
        return
    }
    $detail = [string] $data['DETAIL']
    $reason = switch ($r) {
        'NOT_ROOT'        { ('别名 {0} 登录后不是 root，无法修改防火墙' -f $job.Alias) }
        'WRONG_HOST'      { ('别名 {0} 与 {1} 连到的不是同一台机器（machine-id 不同，可能经过了不同的跳板机），已中止' -f $job.Alias, $ctx.Alias) }
        'NO_SYSTEMD'      { '服务器没有运行 systemd（常见于容器），无法安装开机自动恢复的规则' }
        'NO_IPTABLES'     { '服务器上没有 iptables 命令' }
        'IPTABLES_FAILED' { '服务器拒绝添加 iptables 规则（容器内的 root 通常没有 CAP_NET_ADMIN，或内核缺少 owner/comment 模块）' }
        'START_FAILED'    { 'systemd 单元启动失败，已自动回滚' }
        'ENABLE_FAILED'   { '无法设置开机自启，已自动回滚' }
        'RULES_LEFT'      { '仍有规则未能删除' }
        'BAD_INPUT'       { '参数无效' }
        default           { ('未知结果（{0}）' -f $r) }
    }
    if ($detail) { $reason += '：' + $detail }
    $tail = $(if ($r -in @('NOT_ROOT', 'WRONG_HOST', 'NO_SYSTEMD', 'NO_IPTABLES', 'IPTABLES_FAILED', 'BAD_INPUT')) { '服务器未做任何修改。' } else { '' })
    Set-LockNote $w $false ("{0}失败：{1}。{2}" -f $verb, $reason, $tail)
}

function Invoke-ProfileAction([string] $Path, $q) {
    switch ($Path) {
        '/api/profile/add' {
            $alias = ([string] $q['alias']).Trim()
            $local = 0; $remote = 0
            [void][int]::TryParse([string] $q['localPort'], [ref] $local)
            [void][int]::TryParse([string] $q['remotePort'], [ref] $remote)
            $err = Test-ProfileInput -Alias $alias -LocalPort $local -RemotePort $remote -ExcludeId ''
            if ($err) { return @{ ok = $false; error = $err } }
            $w = New-Worker @{ id = (New-Id); alias = $alias; localPort = $local; remotePort = $remote; desired = 'running' }
            $w.NextAttempt = Get-Mono
            $script:Workers += $w
            Save-Profiles
            Add-Event ("新增 {0}: 本机 {1} → 服务器 {2}" -f $alias, $local, $remote)
            return @{ ok = $true; id = $w.Id }
        }
        '/api/profile/update' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            $alias = ([string] $q['alias']).Trim()
            $local = 0; $remote = 0
            [void][int]::TryParse([string] $q['localPort'], [ref] $local)
            [void][int]::TryParse([string] $q['remotePort'], [ref] $remote)
            $err = Test-ProfileInput -Alias $alias -LocalPort $local -RemotePort $remote -ExcludeId $w.Id
            if ($err) { return @{ ok = $false; error = $err } }
            if ($alias -eq $w.Alias -and $local -eq $w.LocalPort -and $remote -eq $w.RemotePort) { return @{ ok = $true; unchanged = $true } }
            if (($w.Lock -or $w.LockJob) -and ($alias -ne $w.Alias -or $remote -ne $w.RemotePort)) {
                return @{ ok = $false; error = '这条隧道开启了「限本身份」：请先点「解除限制」，再修改 SSH 主机或服务器端口（否则旧端口的规则会一直留在服务器上）。' }
            }
            Stop-RemoteJob $w
            $wasRunning = ($w.Desired -eq 'running')
            if ($wasRunning) { Stop-Worker $w '配置已修改，正在重启…' }
            $w.Alias = $alias
            $w.LocalPort = $local
            $w.RemotePort = $remote
            $w.RemoteState = $null
            $w.LastTest = $null
            $w.LastError = ''
            $w.LastErrorFatal = $false
            $w.Failures = 0
            $w.ConflictCount = 0
            if (-not $wasRunning) { $w.LastEvent = '配置已更新' }
            $w.NextAttempt = (Get-Mono) + 0.5
            Save-Profiles
            Add-Event ("修改 {0}: 本机 {1} → 服务器 {2}" -f $alias, $local, $remote)
            return @{ ok = $true }
        }
        '/api/profile/delete' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            if (($w.Lock -or $w.LockJob) -and [string] $q['force'] -ne '1') {
                return @{ ok = $false; locked = $true; error = '这条隧道开启了「限本身份」：请先点「解除限制」再删除。服务器已无法访问时可选择「仍要删除」，但服务器上的 cadv1-lock 规则会保留。' }
            }
            if ($w.Lock) { Add-Event ("{0}: 强制删除，服务器上的 cadv1-lock-{1} 规则未移除" -f $w.Alias, $w.RemotePort) }
            Stop-RemoteJob $w
            Stop-LockJob $w
            Stop-Worker $w '已删除'
            $script:Workers = @($script:Workers | Where-Object { $_.Id -ne $w.Id })
            Save-Profiles
            Save-ChildPids
            foreach ($f in @($w.ErrLog, $w.OutLog)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
            Add-Event ("删除 {0}（服务器端口 {1}）" -f $w.Alias, $w.RemotePort)
            return @{ ok = $true }
        }
        '/api/profile/start' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            $w.Desired = 'running'
            $w.Failures = 0
            $w.ConflictCount = 0
            $w.LastError = ''
            $w.LastErrorFatal = $false
            $w.NextAttempt = Get-Mono
            if ($w.Job -and $w.Job.Purpose -eq 'conflict') { Stop-RemoteJob $w }
            Save-Profiles
            Add-Event ("{0}: 启动" -f $w.Alias)
            return @{ ok = $true }
        }
        '/api/profile/stop' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            $w.Desired = 'stopped'
            if ($w.Job -and $w.Job.Purpose -eq 'conflict') { Stop-RemoteJob $w }
            Stop-Worker $w '已停止'
            Save-Profiles
            Add-Event ("{0}: 已停止" -f $w.Alias)
            return @{ ok = $true }
        }
        '/api/profile/restart' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            $w.Desired = 'running'
            if ($w.Job -and $w.Job.Purpose -eq 'conflict') { Stop-RemoteJob $w }
            Stop-Worker $w '正在重启…'
            $w.Failures = 0
            $w.ConflictCount = 0
            $w.NextAttempt = (Get-Mono) + 0.5
            Save-Profiles
            Add-Event ("{0}: 重启" -f $w.Alias)
            return @{ ok = $true }
        }
        '/api/profile/lock' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            if ($w.LockJob) { return @{ ok = $false; error = '上一次限制/解除操作还在进行中，请稍候。' } }
            # 显式 enable=1/0：重复点击是幂等的（toggle=1 仅为兼容旧版应用保留）
            $enable = $null
            if ([string] $q['enable'] -eq '1') { $enable = $true }
            elseif ([string] $q['enable'] -eq '0') { $enable = $false }
            elseif ([string] $q['toggle'] -eq '1') { $enable = -not [bool] $w.Lock }
            if ($null -eq $enable) { return @{ ok = $false; error = '缺少 enable 参数。' } }
            $admin = Find-RootAlias $w.Alias
            if (-not $admin) {
                return @{ ok = $false; error = '~/.ssh/config 中没有连到同一台服务器（相同 HostName 和端口）且 User 为 root 的别名；修改防火墙需要 root，服务器未做任何修改。' }
            }
            $ctx = @{ Enable = $enable; Admin = $admin; Port = $w.RemotePort; Alias = $w.Alias; Uid = 0; User = ''; Machine = '' }
            if ($enable) {
                if (-not (Start-LockStep $w $w.Alias $lockIdentScript 'ident' $ctx)) { return @{ ok = $false; error = '无法启动 ssh。' } }
                Set-LockNote $w $true ("正在以 {0} 登录服务器确认身份…" -f $w.Alias) -Quiet
            } else {
                # 解除不需要以隧道身份登录（账户失效也能解除）；仅用开启时记录的 machine-id 核对机器
                $machine = $(if ($w.LockMachine -match '^[0-9A-Fa-f-]{16,64}$') { $w.LockMachine } else { '' })
                try {
                    $text = Get-LockScript 'lock-disable.sh' @{ '__PORT__' = [int] $w.RemotePort; '__MACHINE__' = $machine }
                } catch { return @{ ok = $false; error = $_.Exception.Message } }
                if (-not (Start-LockStep $w $admin $text 'apply' $ctx)) { return @{ ok = $false; error = '无法启动 ssh。' } }
                Set-LockNote $w $true ("正在通过 {0} 解除限制…" -f $admin) -Quiet
            }
            Add-Event ("{0}: {1}（通过 {2}）" -f $w.Alias, $(if ($enable) { '开始限制访问身份' } else { '开始解除访问限制' }), $admin)
            return @{ ok = $true; pending = $true }
        }
        '/api/profile/test' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { return @{ ok = $false; error = '隧道不存在（可能已被删除）。' } }
            if ($w.Job) {
                if ($w.Job.Purpose -eq 'test') { return @{ ok = $true; pending = $true } }
                return @{ ok = $false; error = '正在检查服务器端口，请稍后再自检。' }
            }
            if (-not (Start-RemoteJob $w 'probe' 'test')) { return @{ ok = $false; error = '无法启动自检（ssh 启动失败）。' } }
            return @{ ok = $true; pending = $true }
        }
        '/api/startall' {
            foreach ($w in $script:Workers) {
                if ($w.Desired -ne 'running') {
                    $w.Desired = 'running'; $w.Failures = 0; $w.ConflictCount = 0; $w.NextAttempt = Get-Mono
                }
            }
            Save-Profiles
            Add-Event '全部启动'
            return @{ ok = $true }
        }
        '/api/stopall' {
            foreach ($w in $script:Workers) {
                $w.Desired = 'stopped'
                if ($w.Job -and $w.Job.Purpose -eq 'conflict') { Stop-RemoteJob $w }
                Stop-Worker $w '已停止'
            }
            Save-Profiles
            Add-Event '全部停止'
            return @{ ok = $true }
        }
    }
    return @{ ok = $false; error = 'unknown action' }
}

function Send-HttpResponse($Client, [string] $ContentType, [string] $Body, [int] $Status = 200) {
    $reasons = @{ 200 = 'OK'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 405 = 'Method Not Allowed'; 500 = 'Internal Server Error' }
    $reason = $reasons[$Status]
    if (-not $reason) { $reason = 'OK' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $head = "HTTP/1.1 $Status $reason`r`nContent-Type: $ContentType; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`nCache-Control: no-store`r`nX-Frame-Options: DENY`r`nX-Content-Type-Options: nosniff`r`nReferrer-Policy: no-referrer`r`nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'`r`n`r`n"
    $stream = $Client.GetStream()
    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($headBytes, 0, $headBytes.Length)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

function Send-Json($Client, $Object, [int] $Status = 200) {
    Send-HttpResponse -Client $Client -ContentType 'application/json' -Body ($Object | ConvertTo-Json -Depth 6 -Compress) -Status $Status
}

function Read-HttpRequest($Client) {
    $Client.ReceiveTimeout = 1500
    $stream = $Client.GetStream()
    $buffer = New-Object byte[] 4096
    $sb = New-Object System.Text.StringBuilder
    $total = 0
    while ($total -lt 16384) {
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { break }
        [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($buffer, 0, $read))
        $total += $read
        if ($sb.ToString().Contains("`r`n`r`n")) { break }
    }
    return $sb.ToString()
}

function Get-RequestHeaders([string] $Raw) {
    $headers = @{}
    $lines = $Raw -split "`r`n"
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if (-not $line) { break }
        $idx = $line.IndexOf(':')
        if ($idx -gt 0) { $headers[$line.Substring(0, $idx).Trim().ToLowerInvariant()] = $line.Substring($idx + 1).Trim() }
    }
    return $headers
}

function Handle-Client($Client) {
    $raw = Read-HttpRequest -Client $Client
    if (-not $raw) { return }
    $parts = (($raw -split "`r`n")[0]) -split ' '
    if ($parts.Count -lt 2) { Send-Json $Client @{ ok = $false; error = 'bad request' } 400; return }
    $method = $parts[0].ToUpperInvariant()
    $target = $parts[1]
    $path = $target
    $query = ''
    $qi = $target.IndexOf('?')
    if ($qi -ge 0) { $path = $target.Substring(0, $qi); $query = $target.Substring($qi + 1) }

    # 防 DNS 重绑定：必须带 Host 头且只能是本机地址
    $headers = Get-RequestHeaders -Raw $raw
    $allowedHosts = @(("127.0.0.1:{0}" -f $script:ActualPanelPort), ("localhost:{0}" -f $script:ActualPanelPort))
    if ($allowedHosts -notcontains ([string] $headers['host']).ToLowerInvariant()) {
        Send-HttpResponse -Client $Client -ContentType 'text/plain' -Body 'forbidden' -Status 403
        return
    }

    if ($path -eq '/') {
        Send-HttpResponse -Client $Client -ContentType 'text/html' -Body $panelHtml
        return
    }
    if (-not $path.StartsWith('/api/')) { Send-Json $Client @{ ok = $false; error = 'not found' } 404; return }
    if (-not $script:PanelToken -or [string] $headers['x-tunnel-token'] -ne $script:PanelToken) {
        Send-Json $Client @{ ok = $false; error = 'forbidden' } 403
        return
    }

    $q = Get-QueryMap $query
    switch -Regex ($path) {
        '^/api/status$' { Send-Json $Client (Get-StatusObject); return }
        '^/api/aliases$' { Send-Json $Client @{ ok = $true; aliases = @(Get-SshAliases) }; return }
        '^/api/logs$' {
            $w = Find-Worker ([string] $q['id'])
            if (-not $w) { Send-Json $Client @{ ok = $false; error = '隧道不存在' } 404; return }
            $lines = @(Get-LogTail -Path $w.ErrLog -Count 40)
            $tag = '[' + $w.Alias + ']'
            $panel = @(Get-LogTail -Path $PanelLog -Count 400 -MaxBytes 262144 | Where-Object { $_.Contains($tag) } | Select-Object -Last 30)
            Send-Json $Client @{ ok = $true; ssh = $lines; panel = $panel }
            return
        }
        '^/api/(profile/[a-z]+|startall|stopall)$' {
            if ($method -ne 'POST') { Send-Json $Client @{ ok = $false; error = 'method not allowed' } 405; return }
            Send-Json $Client (Invoke-ProfileAction -Path $path -q $q)
            return
        }
        '^/api/quit$' {
            if ($method -ne 'POST') { Send-Json $Client @{ ok = $false; error = 'method not allowed' } 405; return }
            $script:Quit = $true
            Send-Json $Client @{ ok = $true }
            return
        }
    }
    Send-Json $Client @{ ok = $false; error = 'not found' } 404
}

# =============================================================================================
# 守护进程主循环
# =============================================================================================

function Start-DaemonLoop {
    # 同时持有新旧两个互斥体：避免与旧版守护进程或不同端口的实例同时管理同一份配置
    $mutexes = @()
    foreach ($name in @('Local\CadV1TunnelDaemon', ('Local\CadV1TunnelPanel-{0}' -f $PanelPort))) {
        $m = New-Object System.Threading.Mutex($false, $name)
        $owned = $false
        try { $owned = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { Write-PanelLog "another daemon instance is already running ($name)"; return }
        $mutexes += $m
    }

    Ensure-AppDir
    $script:Ssh = Resolve-Ssh
    $script:CanQueryTcp = [bool] (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)
    $jobOk = Initialize-ChildJob
    Stop-OrphanSsh
    $script:Workers = @(Load-Profiles)
    if (-not (Test-Path -LiteralPath $ProfilesFile)) { Save-Profiles }
    $script:PanelToken = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
    Write-PanelLog ("daemon start v{0} (pid={1}, port={2}, profiles={3}, jobObject={4})" -f $AppVersion, $PID, $PanelPort, $script:Workers.Count, $jobOk)

    $listener = $null
    foreach ($candidatePort in @($PanelPort, 0)) {
        try {
            $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $candidatePort)
            $listener.ExclusiveAddressUse = $true
            $listener.Start()
            break
        } catch {
            Write-PanelLog ("cannot bind panel port {0}: {1}" -f $candidatePort, $_.Exception.Message)
            $listener = $null
        }
    }
    if (-not $listener) { Write-PanelLog 'no panel port available'; return }
    $script:ActualPanelPort = ([System.Net.IPEndPoint] $listener.LocalEndpoint).Port
    try {
        [System.IO.File]::WriteAllText($TokenFile, $script:PanelToken, [System.Text.Encoding]::ASCII)
        [System.IO.File]::WriteAllText($PortFile, [string] $script:ActualPanelPort, [System.Text.Encoding]::ASCII)
    } catch { Write-PanelLog "write port/token failed: $($_.Exception.Message)" }
    Write-PanelLog ("panel listening on 127.0.0.1:{0}" -f $script:ActualPanelPort)
    Add-Event ("守护进程已启动（v{0}），{1} 条隧道" -f $AppVersion, $script:Workers.Count)

    if ($script:ActualPanelPort -ne $PanelPort) {
        $detail = '未知'
        try {
            $conn = Get-NetTCPConnection -LocalPort $PanelPort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($conn) {
                $holder = Get-Process -Id ([int] $conn.OwningProcess) -ErrorAction SilentlyContinue
                $detail = $(if ($holder) { "PID $($conn.OwningProcess)（$($holder.ProcessName)）" } else { "PID $($conn.OwningProcess)（进程已不存在，系统残留监听）" })
            }
        } catch { }
        $script:PanelPortConflict = @{ port = $PanelPort; message = ("守护进程端口 {0} 被占用，已自动改用 {1}。占用者：{2}" -f $PanelPort, $script:ActualPanelPort, $detail) }
        Write-PanelLog $script:PanelPortConflict.message
    }

    foreach ($w in $script:Workers) { if ($w.Desired -eq 'running') { $w.NextAttempt = 0 } }

    $lastRotate = -999
    $lastProbe = -999
    $lastWall = Get-Date
    try {
        while (-not $script:Quit) {
            try {
                $now = Get-Mono
                $wall = Get-Date
                # 系统休眠唤醒 / 时钟跳变：旧 ssh 连接多半已失效，主动重建，不必等 45 秒心跳超时
                $gap = ($wall - $lastWall).TotalSeconds
                if ($gap -gt 30 -or $gap -lt -30) {
                    Write-PanelLog ("wall clock jump {0:N0}s, reconnecting" -f $gap)
                    $reconnected = 0
                    foreach ($w in $script:Workers) {
                        if ($w.Desired -eq 'running' -and $w.Proc) {
                            Stop-Worker $w '检测到系统唤醒，正在重连…'
                            $w.Failures = 0
                            $w.NextAttempt = $now + 3
                            $reconnected++
                        }
                    }
                    if ($reconnected -gt 0) { Add-Event ("检测到系统唤醒/时间跳变，重连 {0} 条隧道" -f $reconnected) }
                }
                $lastWall = $wall

                while ($listener.Pending()) {
                    $client = $listener.AcceptTcpClient()
                    try { Handle-Client -Client $client }
                    catch {
                        Write-PanelLog "request error: $($_.Exception.Message)"
                        try { Send-Json $client @{ ok = $false; error = 'internal error' } 500 } catch { }
                    }
                    finally { $client.Close() }
                }
                if (($now - $lastProbe) -ge 0.5) { Update-LocalProbes; $lastProbe = $now }
                foreach ($w in @($script:Workers)) {
                    try { Update-Worker $w } catch { Write-PanelLog ("[{0}] update error: {1}" -f $w.Alias, $_.Exception.Message) }
                }
                if (($now - $lastRotate) -ge 60) { Rotate-Logs; $lastRotate = $now }
                $anyRunning = @($script:Workers | Where-Object { $_.Desired -eq 'running' }).Count -gt 0
                Invoke-KeepAwake -On $anyRunning
                Start-Sleep -Milliseconds 150
            } catch {
                Write-PanelLog "loop error: $($_.Exception.Message)"
                Start-Sleep -Seconds 1
            }
        }
    } finally {
        try { $listener.Stop() } catch { }
        foreach ($w in $script:Workers) {
            Stop-RemoteJob $w
            Stop-LockJob $w
            Stop-Worker $w '守护进程已退出，隧道已停止'
        }
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $TokenFile -Force -ErrorAction SilentlyContinue
        Invoke-KeepAwake -On $false
        Write-PanelLog 'daemon exit'
        foreach ($m in $mutexes) { try { $m.ReleaseMutex() } catch { } }
    }
}

# =============================================================================================
# 命令行（安装 / 卸载 / 控制）
# =============================================================================================

function Get-PanelToken([int] $Port) {
    if (Test-Path -LiteralPath $TokenFile) {
        try {
            $t = ([System.IO.File]::ReadAllText($TokenFile)).Trim()
            if ($t -match '^[0-9a-f]{32,64}$') { return $t }
        } catch { }
    }
    # 兼容旧版守护进程（令牌写在页面里），仅用于升级时让旧进程退出
    try {
        $page = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/" -f $Port) -TimeoutSec 3
        if ($page.Content -match 'TOKEN="([0-9a-f]{32})"') { return $Matches[1] }
    } catch { }
    return ''
}

function Resolve-PanelEndpoint {
    $candidates = @()
    if (Test-Path -LiteralPath $PortFile) {
        try { $candidates += [int] (([System.IO.File]::ReadAllText($PortFile)).Trim()) } catch { }
    }
    $candidates += $PanelPort
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if ($candidate -le 0) { continue }
        try {
            $token = Get-PanelToken $candidate
            $resp = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/api/status" -f $candidate) -Headers @{ 'X-Tunnel-Token' = $token } -TimeoutSec 4
            return [pscustomobject]@{ Port = $candidate; Token = $token; Status = ($resp.Content | ConvertFrom-Json) }
        } catch { }
    }
    return $null
}

function Invoke-PanelPost([string] $Path, $Found) {
    if (-not $Found) { $Found = Resolve-PanelEndpoint }
    if (-not $Found) { throw '守护进程未运行。' }
    $resp = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}{1}" -f $Found.Port, $Path) -Method Post -Headers @{ 'X-Tunnel-Token' = $Found.Token } -TimeoutSec 15
    return ($resp.Content | ConvertFrom-Json)
}

function Stop-RunningDaemon {
    $found = Resolve-PanelEndpoint
    if (-not $found) { return $false }
    try { Invoke-PanelPost '/api/quit' $found | Out-Null } catch { }
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 250
        if (-not (Resolve-PanelEndpoint)) { return $true }
    }
    return $true
}

function Start-Daemon {
    if (Resolve-PanelEndpoint) { return $true }
    $task = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($task) {
        try { Start-ScheduledTask -TaskName $TaskName -TaskPath '\' } catch { }
    } else {
        $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action Run -PanelPort {1}' -f $script:ScriptPath, $PanelPort
        if ($SshExecutable) { $argLine += ' -SshExecutable "{0}"' -f $SshExecutable }
        Start-Process -FilePath $exe -ArgumentList $argLine -WindowStyle Hidden
    }
    for ($i = 0; $i -lt 60; $i++) { Start-Sleep -Milliseconds 250; if (Resolve-PanelEndpoint) { return $true } }
    return $false
}

function New-RoundRectPath([single] $X, [single] $Y, [single] $W, [single] $H, [single] $R) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [single] ($R * 2)
    $p.AddArc([single] $X, [single] $Y, $d, $d, [single] 180, [single] 90)
    $p.AddArc([single] ($X + $W - $d), [single] $Y, $d, $d, [single] 270, [single] 90)
    $p.AddArc([single] ($X + $W - $d), [single] ($Y + $H - $d), $d, $d, [single] 0, [single] 90)
    $p.AddArc([single] $X, [single] ($Y + $H - $d), $d, $d, [single] 90, [single] 90)
    $p.CloseFigure()
    return $p
}

function Write-AppIcon([string] $Path) {
    Add-Type -AssemblyName System.Drawing
    $images = New-Object System.Collections.ArrayList
    foreach ($s in @(16, 20, 24, 32, 40, 48, 64, 128, 256)) {
        $bmp = New-Object System.Drawing.Bitmap($s, $s, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        try {
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $g.Clear([System.Drawing.Color]::Transparent)
            $tile = New-RoundRectPath 0.5 0.5 ($s - 1) ($s - 1) ([math]::Max(3, $s * 0.22))
            $fill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 16, 16, 18))
            $edge = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 64, 64, 70), [single] [math]::Max(1, $s / 40))
            $g.FillPath($fill, $tile)
            $g.DrawPath($edge, $tile)
            # 隧道拱门 + 尽头的一点光
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, [single] [math]::Max(1.6, $s * 0.085))
            $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
            $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
            $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
            $x = [single] ($s * 0.27); $aw = [single] ($s * 0.46); $top = [single] ($s * 0.24); $bottom = [single] ($s * 0.76)
            $arch = New-Object System.Drawing.Drawing2D.GraphicsPath
            $arch.AddLine($x, $bottom, $x, [single] ($top + $aw / 2))
            $arch.AddArc($x, $top, $aw, $aw, [single] 180, [single] 180)
            $arch.AddLine([single] ($x + $aw), [single] ($top + $aw / 2), [single] ($x + $aw), $bottom)
            $g.DrawPath($pen, $arch)
            $dot = [single] [math]::Max(2, $s * 0.13)
            $g.FillEllipse([System.Drawing.Brushes]::White, [single] ($s / 2 - $dot / 2), [single] ($bottom - $dot - $s * 0.07), $dot, $dot)
            $pen.Dispose(); $edge.Dispose(); $fill.Dispose(); $arch.Dispose(); $tile.Dispose()
        } finally { $g.Dispose() }
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        [void]$images.Add(@{ Size = $s; Bytes = $ms.ToArray() })
        $ms.Dispose()
    }
    $fs = [System.IO.File]::Create($Path)
    $bw = New-Object System.IO.BinaryWriter($fs)
    try {
        $bw.Write([uint16] 0); $bw.Write([uint16] 1); $bw.Write([uint16] $images.Count)
        $offset = 6 + 16 * $images.Count
        foreach ($img in $images) {
            $dim = $(if ($img.Size -ge 256) { 0 } else { $img.Size })
            $bw.Write([byte] $dim); $bw.Write([byte] $dim); $bw.Write([byte] 0); $bw.Write([byte] 0)
            $bw.Write([uint16] 1); $bw.Write([uint16] 32)
            $bw.Write([uint32] $img.Bytes.Length); $bw.Write([uint32] $offset)
            $offset += $img.Bytes.Length
        }
        foreach ($img in $images) { $bw.Write([byte[]] $img.Bytes) }
    } finally { $bw.Dispose() }
}

function Get-ShortcutPaths {
    $programs = Join-Path ([Environment]::GetFolderPath('Programs')) 'CAD-V1'
    return @(
        (Join-Path ([Environment]::GetFolderPath('Desktop')) $ShortcutName),
        (Join-Path $programs $ShortcutName)
    )
}

function Remove-Shortcuts {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $programsRoot = [Environment]::GetFolderPath('Programs')
    $paths = @(Get-ShortcutPaths)
    $paths += @($OldShortcutNames | ForEach-Object { Join-Path $desktop $_ })
    $paths += @($OldShortcutNames | ForEach-Object { Join-Path $programsRoot $_ })
    $paths += @((Join-Path $programsRoot $ShortcutName))
    foreach ($p in $paths) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } }
    $programsDir = Join-Path $programsRoot 'CAD-V1'
    if ((Test-Path -LiteralPath $programsDir) -and -not (Get-ChildItem -LiteralPath $programsDir -Force -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $programsDir -Force -ErrorAction SilentlyContinue
    }
}

function Install-Panel {
    Ensure-AppDir
    $target = Join-Path $AppDir 'tunnel-control.ps1'
    $appTarget = Join-Path $AppDir 'tunnel-app.ps1'
    $appSource = Join-Path (Split-Path -Parent $PSCommandPath) 'tunnel-app.ps1'
    $ssh = Resolve-Ssh
    $windowsUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    Write-Output '[1/5] 停止正在运行的旧守护进程…'
    [void](Stop-RunningDaemon)
    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($existing -and $existing.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue }

    Write-Output "[2/5] 复制程序到 $AppDir"
    if ($PSCommandPath -ne $target) { Copy-Item -LiteralPath $PSCommandPath -Destination $target -Force }
    Unblock-File -LiteralPath $target -ErrorAction SilentlyContinue
    if ((Test-Path -LiteralPath $appSource) -and ($appSource -ne $appTarget)) { Copy-Item -LiteralPath $appSource -Destination $appTarget -Force }
    foreach ($extra in @('lock-enable.sh', 'lock-disable.sh')) {
        $extraSource = Join-Path (Split-Path -Parent $PSCommandPath) $extra
        if (Test-Path -LiteralPath $extraSource) { Copy-Item -LiteralPath $extraSource -Destination (Join-Path $AppDir $extra) -Force }
    }
    Unblock-File -LiteralPath $appTarget -ErrorAction SilentlyContinue

    # VBS 必须用 UTF-16（带 BOM）保存：用户名含中文时 ASCII 会把路径写成 ???
    $launcher = Join-Path $AppDir 'run-hidden.vbs'
    $vbs = 'Set shell = CreateObject("WScript.Shell")' + "`r`n" +
        ('code = shell.Run("powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{0}"" -Action Run -PanelPort {1} -SshExecutable ""{2}""", 0, True)' -f $target, $PanelPort, $ssh) + "`r`n" +
        'WScript.Quit code' + "`r`n"
    Set-Content -LiteralPath $launcher -Value $vbs -Encoding Unicode

    $appLauncher = Join-Path $AppDir 'run-app.vbs'
    $vbsApp = 'Set shell = CreateObject("WScript.Shell")' + "`r`n" +
        ('shell.Run "powershell.exe -Sta -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{0}""", 0, False' -f $appTarget) + "`r`n"
    Set-Content -LiteralPath $appLauncher -Value $vbsApp -Encoding Unicode

    $icoPath = Join-Path $AppDir ('app-{0}.ico' -f $AppVersion)
    try { Write-AppIcon $icoPath } catch { Write-Output "  （图标生成失败，将使用默认图标：$($_.Exception.Message)）" }

    Write-Output '[3/5] 注册计划任务（登录时启动，崩溃自动重启）'
    try {
        if ($existing) { Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false }
        $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') -Argument ('//nologo "{0}"' -f $launcher)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $windowsUser
        $principal = New-ScheduledTaskPrincipal -UserId $windowsUser -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
            -Description 'CAD-V1 多 SSH 隧道管理器（守护进程）' | Out-Null
    } catch {
        if (-not (Test-IsAdmin)) { throw "注册计划任务失败：$($_.Exception.Message)。旧版本的任务可能由管理员创建，请以管理员身份重新运行一次安装。" }
        throw
    }

    Write-Output '[4/5] 创建桌面和开始菜单快捷方式'
    Remove-Shortcuts
    $shell = New-Object -ComObject WScript.Shell
    $programsDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'CAD-V1'
    if (-not (Test-Path -LiteralPath $programsDir)) { New-Item -ItemType Directory -Path $programsDir -Force | Out-Null }
    foreach ($path in (Get-ShortcutPaths)) {
        try {
            $lnk = $shell.CreateShortcut($path)
            $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
            $lnk.Arguments = ('//nologo "{0}"' -f $appLauncher)
            $lnk.WorkingDirectory = $AppDir
            if (Test-Path -LiteralPath $icoPath) { $lnk.IconLocation = "$icoPath,0" }
            $lnk.Description = 'CAD-V1 隧道'
            $lnk.Save()
        } catch { Write-Output "  （创建快捷方式失败：$path）" }
    }

    Write-Output '[5/5] 启动守护进程'
    Start-ScheduledTask -TaskName $TaskName -TaskPath '\'
    $found = $null
    for ($i = 0; $i -lt 80; $i++) { Start-Sleep -Milliseconds 250; $found = Resolve-PanelEndpoint; if ($found) { break } }
    if (-not $found) { throw "已安装，但守护进程没能启动。请查看日志：$PanelLog" }

    Write-Output ''
    Write-Output ("安装完成（v{0}）。双击桌面「隧道」打开管理界面。" -f $AppVersion)
    Write-Output ("当前隧道：{0} 条；守护进程端口 127.0.0.1:{1}" -f @($found.Status.profiles).Count, $found.Port)
}

function Uninstall-Panel {
    [void](Stop-RunningDaemon)
    $t = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($t) {
        try {
            if ($t.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue }
            Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
        } catch {
            throw "删除计划任务失败：$($_.Exception.Message)（如果是管理员创建的旧任务，请以管理员身份运行卸载）"
        }
    }
    Remove-Shortcuts
    Write-Output '已删除计划任务和快捷方式。'
    if ($Purge) {
        Start-Sleep -Milliseconds 500
        Remove-Item -LiteralPath $AppDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Output "已删除数据目录 $AppDir"
    } else {
        Write-Output "配置与日志保留在 $AppDir（加 -Purge 可一并删除）。"
    }
}

if ($Action -eq 'Run') { Start-DaemonLoop; return }

# 访问本机守护进程时绕过系统代理（Clash 等会设置系统代理）
try { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy } catch { }

switch ($Action) {
    'Start' {
        if (-not (Start-Daemon)) { throw "守护进程启动失败，请查看日志：$PanelLog" }
        $r = Invoke-PanelPost '/api/startall'
        if (-not $r.ok) { throw $r.error }
        Write-Output '已启动全部隧道。'
    }
    'Stop' {
        $found = Resolve-PanelEndpoint
        if ($found) {
            $r = Invoke-PanelPost '/api/stopall' $found
            if (-not $r.ok) { throw $r.error }
            Write-Output '已停止全部隧道（守护进程继续运行）。'
        } else { Write-Output '守护进程未运行。' }
    }
    'Restart' {
        [void](Stop-RunningDaemon)
        if (-not (Start-Daemon)) { throw "守护进程启动失败，请查看日志：$PanelLog" }
        Write-Output '守护进程已重启。'
    }
    'Status' {
        $found = Resolve-PanelEndpoint
        if (-not $found) { Write-Output '守护进程未运行。'; break }
        Write-Output ("守护进程 v{0} · PID {1} · 127.0.0.1:{2}" -f $found.Status.version, $found.Status.panelPid, $found.Port)
        $names = @{ running = '运行中'; connecting = '连接中'; retrying = '重试中'; stopped = '已停止' }
        foreach ($p in @($found.Status.profiles)) {
            $st = $names[[string] $p.state]
            if (-not $st) { $st = $p.state }
            Write-Output ("  [{0}] {1,-20} 本机 {2,-5} → 服务器 {3,-5}  {4}" -f $st, $p.alias, $p.localPort, $p.remotePort, $p.lastEvent)
        }
    }
    'Open' {
        if (-not (Start-Daemon)) { throw '守护进程启动失败。' }
        $appLauncher = Join-Path $AppDir 'run-app.vbs'
        if (Test-Path -LiteralPath $appLauncher) {
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('//nologo "{0}"' -f $appLauncher) -WindowStyle Hidden
        }
    }
    'Install' { Install-Panel }
    'Uninstall' { Uninstall-Panel }
}
