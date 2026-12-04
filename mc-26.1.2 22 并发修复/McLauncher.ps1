#requires -Version 5.1
<#
    McLauncher.ps1 —— Minecraft Java 26.1.2 + OptiFine 26.1.2_HD_U_K1_pre2 一键启动器
    设计目标：无核显 / 无独立显卡的服务器（AMD EPYC）上，用 CPU 软件渲染跑起来。

    第一次运行：装 JDK 25 -> 下原版 26.1.2 -> 下资源 -> 装 Mesa 软渲染 -> 装 OptiFine -> 启动
    之后运行  ：只做完整性校验（离线，不联网）-> 直接启动

    入口是 ..\start-minecraft.bat，一般不用直接调这个脚本。
#>
[CmdletBinding()]
param(
    [switch]$ForceUpdate,        # 强制重新校验官方版本清单 / 重下缺失文件
    [switch]$DeepVerify,         # 完整性校验时额外做 SHA1 比对（慢，但最严格）
    [switch]$CheckOnly,          # 只校验不启动
    [switch]$DryRun,             # 只打印启动命令行，不真的启动
    [switch]$ReinstallOptiFine,  # 强制重跑 OptiFine 安装器
    [switch]$SkipOptiFine,       # 本次启动原版（不加载 OptiFine）
    [switch]$Setup,              # 重新打开设置向导（改目录/名字/版本/OptiFine）
    [string]$GameDir = '',       # 直接指定 .minecraft 目录（覆盖配置文件）
    [switch]$NoMirror,           # 本次改用 Mojang 官方源（镜像出问题时的逃生门）
    [switch]$SpeedTest,          # 测下载速度：1/8/16/32/64 线程各跑一遍
    [switch]$SelfTest            # 跑内置自检（不需要联网）
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
Set-StrictMode -Version 2.0

# Windows Server / 老系统上 PowerShell 5.1 默认可能还是 TLS 1.0，Mojang / OptiFine / Adoptium 都会拒连
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch { }

# =====================================================================
#  常量
# =====================================================================
$script:AppName        = 'Minecraft Launcher'
$script:AppVersion     = '1.0'
$script:BuildTag       = '2026-11-29 log-window'
$script:VersionManifestUrl = 'https://launchermeta.mojang.com/mc/game/version_manifest_v2.json'
$script:ResourceBaseUrl    = 'https://resources.download.minecraft.net/'
$script:MesaApiUrl     = 'https://api.github.com/repos/pal1000/mesa-dist-win/releases/latest'

$script:Root       = $PSScriptRoot
$script:GameDir    = $null
$script:StateDir   = Join-Path $script:Root 'state'
$script:LogDir     = Join-Path $script:Root 'logs'
$script:LogFile    = $null
$script:Config     = @{}
$script:Arch       = 'x86_64'
$script:Downloaded = 0
$script:LastPercent = -1
$script:ProgState = $null
$script:ProgUseConsoleWidth = $true
$script:ParallelDownload = $true
$script:SourceMode = $null
$script:MirrorFails = 0
$script:MirrorList = @()
$script:MirrorIndex = 0
$script:MirrorChecked = $false
$script:MirrorFailLimit = 3
$script:ForceOfficial = $false
$script:SkipSourceProbe = $false
$script:RangeSupport = [hashtable]::new()

# 网络层调优：连接复用 + 关掉 100-continue（每个请求能省一次往返）
try {
    [System.Net.ServicePointManager]::DefaultConnectionLimit = 16
    [System.Net.ServicePointManager]::Expect100Continue = $false
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor [System.Net.SecurityProtocolType]::Tls11
} catch { }
$script:HmclIsoCache = $null
$script:IsoCache = @{}
$script:NeedSoftGlCache = $null

# =====================================================================
#  基础工具
# =====================================================================
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    # 进度行是原地刷新的，打日志前先把它清掉，否则会串在一起
    if ($script:ProgState -and $script:ProgState.Active) { Complete-Progress }
    $ts   = Get-Date -Format 'HH:mm:ss'
    $line = '[{0}] [{1,-5}] {2}' -f $ts, $Level, $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        'STEP'  { Write-Host ''; Write-Host $line -ForegroundColor Cyan }
        default { Write-Host $line }
    }
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }
}

function Write-Step([string]$Text) { Write-Log "== $Text ==" 'STEP' }

function Resolve-FullPath {
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path $script:Root $Path))
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Read-JsonFile {
    param([string]$Path)
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    return ($raw | ConvertFrom-Json)
}

function Get-FileSha1 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $fs  = [System.IO.File]::OpenRead($Path)
    try   { $bytes = $sha.ComputeHash($fs) }
    finally { $fs.Dispose(); $sha.Dispose() }
    return [System.BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
}

function Get-BytesSha1 {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try   { $hash = $sha.ComputeHash($Bytes) }
    finally { $sha.Dispose() }
    return [System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
}

# =====================================================================
#  下载进度显示：单行原地刷新（百分比 / 已下大小 / 实时速度 / 剩余时间）
# =====================================================================
function Format-Bytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:0.00} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:0.0} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:0} KB' -f ($Bytes / 1KB)) }
    return ('{0:0} B' -f $Bytes)
}

function Format-Eta {
    param([double]$Seconds)
    if ([double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds) -or $Seconds -lt 0) { return '--:--' }
    if ($Seconds -gt 86399) { return '>1d' }
    if ($Seconds -ge 3600) { return ('{0:0}h{1:00}m' -f [math]::Floor($Seconds / 3600), [math]::Floor(($Seconds % 3600) / 60)) }
    return ('{0:0}m{1:00}s' -f [math]::Floor($Seconds / 60), [math]::Floor($Seconds % 60))
}

function Reset-ProgressState {
    $script:ProgState = [pscustomobject]@{
        Active     = $false
        Width      = 0
        MaxWidth   = 110
        StartTime  = Get-Date
        LastTime   = Get-Date
        LastDone   = [long]0
        Speed      = 0.0
        LastRender = [datetime]::MinValue
        LastRedirect = [datetime]::MinValue
    }
    try {
        $w = $Host.UI.RawUI.WindowSize.Width
        if ($w -gt 30) { $script:ProgState.MaxWidth = $w - 1 }
    } catch { }
}

function Complete-Progress {
    if ($script:ProgState -and $script:ProgState.Active) {
        Write-Host ''
        $script:ProgState.Active = $false
        $script:ProgState.Width = 0
    }
}

# 中日韩字符占两列，命令行按列宽算才不会换行把速度挤到屏幕外
function Get-CharWidth {
    param([char]$Ch)
    $c = [int]$Ch
    if (($c -ge 0x1100 -and $c -le 0x115F) -or
        ($c -ge 0x2E80 -and $c -le 0xA4CF) -or
        ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
        ($c -ge 0xF900 -and $c -le 0xFAFF) -or
        ($c -ge 0xFE30 -and $c -le 0xFE6F) -or
        ($c -ge 0xFF00 -and $c -le 0xFF60) -or
        ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { return 2 }
    return 1
}

function Get-DisplayWidth {
    param([string]$Text)
    if (-not $Text) { return 0 }
    $w = 0
    foreach ($ch in $Text.ToCharArray()) { $w += (Get-CharWidth $ch) }
    return $w
}

function Truncate-ToWidth {
    param([string]$Text, [int]$MaxWidth)
    if (-not $Text -or $MaxWidth -le 0) { return '' }
    $w = 0
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $cw = Get-CharWidth $ch
        if (($w + $cw) -gt $MaxWidth) { break }
        [void]$sb.Append($ch)
        $w += $cw
    }
    return $sb.ToString()
}

# 拼一行进度。顺序刻意把**速度**放在前面：窗口再窄也不会被截掉。
function Format-ProgressLine {
    param(
        [string]$Label = '',
        [double]$Pct = 0,
        [string]$Bar = '',
        [string]$SpeedTxt = '0 B',
        [string]$SizeTxt = '',
        [string]$Eta = '',
        [int]$MaxWidth = 110,
        [string]$Extra = ''
    )

    $speedPart = $SpeedTxt + '/s'

    # 从宽到窄三档退让，速度始终保留
    $lvl1 = ('[{0}] {1,5:0.0}%   {2}   {3}   ETA {4}{5}' -f $Bar, $Pct, $speedPart, $SizeTxt, $Eta, $Extra)
    $lvl2 = ('[{0}] {1,5:0.0}%   {2}' -f $Bar, $Pct, $speedPart)
    $lvl3 = ('{0,5:0.0}%  {1}' -f $Pct, $speedPart)

    $tail = $lvl3
    foreach ($cand in @($lvl1, $lvl2)) {
        if ((Get-DisplayWidth ('  ' + $cand)) -le $MaxWidth) { $tail = $cand; break }
    }

    $room = $MaxWidth - 2 - (Get-DisplayWidth $tail) - 1
    if ($Label -and $room -ge 8) {
        if ((Get-DisplayWidth $Label) -gt $room) { $Label = Truncate-ToWidth $Label $room }
        return ('  ' + $Label + ' ' + $tail)
    }
    return ('  ' + $tail)
}

function Write-ProgressLine {
    param([string]$Label, [long]$Done, [long]$Total, [string]$Extra = '')

    if (-not $script:ProgState) { Reset-ProgressState }
    $st = $script:ProgState
    $now = Get-Date

    if (-not $st.Active) {
        $st.Active = $true
        $st.StartTime = $now
        $st.LastTime = $now
        $st.LastDone = $Done
        $st.Speed = 0.0
        $st.LastRender = [datetime]::MinValue
    }

    # 速度：先算瞬时值，再做指数平滑，避免数字乱跳
    $dt = ($now - $st.LastTime).TotalSeconds
    if ($dt -ge 0.2) {
        $inst = ($Done - $st.LastDone) / $dt
        if ($inst -lt 0) { $inst = 0 }
        if ($st.Speed -le 0) { $st.Speed = $inst } else { $st.Speed = 0.75 * $st.Speed + 0.25 * $inst }
        $st.LastTime = $now
        $st.LastDone = $Done
    }
    # 刚开始那一下还没平滑值时，先用平均速度垫上，别显示 0
    if ($st.Speed -le 0 -and $Done -gt 0) {
        $el = ($now - $st.StartTime).TotalSeconds
        if ($el -gt 0.3) { $st.Speed = $Done / $el }
    }

    # 限流：最多约 8 次/秒
    if (($now - $st.LastRender).TotalMilliseconds -lt 120) { return }
    $st.LastRender = $now

    $pct = 0.0
    if ($Total -gt 0) { $pct = 100.0 * $Done / $Total }
    if ($pct -gt 100) { $pct = 100 }
    if ($pct -lt 0) { $pct = 0 }

    $barW = 22
    $fill = [int][math]::Round($barW * $pct / 100.0)
    if ($fill -gt $barW) { $fill = $barW }
    $bar = ('#' * $fill) + ('-' * ($barW - $fill))

    $sizeTxt = Format-Bytes $Done
    if ($Total -gt 0) { $sizeTxt = (Format-Bytes $Done) + ' / ' + (Format-Bytes $Total) }

    $eta = '--:--'
    if ($Total -gt 0 -and $st.Speed -gt 1024) { $eta = Format-Eta (($Total - $Done) / $st.Speed) }

    $maxW = $st.MaxWidth
    if ($script:ProgUseConsoleWidth -ne $false) {
        try {
            $w2 = $Host.UI.RawUI.WindowSize.Width
            if ($w2 -gt 20) { $maxW = $w2 - 1; $st.MaxWidth = $maxW }
        } catch { }
    }
    if ($maxW -lt 20) { $maxW = 20 }

    # 输出被重定向（没有 \r 覆盖能力）时就别刷屏了，2 秒一行
    if ([Console]::IsOutputRedirected) {
        if (-not $st.PSObject.Properties['LastRedirect']) {
            $st | Add-Member -NotePropertyName LastRedirect -NotePropertyValue ([datetime]::MinValue) -Force
        }
        if (($now - $st.LastRedirect).TotalSeconds -lt 2) { return }
        $st.LastRedirect = $now
        $tmpLine = Format-ProgressLine -Label $Label -Pct $pct -Bar $bar `
                                       -SpeedTxt (Format-Bytes $st.Speed) -SizeTxt $sizeTxt `
                                       -Eta $eta -MaxWidth $maxW -Extra $Extra
        Write-Host $tmpLine
        return
    }

    $line = Format-ProgressLine -Label $Label -Pct $pct -Bar $bar `
                                -SpeedTxt (Format-Bytes $st.Speed) -SizeTxt $sizeTxt `
                                -Eta $eta -MaxWidth $maxW -Extra $Extra

    # 关键：绝对不能超过窗口宽度。超了终端会自动换行，下一帧的 \r 就跑到新行上，
    # 结果每刷新一次就多一行，屏幕疯狂滚动——既难看又拖慢下载（终端重绘很贵）。
    $lw = Get-DisplayWidth $line
    if ($lw -gt $maxW) {
        $line = Truncate-ToWidth $line $maxW
        $lw = Get-DisplayWidth $line
    }

    # 擦掉上一帧多出来的尾巴，但只能补到窗口宽度为止
    $cap = [Math]::Min($st.Width, $maxW)
    if ($lw -lt $cap) {
        $line = $line + (' ' * ($cap - $lw))
        $lw = $cap
    }
    $st.Width = $lw

    Write-Host ("`r" + $line) -NoNewline
}

# 单文件下载：流式读取，边下边显示速度；带重试和 SHA1 校验
# 分片并行下载器：.NET 线程池直接读流，进度靠外部轮询，不需要 runspace
if (-not ('AlfNet.SegDownload' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Threading;

namespace AlfNet
{
    public class SegDownload
    {
        private long _done;
        private int _running;
        private volatile string _error;

        public long Done { get { return Interlocked.Read(ref _done); } }
        public string Error { get { return _error; } }
        public bool Running { get { return Thread.VolatileRead(ref _running) > 0; } }

        public void Start(string url, string basePath, long total, int segments)
        {
            if (segments < 1) segments = 1;
            Interlocked.Exchange(ref _running, segments);
            long per = total / segments + 1;
            for (int i = 0; i < segments; i++)
            {
                long start = i * per;
                long end = start + per - 1;
                if (end > total - 1) end = total - 1;
                if (start > end) { Interlocked.Decrement(ref _running); continue; }
                long s = start, e = end;
                string path = basePath + ".p" + i;
                Thread t = new Thread(delegate() { Fetch(url, s, e, path); });
                t.IsBackground = true;
                t.Start();
            }
        }

        private void Fetch(string url, long start, long end, string path)
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                req.AddRange(start, end);
                req.Timeout = 60000;
                req.ReadWriteTimeout = 300000;
                req.UserAgent = "Mozilla/5.0 mc-launcher/1.0";
                req.ServicePoint.ConnectionLimit = 64;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (Stream s = resp.GetResponseStream())
                using (FileStream fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
                {
                    byte[] buf = new byte[131072];
                    int n;
                    while ((n = s.Read(buf, 0, buf.Length)) > 0)
                    {
                        fs.Write(buf, 0, n);
                        Interlocked.Add(ref _done, n);
                    }
                }
            }
            catch (Exception ex)
            {
                _error = ex.Message;
            }
            finally
            {
                Interlocked.Decrement(ref _running);
            }
        }
    }
}
'@
}

# 探测服务器是否支持 Range，返回文件总大小（不支持返回 0）
function Get-UrlTotalSize {
    param([string]$Url)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        if ($req -is [System.Net.HttpWebRequest]) {
            $req.AddRange(0, 0)
            $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) mc-launcher/1.0'
            $req.Timeout = 20000
            $req.ReadWriteTimeout = 20000
            $req.AllowAutoRedirect = $true
            $req.ServicePoint.ConnectionLimit = 8
        }
        $resp = $req.GetResponse()
        try {
            if ($resp.StatusCode -ne [System.Net.HttpStatusCode]::PartialContent) { return 0 }
            $cr = [string]$resp.Headers['Content-Range']
            if ($cr -match '/(\d+)\s*$') { return [long]$Matches[1] }
        } finally { $resp.Close() }
    } catch {
        try { Write-Log ("Range 探测失败：{0}" -f $_.Exception.Message) 'WARN' } catch { }
    }
    return 0
}

# 大文件切几片：按 8MB 一片算，夹在 2 .. min(download_threads, 16) 之间
function Get-SegmentCount {
    param([long]$Size, [int]$Threads = 0)
    if ($Threads -le 0) { $Threads = Get-DownloadThreads }
    if ($Threads -gt 64) { $Threads = 64 }
    if ($Threads -lt 2) { $Threads = 2 }
    $n = [int]($Size / 8MB)
    if ($n -lt 2) { $n = 2 }
    if ($n -gt $Threads) { $n = $Threads }
    return $n
}

# 大文件分片并行：一条连接 500KB/s 的话，8 条就是好几 MB/s
function Save-RemoteFileParallel {
    param(
        [string]$Url,
        [string]$Destination,
        [string]$Sha1 = '',
        [long]$Size = 0,
        [string]$Label = '',
        [int]$Segments = 0,
        [string]$OfficialUrl = ''
    )
    if (-not $Label) { $Label = Split-Path -Leaf $Destination }
    Ensure-Directory (Split-Path -Parent $Destination)

    # Range 支持是按主机判定的：BMCLAPI 会 302 到各节点，有的节点不认 Range。
    # 每个主机只探一次，不支持就整类文件走单连接（省掉每个文件白探一次的开销）
    $hostKey = ''
    try {
        $h0 = ([uri]$Url).Host
        $prefix = '/'
        if ($Url -match '^https?://[^/]+(/[A-Za-z0-9\-_]+/)') { $prefix = $Matches[1] }
        $hostKey = $h0 + $prefix      # 同一镜像的 /maven 和 /assets 端点不同，分开判定
    } catch { }
    if ($hostKey) {
        if (-not $script:RangeSupport.ContainsKey($hostKey)) {
            $probeTotal = Get-UrlTotalSize $Url
            $script:RangeSupport[$hostKey] = ($probeTotal -gt 0)
            if ($script:RangeSupport[$hostKey]) {
                Write-Log ("{0} 支持 Range，大文件走分片并行" -f $hostKey) 'OK'
            } else {
                Write-Log ("{0} 不支持 Range，大文件改单连接" -f $hostKey) 'WARN'
            }        }
        if (-not $script:RangeSupport[$hostKey]) {
            # 镜像不支持 Range 时，大文件改走官方地址——官方的分片通常比镜像单连接快
            if ($OfficialUrl -and $OfficialUrl -ne $Url) {
                Write-Log ("{0} 不支持 Range，大文件改用官方地址分片下载" -f $hostKey) 'WARN'
                return (Save-RemoteFileParallel -Url $OfficialUrl -Destination $Destination -Sha1 $Sha1 -Size $Size -Label $Label -Segments $Segments)
            }
            return (Save-RemoteFileSingle -Url $Url -Destination $Destination -Sha1 $Sha1 -Size $Size -Label $Label)
        }
    }

    $total = [long]$Size
    if ($total -le 0) { $total = Get-UrlTotalSize $Url }
    if ($total -le 0) {
        Write-Log ("拿不到文件大小，退回单连接：{0}" -f $Label) 'WARN'
        return (Save-RemoteFileSingle -Url $Url -Destination $Destination -Sha1 $Sha1 -Size $Size -Label $Label)
    }

    if ($Segments -le 0) {
        $Segments = Get-SegmentCount -Size $total
    }

    $base = $Destination + '.seg'

    $dl = New-Object AlfNet.SegDownload
    $dl.Start($Url, $base, $total, $Segments)
    while ($dl.Running) {
        Write-ProgressLine -Label $Label -Done $dl.Done -Total $total
        Start-Sleep -Milliseconds 250
    }
    Write-ProgressLine -Label $Label -Done $total -Total $total
    Complete-Progress

    if ($dl.Error) {
        Remove-Item -LiteralPath ($base + '.p*') -Force -ErrorAction SilentlyContinue
        throw ("分片下载失败：{0}" -f $dl.Error)
    }

    # 合并分片
    $tmp = $Destination + '.part'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $out = [System.IO.File]::Create($tmp)
    try {
        for ($i = 0; $i -lt $Segments; $i++) {
            $p = $base + '.p' + $i
            if (-not (Test-Path -LiteralPath $p)) { continue }
            $in = [System.IO.File]::OpenRead($p)
            try { $in.CopyTo($out, 131072) } finally { $in.Dispose() }
            Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        }
    } finally { $out.Dispose() }

    $actual = (Get-Item -LiteralPath $tmp).Length
    if ($Size -gt 0 -and $actual -ne $Size) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw ("大小不符：期望 $Size，实际 $actual")
    }
    if ($Sha1 -and (Get-FileSha1 $tmp) -ne $Sha1) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw 'SHA1 校验失败'
    }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
    Move-Item -LiteralPath $tmp -Destination $Destination -Force
}

# 入口：大文件自动走分片，失败退回单连接
# =====================================================================
#  下载源：官方 / 国内镜像（BMCLAPI）

# 真拉 128KB 测吞吐。TCP 延迟不靠谱：Mojang 的 CDN 连得快但传得慢

# 快速判断一个地址通不通（只取 1KB）
function Test-UrlAlive {
    param([string]$Url, [int]$TimeoutMs = 8000)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        if ($req -is [System.Net.HttpWebRequest]) {
            $req.AddRange(0, 1023)
            $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) mc-launcher/1.0'
            $req.Timeout = $TimeoutMs
            $req.ReadWriteTimeout = $TimeoutMs
            $req.AllowAutoRedirect = $true
        }
        $resp = $req.GetResponse()
        try { return ([int]$resp.StatusCode -ge 200 -and [int]$resp.StatusCode -lt 400) }
        finally { $resp.Close() }
    } catch {
        return $false
    }
}

# 测一个主机的 TCP 连接延迟（取 3 次里最快的一次），连不上返回 -1
function Test-HostLatency {
    param([string]$HostName, [int]$Port = 443)
    $h = $HostName
    try { if ($h -match '^https?://') { $h = ([uri]$h).Host } } catch { }
    if (-not $h) { return -1 }

    $best = -1
    for ($i = 0; $i -lt 2; $i++) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $c = New-Object System.Net.Sockets.TcpClient
            $iar = $c.BeginConnect($h, $Port, $null, $null)
            if (-not $iar.AsyncWaitHandle.WaitOne(2000)) { $c.Close(); continue }
            $c.EndConnect($iar)
            $sw.Stop()
            $c.Close()
            $ms = [int]$sw.ElapsedMilliseconds
            if ($best -lt 0 -or $ms -lt $best) { $best = $ms }
            if ($best -le 60) { break }
        } catch { }
    }
    return $best
}

# 按延迟选源：默认镜像，官方更快（或镜像连不上）就用官方
function Select-SourceByLatency {
    param([int]$MirrorMs, [int]$OfficialMs)
    if ($MirrorMs -lt 0 -and $OfficialMs -ge 0) { return 'official' }
    if ($MirrorMs -ge 0 -and $OfficialMs -ge 0 -and $OfficialMs -lt $MirrorMs) { return 'official' }
    return 'mirror'
}

function Get-SourceMode {
    if ($script:SourceMode) { return $script:SourceMode }

    if ($script:ForceOfficial) {
        $script:SourceMode = 'official'
        Write-Log '下载源：Mojang 官方（-NoMirror 指定）' 'OK'
        return 'official'
    }

    # 默认先用 BMCLAPI；只有明确写 official 才一开始就走官方
    $cfg = ('' + (Get-Cfg 'download_source' 'mirror')).Trim().ToLowerInvariant()

    if ($cfg -eq 'official') {
        $script:SourceMode = 'official'
        Write-Log '下载源：Mojang 官方（config.ini 里写的是 official，想用镜像改成 mirror）' 'OK'
        return 'official'
    }

    $mh = Get-MirrorHost
    if (-not $mh) {
        $script:SourceMode = 'official'
        Write-Log '镜像已判定不可用，下载源：Mojang 官方' 'WARN'
        return 'official'
    }

    # 开始下载前先测一次延迟：默认用镜像，但官方明显更快就用官方
    if (-not $script:SkipSourceProbe) {
        Write-Log '测延迟：镜像 vs 官方 ……'
        $latM = Test-HostLatency $mh
        $latO = Test-HostLatency 'piston-meta.mojang.com'

        $mt = '连不上'
        if ($latM -ge 0) { $mt = "$latM ms" }
        $ot = '连不上'
        if ($latO -ge 0) { $ot = "$latO ms" }

        $useOfficial = ((Select-SourceByLatency -MirrorMs $latM -OfficialMs $latO) -eq 'official')

        if ($useOfficial) {
            $script:SourceMode = 'official'
            Write-Log ("测延迟：镜像 {0} / 官方 {1} → 官方更快，本次全部走官方源" -f $mt, $ot) 'OK'
            return 'official'
        }

        Write-Log ("测延迟：镜像 {0} / 官方 {1} → 用镜像" -f $mt, $ot) 'OK'
    }

    $script:SourceMode = 'mirror'
    Write-Log ('下载源：镜像 ' + $mh + '（连续失败 ' + $script:MirrorFailLimit + ' 次自动回官方）') 'OK'
    return 'mirror'
}

# 镜像主机：按配置顺序轮换，全挂了才回官方
function Get-MirrorHost {
    if ($script:MirrorList.Count -eq 0) {
        $raw = '' + (Get-Cfg 'download_mirror' 'bmclapi2.bangbang93.com')
        $script:MirrorList = @($raw.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($script:MirrorList.Count -eq 0) { $script:MirrorList = @('bmclapi2.bangbang93.com') }
    }
    if ($script:MirrorIndex -ge $script:MirrorList.Count) { return $null }
    return [string]$script:MirrorList[$script:MirrorIndex]
}

# 把 Mojang 的地址改写成镜像地址（规则按 BMCLAPI 官方文档）
#   libraries.minecraft.net / maven.fabricmc.net / forge maven → /maven/
#   resources.download.minecraft.net                          → /assets/
#   piston-meta / piston-data / launchermeta / launcher       → 只换域名，路径不变
#   meta.fabricmc.net                                         → /fabric-meta
function ConvertTo-SourceUrl {
    param([string]$Url)
    if (-not $Url) { return $Url }
    if ((Get-SourceMode) -ne 'mirror') { return $Url }

    $mh = Get-MirrorHost
    if (-not $mh) { return $Url }
    $base = 'https://' + $mh

    $u = $Url
    $u = $u -replace '^https?://libraries\.minecraft\.net/',            ($base + '/maven/')
    $u = $u -replace '^https?://maven\.fabricmc\.net/',                 ($base + '/maven/')
    $u = $u -replace '^https?://maven\.minecraftforge\.net/',           ($base + '/maven/')
    $u = $u -replace '^https?://files\.minecraftforge\.net/maven/',     ($base + '/maven/')
    $u = $u -replace '^https?://maven\.neoforged\.net/releases/',       ($base + '/maven/')
    $u = $u -replace '^https?://resources\.download\.minecraft\.net/',  ($base + '/assets/')
    $u = $u -replace '^https?://(piston-meta|piston-data)\.mojang\.com/',($base + '/')
    $u = $u -replace '^https?://launchermeta\.mojang\.com/',            ($base + '/')
    $u = $u -replace '^https?://launcher\.mojang\.com/',                ($base + '/')
    $u = $u -replace '^https?://meta\.fabricmc\.net/',                  ($base + '/fabric-meta/')
    return $u
}

function Save-RemoteFile {
    param(
        [string]$Url,
        [string]$Destination,
        [string]$Sha1 = '',
        [long]$Size = 0,
        [int]$Retries = 3,
        [string]$Label = ''
    )

    $origUrl = $Url
    $Url = ConvertTo-SourceUrl $Url

    try {
        if ($script:ParallelDownload -ne $false -and $Url -match '^https?://' -and $Size -ge 8MB) {
            Save-RemoteFileParallel -Url $Url -Destination $Destination -Sha1 $Sha1 -Size $Size -Label $Label -OfficialUrl $origUrl
        } else {
            Save-RemoteFileSingle -Url $Url -Destination $Destination -Sha1 $Sha1 -Size $Size -Retries $Retries -Label $Label
        }
        $script:MirrorFails = 0
        return
    } catch {
        if ($Url -ne $origUrl) {
            # 连续失败到阈值就换下一个镜像；没有下一个就用官方，本次不再碰镜像
            $script:MirrorFails++
            if ($script:MirrorFails -ge $script:MirrorFailLimit) {
                $script:MirrorFails = 0
                $script:MirrorIndex++
                $nextHost = Get-MirrorHost
                if ($nextHost) {
                    Write-Log ("镜像连续失败 {0} 次，切换到 {1}" -f $script:MirrorFailLimit, $nextHost) 'WARN'
                } else {
                    Write-Log ("镜像连续失败 {0} 次，本次运行改用官方源" -f $script:MirrorFailLimit) 'WARN'
                }
            }
            Write-Log ("镜像下载失败，改用官方源重试：{0}" -f $_.Exception.Message) 'WARN'
            if ($script:ParallelDownload -ne $false -and $origUrl -match '^https?://' -and $Size -ge 8MB) {
                Save-RemoteFileParallel -Url $origUrl -Destination $Destination -Sha1 $Sha1 -Size $Size -Label $Label
            } else {
                Save-RemoteFileSingle -Url $origUrl -Destination $Destination -Sha1 $Sha1 -Size $Size -Retries $Retries -Label $Label
            }
            return
        }
        throw
    }
}

function Save-RemoteFileSingle {
    param(
        [string]$Url,
        [string]$Destination,
        [string]$Sha1 = '',
        [long]$Size = 0,
        [int]$Retries = 3,
        [string]$Label = ''
    )
    if ((Test-Path -LiteralPath $Destination) -and $Sha1) {
        if ((Get-Item -LiteralPath $Destination).Length -eq $Size -or $Size -eq 0) {
            if ((Get-FileSha1 $Destination) -eq $Sha1) { return }
        }
    }
    $dir = Split-Path -Parent $Destination
    Ensure-Directory $dir
    $tmp = "$Destination.part"
    if (-not $Label) { $Label = Split-Path -Leaf $Destination }
    $lastErr = $null

    for ($i = 1; $i -le $Retries; $i++) {
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            Complete-Progress

            $req = [System.Net.WebRequest]::Create($Url)
            if ($req -is [System.Net.HttpWebRequest]) {
                $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) mc-launcher/1.0'
                $req.AllowAutoRedirect = $true
                $req.Timeout = 60000
                $req.ReadWriteTimeout = 300000
            }

            $resp = $req.GetResponse()
            try {
                $total = [long]$resp.ContentLength
                if ($total -le 0) { $total = [long]$Size }

                $inS = $resp.GetResponseStream()
                $outS = [System.IO.File]::Create($tmp)
                try {
                    $buf  = New-Object byte[] 131072
                    $done = [long]0
                    while ($true) {
                        $n = $inS.Read($buf, 0, $buf.Length)
                        if ($n -le 0) { break }
                        $outS.Write($buf, 0, $n)
                        $done += $n
                        Write-ProgressLine -Label $Label -Done $done -Total $total
                    }
                } finally {
                    $outS.Dispose()
                    $inS.Dispose()
                }
            } finally {
                $resp.Close()
            }
            Complete-Progress

            $actual = (Get-Item -LiteralPath $tmp).Length
            if ($Size -gt 0 -and $actual -ne $Size) { throw "大小不符：期望 $Size，实际 $actual" }
            if ($Sha1 -and (Get-FileSha1 $tmp) -ne $Sha1) { throw 'SHA1 校验失败' }
            if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
            Move-Item -LiteralPath $tmp -Destination $Destination -Force
            return
        } catch {
            Complete-Progress
            $lastErr = $_.Exception.Message
            if (Test-Path -LiteralPath $tmp) { try { Remove-Item -LiteralPath $tmp -Force } catch { } }
            if ($i -lt $Retries) {
                Write-Log ("下载重试 {0}/{1}：{2}" -f $i, $Retries, $lastErr) 'WARN'
                Start-Sleep -Seconds (2 * $i)
            }
        }
    }
    throw "下载失败（$Retries 次）：$Url`n  -> $lastErr"
}

# =====================================================================
#  启动规则（Mojang 版本 JSON 里的 rules / arguments）
# =====================================================================
function Test-OsVersionRange {
    param($Range)
    $cur = [Environment]::OSVersion.Version
    if ($Range.PSObject.Properties['min']) {
        $min = [version]$Range.min
        if ($cur -lt $min) { return $false }
    }
    if ($Range.PSObject.Properties['max']) {
        $max = [version]$Range.max
        if ($cur -gt $max) { return $false }
    }
    return $true
}

function Test-RuleSet {
    param($Rules)
    if ($null -eq $Rules) { return $true }
    $arr = @($Rules)
    if ($arr.Count -eq 0) { return $true }

    $allowed = $false
    foreach ($r in $arr) {
        $match = $true
        if ($r.PSObject.Properties['os']) {
            $os = $r.os
            if ($os.PSObject.Properties['name'] -and $os.name -ne 'windows') { $match = $false }
            if ($match -and $os.PSObject.Properties['arch']) {
                if ($os.arch -ne $script:Arch) { $match = $false }
            }
            if ($match -and $os.PSObject.Properties['versionRange']) {
                if (-not (Test-OsVersionRange $os.versionRange)) { $match = $false }
            }
        }
        if ($match -and $r.PSObject.Properties['features']) {
            # 本启动器不使用任何可选功能（demo / 自定义分辨率 / 快速进入）
            foreach ($p in $r.features.PSObject.Properties) {
                if ($p.Value -ne $false) { $match = $false; break }
            }
        }
        if ($match) {
            if ($r.action -eq 'allow') { $allowed = $true } else { $allowed = $false }
        }
    }
    return $allowed
}

# 从 Maven 坐标推导库文件相对路径（OptiFine 这类库常常不带 downloads 段）
function Get-MavenRelativePath {
    param([string]$Name)
    $p = $Name -split ':'
    if ($p.Count -lt 3) { return $null }
    $group = $p[0]; $artifact = $p[1]; $ver = $p[2]
    $classifier = ''
    if ($p.Count -ge 4 -and $p[3]) { $classifier = $p[3] }
    $file = "$artifact-$ver"
    if ($classifier) { $file = "$file-$classifier" }
    return (($group -replace '\.', '/') + "/$artifact/$ver/$file.jar")
}

function Test-LibraryAllowed {
    param($Library)
    $rules = $null
    if ($Library.PSObject.Properties['rules']) { $rules = $Library.rules }
    if (-not (Test-RuleSet $rules)) { return $false }

    $name = [string]$Library.name
    if ($name -match ':natives-([A-Za-z0-9\-]+)$') {
        $want = switch ($script:Arch) {
            'x86_64' { 'natives-windows' }
            'arm64'  { 'natives-windows-arm64' }
            'x86'    { 'natives-windows-x86' }
            default  { 'natives-windows' }
        }
        if (('natives-' + $Matches[1]) -ne $want) { return $false }
    }
    return $true
}

function Expand-ArgumentList {
    param($List, [hashtable]$Variables)
    $result = New-Object System.Collections.ArrayList
    if ($null -eq $List) { return @() }
    foreach ($el in @($List)) {
        if ($null -eq $el) { continue }
        if ($el -is [string]) { [void]$result.Add($el); continue }
        if ($el.PSObject.Properties['rules']) {
            if (-not (Test-RuleSet $el.rules)) { continue }
        }
        if ($el.PSObject.Properties['value']) {
            $v = $el.value
            if ($v -is [string] -or $v -is [int] -or $v -is [long]) {
                [void]$result.Add([string]$v)
            } else {
                foreach ($x in @($v)) { [void]$result.Add([string]$x) }
            }
        }
    }
    $final = New-Object System.Collections.ArrayList
    foreach ($a in $result) {
        $s = $a
        foreach ($k in $Variables.Keys) {
            $s = $s.Replace('${' + $k + '}', [string]$Variables[$k])
        }
        [void]$final.Add($s)
    }
    return $final.ToArray()
}

# =====================================================================
#  INI 配置
# =====================================================================
function Read-IniFile {
    param([string]$Path)
    $res = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $res }
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $t = $line.Trim()
        if ($t -eq '') { continue }
        if ($t.StartsWith('#') -or $t.StartsWith(';') -or $t.StartsWith('[')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $t.Substring(0, $i).Trim().ToLowerInvariant()
        $v = $t.Substring($i + 1).Trim()
        if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        $res[$k] = $v
    }
    return $res
}

function Get-Cfg {
    param([string]$Key, [string]$Default)
    if ($script:Config.ContainsKey($Key) -and $script:Config[$Key] -ne '') { return $script:Config[$Key] }
    return $Default
}

function Get-CfgBool {
    param([string]$Key, [bool]$Default)
    $v = Get-Cfg $Key ''
    if ($v -eq '') { return $Default }
    return ($v -match '^(1|true|yes|on|是)$')
}

# =====================================================================
#  设置向导：玩家名 / 版本 / OptiFine
#  结果存 state\settings.json，优先级高于 config.ini
#  （向导只负责这三项，内存/显卡等仍然读 config.ini）
# =====================================================================
function Get-SettingsPath { return (Join-Path $script:StateDir 'settings.json') }

function Read-Settings {
    $p = Get-SettingsPath
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Read-JsonFile $p) } catch { return $null }
}

function Save-Settings {
    param($Settings)
    Ensure-Directory $script:StateDir
    ($Settings | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath (Get-SettingsPath) -Encoding UTF8
}

function Import-SettingsToConfig {
    $s = Read-Settings
    if (-not $s) { return $false }
    foreach ($k in @('minecraft_dir', 'username', 'mc_version', 'use_optifine', 'optifine_file')) {
        if ($s.PSObject.Properties[$k]) {
            $v = [string]$s.$k
            if ($v -ne '') { $script:Config[$k] = $v }
        }
    }
    return $true
}

function Get-VersionManifest {
    $cache = Join-Path $script:StateDir 'version_manifest_v2.json'
    $need = $true
    if ((-not $ForceUpdate) -and (Test-Path -LiteralPath $cache)) {
        if ((Get-Item -LiteralPath $cache).LastWriteTime -gt (Get-Date).AddHours(-12)) { $need = $false }
    }
    if ($need) {
        Write-Log '获取官方版本清单……'
        Save-RemoteFile -Url $script:VersionManifestUrl -Destination $cache
    }
    return (Read-JsonFile $cache)
}

# 解析 optifine.net/downloads，返回指定 Minecraft 版本下所有可下载的 OptiFine
function Get-OptiFineCatalog {
    param([string]$McVersion)

    $cache = Join-Path $script:StateDir 'optifine_downloads.html'
    $need = $true
    if (Test-Path -LiteralPath $cache) {
        if ((Get-Item -LiteralPath $cache).LastWriteTime -gt (Get-Date).AddMinutes(-15)) { $need = $false }
    }
    if ($need) {
        $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
        $r = Invoke-WebRequest -Uri 'https://optifine.net/downloads' -UseBasicParsing -TimeoutSec 60 -UserAgent $ua
        Set-Content -LiteralPath $cache -Value $r.Content -Encoding UTF8
    }
    $html = Get-Content -LiteralPath $cache -Raw -Encoding UTF8

    $list = New-Object System.Collections.ArrayList
    $sections = [regex]::Matches($html, '(?s)<h2>\s*Minecraft\s+([^<]+?)\s*</h2>(.*?)(?=<h2>|\z)')
    foreach ($sec in $sections) {
        if ($sec.Groups[1].Value.Trim() -ne $McVersion) { continue }
        $rows = [regex]::Matches($sec.Groups[2].Value, '(?s)<tr[^>]*downloadLine[^>]*>(.*?)</tr>')
        foreach ($rm in $rows) {
            $row = $rm.Groups[1].Value
            $fm = [regex]::Match($row, 'adloadx\?f=([A-Za-z0-9_.\-]+)')
            if (-not $fm.Success) { continue }
            $lm = [regex]::Match($row, 'colFile[^>]*>\s*([^<]+?)\s*<')
            $dm = [regex]::Match($row, 'colDate[^>]*>\s*([^<]*?)\s*<')
            $label = $fm.Groups[1].Value
            if ($lm.Success) { $label = $lm.Groups[1].Value }
            $date = ''
            if ($dm.Success) { $date = $dm.Groups[1].Value }
            [void]$list.Add([pscustomobject]@{ file = $fm.Groups[1].Value; label = $label; date = $date })
        }
    }
    return $list.ToArray()
}

# 选 .minecraft 目录（向导用）
function Select-GameDir {
    $portable = Resolve-FullPath '.minecraft'
    $official = Join-Path $env:APPDATA '.minecraft'
    $officialExists = Test-Path -LiteralPath $official

    Write-Host ''
    Write-Host '  -- 游戏目录（.minecraft） --' -ForegroundColor White
    Write-Host ('        1 = 本目录下的 .minecraft（便携，推荐）' + '   ' + $portable) -ForegroundColor DarkGray
    if ($officialExists) {
        Write-Host ('        2 = 官方启动器的 %APPDATA%\.minecraft（已存在，可复用存档 / 资源包）') -ForegroundColor DarkGray
    } else {
        Write-Host '        2 = 官方启动器目录 %APPDATA%\.minecraft（当前不存在，会自动创建）' -ForegroundColor DarkGray
    }
    Write-Host '        3 = 手动输入路径' -ForegroundColor DarkGray

    while ($true) {
        $in = (Read-Host '        选择（回车 = 1）').Trim()
        if ($in -eq '' -or $in -eq '1') { return '.minecraft' }
        if ($in -eq '2') { return $official }
        if ($in -eq '3') {
            $p = (Read-Host '        输入 .minecraft 的完整路径（例如 D:\MC\.minecraft）').Trim().Trim('"')
            if (-not $p) { continue }
            try {
                $full = Resolve-FullPath $p
            } catch {
                Write-Host '        路径不合法，重输。' -ForegroundColor Yellow
                continue
            }
            Write-Host ('        将使用：{0}' -f $full) -ForegroundColor DarkGray
            return $full
        }
        Write-Host '        输入无效。' -ForegroundColor Yellow
    }
}

# 从官方清单里选一个 Minecraft 版本
#   -Installed : 已下载的版本名，用来标「已装」
#   -AllowBack : 允许按 b 返回上一层（返回 $null）
function Select-McVersion {
    param([switch]$AllowBack, [object[]]$Installed = @())

    $installedNames = @($Installed | ForEach-Object { $_.Name })

    $releases = @()
    $manifest = $null
    try {
        $manifest = Get-VersionManifest
        $releases = @($manifest.versions | Where-Object { $_.type -eq 'release' })
    } catch {
        Write-Host ('        读取官方版本清单失败：{0}' -f $_.Exception.Message) -ForegroundColor Yellow
        Write-Host '        只能手动输入版本号。' -ForegroundColor Yellow
    }

    $mcVer = $null
    $shown = 15
    while (-not $mcVer) {
        if ($releases.Count -gt 0) {
            $n = [Math]::Min($shown, $releases.Count)
            for ($i = 0; $i -lt $n; $i++) {
                $d = ''
                if ($releases[$i].releaseTime) { $d = ([string]$releases[$i].releaseTime).Substring(0, 10) }
                $flag = ''
                if ($installedNames -contains $releases[$i].id) { $flag = '  已装' }
                Write-Host ('        [{0,2}] {1,-12} {2}{3}' -f ($i + 1), $releases[$i].id, $d, $flag)
            }
            if ($shown -lt $releases.Count) {
                Write-Host ('        [ a] 显示全部 {0} 个正式版' -f $releases.Count) -ForegroundColor DarkGray
            }
        }
        Write-Host '        [ m] 手动输入版本号（正式版 / 快照都行）' -ForegroundColor DarkGray
        if ($AllowBack) { Write-Host '        [ b] 返回' -ForegroundColor DarkGray }
        $in = (Read-Host '        输入序号 / a / m').Trim().ToLowerInvariant()

        if ($AllowBack -and $in -eq 'b') { return $null }
        if ($in -eq 'a') { $shown = $releases.Count; continue }
        if ($in -eq 'm') {
            # 手动输入：输了无效版本号就继续问，别把用户踢回菜单；直接回车才回菜单
            while (-not $mcVer) {
                $typed = (Read-Host '        版本号（例如 26.1.2，直接回车回菜单）').Trim()
                if ($typed -eq '') { break }
                if ($manifest) {
                    $hit = @($manifest.versions | Where-Object { $_.id -eq $typed }) | Select-Object -First 1
                    if (-not $hit) {
                        Write-Host '        官方清单里没有这个版本号，重输。' -ForegroundColor Yellow
                        continue
                    }
                }
                $mcVer = $typed
            }
            continue
        }
        $idx = 0
        if ([int]::TryParse($in, [ref]$idx) -and $idx -ge 1 -and $idx -le [Math]::Min($shown, $releases.Count)) {
            $mcVer = $releases[$idx - 1].id
        } else {
            Write-Host '        输入无效。' -ForegroundColor Yellow
        }
    }
    return $mcVer
}

# 选 OptiFine（向导和「安装新版本」共用）
function Select-OptiFine {
    param([string]$McVersion)

    $useOf = $false
    $ofFile = Get-Cfg 'optifine_file' ''
    $catalog = @()
    try {
        $catalog = @(Get-OptiFineCatalog -McVersion $McVersion)
    } catch {
        Write-Host ('        读取 optifine.net 失败：{0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }

    if ($catalog.Count -eq 0) {
        Write-Host ('        官方没有 {0} 对应的 OptiFine，本次只装原版。' -f $McVersion) -ForegroundColor Yellow
        $useOf = $false
    } else {
        Write-Host ('        找到 {0} 个可用版本：' -f $catalog.Count)
        Write-Host '        [ 0] 不装 OptiFine（只玩原版）' -ForegroundColor DarkGray
        for ($i = 0; $i -lt $catalog.Count; $i++) {
            Write-Host ('        [{0,2}] {1,-26} {2}' -f ($i + 1), $catalog[$i].label, $catalog[$i].date)
        }
        while ($true) {
            $in = (Read-Host '        选择序号（回车 = 0）').Trim()
            if ($in -eq '') { $in = '0' }
            $idx = -1
            if ([int]::TryParse($in, [ref]$idx) -and $idx -ge 0 -and $idx -le $catalog.Count) {
                if ($idx -eq 0) { $useOf = $false }
                else { $useOf = $true; $ofFile = $catalog[$idx - 1].file }
                break
            }
            Write-Host '        输入无效。' -ForegroundColor Yellow
        }
    }
    return [pscustomobject]@{ use = $useOf; file = $ofFile }
}

# 只更新 settings.json 里的部分键，其它保留
function Update-Settings {
    param([hashtable]$Changes)
    $s = Read-Settings
    $obj = [ordered]@{}
    if ($s) {
        foreach ($p in $s.PSObject.Properties) { $obj[$p.Name] = $p.Value }
    }
    foreach ($k in $Changes.Keys) {
        $obj[$k] = $Changes[$k]
        $script:Config[$k] = [string]$Changes[$k]
    }
    $obj['saved_at'] = (Get-Date).ToString('o')
    Save-Settings $obj
}

# 本地已经装好的版本（有 <名字>.json 的都算，包括别的启动器装的）
function Get-InstalledBaseVersions {
    $vd = Join-Path $script:GameDir 'versions'
    $list = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $vd)) { return $list.ToArray() }
    foreach ($d in (Get-ChildItem -LiteralPath $vd -Directory -ErrorAction SilentlyContinue)) {
        $j = Join-Path $d.FullName ($d.Name + '.json')
        if (-not (Test-Path -LiteralPath $j)) { continue }
        [void]$list.Add([pscustomobject]@{
            Name        = $d.Name
            HasOptiFine = [bool]($d.Name -match '(?i)optifine')
        })
    }
    return $list.ToArray()
}

# 选一个「已经下载好」的版本（本地列表）；按 b 返回 $null
function Select-InstalledVersion {
    param([string]$Current, [object[]]$Installed = @())

    $versions = @($Installed)
    if ($versions.Count -eq 0) {
        Write-Host '    本地还没有下载过任何版本，请先下载一个。' -ForegroundColor Yellow
        return $null
    }
    $names = @($versions | ForEach-Object { $_.Name })

    # 默认选中：配置里的当前版本（前提是它真的装了），
    # 否则找名字以它开头的（比如配的是 26.1.2，装着 26.1.2-OptiFine_K1_pre2），再否则第一个
    $defaultPick = $null
    if ($Current -and ($names -contains $Current)) { $defaultPick = $Current }
    if (-not $defaultPick -and $Current) {
        $like = @($versions | Where-Object { $_.Name -like ($Current + '*') }) | Select-Object -First 1
        if ($like) { $defaultPick = $like.Name }
    }
    if (-not $defaultPick) { $defaultPick = $versions[0].Name }

    # 默认项排第一
    $versions = @($versions | Where-Object { $_.Name -eq $defaultPick }) + @($versions | Where-Object { $_.Name -ne $defaultPick })

    $maxShow = 20
    $shown = [Math]::Min($maxShow, $versions.Count)

    Write-Host ''
    Write-Host '  ========== 启动已下载的版本 ==========' -ForegroundColor Cyan
    for ($i = 0; $i -lt $shown; $i++) {
        $tag = '原版'
        if ($versions[$i].HasOptiFine) { $tag = 'OptiFine' }
        $mark = ''
        if ($versions[$i].Name -eq $defaultPick) { $mark = '   ← 默认' }
        Write-Host ('    [{0}] {1,-34} {2}{3}' -f ($i + 1), $versions[$i].Name, $tag, $mark)
    }
    if ($versions.Count -gt $shown) {
        Write-Host ('         …… 还有 {0} 个，直接输入版本名也能选中' -f ($versions.Count - $shown)) -ForegroundColor DarkGray
    }
    if ($Current -and ($names -notcontains $Current)) {
        Write-Host ('    注意：配置里的 {0} 不在这个目录中，已改为默认 {1}' -f $Current, $defaultPick) -ForegroundColor DarkGray
    }
    Write-Host '    [ i] 手动切换当前版本的隔离状态' -ForegroundColor DarkGray
    Write-Host '    [ b] 返回' -ForegroundColor DarkGray

    while ($true) {
        $in = (Read-Host ('    回车 = 启动 {0}' -f $defaultPick)).Trim()
        if ($in -eq '') { return [pscustomobject]@{ action = 'launch'; version = $defaultPick; hasOptiFine = [bool]($defaultPick -match '(?i)optifine') } }
        $low = $in.ToLowerInvariant()
        if ($low -eq 'b') { return $null }
        if ($low -eq 'i') {
            # 自动判定不准时，用户可以按 i 手动纠正这个版本（写到版本目录里，永久生效）
            try {
                $curIso = [bool](Get-VersionIsolation $defaultPick)
                Set-VersionIsolationOverride -VersionId $defaultPick -Isolated (-not $curIso)
                $what = '公用'
                if (-not $curIso) { $what = '隔离' }
                Write-Host ('    {0} 现在是：{1}（已写入该版本目录，按 i 可改回来）' -f $defaultPick, $what) -ForegroundColor Green
            } catch {
                Write-Host ('    改不了：{0}' -f $_.Exception.Message) -ForegroundColor Yellow
            }
            continue
        }
        $idx = 0
        if ([int]::TryParse($in, [ref]$idx) -and $idx -ge 1 -and $idx -le $shown) {
            return [pscustomobject]@{ action = 'launch'; version = $versions[$idx - 1].Name; hasOptiFine = $versions[$idx - 1].HasOptiFine }
        }
        # 直接输入版本名（列表太长时用）
        $exact = @($versions | Where-Object { $_.Name -eq $in }) | Select-Object -First 1
        if ($exact) {
            return [pscustomobject]@{ action = 'launch'; version = $exact.Name; hasOptiFine = $exact.HasOptiFine }
        }
        Write-Host '    输入无效（序号 / 版本名 / i / b）。' -ForegroundColor Yellow
    }
}

# 启动时的第一层菜单：启动已有的，还是下载新的
function Invoke-StartChoice {
    param([string]$Current)

    while ($true) {
        $installed = @(Get-InstalledBaseVersions)
        $curOk = ($installed.Count -gt 0) -and (@($installed | Where-Object { $_.Name -eq $Current }).Count -gt 0)
        Write-Host ''
        Write-Host '  ================= Minecraft =================' -ForegroundColor White
        Write-Host ('    [1] 启动已下载的版本（{0} 个）' -f $installed.Count)
        Write-Host '    [2] 下载新版本'
        Write-Host '    [ s] 重新设置（目录 / 名字 / OptiFine）' -ForegroundColor DarkGray
        if ($curOk) {
            Write-Host ('    当前版本：{0}' -f $Current) -ForegroundColor DarkGray
        } else {
            Write-Host ('    当前版本：{0}（这个目录里没有）' -f $Current) -ForegroundColor DarkGray
        }

        if ($curOk) { $prompt = ('    回车 = 启动 {0}' -f $Current) } else { $prompt = '    回车 = 从列表里选' }
        $in = (Read-Host $prompt).Trim().ToLowerInvariant()
        if ($in -eq '') {
            # 回车 = 直接启动当前版本（它不存在时就进列表挑）
            if ($curOk) {
                return [pscustomobject]@{ action = 'launch'; version = $Current; hasOptiFine = [bool]($Current -match '(?i)optifine') }
            }
            $r = Select-InstalledVersion -Current $Current -Installed $installed
            if ($r) { return $r }
            continue
        }
        if ($in -eq '1') {
            $r = Select-InstalledVersion -Current $Current -Installed $installed
            if ($r) { return $r }
            continue
        }
        if ($in -eq '2') {
            Write-Host ''
            Write-Host '  ========== 下载新版本 ==========' -ForegroundColor Cyan
            $v = Select-McVersion -AllowBack -Installed $installed
            if (-not $v) { continue }
            if (@($installed | Where-Object { $_.Name -eq $v }).Count -gt 0) {
                Write-Log ("{0} 已经下载过，直接启动" -f $v) 'OK'
                return [pscustomobject]@{ action = 'launch'; version = $v; hasOptiFine = [bool]($v -match '(?i)optifine') }
            }
            return [pscustomobject]@{ action = 'download'; version = $v; hasOptiFine = $false }
        }
        if ($in -eq 's') { return [pscustomobject]@{ action = 'setup'; version = $null; hasOptiFine = $false } }
        Write-Host '    输入无效（1 / 2 / s）。' -ForegroundColor Yellow
    }
}

# 向导里问「启动已有的还是下载新的」
function Select-SetupAction {
    Write-Host ''
    Write-Host '  -- 接下来做什么 --' -ForegroundColor White
    Write-Host '    [1] 启动已下载的版本'
    Write-Host '    [2] 下载新版本'
    while ($true) {
        $in = (Read-Host '    选择（回车 = 1）').Trim()
        if ($in -eq '' -or $in -eq '1') { return 'launch' }
        if ($in -eq '2') { return 'download' }
        Write-Host '    输入无效。' -ForegroundColor Yellow
    }
}

function Invoke-SetupWizard {
    Write-Host ''
    Write-Host '  ================= 设置向导 =================' -ForegroundColor Cyan

    # ---------- 1. 游戏目录 ----------
    $gameDir = Select-GameDir
    $script:GameDir = Resolve-FullPath $gameDir
    Ensure-Directory $script:GameDir

    # ---------- 2. 这个目录里已经有版本，就先问启动还是下载 ----------
    $installed = @(Get-InstalledBaseVersions)
    $defaultCur = Get-Cfg 'mc_version' '26.1.2'
    $mcVer = $null
    $useOf = $false
    $ofFile = Get-Cfg 'optifine_file' ''

    if ($installed.Count -gt 0) {
        Write-Host ''
        Write-Host ('  这个目录里已经有 {0} 个已下载的版本' -f $installed.Count) -ForegroundColor White
        $act = Select-SetupAction
        if ($act -eq 'launch') {
            Write-Host ''
            Write-Host '  -- 选一个已下载的版本 --' -ForegroundColor White
            $pick = Select-InstalledVersion -Current $defaultCur -Installed $installed
            if ($pick) {
                $mcVer = $pick.version
                $useOf = [bool]$pick.hasOptiFine
            }
        }
    }

    # ---------- 3. 需要下载的话，再问版本、OptiFine、额外组件 ----------
    $exFab = $false; $exFabApi = $false; $exForge = $false
    if (-not $mcVer) {
        Write-Host ''
        if ($installed.Count -eq 0) {
            Write-Host '  这个目录里还没有版本，需要下载一个。' -ForegroundColor White
        }
        Write-Host '  -- 选择要下载的版本 --' -ForegroundColor White
        $mcVer = Select-McVersion -Installed $installed
        Write-Host ''
        Write-Host '  -- OptiFine（可选，装了才有高清修复/光影） --' -ForegroundColor White
        $of = Select-OptiFine -McVersion $mcVer
        $useOf = $of.use
        $ofFile = $of.file

        $ex = Ask-ExtraComponents -McVersion $mcVer -OptiFineInUse ([bool]$useOf)
        if ($ex.dropOptiFine) { $useOf = $false; $ofFile = '' }
        $exFab = $ex.fabric; $exFabApi = $ex.fabricApi; $exForge = $ex.forge
    }

    # ---------- 4. 登录配置 ----------
    $playerName = Select-Profile -Current '' -AlwaysAsk

    # ---------- 保存 ----------
    $settings = [ordered]@{
        minecraft_dir    = $gameDir
        username         = $playerName
        mc_version       = $mcVer
        use_optifine     = $useOf
        optifine_file    = $ofFile
        extra_fabric     = $exFab
        extra_fabric_api = $exFabApi
        extra_forge      = $exForge
        saved_at         = (Get-Date).ToString('o')
    }
    Save-Settings $settings
    $script:Config['minecraft_dir']     = $gameDir
    $script:Config['username']          = $playerName
    $script:Config['mc_version']        = $mcVer
    $script:Config['use_optifine']      = $(if ($useOf) { 'true' } else { 'false' })
    $script:Config['extra_fabric']      = $(if ($exFab) { 'true' } else { 'false' })
    $script:Config['extra_fabric_api']  = $(if ($exFabApi) { 'true' } else { 'false' })
    $script:Config['extra_forge']       = $(if ($exForge) { 'true' } else { 'false' })
    if ($ofFile) { $script:Config['optifine_file'] = $ofFile }

    Write-Host ''
    Write-Host '  ---------------- 已保存 ----------------' -ForegroundColor Green
    Write-Host ("  游戏目录: {0}" -f (Resolve-FullPath $gameDir))
    Write-Host ("  玩家名  : {0}" -f $playerName)
    Write-Host ("  版本    : {0}" -f $mcVer)
    if ($useOf) { Write-Host ("  OptiFine: {0}" -f $ofFile) } else { Write-Host '  OptiFine: 不安装' }
    Write-Host '  想改：start-minecraft.bat -Setup' -ForegroundColor DarkGray
    Write-Host ''
}

# =====================================================================
#  登录配置（离线账号列表）
#    state\profiles.json 里存多套，第一次自动存成「配置1」
# =====================================================================
function Get-ProfilePath { return (Join-Path $script:StateDir 'profiles.json') }

function Get-Profiles {
    $p = Get-ProfilePath
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    try {
        $j = Read-JsonFile $p
        if ($j.PSObject.Properties['profiles']) { return @($j.profiles) }
    } catch { }
    return @()
}

function Save-Profiles {
    param([object[]]$Profiles)
    Ensure-Directory $script:StateDir
    $obj = [ordered]@{
        profiles = @($Profiles)
        saved_at = (Get-Date).ToString('o')
    }
    ($obj | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Get-ProfilePath) -Encoding UTF8
}

function Add-Profile {
    param([string]$UserName)
    $list = @(Get-Profiles)
    $exist = @($list | Where-Object { $_.username -eq $UserName }) | Select-Object -First 1
    if ($exist) { return $exist }

    $nextId = 1
    if ($list.Count -gt 0) {
        $maxId = ($list | Measure-Object -Property id -Maximum).Maximum
        if ($null -ne $maxId) { $nextId = [int]$maxId + 1 }
    }
    $item = [pscustomobject]@{
        id       = $nextId
        name     = ('配置' + $nextId)
        username = $UserName
        created  = (Get-Date).ToString('o')
    }
    Save-Profiles (@($list) + @($item))
    return $item
}

function Read-PlayerName {
    param([string]$Default = 'Steve')
    $name = $null
    while (-not $name) {
        $in = Read-Host ("     回车 = {0}" -f $Default)
        if ([string]::IsNullOrWhiteSpace($in)) { $in = $Default }
        $in = $in.Trim()
        if ($in -match '^[A-Za-z0-9_]{3,16}$') { $name = $in }
        else { Write-Host '     不合法（长度 3-16，只能字母/数字/下划线），再试。' -ForegroundColor Yellow }
    }
    return $name
}

# 选一套登录配置；没有就新建
function Select-Profile {
    param([string]$Current = '', [switch]$AlwaysAsk)

    $list = @(Get-Profiles)

    # 一套都没有
    if ($list.Count -eq 0) {
        if ($Current -and -not $AlwaysAsk) {
            # 老版本升级上来：把当前名字存成配置1
            $null = Add-Profile $Current
            return $Current
        }
        Write-Host ''
        Write-Host '  -- 登录配置（第一次，自动保存为「配置1」） --' -ForegroundColor White
        $n = Read-PlayerName -Default (Get-Cfg 'username' 'Steve')
        $null = Add-Profile $n
        Write-Host ('     配置1：离线{0}（已保存）' -f $n) -ForegroundColor DarkGray
        return $n
    }

    # 只有一套、又不是非要问，直接用
    if ($list.Count -eq 1 -and -not $AlwaysAsk) { return [string]$list[0].username }

    Write-Host ''
    Write-Host '  -- 选择登录配置 --' -ForegroundColor White
    for ($i = 0; $i -lt $list.Count; $i++) {
        $mark = ''
        if ([string]$list[$i].username -eq $Current) { $mark = '   ← 当前' }
        Write-Host ('    [{0}] {1}：离线{2}{3}' -f ($i + 1), $list[$i].name, $list[$i].username, $mark)
    }
    $newIdx = $list.Count + 1
    Write-Host ('    [{0}] 新建配置' -f $newIdx) -ForegroundColor DarkGray

    while ($true) {
        $in = (Read-Host ('    选择 [1/{0}]，回车 = 当前' -f $newIdx)).Trim()
        if ($in -eq '') {
            if ($Current) { return $Current }
            return [string]$list[0].username
        }
        $idx = 0
        if ([int]::TryParse($in, [ref]$idx) -and $idx -ge 1 -and $idx -le $newIdx) {
            if ($idx -eq $newIdx) {
                $n = Read-PlayerName -Default (Get-Cfg 'username' 'Steve')
                $item = Add-Profile $n
                Write-Host ('     已保存 {0}：离线{1}' -f $item.name, $item.username) -ForegroundColor Green
                return $n
            }
            return [string]$list[$idx - 1].username
        }
        Write-Host '    输入无效。' -ForegroundColor Yellow
    }
}

# =====================================================================
#  额外组件：Fabric 加载器 / Fabric API / Forge
# =====================================================================
# 逐个询问额外组件（下载分支共用）
function Ask-ExtraComponents {
    param([string]$McVersion, [bool]$OptiFineInUse = $false)

    Write-Host ''
    Write-Host '  -- 额外组件（逐个询问，回车 = 不装） --' -ForegroundColor White

    $fab = Read-YesNo -Prompt ('给 ' + $McVersion + ' 装 Fabric 加载器？')
    $fabApi = $false
    if ($fab) { $fabApi = Read-YesNo -Prompt '顺带下载 Fabric API？' -Default $true }
    $forge = Read-YesNo -Prompt '装 Forge？'

    $dropOf = (($fab -or $forge) -and $OptiFineInUse)
    if ($dropOf) {
        Write-Host '    提醒：OptiFine 和 Fabric/Forge 一般不能叠加，本次按独立加载器版本启动，OptiFine 不参与' -ForegroundColor Yellow
    }
    return [pscustomobject]@{
        fabric     = [bool]$fab
        fabricApi  = [bool]$fabApi
        forge      = [bool]$forge
        dropOptiFine = [bool]$dropOf
    }
}

# 逐个询问额外组件
function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $false)
    $hint = 'y/N'
    if ($Default) { $hint = 'Y/n' }
    while ($true) {
        $in = (Read-Host ('    ' + $Prompt + ' [' + $hint + ']')).Trim().ToLowerInvariant()
        if ($in -eq '') { return $Default }
        if ($in -eq 'y' -or $in -eq 'yes' -or $in -eq '是' -or $in -eq '1') { return $true }
        if ($in -eq 'n' -or $in -eq 'no'  -or $in -eq '否' -or $in -eq '0') { return $false }
        Write-Host '    输入 y 或 n。' -ForegroundColor Yellow
    }
}

# 已经装过 Fabric 的话直接复用
function Find-FabricVersion {
    param([string]$McVersion)
    $vd = Join-Path $script:GameDir 'versions'
    if (-not (Test-Path -LiteralPath $vd)) { return $null }
    $hit = Get-ChildItem -LiteralPath $vd -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^fabric-loader-.*' -and $_.Name -match [regex]::Escape($McVersion) } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($hit) { return $hit.Name }
    return $null
}

# Fabric 官方 meta 直接给一份 inheritsFrom 的版本 JSON，不需要打补丁
function Install-FabricLoader {
    param([string]$McVersion)

    $exist = Find-FabricVersion $McVersion
    if ($exist) {
        Write-Log ("Fabric 已安装：{0}（跳过）" -f $exist) 'OK'
        return $exist
    }

    $ua = @{ 'User-Agent' = 'Alfness-Launcher' }
    Write-Log ("查询 Fabric 加载器……")
    $list = @(Invoke-MetaRequest -Url ("https://meta.fabricmc.net/v2/versions/loader/" + $McVersion) -Kind json)
    if ($list.Count -eq 0) { throw "Fabric 还没有支持 $McVersion 的加载器" }
    $loader = [string]$list[0].loader.version

    $resp = Invoke-MetaRequest -Url ("https://meta.fabricmc.net/v2/versions/loader/" + $McVersion + '/' + $loader + '/profile/json')
    $json = $resp.Content | ConvertFrom-Json
    $id = [string]$json.id
    if (-not $id) { $id = "fabric-loader-$loader-$McVersion" }

    $dir = Join-Path $script:GameDir ("versions\$id")
    Ensure-Directory $dir
    Set-Content -LiteralPath (Join-Path $dir "$id.json") -Value $resp.Content -Encoding UTF8

    # Fabric 的版本 JSON 自己带了一组库（fabric-loader / sponge-mixin / asm…），要一起下下来
    $libCount = 0
    foreach ($lib in @($json.libraries)) {
        if (-not $lib.PSObject.Properties['downloads']) { continue }
        $art = $lib.downloads.artifact
        if (-not $art -or -not $art.PSObject.Properties['url'] -or -not $art.url) { continue }
        if (-not $art.PSObject.Properties['path'] -or -not $art.path) { continue }
        $dest = Join-Path $script:GameDir ('libraries\' + ([string]$art.path).Replace('/', '\'))
        $sha = ''
        if ($art.PSObject.Properties['sha1']) { $sha = [string]$art.sha1 }
        $sz = 0
        if ($art.PSObject.Properties['size']) { $sz = [long]$art.size }
        Save-RemoteFile -Url ([string]$art.url) -Destination $dest -Sha1 $sha -Size $sz -Label (Split-Path -Leaf ([string]$art.path))
        $libCount++
    }
    Write-Log ("Fabric 加载器已安装：{0}（loader {1}，附带 {2} 个库）" -f $id, $loader, $libCount) 'OK'
    return $id
}

# Fabric API 从 Modrinth 官方 API 拿对应游戏版本的 primary 文件
function Install-FabricApi {
    param([string]$McVersion, [string]$VersionId)

    $modsDir = Join-Path (Get-VersionGameDir $VersionId) 'mods'
    if (Test-Path -LiteralPath $modsDir) {
        $old = @(Get-ChildItem -LiteralPath $modsDir -Filter 'fabric-api-*.jar' -File -ErrorAction SilentlyContinue)
        if ($old.Count -gt 0) {
            Write-Log ("Fabric API 已存在：{0}" -f $old[0].Name) 'OK'
            return $null
        }
    }

    $gv = [uri]::EscapeDataString('["' + $McVersion + '"]')
    $ld = [uri]::EscapeDataString('["fabric"]')
    $u  = "https://api.modrinth.com/v2/project/fabric-api/version?game_versions=$gv&loaders=$ld"

    Write-Log '查询 Fabric API 版本……'
    $vers = @(Invoke-RestMethod -Uri $u -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Alfness-Launcher' })
    if ($vers.Count -eq 0) { throw "Modrinth 上没找到适用于 $McVersion 的 Fabric API" }

    $file = @($vers[0].files | Where-Object { $_.primary }) | Select-Object -First 1
    if (-not $file) { $file = @($vers[0].files)[0] }
    if (-not $file) { throw 'Fabric API 版本里没有可用文件' }

    Ensure-Directory $modsDir
    $dest = Join-Path $modsDir ([string]$file.filename)
    Save-RemoteFile -Url ([string]$file.url) -Destination $dest -Label 'Fabric API'
    Write-Log ("Fabric API 已下载：{0}" -f $dest) 'OK'
    return $dest
}

# Forge 要跑它的安装器；maven-metadata 里找 {mc}- 开头的最高版本
function Get-ForgeVersion {
    param([string]$McVersion)
    $ua = @{ 'User-Agent' = 'Alfness-Launcher' }
    $xml = (Invoke-MetaRequest -Url 'https://maven.minecraftforge.net/net/minecraftforge/forge/maven-metadata.xml').Content
    $hits = [regex]::Matches($xml, '<version>\s*' + [regex]::Escape($McVersion) + '-([0-9][^<]*?)\s*</version>')
    if ($hits.Count -eq 0) { return $null }
    $last = $hits[$hits.Count - 1].Groups[1].Value
    return ($McVersion + '-' + $last)
}

function Install-Forge {
    param([string]$McVersion, [string]$JdkDir)

    $exist = $null
    $vd = Join-Path $script:GameDir 'versions'
    if (Test-Path -LiteralPath $vd) {
        $exist = Get-ChildItem -LiteralPath $vd -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match 'forge' -and $_.Name -match [regex]::Escape($McVersion) } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
    if ($exist) {
        Write-Log ("Forge 已安装：{0}（跳过）" -f $exist.Name) 'OK'
        return $exist.Name
    }

    $full = Get-ForgeVersion $McVersion
    if (-not $full) { throw "Forge 还没有 $McVersion 的版本" }

    $url = "https://maven.minecraftforge.net/net/minecraftforge/forge/$full/forge-$full-installer.jar"
    $jar = Join-Path $env:TEMP ("forge-$full-installer.jar")
    Save-RemoteFile -Url $url -Destination $jar -Label 'Forge 安装器'

    New-LauncherProfilesFile

    $java = Join-Path $JdkDir 'bin\java.exe'
    if (-not (Test-Path -LiteralPath $java)) { throw "找不到 java：$java" }

    Write-Log '运行 Forge 安装器（--installClient）……'
    $p = Start-Process -FilePath $java `
        -ArgumentList @('-jar', ('"' + $jar + '"'), '--installClient') `
        -WorkingDirectory $script:GameDir -PassThru -Wait -NoNewWindow
    Write-Log ("Forge 安装器退出码：{0}" -f $p.ExitCode)

    # 找它生成出来的版本目录
    $found = $null
    foreach ($root in @($script:GameDir, (Join-Path $env:APPDATA '.minecraft'))) {
        $vdir = Join-Path $root 'versions'
        if (-not (Test-Path -LiteralPath $vdir)) { continue }
        $hit = Get-ChildItem -LiteralPath $vdir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match 'forge' -and (Test-Path -LiteralPath (Join-Path $_.FullName ($_.Name + '.json'))) } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($hit) {
            if ($root -ne $script:GameDir) {
                # 装到默认目录去了，搬回来
                $dst = Join-Path $script:GameDir ('versions\' + $hit.Name)
                Copy-Item -LiteralPath $hit.FullName -Destination $dst -Recurse -Force
                Write-Log ("已从默认目录复制 Forge 版本：{0}" -f $hit.Name) 'WARN'
            }
            $found = $hit.Name
            break
        }
    }
    if (-not $found) { throw 'Forge 安装器没有生成版本目录（可能没装成功）' }

    Remove-Item -LiteralPath $jar -Force -ErrorAction SilentlyContinue
    Write-Log ("Forge 已安装：{0}" -f $found) 'OK'
    return $found
}

# 按设置逐个装，返回最终要启动的版本 id（没装任何加载器就返回 $null）
# 元数据请求：先按当前源去要，失败就用官方地址再来一次
function Invoke-MetaRequest {
    param([string]$Url, [string]$Kind = 'web')
    $u = ConvertTo-SourceUrl $Url
    try {
        if ($Kind -eq 'json') { return (Invoke-RestMethod -Uri $u -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Alfness-Launcher' }) }
        return (Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Alfness-Launcher' })
    } catch {
        if ($u -ne $Url) {
            Write-Log ("镜像取元数据失败，改用官方地址：{0}" -f $_.Exception.Message) 'WARN'
            if ($Kind -eq 'json') { return (Invoke-RestMethod -Uri $Url -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Alfness-Launcher' }) }
            return (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Alfness-Launcher' })
        }
        throw
    }
}

function Install-ExtraComponents {
    param([string]$McVersion, [string]$JdkDir)

    $cur = $McVersion
    $okFabric = $false; $okApi = $false; $okForge = $false

    if (Get-CfgBool 'extra_fabric' $false) {
        try {
            Write-Log '查询并安装 Fabric 加载器……'
            $cur = Install-FabricLoader -McVersion $McVersion
            $okFabric = $true
        } catch {
            Write-Log ("Fabric 安装失败：{0}" -f $_.Exception.Message) 'WARN'
        }
    }
    if (Get-CfgBool 'extra_fabric_api' $false) {
        try {
            Write-Log '查询并下载 Fabric API……'
            $null = Install-FabricApi -McVersion $McVersion -VersionId $cur
            $okApi = $true
        } catch {
            Write-Log ("Fabric API 下载失败：{0}" -f $_.Exception.Message) 'WARN'
        }
    }
    if (Get-CfgBool 'extra_forge' $false) {
        try {
            Write-Log '查询并安装 Forge……'
            $fg = Install-Forge -McVersion $McVersion -JdkDir $JdkDir
            if ($fg) { $cur = $fg; $okForge = $true }
        } catch {
            Write-Log ("Forge 安装失败：{0}" -f $_.Exception.Message) 'WARN'
        }
    }

    $ver = $null
    if ($cur -ne $McVersion) { $ver = $cur }
    return [pscustomobject]@{
        Version = $ver
        Fabric  = $okFabric
        Api     = $okApi
        Forge   = $okForge
    }
}

# =====================================================================
#  JDK：先在本机找，找不到才下载
#  检测范围
#    1) 本启动器自己装的  runtime\jdk<主版本>
#    2) Oracle 及其它发行版  C:\Program Files\Java 等
#    3) 官方启动器自带的    %APPDATA%\.minecraft\runtime
# =====================================================================
function Get-JavaMajorVersion {
    param([string]$JdkHome)
    if (-not $JdkHome) { return 0 }
    $java = Join-Path $JdkHome 'bin\java.exe'
    if (-not (Test-Path -LiteralPath $java)) { return 0 }

    # java -version 是往 stderr 输出的。当前 $ErrorActionPreference 是 Stop，
    # 原生命令的 stderr 会被当成异常，必须临时降级，否则永远读不到版本号。
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = ''
    try { $out = (& $java '-version' 2>&1 | Out-String) } catch { $out = '' }
    finally { $ErrorActionPreference = $oldEap }

    if ($out -match 'version\s+"(\d+)(?:\.(\d+))?') {
        $maj = [int]$Matches[1]
        if ($maj -eq 1 -and $Matches[2]) { return [int]$Matches[2] }   # 1.8 -> 8
        return $maj
    }
    return 0
}

function Get-JdkCandidatePaths {
    $paths = New-Object System.Collections.ArrayList

    # 1) 本启动器 runtime\ 下自己装的
    $runtimeRoot = Join-Path $script:Root 'runtime'
    if (Test-Path -LiteralPath $runtimeRoot) {
        foreach ($d in (Get-ChildItem -LiteralPath $runtimeRoot -Directory -ErrorAction SilentlyContinue)) {
            [void]$paths.Add($d.FullName)
        }
    }
    $own = Get-Cfg 'jdk_dir' ''
    if ($own) { [void]$paths.Add((Resolve-FullPath $own)) }

    # 2) Program Files 下的各家 JDK（Oracle 目录名不加过滤，其它厂商只看 jdk/jre 开头）
    $vendorRoots = @(
        @{ path = "$env:ProgramFiles\Java";                       filter = '' },
        @{ path = "${env:ProgramFiles(x86)}\Java";                filter = '' },
        @{ path = "$env:ProgramFiles\Eclipse Adoptium";           filter = '^(jdk|jre)' },
        @{ path = "$env:ProgramFiles\Microsoft";                  filter = '^(jdk|jre)' },
        @{ path = "$env:ProgramFiles\Amazon Corretto";            filter = '^(jdk|jre)' },
        @{ path = "$env:ProgramFiles\Zulu";                       filter = '^(jdk|jre)' },
        @{ path = "$env:ProgramFiles\BellSoft";                   filter = '^(jdk|jre)' },
        @{ path = "$env:ProgramFiles\Semeru";                     filter = '^(jdk|jre)' }
    )
    foreach ($vr in $vendorRoots) {
        if (-not $vr.path) { continue }
        if (-not (Test-Path -LiteralPath $vr.path)) { continue }
        foreach ($d in (Get-ChildItem -LiteralPath $vr.path -Directory -ErrorAction SilentlyContinue)) {
            if ($vr.filter -and ($d.Name -notmatch $vr.filter)) { continue }
            [void]$paths.Add($d.FullName)
        }
    }

    # 3) 官方启动器自带的：.minecraft\runtime\java-runtime-x\windows-x64\java-runtime-x\bin\java.exe
    $mcRuntime = Join-Path $env:APPDATA '.minecraft\runtime'
    if (Test-Path -LiteralPath $mcRuntime) {
        Get-ChildItem -LiteralPath $mcRuntime -Directory -Recurse -Depth 3 -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'bin\java.exe') } |
            ForEach-Object { [void]$paths.Add($_.FullName) }
    }

    return ($paths | Where-Object { $_ } | Select-Object -Unique)
}

function Find-CompatibleJdk {
    param([int]$Major)

    foreach ($p in (Get-JdkCandidatePaths)) {
        $v = Get-JavaMajorVersion $p
        if ($v -eq $Major) {
            Write-Log ("检测到本机已有的 Java {0}：{1}" -f $Major, $p) 'OK'
            return $p
        }
    }
    Write-Log ("本机没有可用的 Java {0}，需要下载。" -f $Major) 'WARN'
    return $null
}

# 从镜像目录页里挑出最新的 zip 文件名（纯函数，便于离线测试）
function Select-NewestJdkZip {
    param([string]$Html, [int]$Major)

    $hits = [regex]::Matches([string]$Html, 'href="(OpenJDK' + $Major + 'U-jdk_x64_windows_hotspot_[^"]+\.zip)"')
    $best = $null
    $bestKey = ''
    foreach ($h in $hits) {
        $name = $h.Groups[1].Value
        $mm = [regex]::Match($name, 'hotspot_(\d+(?:\.\d+)*)_(\d+)\.zip$')
        if (-not $mm.Success) { continue }
        $parts = $mm.Groups[1].Value.Split('.')
        while ($parts.Count -lt 4) { $parts += '0' }
        $key = ('{0:0000}.{1:0000}.{2:0000}.{3:0000}_{4:0000}' -f `
            [int]$parts[0], [int]$parts[1], [int]$parts[2], [int]$parts[3], [int]$mm.Groups[2].Value)
        if ($key -gt $bestKey) { $bestKey = $key; $best = $name }
    }
    return $best
}

# 国内 Adoptium 镜像：列出目录里最新的 zip，拿不到返回 $null
function Get-JdkMirrorUrl {
    param([int]$Major, [string]$Base)

    $dir = $Base.TrimEnd('/') + '/' + $Major + '/jdk/x64/windows/'
    $r = Invoke-WebRequest -Uri $dir -UseBasicParsing -TimeoutSec 30 -Headers @{ 'User-Agent' = 'Alfness-Launcher' }
    $best = Select-NewestJdkZip -Html ([string]$r.Content) -Major $Major
    if (-not $best) { return $null }
    return ($dir + $best)
}

function Install-Jdk {
    param([int]$Major = 25)

    # 1) 先找现成的，不无脑下载
    $found = Find-CompatibleJdk -Major $Major
    if ($found) { return $found }

    $jdkDir = Resolve-FullPath ("runtime\jdk" + $Major)
    Write-Step ("第 1 步 / 下载并安装 JDK " + $Major + "（Temurin）")
    if ($DryRun) {
        Write-Log "DryRun：跳过 JDK 下载（预期路径 $jdkDir）" 'WARN'
        return $jdkDir
    }

    $zip = Join-Path $env:TEMP ("temurin" + $Major + '_' + [guid]::NewGuid().ToString('N') + '.zip')

    # 2) 先用国内镜像（清华 / 中科大），静态 nginx 支持 Range，能分片并发
    $got = $false
    $srcName = ''
    if ((Get-Cfg 'jdk_source' 'mirror') -ne 'official') {
        $bases = @((Get-Cfg 'jdk_mirror' 'https://mirrors.tuna.tsinghua.edu.cn/Adoptium/,https://mirrors.ustc.edu.cn/adoptium/').Split(',') |
                   ForEach-Object { $_.Trim() } | Where-Object { $_ })
        foreach ($base in $bases) {
            try {
                $mu = Get-JdkMirrorUrl -Major $Major -Base $base
                if (-not $mu) { Write-Log ("镜像 {0} 没有 Java {1} 的包" -f $base, $Major) 'WARN'; continue }
                Write-Log ("从镜像下载 JDK：{0}" -f $mu)
                Save-RemoteFile -Url $mu -Destination $zip -Retries 2 -Label ("JDK " + $Major)
                if ((Test-Path -LiteralPath $zip) -and (Get-Item -LiteralPath $zip).Length -gt 10MB) {
                    $got = $true
                    $srcName = ([uri]$mu).Host
                    break
                }
            } catch {
                Write-Log ("镜像 {0} 下载失败：{1}" -f $base, $_.Exception.Message) 'WARN'
            }
        }
    }

    # 3) 官方 Adoptium 兜底
    if (-not $got) {
        $url = "https://api.adoptium.net/v3/binary/latest/$Major/ga/windows/x64/jdk/hotspot/normal/eclipse"
        Write-Log "下载：$url"
        try {
            Save-RemoteFile -Url $url -Destination $zip -Retries 3 -Label ("JDK " + $Major + " (Temurin)")
            $srcName = 'api.adoptium.net'
            $got = $true
        } catch {
            throw "JDK 下载失败：$($_.Exception.Message)`n可手动装一个 Java $Major（Oracle 或 OpenJDK 都行），脚本会自动检测。"
        }
    }

    $sizeMb = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
    Write-Log "下载完成（$sizeMb MB），解压中……"

    $tmpDir = Join-Path $env:TEMP ("temurin" + $Major + '_' + [guid]::NewGuid().ToString('N'))
    Ensure-Directory $tmpDir
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmpDir)

    $inner = Get-ChildItem -LiteralPath $tmpDir -Directory | Select-Object -First 1
    if (-not $inner) { throw 'JDK 压缩包结构异常（没有顶层目录）' }

    Ensure-Directory (Split-Path -Parent $jdkDir)
    if (Test-Path -LiteralPath $jdkDir) { Remove-Item -LiteralPath $jdkDir -Recurse -Force }
    Move-Item -LiteralPath $inner.FullName -Destination $jdkDir
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue

    $got = Get-JavaMajorVersion $jdkDir
    if ($got -ne $Major) { throw "JDK 安装后校验失败：期望 Java $Major，实际 $got（$jdkDir）" }
    Write-Log "JDK $Major 安装完成：$jdkDir" 'OK'
    return $jdkDir
}

# =====================================================================
#  原版 26.1.2：获取官方文件清单
# =====================================================================
function New-FileItem {
    param([string]$Url, [string]$Path, [string]$Sha1, [long]$Size)
    return [pscustomobject]@{
        url  = $Url
        path = $Path
        sha1 = $Sha1
        size = $Size
    }
}

function Get-ManifestEntry {
    param([string]$VersionId)
    $manifest = Get-VersionManifest
    $entry = @($manifest.versions | Where-Object { $_.id -eq $VersionId }) | Select-Object -First 1
    if (-not $entry) { throw "官方版本清单中找不到版本：$VersionId" }
    return $entry
}

function Get-VanillaPlan {
    param([string]$VersionId)

    $entry = Get-ManifestEntry -VersionId $VersionId

    $vjsonRel = "versions/$VersionId/$VersionId.json"
    $vjsonAbs = Join-Path $script:GameDir $vjsonRel.Replace('/', '\')
    Save-RemoteFile -Url $entry.url -Destination $vjsonAbs -Sha1 $entry.sha1

    $vj = Read-JsonFile $vjsonAbs

    # 该版本要求的 Java 主版本（官方 JSON 里写着，例如 26.1.2 是 25）
    $javaMajor = 0
    if ($vj.PSObject.Properties['javaVersion'] -and $vj.javaVersion.PSObject.Properties['majorVersion']) {
        $javaMajor = [int]$vj.javaVersion.majorVersion
    }
    if ($javaMajor -le 0) {
        $cfgMajor = Get-Cfg 'java_major' ''
        if ($cfgMajor) { $javaMajor = [int]$cfgMajor } else { $javaMajor = 21 }
    }

    $files = New-Object System.Collections.ArrayList
    [void]$files.Add((New-FileItem $entry.url $vjsonRel $entry.sha1 0))
    [void]$files.Add((New-FileItem $vj.downloads.client.url $vjsonRel.Replace('json', 'jar') $vj.downloads.client.sha1 ([long]$vj.downloads.client.size)))

    # 依赖库（按平台规则 + 架构过滤）
    foreach ($lib in @($vj.libraries)) {
        if (-not (Test-LibraryAllowed $lib)) { continue }
        if (-not $lib.PSObject.Properties['downloads']) { continue }
        if (-not $lib.downloads.PSObject.Properties['artifact']) { continue }
        $art = $lib.downloads.artifact
        if (-not $art.PSObject.Properties['url'] -or -not $art.url) { continue }
        [void]$files.Add((New-FileItem $art.url ("libraries/" + $art.path) $art.sha1 ([long]$art.size)))
    }

    # 资源索引
    $assetIndexId = [string]$vj.assetIndex.id
    $idxRel = "assets/indexes/$assetIndexId.json"
    $idxAbs = Join-Path $script:GameDir $idxRel.Replace('/', '\')
    [void]$files.Add((New-FileItem $vj.assetIndex.url $idxRel $vj.assetIndex.sha1 ([long]$vj.assetIndex.size)))
    Save-RemoteFile -Url $vj.assetIndex.url -Destination $idxAbs -Sha1 $vj.assetIndex.sha1

    # 日志配置
    $logRel = $null
    if ($vj.PSObject.Properties['logging'] -and $vj.logging.PSObject.Properties['client']) {
        $lf = $vj.logging.client.file
        if ($lf) {
            $logRel = "assets/log_configs/$($lf.id)"
            [void]$files.Add((New-FileItem $lf.url $logRel $lf.sha1 ([long]$lf.size)))
        }
    }

    # 资源对象
    $idx = Read-JsonFile $idxAbs
    foreach ($p in $idx.objects.PSObject.Properties) {
        $h = [string]$p.Value.hash
        $prefix = $h.Substring(0, 2)
        [void]$files.Add((New-FileItem ($script:ResourceBaseUrl + $prefix + '/' + $h) ("assets/objects/$prefix/$h") $h ([long]$p.Value.size)))
    }

    return [pscustomobject]@{
        versionId  = $VersionId
        javaMajor  = $javaMajor
        jsonPath   = $vjsonRel
        jarPath    = $vjsonRel.Replace('json', 'jar')
        assetIndex = $assetIndexId
        logConfig  = $logRel
        files      = $files.ToArray()
    }
}

# 从本地已下载的版本 JSON 读 Java 主版本（离线快路径用）
function Get-JavaMajorFromVersion {
    param([string]$VersionId)
    $p = Join-Path $script:GameDir ("versions\$VersionId\$VersionId.json")
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        $j = Read-JsonFile $p
        if ($j.PSObject.Properties['javaVersion'] -and $j.javaVersion.PSObject.Properties['majorVersion']) {
            return [int]$j.javaVersion.majorVersion
        }
    } catch { }
    return 0
}

# =====================================================================
#  批量下载
# =====================================================================
# 并发线程数：按当前下载源取不同默认值（镜像 16 / 官方 64），限制在 1..64
function Get-DownloadThreads {
    param([int]$Override = 0)

    $n = $Override
    if ($n -le 0) {
        $mode = 'mirror'
        try { $mode = Get-SourceMode } catch { }
        if ($mode -eq 'mirror') {
            $n = [int](Get-Cfg 'download_threads_mirror' '16')
        } else {
            $n = [int](Get-Cfg 'download_threads_official' (Get-Cfg 'download_threads' '64'))
        }
    }
    if ($n -lt 1)  { $n = 1 }
    if ($n -gt 64) { $n = 64 }
    return $n
}

# 并发下载一批小文件（滚动窗口 + 自动调速），返回失败列表。
# 断点续传/重试都复用它，所以永远是 64 线程，不会退化成串行。
function Save-FileBatch {
    param(
        [object[]]$Files,
        [int]$Threads = 0,
        [string]$Label = '原版文件',
        [hashtable]$Stats = $null,
        [int]$Total = 0,
        [long]$TotalBytes = 0
    )

    $fails = New-Object System.Collections.ArrayList
    if (-not $Files -or @($Files).Count -eq 0) { return }

    if (-not $Stats) { $Stats = @{ Bytes = [long]0; Count = 0 } }

    Add-Type -AssemblyName System.Net.Http
    $limit0 = Get-DownloadThreads -Override $Threads

    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.MaxConnectionsPerServer = 64
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(600)

    try {
        $inflight = New-Object 'System.Collections.Generic.Dictionary[System.Threading.Tasks.Task,object]'
        $next = 0
        $finished = 0

        $limit     = $limit0
        $tuneMark  = Get-Date
        $tuneBytes = [long]$Stats.Bytes
        $tuned     = 0
        $fileCount = @($Files).Count

        while ($finished -lt $fileCount) {

            $el = ((Get-Date) - $tuneMark).TotalSeconds
            if ($el -ge 2.5 -and $tuned -lt 3 -and $limit -lt 64) {
                $sp = ([long]$Stats.Bytes - $tuneBytes) / $el
                if ($sp -lt (400KB) -and ($fileCount - $finished) -gt 100) {
                    $limit = [Math]::Min(64, $limit * 2)
                    $tuned++
                    Write-Log ("当前 {0}/s，偏慢，并发提到 {1} 线程" -f (Format-Bytes $sp), $limit) 'WARN'
                }
                $tuneMark  = Get-Date
                $tuneBytes = [long]$Stats.Bytes
            }

            while ($inflight.Count -lt $limit -and $next -lt $fileCount) {
                $f = $Files[$next]
                $next++
                try {
                    $inflight[$client.GetByteArrayAsync((ConvertTo-SourceUrl $f.url))] = $f
                } catch {
                    [void]$fails.Add($f)
                    $finished++
                }
            }
            if ($inflight.Count -eq 0) { break }

            $tasks = New-Object 'System.Threading.Tasks.Task[]' $inflight.Count
            $inflight.Keys.CopyTo($tasks, 0)
            $idx = [System.Threading.Tasks.Task]::WaitAny($tasks, 800)

            if ($idx -lt 0) {
                Write-ProgressLine -Label ("{0} {1}/{2}" -f $Label, $Stats.Count, $Total) -Done $Stats.Bytes -Total $TotalBytes
                continue
            }

            $task = $tasks[$idx]
            $file = $inflight[$task]
            [void]$inflight.Remove($task)

            try {
                $bytes = $task.Result
                if ($file.sha1 -and (Get-BytesSha1 $bytes) -ne $file.sha1) { throw 'SHA1 不匹配' }
                $abs = Join-Path $script:GameDir $file.path.Replace('/', '\')
                Ensure-Directory (Split-Path -Parent $abs)
                [System.IO.File]::WriteAllBytes($abs, $bytes)
                $Stats.Bytes = [long]$Stats.Bytes + $bytes.Length
                $Stats.Count = [int]$Stats.Count + 1
            } catch {
                [void]$fails.Add($file)
            }
            $finished++

            Write-ProgressLine -Label ("{0} {1}/{2}" -f $Label, $Stats.Count, $Total) -Done $Stats.Bytes -Total $TotalBytes
        }
    } finally {
        $client.Dispose()
    }

    # 正常输出（不要用逗号包裹），调用方用 @() 收集即可；空列表自然变成空数组
    foreach ($x in $fails) { $x }
}

function Invoke-DownloadPlan {
    param([object[]]$Files, [int]$BatchSize = 0)

    $BatchSize = Get-DownloadThreads -Override $BatchSize

    $need = New-Object System.Collections.ArrayList
    foreach ($f in $Files) {
        $abs = Join-Path $script:GameDir $f.path.Replace('/', '\')
        if (-not (Test-Path -LiteralPath $abs)) { [void]$need.Add($f); continue }
        if ($f.size -gt 0 -and (Get-Item -LiteralPath $abs).Length -ne [long]$f.size) { [void]$need.Add($f) }
    }
    $total = $need.Count
    if ($total -eq 0) { return }

    $totalBytes = [long]0
    foreach ($f in $need) { if ($f.size -gt 0) { $totalBytes += [long]$f.size } }
    Write-Log ("需要下载 {0} 个文件，共 {1}（{2} 线程）" -f $total, (Format-Bytes $totalBytes), $BatchSize)

    # 大文件（客户端 jar 38MB、icu4j 14MB 这些）单独流式下载，能看到实时速度
    $bigFiles   = @($need | Where-Object { [long]$_.size -ge 3MB })
    $smallFiles = @($need | Where-Object { [long]$_.size -lt 3MB })

    $doneBytes = [long]0
    $doneCount = 0

    foreach ($f in $bigFiles) {
        $abs = Join-Path $script:GameDir $f.path.Replace('/', '\')
        Save-RemoteFile -Url $f.url -Destination $abs -Sha1 $f.sha1 -Size $f.size -Label (Split-Path -Leaf $f.path)
        $doneBytes += [long]$f.size
        $doneCount++
    }

    $stats = @{ Bytes = [long]$doneBytes; Count = [int]$doneCount }
    $pending = @($smallFiles)
    $roundMax = 6
    $stuck = 0           # 失败数量连续没减少的次数
    $lastCount = -1

    for ($round = 1; $round -le $roundMax -and $pending.Count -gt 0; $round++) {
        if ($round -gt 1) {
            $waitSec = [Math]::Min(20, 2 * ($round - 1))
            Write-Log ("第 {0} 轮补下，剩余 {1} 个文件，等 {2} 秒后继续（并发 {3} 线程）" -f $round, $pending.Count, $waitSec, $BatchSize) 'WARN'
            Start-Sleep -Seconds $waitSec
        }
        $fails = @(Save-FileBatch -Files $pending -Threads $BatchSize -Label '原版文件' `
                                  -Stats $stats -Total $total -TotalBytes $totalBytes)
        Complete-Progress
        $pending = @($fails)

        if ($pending.Count -gt 0) {
            # 失败数量没变 = 并发这条路走不通（多半被限速/挡了），
            # 记一次「卡住」，满 3 次就改单线程逐个下
            if ($pending.Count -eq $lastCount) { $stuck++ } else { $stuck = 1 }
            $lastCount = $pending.Count
            Write-Log ("下载失败重试（{0}/3）：还剩 {1} 个文件" -f $stuck, $pending.Count) 'WARN'

            if ($stuck -ge 3) {
                Write-Log '连续 3 次失败数量没有减少，改用单线程逐个下载' 'WARN'
                $pending = @(Invoke-SerialRescue -Files $pending -Stats $stats -Total $total -TotalBytes $totalBytes)
                break
            }
        }
    }

    $doneBytes = [long]$stats.Bytes
    $doneCount = [int]$stats.Count
    if ($pending.Count -gt 0) {
        Write-Log ("{0} 个文件最终仍失败" -f $pending.Count) 'ERROR'
        throw ("有 {0} 个文件下载失败，请检查网络后重新启动（已下好的不会重下）" -f $pending.Count)
    }
    Write-Log ("资源下载完成：{0} 个文件，{1}" -f $total, (Format-Bytes $doneBytes)) 'OK'
}

# 单线程逐个补下（并发被挡时的兜底）。返回仍然失败的列表。
function Invoke-SerialRescue {
    param(
        [object[]]$Files,
        [hashtable]$Stats,
        [int]$Total = 0,
        [long]$TotalBytes = 0,
        [string]$Label = '原版文件'
    )

    $left = New-Object System.Collections.ArrayList
    $all = @($Files)
    $i = 0

    Write-Log ("开始单线程补下，共 {0} 个文件" -f $all.Count) 'WARN'

    foreach ($f in $all) {
        $i++
        $abs = Join-Path $script:GameDir $f.path.Replace('/', '\')
        try {
            Save-RemoteFile -Url $f.url -Destination $abs -Sha1 $f.sha1 -Size $f.size -Retries 3 -Label (Split-Path -Leaf $f.path)
            $Stats.Bytes = [long]$Stats.Bytes + [long]$f.size
            $Stats.Count = [int]$Stats.Count + 1
        } catch {
            [void]$left.Add($f)
            Write-Log ("单线程补下失败：{0}（{1}）" -f $f.path, $_.Exception.Message) 'WARN'
        }
        Write-ProgressLine -Label ("{0} {1}/{2}（单线程 {3}/{4}）" -f $Label, $Stats.Count, $Total, $i, $all.Count) `
                           -Done $Stats.Bytes -Total $TotalBytes
    }
    Complete-Progress

    if ($left.Count -eq 0) { Write-Log '单线程补下全部成功' 'OK' }
    else { Write-Log ("单线程补下后仍剩 {0} 个失败" -f $left.Count) 'WARN' }

    foreach ($x in $left) { $x }
}

# =====================================================================
#  安装清单（第二次启动只靠它做离线校验）
# =====================================================================
function Get-InstallManifestPath { return (Join-Path $script:StateDir 'install-manifest.json') }

function Save-InstallManifest {
    param($Plan)
    Ensure-Directory $script:StateDir
    $obj = [ordered]@{
        schema    = 1
        created   = (Get-Date).ToString('o')
        version   = $Plan.versionId
        gameDir   = $script:GameDir
        assetIndex = $Plan.assetIndex
        files     = $Plan.files
    }
    $json = $obj | ConvertTo-Json -Depth 6 -Compress
    Set-Content -LiteralPath (Get-InstallManifestPath) -Value $json -Encoding UTF8
}

function Read-InstallManifest {
    $p = Get-InstallManifestPath
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Read-JsonFile $p) } catch { return $null }
}

# 返回 @{ Ok=$bool; Missing=@(); Corrupt=@() }
function Test-InstallIntegrity {
    param($Manifest, [bool]$Deep)

    $missing = New-Object System.Collections.ArrayList
    $corrupt = New-Object System.Collections.ArrayList
    $checked = 0
    $rootPrefix = $script:GameDir.TrimEnd('\') + '\'

    foreach ($f in @($Manifest.files)) {
        $abs = $rootPrefix + $f.path.Replace('/', '\')
        if (-not [System.IO.File]::Exists($abs)) { [void]$missing.Add($f); continue }
        $info = New-Object System.IO.FileInfo $abs
        if ($f.size -gt 0 -and $info.Length -ne [long]$f.size) { [void]$corrupt.Add($f); continue }
        if ($Deep -and $f.sha1) {
            if ((Get-FileSha1 $abs) -ne $f.sha1) { [void]$corrupt.Add($f) }
        }
        $checked++
        if (($checked % 500) -eq 0) { Write-Host ("    已校验 {0}/{1}" -f $checked, @($Manifest.files).Count) -ForegroundColor DarkGray }
    }
    return [pscustomobject]@{
        Ok      = (($missing.Count + $corrupt.Count) -eq 0)
        Missing = $missing.ToArray()
        Corrupt = $corrupt.ToArray()
        Checked = $checked
    }
}

# =====================================================================
#  Mesa3D 软件渲染（无显卡时用 CPU 当 GPU）
# =====================================================================
function Get-GpuInfo {
    try {
        $cards = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
        return ($cards | ForEach-Object { $_.Name }) -join ' / '
    } catch { return '' }
}

function Test-NeedSoftwareGl {
    if ($null -ne $script:NeedSoftGlCache) { return $script:NeedSoftGlCache }

    $mode = (Get-Cfg 'software_gl' 'auto').ToLowerInvariant()
    if ($mode -eq 'always' -or $mode -eq '1' -or $mode -eq 'true') { $script:NeedSoftGlCache = $true; return $true }
    if ($mode -eq 'never' -or $mode -eq '0' -or $mode -eq 'false') { $script:NeedSoftGlCache = $false; return $false }

    # 白名单判定：只有探测到真正的桌面/独显厂商才认「有显卡」。
    # 服务器 BMC（ASPEED/AST2500）、Microsoft Basic Display、Hyper-V/VMware/QXL 虚拟显卡
    # 都只有 OpenGL 1.1，跑不了 MC，必须走 Mesa。
    $gpu = Get-GpuInfo
    if (-not $gpu) { $script:NeedSoftGlCache = $true; return $true }

    $real = $false
    foreach ($g in ($gpu -split ' / ')) {
        if ($g -match 'NVIDIA|GeForce|Quadro|RTX|GTX|Radeon|Advanced Micro Devices|AMD [A-Z]|Intel\(R\)|Intel Corporation|Intel Graphics|Arc\(TM\)') {
            $real = $true
        }
    }
    $script:NeedSoftGlCache = (-not $real)
    return $script:NeedSoftGlCache
}

function Install-MesaSoftwareGl {
    param([string]$JdkDir)
    $binDir = Join-Path $JdkDir 'bin'
    $marker = Join-Path $script:StateDir 'mesa.done'
    $openGlTarget = Join-Path $binDir 'opengl32.dll'

    if (Test-Path -LiteralPath $marker) {
        if (Test-Path -LiteralPath $openGlTarget) {
            Write-Log "Mesa 软件渲染已就位：$binDir" 'OK'
            return $true
        }
    }
    if (-not (Test-NeedSoftwareGl)) {
        Write-Log '检测到可用显卡，跳过 Mesa 软件渲染。' 'OK'
        return $false
    }
    if ($DryRun) { return $true }

    Write-Step '第 4 步 / 安装 Mesa3D 软件渲染（把 CPU 当虚拟 GPU）'
    Write-Log "当前显示适配器：$(Get-GpuInfo)"

    $sevenZip = $null
    foreach ($cand in @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")) {
        if (Test-Path -LiteralPath $cand) { $sevenZip = $cand; break }
    }

    $api = $null
    try {
        $api = Invoke-RestMethod -Uri $script:MesaApiUrl -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'mc-launcher' }
    } catch {
        throw "获取 Mesa 版本信息失败：$($_.Exception.Message)`n可以手动下载 https://github.com/pal1000/mesa-dist-win/releases 里的 x64 版 opengl32.dll 放到：$binDir"
    }

    $asset = @($api.assets | Where-Object { $_.name -match 'release-msvc\.7z$' }) | Select-Object -First 1
    if (-not $asset) {
        $asset = @($api.assets | Where-Object { $_.name -match '\.7z$' }) | Select-Object -First 1
    }
    if (-not $asset) { throw 'Mesa 发布页里没找到 .7z 包，请手动安装' }

    $archive = Join-Path $env:TEMP ('mesa_' + [guid]::NewGuid().ToString('N') + '.7z')
    Write-Log "下载：$($asset.name)"
    Save-RemoteFile -Url $asset.browser_download_url -Destination $archive -Retries 3 -Label 'Mesa3D'

    $outDir = Join-Path $env:TEMP ('mesa_' + [guid]::NewGuid().ToString('N'))
    Ensure-Directory $outDir

    $extracted = $false
    if ($sevenZip) {
        & $sevenZip 'x' $archive ('-o' + $outDir) '-y' | Out-Null
        $extracted = $true
    } else {
        # Win10 1803+ 自带的 bsdtar 能解 7z
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path -LiteralPath $tar) {
            try { & $tar '-xf' $archive '-C' $outDir; if ($LASTEXITCODE -eq 0) { $extracted = $true } } catch { }
        }
    }
    if (-not $extracted) {
        throw "无法解压 Mesa 包（$archive）。请安装 7-Zip 后重试，或手动把 x64\opengl32.dll 等 dll 复制到：$binDir"
    }

    $x64 = Join-Path $outDir 'x64'
    if (-not (Test-Path -LiteralPath $x64)) {
        $cand = Get-ChildItem -LiteralPath $outDir -Directory -Recurse -Filter 'x64' | Select-Object -First 1
        if ($cand) { $x64 = $cand.FullName }
    }
    if (-not (Test-Path -LiteralPath $x64)) { throw 'Mesa 包里没有 x64 目录' }

    $copied = 0
    foreach ($dll in (Get-ChildItem -LiteralPath $x64 -Filter '*.dll')) {
        Copy-Item -LiteralPath $dll.FullName -Destination (Join-Path $binDir $dll.Name) -Force
        $copied++
    }
    if ($copied -eq 0) { throw 'Mesa x64 目录里没有 dll' }

    Set-Content -LiteralPath $marker -Value (Get-Date).ToString('o') -Encoding UTF8
    Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue

    Write-Log "已把 $copied 个 Mesa DLL 放进 $binDir（llvmpipe 软件渲染）" 'OK'
    return $true
}

# =====================================================================
#  OptiFine
# =====================================================================
function Get-OptiFineJarPath {
    $custom = Get-Cfg 'optifine_jar_path' ''
    if ($custom) {
        $p = Resolve-FullPath $custom
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $dir = Join-Path $script:GameDir 'optifine'
    return (Join-Path $dir (Get-Cfg 'optifine_file' 'preview_OptiFine_26.1.2_HD_U_K1_pre2.jar'))
}

function Test-JarFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $fi = New-Object System.IO.FileInfo $Path
    if ($fi.Length -lt 200000) { return $false }
    $fs = [System.IO.File]::OpenRead($Path)
    try { $b = New-Object byte[] 4; $n = $fs.Read($b, 0, 4) } finally { $fs.Dispose() }
    return ($n -eq 4 -and $b[0] -eq 0x50 -and $b[1] -eq 0x4B)
}

function Save-OptiFineJar {
    $dest = Get-OptiFineJarPath
    if ((Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -gt 500KB) {
        Write-Log "OptiFine 安装包已存在：$dest" 'OK'
        return $dest
    }
    if ($DryRun) { return $dest }

    Write-Step '第 3 步 / 下载 OptiFine（官方源 optifine.net）'
    $fileName = Split-Path -Leaf $dest
    Ensure-Directory (Split-Path -Parent $dest)

    # optifine.net 对 PowerShell 默认 UA 返回的内容不一样，用浏览器 UA
    $ua   = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    $hdr  = @{ 'Accept' = 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8'; 'Accept-Language' = 'en-US,en;q=0.9' }
    $hdrRef = $hdr + @{ 'Referer' = 'https://optifine.net/downloads' }

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $tmp = "$dest.part"
    $escaped = [regex]::Escape($fileName)

    # 依次尝试拿 jar；只要解出来的文件是 zip（PK 头）就成功
    function Try-FetchJar([string]$url) {
        if (-not $url) { return $false }
        Write-Log "尝试：$url"
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -WebSession $session -TimeoutSec 900 -UserAgent $ua -Headers $hdrRef -ErrorAction Stop
            return (Test-JarFile $tmp)
        } catch {
            Write-Log ("  失败：{0}" -f $_.Exception.Message) 'WARN'
            return $false
        }
    }

    $ok = $false
    try {
        # --- 1) 官方 "(Mirror)" 按钮：adloadx?f=文件。这条路不经过广告站，
        #         一般 302 到 downloadx?f=...&x=<hex>，重定向后直接就是 jar ---
        $mirrorUrl = "https://optifine.net/adloadx?f=$fileName"
        $ok = Try-FetchJar $mirrorUrl

        # --- 2) 如果拿到的是网页，从里面抠出 downloadx 链接（形如 downloadx?f=xxx&x=<hex>）---
        if (-not $ok -and (Test-Path -LiteralPath $tmp)) {
            $html = ''
            try { $html = [System.IO.File]::ReadAllText($tmp) } catch { }
            $dm = [regex]::Match($html, 'downloadx\?f=' + $escaped + '(?:&amp;|&)x=([A-Za-z0-9]+)')
            if ($dm.Success) {
                $ok = Try-FetchJar ("https://optifine.net/downloadx?f=$fileName&x=" + $dm.Groups[1].Value)
            } else {
                $dm2 = [regex]::Match($html, '(?:href|src|action|location)\s*[=:]\s*["'']?([^"''<>\s]*downloadx\?[^"''<>\s]+)')
                if ($dm2.Success) {
                    $u = $dm2.Groups[1].Value -replace '&amp;', '&'
                    if ($u -notmatch '^https?://') {
                        if ($u.StartsWith('/')) { $u = 'https://optifine.net' + $u } else { $u = 'https://optifine.net/' + $u }
                    }
                    $ok = Try-FetchJar $u
                }
            }
        }

        # --- 3) 兜底：config.ini 里粘的完整链接（从浏览器抓到的 downloadx 地址）---
        if (-not $ok) {
            $manual = Get-Cfg 'optifine_url' ''
            if ($manual) {
                Write-Log '自动链路没拿到 jar，改用 config.ini 里的 optifine_url'
                $ok = Try-FetchJar $manual
            }
        }

        # --- 4) 最后直接请求 downloadx（个别版本不需要令牌）---
        if (-not $ok) { $ok = Try-FetchJar ("https://optifine.net/downloadx?f=$fileName") }

        if (-not $ok) { throw '所有下载入口拿到的都是网页而不是 jar' }

        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
        Move-Item -LiteralPath $tmp -Destination $dest -Force
        Write-Log "OptiFine 下载完成：$dest" 'OK'
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw "OptiFine 下载失败：$($_.Exception.Message)"
    }
    return $dest
}

# OptiFine 当 Mod 装：把 jar 放进 libraries，自己生成一个 inheritsFrom 的版本 JSON。
# 这样不需要弹官方安装器、不需要点 Install（PCL 的「OptiFine 将作为 Mod 进行下载」就是这个思路）。
function Install-OptiFineAsVersion {
    param([string]$McVersion, [string]$OptiFineJar)

    if (-not (Test-Path -LiteralPath $OptiFineJar)) { throw "OptiFine 安装包不存在：$OptiFineJar" }

    # 文件名 -> 版本号：OptiFine-26.1.2_HD_U_K1_pre2.jar / preview_OptiFine_1.21_HD_U_J1.jar
    $leaf = [System.IO.Path]::GetFileNameWithoutExtension($OptiFineJar)
    $ver = $leaf -replace '^(preview_)?OptiFine[-_]', ''
    $ver = $ver -replace '^preview[-_]', ''
    if (-not $ver -or $ver -eq $leaf) { throw "无法从文件名解析 OptiFine 版本：$leaf" }

    $libRel = "optifine/OptiFine/$ver/OptiFine-$ver.jar"
    $libAbs = Join-Path $script:GameDir ('libraries\' + ($libRel -replace '/', '\'))
    Ensure-Directory (Split-Path -Parent $libAbs)
    Copy-Item -LiteralPath $OptiFineJar -Destination $libAbs -Force

    $id = "$McVersion-OptiFine_$ver"
    $vdir = Join-Path $script:GameDir ("versions\$id")
    Ensure-Directory $vdir

    $obj = [ordered]@{
        id           = $id
        inheritsFrom = $McVersion
        type         = 'release'
        libraries    = @(
            [ordered]@{
                name      = "optifine:OptiFine:$ver"
                downloads = [ordered]@{
                    artifact = [ordered]@{
                        path = $libRel
                        size = [long](Get-Item -LiteralPath $libAbs).Length
                    }
                }
            }
        )
        arguments    = [ordered]@{
            game = @('--tweakClass', 'optifine.OptiFineTweaker')
        }
    }
    ($obj | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath (Join-Path $vdir "$id.json") -Encoding UTF8

    Write-Log ("OptiFine 已作为 Mod 安装：{0}" -f $id) 'OK'
    Write-Log ("  库文件：{0}" -f $libAbs)
    return $id
}

function Get-InstalledOptiFineVersion {
    param([string]$McVersion)
    $vd = Join-Path $script:GameDir 'versions'
    if (-not (Test-Path -LiteralPath $vd)) { return $null }
    $hit = Get-ChildItem -LiteralPath $vd -Directory |
        Where-Object { $_.Name -match 'OptiFine' -and $_.Name -match [regex]::Escape($McVersion) } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($hit) { return $hit.Name }
    return $null
}

function New-LauncherProfilesFile {
    $p = Join-Path $script:GameDir 'launcher_profiles.json'
    if (Test-Path -LiteralPath $p) { return }
    $json = @'
{"profiles":{},"settings":{"enableSnapshots":false,"enableAdvanced":false},"version":3}
'@
    Set-Content -LiteralPath $p -Value $json -Encoding UTF8
}

# OptiFine 官方安装器没有静默参数，只能弹 GUI 点一次 Install。
# 这里负责：准备好目录 -> 拉起安装器 -> 轮询等待 -> 自动接着启动。
function Install-OptiFineProfile {
    param([string]$JdkDir, [string]$McVersion)

    $existing = Get-InstalledOptiFineVersion $McVersion
    if ($existing -and -not $ReinstallOptiFine) {
        Write-Log "OptiFine 已安装：$existing" 'OK'
        return $existing
    }
    if ($DryRun) { return $null }

    $jar = Get-OptiFineJarPath
    if (-not (Test-Path -LiteralPath $jar)) { throw "OptiFine 安装包不存在：$jar" }

    Write-Step '第 5 步 / 安装 OptiFine（这一步需要你点一次按钮）'
    New-LauncherProfilesFile

    # 安装器默认往 %APPDATA%\.minecraft 装；若该目录不存在，用目录联接把它指向本目录，
    # 这样点 Install 就会装到我们这边，不需要你手动改路径。
    $defaultMc = Join-Path $env:APPDATA '.minecraft'
    $junctionMade = $false
    if (-not (Test-Path -LiteralPath $defaultMc)) {
        try {
            New-Item -ItemType Junction -Path $defaultMc -Target $script:GameDir -ErrorAction Stop | Out-Null
            $junctionMade = $true
            Write-Log "已临时把 $defaultMc 联接指向 $script:GameDir"
        } catch {
            Write-Log "创建目录联接失败（$($_.Exception.Message)），将需要你手动填写路径" 'WARN'
        }
    }

    $javaW = Join-Path $JdkDir 'bin\javaw.exe'
    Write-Host ''
    Write-Host '  ------------------------------------------------------------' -ForegroundColor Yellow
    Write-Host '   OptiFine 安装器即将打开，请在弹出的窗口里：' -ForegroundColor Yellow
    Write-Host '     1) 确认 "Minecraft directory" 指向：' -ForegroundColor Yellow
    Write-Host "        $script:GameDir" -ForegroundColor White
    Write-Host '     2) 点 Install' -ForegroundColor Yellow
    Write-Host '   装好后本窗口会自动继续，无需手动操作。' -ForegroundColor Yellow
    Write-Host '  ------------------------------------------------------------' -ForegroundColor Yellow
    Write-Host ''

    $proc = Start-Process -FilePath $javaW -ArgumentList @('-jar', ('"' + $jar + '"')) -PassThru

    $deadline = (Get-Date).AddMinutes(20)
    $found = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $found = Get-InstalledOptiFineVersion $McVersion
        if ($found) { break }
        if ($proc.HasExited) {
            Start-Sleep -Seconds 2
            $found = Get-InstalledOptiFineVersion $McVersion
            break
        }
    }

    if ($junctionMade) {
        try { (Get-Item -LiteralPath $defaultMc -Force).Delete() } catch { }
    }

    # 万一安装器装到了别处（%APPDATA%\.minecraft 本来就存在的情况），把结果搬回来
    if (-not $found) {
        $other = Join-Path $defaultMc 'versions'
        if (Test-Path -LiteralPath $other) {
            $hit = Get-ChildItem -LiteralPath $other -Directory |
                Where-Object { $_.Name -match 'OptiFine' -and $_.Name -match [regex]::Escape($McVersion) } |
                Select-Object -First 1
            if ($hit) {
                $dst = Join-Path $script:GameDir ('versions\' + $hit.Name)
                Copy-Item -LiteralPath $hit.FullName -Destination $dst -Recurse -Force
                $libSrc = Join-Path $defaultMc 'libraries\optifine'
                if (Test-Path -LiteralPath $libSrc) {
                    $libDst = Join-Path $script:GameDir 'libraries\optifine'
                    Ensure-Directory (Split-Path -Parent $libDst)
                    Copy-Item -LiteralPath $libSrc -Destination $libDst -Recurse -Force
                }
                $found = $hit.Name
                Write-Log "已从 $defaultMc 把 OptiFine 安装结果复制过来：$found" 'WARN'
            }
        }
    }

    if (-not $found) {
        Write-Log '没有检测到 OptiFine 安装结果（可能你点了 Cancel 或超时）。本次先启动原版。' 'WARN'
        return $null
    }

    Write-Log "OptiFine 安装成功：$found" 'OK'
    return $found
}

# =====================================================================
#  版本解析（处理 inheritsFrom，OptiFine 装的版本要用）
# =====================================================================
function Resolve-VersionChain {
    param([string]$VersionId)
    $chain = New-Object System.Collections.ArrayList
    $cur = $VersionId
    for ($i = 0; $i -lt 8; $i++) {
        $p = Join-Path $script:GameDir ("versions\$cur\$cur.json")
        if (-not (Test-Path -LiteralPath $p)) {
            if ($i -eq 0) { throw "版本文件不存在：$p" }
            break
        }
        $j = Read-JsonFile $p
        [void]$chain.Add([pscustomobject]@{ id = $cur; json = $j })
        if ($j.PSObject.Properties['inheritsFrom'] -and $j.inheritsFrom) { $cur = [string]$j.inheritsFrom } else { break }
    }
    return $chain.ToArray()
}

# =====================================================================
#  版本隔离判定（与具体启动器无关）
#
#  隔离 = mods / resourcepacks / saves / 配置 都在 versions\<版本>\ 下，互不影响
#  公用 = 都在 .minecraft\mods 那套公共目录里
#
#  判定优先级（先命中先用）：
#    1) config.ini 的 version_isolation = always / never   （用户一锤定音）
#    2) 用户手动标记 versions\<版本>\.mclauncher-isolation  （单个版本手动纠正）
#    3) 各启动器自己的记录（PCL2 / HMCL）
#    4) 目录内容特征（任何启动器隔离后都会留下这些）
# =====================================================================
function Get-VersionIsolationOverride {
    param([string]$VersionId)
    $f = Join-Path $script:GameDir ("versions\$VersionId\.mclauncher-isolation")
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { $t = ((Get-Content -LiteralPath $f -Raw -ErrorAction Stop) -replace '\s', '').ToLowerInvariant() } catch { return $null }
    if ($t -match '^(isolated|true|1|隔离)') { return $true }
    if ($t -match '^(shared|false|0|公用)')  { return $false }
    return $null
}

function Set-VersionIsolationOverride {
    param([string]$VersionId, [bool]$Isolated)
    $dir = Join-Path $script:GameDir ("versions\$VersionId")
    if (-not (Test-Path -LiteralPath $dir)) { throw "版本目录不存在：$dir" }
    $f = Join-Path $dir '.mclauncher-isolation'
    if ($Isolated) { $v = 'isolated' } else { $v = 'shared' }
    Set-Content -LiteralPath $f -Value $v -Encoding UTF8
    if ($script:IsoCache.ContainsKey($VersionId)) { $script:IsoCache.Remove($VersionId) }
    Write-Log ("已标记 {0} 为{1}" -f $VersionId, $(if ($Isolated) { '隔离' } else { '公用' })) 'OK'
}

# HMCL 把每个版本的隔离开关记在 .minecraft\hmcl.json 的 versionConfigs 里
function Get-HmclIsolationMap {
    if ($null -ne $script:HmclIsoCache) { return $script:HmclIsoCache }
    $map = @{}
    $f = Join-Path $script:GameDir 'hmcl.json'
    if (Test-Path -LiteralPath $f) {
        try {
            $j = Read-JsonFile $f
            if ($j.PSObject.Properties['versionConfigs']) {
                foreach ($vc in @($j.versionConfigs)) {
                    if ($vc.PSObject.Properties['id'] -and $vc.PSObject.Properties['independent']) {
                        $map[[string]$vc.id] = [bool]$vc.independent
                    }
                }
            }
        } catch { }
    }
    $script:HmclIsoCache = $map
    return $map
}

# PCL2 把开关写进 versions\<版本>\PCL\Setup.ini，返回 $null 表示"这个文件没给出答案"
function Get-PclIsolationFlag {
    param([string]$VersionDir)
    $setup = Join-Path $VersionDir 'PCL\Setup.ini'
    if (-not (Test-Path -LiteralPath $setup)) { return $null }
    try { $lines = Get-Content -LiteralPath $setup -Encoding UTF8 } catch { return $null }
    foreach ($line in $lines) {
        if ($line -match '^\s*VersionArgumentIndieV2\s*:\s*True\s*$')  { return $true }
        if ($line -match '^\s*VersionArgumentIndie\s*:\s*1\s*$')        { return $true }
        if ($line -match '^\s*VersionArgumentIndieV2\s*:\s*False\s*$') { return $false }
        if ($line -match '^\s*VersionArgumentIndie\s*:\s*0\s*$')        { return $false }
    }
    return $null
}

function Get-VersionIsolation {
    param([string]$VersionId)

    # 1) 全局强制
    $mode = (Get-Cfg 'version_isolation' 'auto').ToLowerInvariant()
    if ($mode -eq 'always' -or $mode -eq '1' -or $mode -eq 'true') { return $true }
    if ($mode -eq 'never' -or $mode -eq '0' -or $mode -eq 'false') { return $false }

    # 只对真正要启动的版本查一次，查过就记住
    if ($script:IsoCache.ContainsKey($VersionId)) { return [bool]$script:IsoCache[$VersionId] }

    $result = $false
    # 2) 单版本手动标记
    $ov = Get-VersionIsolationOverride $VersionId
    if ($null -ne $ov) {
        $result = $ov
    } else {
        $vdir = Join-Path $script:GameDir ("versions\$VersionId")

        # 3a) PCL2
        $pcl = Get-PclIsolationFlag $vdir
        # 3b) HMCL（全局表 + 版本目录里的 hmclversion.cfg）
        $hmclMap = Get-HmclIsolationMap
        if ($null -ne $pcl) {
            $result = $pcl
        } elseif ($hmclMap.ContainsKey($VersionId)) {
            $result = [bool]$hmclMap[$VersionId]
        } elseif (Test-Path -LiteralPath (Join-Path $vdir 'hmclversion.cfg')) {
            try {
                $hc = Read-JsonFile (Join-Path $vdir 'hmclversion.cfg')
                if ($hc.PSObject.Properties['independent']) { $result = [bool]$hc.independent }
                else { $result = $false }
            } catch { $result = $false }
        } else {
            # 4) 目录内容特征：任何启动器做完版本隔离，这些都会出现在版本目录里
            $result = $false
            foreach ($mark in @('mods', 'resourcepacks', 'saves', 'shaderpacks', 'options.txt', 'config')) {
                if (Test-Path -LiteralPath (Join-Path $vdir $mark)) { $result = $true; break }
            }
        }
    }

    $script:IsoCache[$VersionId] = $result
    return $result
}

# 该版本启动时真正的 --gameDir
function Get-VersionGameDir {
    param([string]$VersionId)
    if (Get-VersionIsolation $VersionId) {
        $d = Join-Path $script:GameDir ("versions\" + $VersionId)
        if (Test-Path -LiteralPath $d) { return $d }
    }
    return $script:GameDir
}

function Build-Classpath {
    param([object[]]$Chain)

    # 父 -> 子 合并，子覆盖父
    $libs = New-Object System.Collections.ArrayList
    $mainClass = $null
    $assetIndex = $null
    $logConfigId = $null
    $jvmArgs = New-Object System.Collections.ArrayList
    $gameArgs = New-Object System.Collections.ArrayList
    $defaultUserJvm = $null

    for ($i = $Chain.Count - 1; $i -ge 0; $i--) {
        $j = $Chain[$i].json
        if ($j.PSObject.Properties['mainClass'] -and $j.mainClass) { $mainClass = [string]$j.mainClass }
        if ($j.PSObject.Properties['assetIndex'] -and $j.assetIndex) { $assetIndex = $j.assetIndex }
        if ($j.PSObject.Properties['logging'] -and $j.logging -and $j.logging.PSObject.Properties['client']) {
            $logConfigId = [string]$j.logging.client.file.id
        }
        if ($j.PSObject.Properties['arguments']) {
            if ($j.arguments.PSObject.Properties['jvm']) { foreach ($a in @($j.arguments.jvm)) { [void]$jvmArgs.Add($a) } }
            if ($j.arguments.PSObject.Properties['game']) { foreach ($a in @($j.arguments.game)) { [void]$gameArgs.Add($a) } }
            if ($j.arguments.PSObject.Properties['default-user-jvm']) { $defaultUserJvm = $j.arguments.'default-user-jvm' }
        }
        if ($j.PSObject.Properties['libraries']) { foreach ($l in @($j.libraries)) { [void]$libs.Add($l) } }
    }

    # 游戏主 jar
    $jarId = $null
    foreach ($c in $Chain) {
        $j = $c.json
        if ($j.PSObject.Properties['jar'] -and $j.jar) { $jarId = [string]$j.jar; break }
        if (Test-Path -LiteralPath (Join-Path $script:GameDir ("versions\$($c.id)\$($c.id).jar"))) { $jarId = $c.id; break }
    }
    if (-not $jarId) { $jarId = $Chain[$Chain.Count - 1].id }

    $cp = New-Object System.Collections.ArrayList
    $nativesJars = New-Object System.Collections.ArrayList
    $missing = New-Object System.Collections.ArrayList
    foreach ($lib in $libs) {
        if (-not (Test-LibraryAllowed $lib)) { continue }

        $relPath = $null
        if ($lib.PSObject.Properties['downloads'] -and $lib.downloads.PSObject.Properties['artifact']) {
            $art = $lib.downloads.artifact
            if ($art.PSObject.Properties['path'] -and $art.path) { $relPath = [string]$art.path }
        }
        if (-not $relPath) { $relPath = Get-MavenRelativePath ([string]$lib.name) }
        if (-not $relPath) { continue }

        $abs = Join-Path $script:GameDir ('libraries\' + $relPath.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $abs)) {
            [void]$missing.Add($abs)
            continue
        }
        [void]$cp.Add($abs)
        if ([string]$lib.name -match ':natives-') { [void]$nativesJars.Add($abs) }
    }
    $gameJar = Join-Path $script:GameDir ("versions\$jarId\$jarId.jar")
    if (-not (Test-Path -LiteralPath $gameJar)) { [void]$missing.Add($gameJar) }
    [void]$cp.Add($gameJar)

    return [pscustomobject]@{
        MainClass     = $mainClass
        Classpath     = $cp.ToArray()
        NativesJars   = $nativesJars.ToArray()
        Missing       = $missing.ToArray()
        AssetIndex    = $assetIndex
        LogConfigId   = $logConfigId
        JvmArgs       = $jvmArgs.ToArray()
        GameArgs      = $gameArgs.ToArray()
        DefaultUserJvm = $defaultUserJvm
        JarId         = $jarId
    }
}

function Expand-NativeLibraries {
    param([object[]]$NativesJars, [string]$NativesDir)
    Ensure-Directory $NativesDir
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    foreach ($jar in $NativesJars) {
        try {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($jar)
            try {
                foreach ($entry in $zip.Entries) {
                    if ($entry.Name -match '\.(dll|so|dylib)$') {
                        $target = Join-Path $NativesDir $entry.Name
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
                    }
                }
            } finally { $zip.Dispose() }
        } catch {
            Write-Log "解压本地库失败（可忽略，LWJGL 会自行解压）：$jar" 'WARN'
        }
    }
}

# =====================================================================
#  离线 UUID（Java 版 OfflinePlayer 算法）
# =====================================================================
function Get-OfflineUuid {
    param([string]$Name)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try { $h = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("OfflinePlayer:$Name")) }
    finally { $md5.Dispose() }
    $h[6] = [byte](($h[6] -band 0x0F) -bor 0x30)
    $h[8] = [byte](($h[8] -band 0x3F) -bor 0x80)
    $hex = [System.BitConverter]::ToString($h).Replace('-', '').ToLowerInvariant()
    return '{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12)
}

# =====================================================================
#  启动
# =====================================================================
function ConvertTo-CommandLineArg {
    param([string]$Arg)
    if ($Arg -eq '') { return '""' }
    # 空格、引号、以及 cmd 的元字符都要加引号（& 在 .cmd 里会被当成命令分隔符）
    if ($Arg -match '[\s"&|<>^]') {
        return '"' + ($Arg -replace '(\\*)"', '$1$1\"') + '"'
    }
    return $Arg
}

function Build-LaunchCommandLine {
    param([string]$VersionId, [string]$JdkDir)

    $chain = Resolve-VersionChain $VersionId
    $plan  = Build-Classpath $chain
    if ($plan.Missing.Count -gt 0) {
        $list = ($plan.Missing | Select-Object -First 5) -join "`n  "
        throw "启动所需的文件缺失（共 $($plan.Missing.Count) 个）：`n  $list`n请用 -ForceUpdate 重新运行修复。"
    }
    if (-not $plan.MainClass) { throw '版本 JSON 里没有 mainClass' }

    $nativesDir = Join-Path $script:GameDir ("natives\" + $VersionId)
    Expand-NativeLibraries -NativesJars $plan.NativesJars -NativesDir $nativesDir

    # 版本隔离：mods / resourcepacks / saves 在 versions\<版本>\ 下，--gameDir 要跟着走
    $gameDirForRun = Get-VersionGameDir $VersionId
    if ($gameDirForRun -ne $script:GameDir) {
        Write-Log ("版本隔离：游戏目录 → {0}" -f $gameDirForRun) 'OK'
    }

    $userName = Get-Cfg 'username' 'Steve'
    $vars = @{
        'auth_player_name'  = $userName
        'auth_uuid'         = (Get-OfflineUuid $userName)
        'auth_access_token' = '0'
        'clientid'          = ''
        'auth_xuid'         = ''
        'user_type'         = 'legacy'
        'version_name'      = $VersionId
        'version_type'      = 'release'
        'game_directory'    = $gameDirForRun
        'assets_root'       = (Join-Path $script:GameDir 'assets')
        'assets_index_name' = [string]$plan.AssetIndex.id
        'natives_directory' = $nativesDir
        'launcher_name'     = (Get-Cfg 'launcher_brand' 'Alfness-Launcher')
        'launcher_version'  = $script:AppVersion
        'classpath'         = ($plan.Classpath -join ';')
        'classpath_separator' = ';'
        'library_directory' = (Join-Path $script:GameDir 'libraries')
    }

    $argv = New-Object System.Collections.ArrayList

    # 1) 用户自定义 JVM 参数
    $extra = (Get-Cfg 'java_extra_args' '').Trim()
    if ($extra) { foreach ($t in ($extra -split '\s+')) { if ($t) { [void]$argv.Add($t) } } }

    # 2) 官方 default-user-jvm（内存 / GC），内存量按配置覆盖
    if ($plan.DefaultUserJvm) {
        $du = Expand-ArgumentList -List $plan.DefaultUserJvm -Variables $vars
        $minMb = [int](Get-Cfg 'min_memory_mb' '2048')
        $maxMb = [int](Get-Cfg 'max_memory_mb' '4096')
        foreach ($a in $du) {
            if ($a -match '^-Xm[sx]') { continue }
            [void]$argv.Add($a)
        }
        [void]$argv.Add("-Xms${minMb}M")
        [void]$argv.Add("-Xmx${maxMb}M")
    }

    # 3) 版本 JSON 的 jvm 参数
    foreach ($a in (Expand-ArgumentList -List $plan.JvmArgs -Variables $vars)) { [void]$argv.Add($a) }

    # 4) 日志配置
    if ($plan.LogConfigId) {
        $logCfg = Join-Path $script:GameDir ("assets\log_configs\$($plan.LogConfigId)")
        if (Test-Path -LiteralPath $logCfg) {
            [void]$argv.Add("-Dlog4j.configurationFile=$logCfg")
        }
    }

    # 5) 主类 + 游戏参数
    [void]$argv.Add($plan.MainClass)
    foreach ($a in (Expand-ArgumentList -List $plan.GameArgs -Variables $vars)) { [void]$argv.Add($a) }

    $gameExtra = (Get-Cfg 'game_extra_args' '').Trim()
    if ($gameExtra) { foreach ($t in ($gameExtra -split '\s+')) { if ($t) { [void]$argv.Add($t) } } }

    # 窗口大小（0 = 不指定，交给游戏自己决定）
    $winW = [int](Get-Cfg 'window_width' '0')
    $winH = [int](Get-Cfg 'window_height' '0')
    if ($winW -gt 0 -and $winH -gt 0) {
        [void]$argv.Add('--width');  [void]$argv.Add([string]$winW)
        [void]$argv.Add('--height'); [void]$argv.Add([string]$winH)
    }

    # 要在控制台里看输出就必须用 java.exe（javaw.exe 没有控制台输出）
    $wantConsole = (Get-CfgBool 'log_window' $true) -or (Get-CfgBool 'keep_console' $false)
    $exe = Join-Path $JdkDir 'bin\java.exe'
    if (-not $wantConsole) { $exe = Join-Path $JdkDir 'bin\javaw.exe' }

    $cmd = ($argv | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' '
    return [pscustomobject]@{
        Exe       = $exe
        Arguments = $cmd
        Argv      = $argv.ToArray()
        WorkingDir = $gameDirForRun
        NativesDir = $nativesDir
        JavaHome   = $JdkDir
        GameDir    = $gameDirForRun
        Isolated   = ($gameDirForRun -ne $script:GameDir)
        VersionName = $VersionId
    }
}

# 启动游戏需要的环境变量（软渲染时才设）
function Get-GameEnv {
    $envs = @{}
    if (Test-NeedSoftwareGl) {
        $envs['GALLIUM_DRIVER'] = Get-Cfg 'mesa_driver' 'llvmpipe'
        $envs['LIBGL_ALWAYS_SOFTWARE'] = '1'
        $override = Get-Cfg 'mesa_gl_version' ''
        if ($override) { $envs['MESA_GL_VERSION_OVERRIDE'] = $override }
    }
    return $envs
}

# 生成「在新 cmd 窗口里跑游戏」的批处理，日志直接打在那个窗口
function New-GameRunnerCmd {
    param($Launch)

    $envs = Get-GameEnv
    Ensure-Directory $script:StateDir
    $runner = Join-Path $script:StateDir 'run-last.cmd'

    # cmd 会把 % 当变量展开，路径里万一有 % 要转义
    $safeExe  = $Launch.Exe -replace '%', '%%'
    $safeArgs = $Launch.Arguments -replace '%', '%%'

    $verTitle = ''
    if ($Launch.PSObject.Properties['VersionName'] -and $Launch.VersionName) { $verTitle = ' ' + $Launch.VersionName }

    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('@echo off')
    [void]$lines.Add('setlocal')
    [void]$lines.Add(('title Minecraft{0}' -f $verTitle))
    # 自己切到游戏目录，这样双击这个 cmd 也能直接跑
    # 注意结尾的反斜杠：cd /d "D:\x\" 里的 \" 会被 cmd 当成转义引号
    $cdDir = $Launch.WorkingDir.TrimEnd('\')
    if ($cdDir -match '^[A-Za-z]:$') { $cdDir = $cdDir + '\' }
    if ($cdDir.EndsWith('\')) { [void]$lines.Add(('cd /d {0}' -f $cdDir)) }
    else { [void]$lines.Add(('cd /d "{0}"' -f $cdDir)) }
    [void]$lines.Add('echo ------------------------------------------------------------')
    [void]$lines.Add(('echo  Minecraft{0}' -f $verTitle))
    [void]$lines.Add('echo  This window shows the game log.')
    [void]$lines.Add('echo  Closing this window will also stop Minecraft.')
    [void]$lines.Add('echo ------------------------------------------------------------')
    [void]$lines.Add('echo.')
    foreach ($k in $envs.Keys) { [void]$lines.Add(('set "{0}={1}"' -f $k, $envs[$k])) }
    [void]$lines.Add(('"{0}" {1}' -f $safeExe, $safeArgs))
    [void]$lines.Add('set "MC_EXIT=%ERRORLEVEL%"')
    [void]$lines.Add('echo.')
    # 注意：pause 和 timeout 在 stdin 被重定向时都会立刻返回（窗口一闪而过），
    # 只有 ping 这种纯网络等待不依赖控制台输入。
    [void]$lines.Add('if not "%MC_EXIT%"=="0" (')
    [void]$lines.Add('  echo ============================================================')
    [void]$lines.Add('  echo  Minecraft exited with code %MC_EXIT%')
    [void]$lines.Add('  echo  Window stays open 60 seconds so you can read the error.')
    [void]$lines.Add('  echo ============================================================')
    [void]$lines.Add('  ping -n 61 127.0.0.1 >nul 2>&1')
    [void]$lines.Add(') else (')
    [void]$lines.Add('  echo ============================================================')
    [void]$lines.Add('  echo  Minecraft exited normally.')
    [void]$lines.Add('  echo ============================================================')
    [void]$lines.Add('  ping -n 4 127.0.0.1 >nul 2>&1')
    [void]$lines.Add(')')
    [void]$lines.Add('endlocal')

    Set-Content -LiteralPath $runner -Value $lines -Encoding ASCII
    return $runner
}

# 用 CreateProcess + CREATE_NEW_CONSOLE 起一个真正独立的控制台进程。
# 这是唯一可靠的「新开一个 cmd 窗口」的办法：
#   - Start-Process 一个 .cmd：子进程可能挂在启动器的控制台上，父窗口一关就被带走
#   - cmd /c start：依赖中间脚本文件，实测在部分机器上文件刚写完就没了
# 失败时返回 $null，调用方可以回退。
function Start-ProcessInNewConsole {
    param([string]$Exe, [string]$Arguments, [string]$WorkingDirectory)

    if (-not ('Win32Console.Proc' -as [type])) {
        Add-Type -Namespace Win32Console -Name Proc -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct STARTUPINFO {
    public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
    public int dwX; public int dwY; public int dwXSize; public int dwYSize;
    public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute;
    public int dwFlags; public short wShowWindow; public short cbReserved2;
    public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
}
[StructLayout(LayoutKind.Sequential)]
public struct PROCESS_INFORMATION {
    public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId;
}
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern bool CreateProcess(string lpApplicationName, string lpCommandLine,
    IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles,
    uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory,
    ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool CloseHandle(IntPtr hObject);
'@
    }

    $CREATE_NEW_CONSOLE = 0x00000010
    $si = New-Object Win32Console.Proc+STARTUPINFO
    $si.cb = [System.Runtime.InteropServices.Marshal]::SizeOf([type]([Win32Console.Proc+STARTUPINFO]))
    $pi = New-Object Win32Console.Proc+PROCESS_INFORMATION

    $cmdLine = '"' + $Exe + '" ' + $Arguments
    # 同时给 lpApplicationName 和完整命令行：前者避免路径解析出错，后者保证 argv[0] 正确
    $ok = [Win32Console.Proc]::CreateProcess($Exe, $cmdLine, [IntPtr]::Zero, [IntPtr]::Zero,
            $false, $CREATE_NEW_CONSOLE, [IntPtr]::Zero, $WorkingDirectory, [ref]$si, [ref]$pi)
    if (-not $ok) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        Write-Log ("CreateProcess 失败（Win32 错误 {0}）命令行=[{1}] 工作目录=[{2}]" -f $err, $cmdLine, $WorkingDirectory) 'WARN'
        return $null
    }
    [void][Win32Console.Proc]::CloseHandle($pi.hThread)
    [void][Win32Console.Proc]::CloseHandle($pi.hProcess)
    return $pi.dwProcessId
}

# 在新窗口里启动游戏：启动器自己可以马上关掉，日志留在那个窗口
function Start-GameInLogWindow {
    param($Launch)

    $envs = Get-GameEnv
    foreach ($k in $envs.Keys) { Set-Item -Path ("env:" + $k) -Value $envs[$k] -ErrorAction SilentlyContinue }

    $stateDir = $script:StateDir
    Ensure-Directory $stateDir

    Write-Log ("启动命令行：" + $Launch.Exe + ' ' + $Launch.Arguments)

    # 留两份给人复现用（失败也无所谓，不参与启动）
    try {
        $dump = Join-Path $stateDir 'last-command.txt'
        Set-Content -LiteralPath $dump -Value ('"' + $Launch.Exe + '" ' + $Launch.Arguments) -Encoding UTF8
    } catch { }
    try { $null = New-GameRunnerCmd -Launch $Launch } catch { }

    $argsStr = $Launch.Arguments
    $pid2 = Start-ProcessInNewConsole -Exe $Launch.Exe -Arguments $argsStr -WorkingDirectory $Launch.WorkingDir
    if ($pid2) {
        Write-Log ("已在新控制台里启动，PID {0}" -f $pid2) 'OK'
        return $pid2
    }

    # 回退：用 start 再试一次
    Write-Log '改用 start 启动' 'WARN'
    $argvStart = @('/c', 'start', '""', '/D', $Launch.WorkingDir, 'cmd', '/c', $Launch.Exe) + @($Launch.Argv)
    $p = Start-Process -FilePath 'cmd.exe' -ArgumentList $argvStart -NoNewWindow -PassThru
    return $p
}

# 在游戏窗口右下角贴一个 Alfness-Launcher 角标（透明、可穿透、跟着窗口走）
function Start-LauncherBadge {
    param([int]$GamePid, [string]$Text, [string]$LogPath, [bool]$HideOnMenu = $true)

    $script2 = Join-Path $script:Root 'AlfnessOverlay.ps1'
    if (-not (Test-Path -LiteralPath $script2)) {
        Write-Log '找不到 AlfnessOverlay.ps1，跳过角标' 'WARN'
        return
    }
    $ps = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
    if (-not $ps) { Write-Log '找不到 powershell.exe，跳过角标' 'WARN'; return }

    $dbg = Join-Path $script:LogDir 'badge.log'
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
        '-File', ('"' + $script2 + '"'),
        '-GamePid', [string]$GamePid,
        '-Text', ('"' + $Text + '"'),
        '-DebugLog', ('"' + $dbg + '"')
    )
    if ($LogPath) { $argList += @('-LogPath', ('"' + $LogPath + '"')) }
    if ($HideOnMenu) { $argList += '-HideOnMenu' }

    try {
        Start-Process -FilePath $ps -ArgumentList $argList -WindowStyle Hidden | Out-Null
        if ($HideOnMenu) {
            Write-Log ("角标已安排：{0}（进主菜单后自动隐藏）" -f $Text) 'OK'
        } else {
            Write-Log ("角标已安排：{0}（常驻）" -f $Text) 'OK'
        }
    } catch {
        Write-Log ("角标启动失败：{0}" -f $_.Exception.Message) 'WARN'
    }
}

function Start-Game {
    param($Launch)

    $envs = Get-GameEnv

    if ($DryRun) {
        Write-Host ''
        Write-Host '--- 启动命令行（DryRun，不执行）---' -ForegroundColor Cyan
        Write-Host ("工作目录: " + $Launch.WorkingDir)
        foreach ($k in $envs.Keys) { Write-Host ("env {0}={1}" -f $k, $envs[$k]) }
        Write-Host ($Launch.Exe + ' ' + $Launch.Arguments)
        Write-Host '-----------------------------------' -ForegroundColor Cyan
        return 0
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName         = $Launch.Exe
    $psi.Arguments        = $Launch.Arguments
    $psi.WorkingDirectory = $Launch.WorkingDir
    $psi.UseShellExecute  = $false
    foreach ($k in $envs.Keys) { $psi.EnvironmentVariables[$k] = $envs[$k] }

    Write-Log "启动：$($Launch.Exe)" 'OK'
    $proc = [System.Diagnostics.Process]::Start($psi)
    return $proc
}

# =====================================================================
#  自检
# =====================================================================
# 取一批真实的下载地址用来测速（优先资源对象，和实际下载走同一条 CDN 路径）
function Get-TestDownloadUrls {
    param([int]$Count = 48)

    $urls = New-Object System.Collections.ArrayList
    $idxDir = Join-Path $script:GameDir 'assets\indexes'
    if (Test-Path -LiteralPath $idxDir) {
        $idxFile = Get-ChildItem -LiteralPath $idxDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
                   Sort-Object Length -Descending | Select-Object -First 1
        if ($idxFile) {
            try {
                $j = Read-JsonFile $idxFile.FullName
                $hashes = @($j.objects.PSObject.Properties | ForEach-Object { [string]$_.Value.hash } |
                            Where-Object { $_ -and $_.Length -ge 2 } | Select-Object -First $Count)
                foreach ($h in $hashes) {
                    [void]$urls.Add('https://resources.download.minecraft.net/' + $h.Substring(0, 2) + '/' + $h)
                }
            } catch { }
        }
    }

    if ($urls.Count -lt 8) {
        try {
            $man = Get-VersionManifest
            foreach ($v in @($man.versions | Select-Object -First $Count)) { [void]$urls.Add([string]$v.url) }
        } catch { }
    }
    # 注意：空数组直接 return 会变成 $null，用一元逗号保住数组
    return ,$urls.ToArray()
}

function Invoke-SpeedTest {
    param([int[]]$Threads = @(1, 8, 16, 32, 64), [int]$Count = 48)

    Write-Host ''
    Write-Host '  ======== 下载速度测试 ========' -ForegroundColor White

    $src = Get-SourceMode
    $srcName = 'Mojang 官方'
    if ($src -eq 'mirror') { $srcName = '镜像 ' + (Get-MirrorHost) }
    Write-Host ("  下载源: {0}" -f $srcName) -ForegroundColor DarkGray

    $urls = @(Get-TestDownloadUrls -Count $Count)
    if ($urls.Count -eq 0) {
        Write-Host '  拿不到测试地址（需要先跑过一次下载，或网络不通）' -ForegroundColor Red
        return 1
    }
    Write-Host ("  测试文件: {0} 个" -f $urls.Count) -ForegroundColor DarkGray
    Write-Host ''

    Add-Type -AssemblyName System.Net.Http
    $results = @()

    foreach ($t in $Threads) {
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.MaxConnectionsPerServer = $t
        $client = New-Object System.Net.Http.HttpClient($handler)
        $client.Timeout = [TimeSpan]::FromSeconds(60)

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $bytes = [long]0
        $inflight = New-Object 'System.Collections.Generic.Dictionary[System.Threading.Tasks.Task,object]'
        $next = 0
        $done = 0

        while ($done -lt $urls.Count) {
            while ($inflight.Count -lt $t -and $next -lt $urls.Count) {
                $u = ConvertTo-SourceUrl $urls[$next]
                $next++
                try { $inflight[$client.GetByteArrayAsync($u)] = 1 } catch { $done++ }
            }
            if ($inflight.Count -eq 0) { break }
            $arr = New-Object 'System.Threading.Tasks.Task[]' $inflight.Count
            $inflight.Keys.CopyTo($arr, 0)
            $i = [System.Threading.Tasks.Task]::WaitAny($arr, 2000)
            if ($i -lt 0) { continue }
            $task = $arr[$i]
            [void]$inflight.Remove($task)
            try { $bytes += $task.Result.Length } catch { }
            $done++
        }
        $sw.Stop()
        $client.Dispose()

        $speed = [long]0
        if ($sw.Elapsed.TotalSeconds -gt 0) { $speed = [long]($bytes / $sw.Elapsed.TotalSeconds) }
        $results += [pscustomobject]@{ Threads = $t; Speed = $speed }
        Write-Host ("  {0,3} 线程: {1,12}   ({2} 个文件 / {3:N1}s)" -f $t, ((Format-Bytes $speed) + '/s'), $done, $sw.Elapsed.TotalSeconds)
    }

    Write-Host ''
    $best = $results | Sort-Object Speed -Descending | Select-Object -First 1
    Write-Host ("  最快: {0} 线程 → {1}/s" -f $best.Threads, (Format-Bytes $best.Speed)) -ForegroundColor Green
    Write-Host ''
    return 0
}

function Invoke-SelfTest {    Write-Host '=== 自检 ===' -ForegroundColor Cyan
    $script:SelfTestFailed = $false
    $script:NeedSoftGlCache = $null

    $fixture = @'
{
  "id": "26.1.2", "mainClass": "net.minecraft.client.main.Main",
  "assetIndex": { "id": "30", "sha1": "x", "size": 1, "url": "https://example/30.json" },
  "arguments": {
    "default-user-jvm": [ {"value": ["-Xms2G","-Xmx4G"]}, {"rules":[{"action":"allow","os":{"name":"windows","versionRange":{"min":"10.0.17134"}}}],"value":["-XX:+UseZGC"]} ],
    "jvm": [ "-Djava.library.path=${natives_directory}", {"rules":[{"action":"allow","os":{"name":"windows"}}],"value":"-XX:HeapDumpPath=x"}, {"rules":[{"action":"allow","os":{"name":"osx"}}],"value":["-XstartOnFirstThread"]}, "-cp", "${classpath}" ],
    "game": [ "--username", "${auth_player_name}", {"rules":[{"action":"allow","features":{"is_demo_user":true}}],"value":"--demo"} ]
  },
  "libraries": [
    {"name":"org.lwjgl:lwjgl:3.4.1","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1.jar","url":"https://example/a.jar","sha1":"s","size":1}}},
    {"name":"org.lwjgl:lwjgl:3.4.1:natives-windows","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows.jar","url":"https://example/b.jar","sha1":"s","size":1}},"rules":[{"action":"allow","os":{"name":"windows"}}]},
    {"name":"org.lwjgl:lwjgl:3.4.1:natives-windows-x86","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows-x86.jar","url":"https://example/c.jar","sha1":"s","size":1}},"rules":[{"action":"allow","os":{"name":"windows"}}]},
    {"name":"org.lwjgl:lwjgl:3.4.1:natives-linux","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-linux.jar","url":"https://example/d.jar","sha1":"s","size":1}},"rules":[{"action":"allow","os":{"name":"linux"}}]}
  ]
}
'@
    $j = $fixture | ConvertFrom-Json

    $ok = $true
    function Check([string]$Name, [bool]$Cond) {
        if ($Cond) { Write-Host ("  [PASS] " + $Name) -ForegroundColor Green }
        else { Write-Host ("  [FAIL] " + $Name) -ForegroundColor Red; $script:SelfTestFailed = $true }
    }

    $script:Arch = 'x86_64'

    $libs = @($j.libraries | Where-Object { Test-LibraryAllowed $_ })
    Check '依赖过滤：Linux 变体被排除' (-not ($libs.name -match 'natives-linux'))
    Check '依赖过滤：x86 变体被排除'   (-not ($libs.name -match 'natives-windows-x86'))
    Check '依赖过滤：x64 变体保留'      ([bool]($libs.name -match 'natives-windows$'))

    $vars = @{ 'natives_directory' = 'C:\n'; 'classpath' = 'a.jar;b.jar' }
    $jvm = Expand-ArgumentList -List $j.arguments.jvm -Variables $vars
    Check 'macOS 专属参数被排除' (-not ($jvm -contains '-XstartOnFirstThread'))
    Check 'Windows 专属参数保留' ([bool]($jvm -match 'HeapDumpPath')) 
    Check '占位符替换生效'       ($jvm -contains '-Djava.library.path=C:\n')
    Check 'classpath 替换生效'   ($jvm -contains 'a.jar;b.jar')

    $gv = @{ 'auth_player_name' = 'Steve' }
    $game = Expand-ArgumentList -List $j.arguments.game -Variables $gv
    Check 'demo 参数被排除' ($game -notcontains '--demo')
    Check '游戏参数替换'    ($game -contains 'Steve')

    $du = Expand-ArgumentList -List $j.arguments.'default-user-jvm' -Variables @{}
    Check 'default-user-jvm 解析' (($du -contains '-Xmx4G') -and ($du -contains '-XX:+UseZGC'))

    $uuid = Get-OfflineUuid 'Notch'
    Check '离线 UUID 算法' ($uuid -eq 'b50ad385-829d-3141-a216-7e7d7539ba7f')

    $q = ConvertTo-CommandLineArg 'C:\Program Files\x.jar'
    Check '带空格参数加引号' ($q -eq '"C:\Program Files\x.jar"')

    if ($script:SelfTestFailed) { Write-Host '=== 自检失败 ===' -ForegroundColor Red; return 1 }
    Write-Host '=== 自检全部通过 ===' -ForegroundColor Green
    return 0
}

# =====================================================================
#  主流程
# =====================================================================
function Main {
    Write-Host ''
    Write-Host '  Minecraft Java 启动器' -ForegroundColor White
    Write-Host ("  " + $script:AppName + " v" + $script:AppVersion + "  [" + $script:BuildTag + "]") -ForegroundColor DarkGray
    Write-Host ''

    if ($NoMirror) {
        $script:ForceOfficial = $true
        $script:SourceMode = 'official'
    }

    if ($env:PROCESSOR_ARCHITEW6432) {
        $archRaw = $env:PROCESSOR_ARCHITEW6432
    } else {
        $archRaw = $env:PROCESSOR_ARCHITECTURE
    }
    switch ($archRaw) {
        'AMD64' { $script:Arch = 'x86_64' }
        'ARM64' { $script:Arch = 'arm64' }
        'x86'   { $script:Arch = 'x86' }
        default { $script:Arch = 'x86_64' }
    }

    $script:Config = Read-IniFile (Join-Path $script:Root 'config.ini')
    Ensure-Directory $script:StateDir
    Ensure-Directory $script:LogDir

    # 向导结果优先于 config.ini
    $hasSettings = Import-SettingsToConfig

    # 命令行 -GameDir 优先级最高
    if ($GameDir) { $script:Config['minecraft_dir'] = $GameDir }

    $script:GameDir = Resolve-FullPath (Get-Cfg 'minecraft_dir' '.minecraft')
    Ensure-Directory $script:GameDir
    $script:LogFile = Join-Path $script:LogDir ('launcher-' + (Get-Date -Format 'yyyyMMdd') + '.log')

    # 首次运行（或 -Setup）：问 玩家名 / 版本 / OptiFine
    $interactive = (-not $DryRun) -and (-not $CheckOnly)
    if ($Setup -or (-not $hasSettings)) {
        if (-not $interactive) {
            Write-Log '非交互模式且还没有设置，跳过向导，使用 config.ini 里的默认值。' 'WARN'
        } else {
            Invoke-SetupWizard
        }
    } elseif ($interactive -and (Get-CfgBool 'ask_version' $true)) {
        # 启动前先问：启动已下载的，还是下载新的
        $cur = Get-Cfg 'mc_version' '26.1.2'
        $sel = Invoke-StartChoice -Current $cur
        switch ($sel.action) {
            'setup' {
                Invoke-SetupWizard
            }
            'download' {
                $nv = $sel.version
                Write-Host ''
                Write-Host ('  [OptiFine] 为 {0} 选择' -f $nv) -ForegroundColor White
                $of = Select-OptiFine -McVersion $nv

                # ---- 额外组件：逐个询问 ----
                $ex = Ask-ExtraComponents -McVersion $nv -OptiFineInUse ([bool]$of.use)
                if ($ex.dropOptiFine) { $of.use = $false }

                $who = Select-Profile -Current (Get-Cfg 'username' '')
                Update-Settings @{
                    mc_version       = $nv
                    use_optifine     = [bool]$of.use
                    optifine_file    = [string]$of.file
                    username         = [string]$who
                    extra_fabric     = [bool]$ex.fabric
                    extra_fabric_api = [bool]$ex.fabricApi
                    extra_forge      = [bool]$ex.forge
                }
                Write-Log ("已选择下载 {0}，玩家 {1}" -f $nv, $who) 'OK'
            }
            'launch' {
                if ($sel.version -and $sel.version -ne $cur) {
                    Update-Settings @{ mc_version = $sel.version }
                    $wantOf = Get-CfgBool 'use_optifine' $false
                    if ($sel.hasOptiFine -and (-not $wantOf)) {
                        Update-Settings @{ use_optifine = $true }
                        Write-Log ("{0} 已装 OptiFine，本次带上" -f $sel.version) 'OK'
                    } elseif ((-not $sel.hasOptiFine) -and $wantOf) {
                        $script:Config['use_optifine'] = 'false'
                        Write-Log ("{0} 还没装 OptiFine，本次按原版启动（想装用 -ReinstallOptiFine）" -f $sel.version) 'WARN'
                    }
                    Write-Log ("本次启动版本：{0}" -f $sel.version) 'OK'
                }
                # 选完版本再问用哪套登录配置（只有一套时不会打扰）
                $who = Select-Profile -Current (Get-Cfg 'username' '')
                if ($who -and $who -ne (Get-Cfg 'username' '')) {
                    Update-Settings @{ username = [string]$who }
                    Write-Log ("本次使用登录配置：离线{0}" -f $who) 'OK'
                }
            }
        }
    }

    # 向导 / 版本菜单里可能改了游戏目录，重新解析
    $script:GameDir = Resolve-FullPath (Get-Cfg 'minecraft_dir' '.minecraft')
    Ensure-Directory $script:GameDir

    $mcVersion = Get-Cfg 'mc_version' '26.1.2'
    Write-Log "游戏目录：$script:GameDir"
    Write-Log "目标版本：$mcVersion   玩家：$(Get-Cfg 'username' 'Steve')   CPU 架构：$($script:Arch)"

    # ---- 已装过？走「只校验 + 启动」快路径 ----
    $manifest = Read-InstallManifest
    $manifestDir = ''
    if ($manifest -and $manifest.PSObject.Properties['gameDir']) { $manifestDir = [string]$manifest.gameDir }
    $needInstall = $ForceUpdate -or ($null -eq $manifest) -or ($manifest.version -ne $mcVersion) -or
                   ($manifestDir -ne '' -and $manifestDir -ne $script:GameDir)
    if ($needInstall -and $manifest -and $manifestDir -ne '' -and $manifestDir -ne $script:GameDir) {
        Write-Log ("游戏目录变了（{0} → {1}），需要重新准备文件" -f $manifestDir, $script:GameDir) 'WARN'
    }

    # 这个版本是别的启动器（PCL2 / HMCL / 官方）装好的？那就不重新下载，直接用它自己的 json 启动
    $localJson = Join-Path $script:GameDir ("versions\$mcVersion\$mcVersion.json")
    $coveredByManifest = ($manifest -and $manifest.version -eq $mcVersion -and
                          ($manifestDir -eq '' -or $manifestDir -eq $script:GameDir))
    $externalVersion = (Test-Path -LiteralPath $localJson) -and (-not $coveredByManifest) -and (-not $ForceUpdate)

    $jdkDir = $null
    $javaMajor = 0

    if ($externalVersion) {
        Write-Step ("使用本地已有版本 " + $mcVersion + "（不重新下载）")
        $javaMajor = Get-JavaMajorFromVersion $mcVersion
        if ($javaMajor -le 0) {
            $cfgMajor = Get-Cfg 'java_major' ''
            if ($cfgMajor) { $javaMajor = [int]$cfgMajor } else { $javaMajor = 21 }
        }
        $jdkDir = Install-Jdk -Major $javaMajor
    } elseif (-not $needInstall) {
        Write-Step '第 2 步 / 完整性校验（离线，不联网）'
        $res = Test-InstallIntegrity -Manifest $manifest -Deep:$DeepVerify
        if ($res.Ok) {
            Write-Log ("校验通过：{0} 个文件一致{1}" -f $res.Checked, $(if ($DeepVerify) { '（含 SHA1）' } else { '' })) 'OK'
        } else {
            Write-Log ("发现 {0} 个缺失、{1} 个损坏，开始修复……" -f $res.Missing.Count, $res.Corrupt.Count) 'WARN'
            $plan = Get-VanillaPlan -VersionId $mcVersion
            Invoke-DownloadPlan -Files $plan.files
            Save-InstallManifest -Plan $plan
            Write-Log '修复完成' 'OK'
        }
        $javaMajor = Get-JavaMajorFromVersion $mcVersion
        if ($javaMajor -le 0) {
            $cfgMajor = Get-Cfg 'java_major' ''
            if ($cfgMajor) { $javaMajor = [int]$cfgMajor } else { $javaMajor = 21 }
        }
        $jdkDir = Install-Jdk -Major $javaMajor
    } else {
        # ---- 首次安装 ----
        Write-Step ("第 0 步 / 读取 Minecraft " + $mcVersion + " 的版本信息")
        $plan = Get-VanillaPlan -VersionId $mcVersion
        $jdkDir = Install-Jdk -Major $plan.javaMajor
        $srcName = 'Mojang 官方'
        if ((Get-SourceMode) -eq 'mirror') { $srcName = '镜像 ' + (Get-MirrorHost) }
        Write-Step ("第 2 步 / 下载原版 Minecraft " + $mcVersion + "（" + $srcName + "）")
        Write-Log ("需要 {0} 个文件，来源：{1}" -f $plan.files.Count, $srcName)
        Invoke-DownloadPlan -Files $plan.files
        Save-InstallManifest -Plan $plan
        Write-Log '原版安装完成' 'OK'
    }

    if (-not $needInstall) { Write-Step '第 3 步 / 检查 OptiFine 与运行环境' }

    $null = Install-MesaSoftwareGl -JdkDir $jdkDir

    # ---- 额外组件（Fabric / Fabric API / Forge）：首次下载时选过就装一次 ----
    $loaderVersion = $null
    if ((Get-CfgBool 'extra_fabric' $false) -or (Get-CfgBool 'extra_fabric_api' $false) -or (Get-CfgBool 'extra_forge' $false)) {
        Write-Step '安装额外组件（Fabric / Fabric API / Forge）'
        $ex = Install-ExtraComponents -McVersion $mcVersion -JdkDir $jdkDir

        # 只清成功的标记；失败的留着，下次启动还会再试
        $keepFab = (Get-CfgBool 'extra_fabric' $false) -and (-not $ex.Fabric)
        $keepApi = (Get-CfgBool 'extra_fabric_api' $false) -and (-not $ex.Api)
        $keepFr  = (Get-CfgBool 'extra_forge' $false) -and (-not $ex.Forge)

        $script:Config['extra_fabric']     = $(if ($keepFab) { 'true' } else { 'false' })
        $script:Config['extra_fabric_api'] = $(if ($keepApi) { 'true' } else { 'false' })
        $script:Config['extra_forge']      = $(if ($keepFr)  { 'true' } else { 'false' })
        Update-Settings @{
            extra_fabric     = $script:Config['extra_fabric']
            extra_fabric_api = $script:Config['extra_fabric_api']
            extra_forge      = $script:Config['extra_forge']
        }
        if ($keepFab -or $keepApi -or $keepFr) {
            Write-Log '有额外组件没装上，标记已保留，下次启动会重试' 'WARN'
        }

        if ($ex.Version) {
            $loaderVersion = $ex.Version
            $mcVersion = $loaderVersion
            $script:Config['mc_version'] = $loaderVersion
            $script:Config['use_optifine'] = 'false'
            Update-Settings @{ mc_version = $loaderVersion; use_optifine = 'false' }
            Write-Log ("启动版本改为：{0}" -f $loaderVersion) 'OK'
        }
    }

    # ---- OptiFine：可选，任何环节失败都自动跳过，不影响启动原版 ----
    $useOptiFine = (-not $SkipOptiFine) -and (Get-CfgBool 'use_optifine' $false) -and (-not $externalVersion)
    $optiVersion = $null

    if ($externalVersion) {
        Write-Log '这是别的启动器装的版本，OptiFine / mod 都跟版本本身走，跳过安装流程。'
    } elseif (-not $useOptiFine) {
        Write-Log '未启用 OptiFine，直接启动原版。'
    } else {
        try {
            if (-not (Test-JarFile (Get-OptiFineJarPath))) { $null = Save-OptiFineJar }
            if ($needInstall -or $ReinstallOptiFine) {
                # 首选：当 Mod 装（无需 GUI），失败才退回官方安装器
                try {
                    $optiVersion = Install-OptiFineAsVersion -McVersion $mcVersion -OptiFineJar (Get-OptiFineJarPath)
                } catch {
                    Write-Log ("按 Mod 安装失败，改用官方安装器：{0}" -f $_.Exception.Message) 'WARN'
                    $optiVersion = Install-OptiFineProfile -JdkDir $jdkDir -McVersion $mcVersion
                }
            } else {
                $optiVersion = Get-InstalledOptiFineVersion $mcVersion
                if (-not $optiVersion) {
                    Write-Log '没有检测到 OptiFine 安装，开始安装……' 'WARN'
                    try {
                        $optiVersion = Install-OptiFineAsVersion -McVersion $mcVersion -OptiFineJar (Get-OptiFineJarPath)
                    } catch {
                        Write-Log ("按 Mod 安装失败，改用官方安装器：{0}" -f $_.Exception.Message) 'WARN'
                        $optiVersion = Install-OptiFineProfile -JdkDir $jdkDir -McVersion $mcVersion
                    }
                } else {
                    Write-Log "OptiFine 已安装：$optiVersion" 'OK'
                }
            }
        } catch {
            Write-Log ("OptiFine 环节失败，自动跳过：{0}" -f $_.Exception.Message) 'WARN'
            $optiVersion = $null
        }
        if (-not $optiVersion) {
            Write-Log '本次以原版启动。以后想再试：start-minecraft.bat -ReinstallOptiFine' 'WARN'
        }
    }

    $launchVersion = $mcVersion
    if ($optiVersion) { $launchVersion = $optiVersion }

    Write-Step ("第 6 步 / 启动（" + $launchVersion + "）")
    $launch = Build-LaunchCommandLine -VersionId $launchVersion -JdkDir $jdkDir

    if ($CheckOnly) {
        Write-Log '资源校验通过（-CheckOnly 指定只校验），文件齐全，可以启动。' 'OK'
        Write-Host ''
        Write-Host ('  将使用 Java：' + $launch.Exe) -ForegroundColor DarkGray
        Write-Host ('  工作目录    ：' + $launch.WorkingDir) -ForegroundColor DarkGray
        return
    }

    if ($DryRun) {
        $null = Start-Game -Launch $launch   # 只打印命令行，不执行
        return
    }

    $proc = $null
    $gamePid = 0
    if (Get-CfgBool 'log_window' $true) {
        # 新开一个 cmd 窗口跑游戏，日志留在那儿；启动器自己可以马上关
        $proc = Start-GameInLogWindow -Launch $launch
        if ($proc -is [int]) { $gamePid = [int]$proc }
        elseif ($proc -and $proc.PSObject.Properties['Id']) { $gamePid = [int]$proc.Id }
        Write-Host ''
        Write-Host '  已在新窗口里启动，日志就在那个窗口里。' -ForegroundColor DarkGray
        Write-Host '  这个启动器窗口可以直接关掉；关掉日志窗口会连游戏一起关。' -ForegroundColor DarkGray
    } else {
        $proc = Start-Game -Launch $launch
        if ($proc -and $proc.PSObject.Properties['Id']) { $gamePid = [int]$proc.Id }
    }

    # 游戏窗口右下角的角标（默认关闭，见 config.ini 的说明）
    if (Get-CfgBool 'badge' $false) {
        $badgeLog = Join-Path $launch.GameDir 'logs\latest.log'
        Start-LauncherBadge -GamePid $gamePid `
                            -Text (Get-Cfg 'badge_text' 'Alfness-Launcher') `
                            -LogPath $badgeLog `
                            -HideOnMenu (Get-CfgBool 'badge_hide_on_menu' $true)
    }

    if (Get-CfgBool 'wait_for_exit' $false) {
        Write-Log '等待游戏退出……（关闭游戏后本窗口才会结束）'
        if ($gamePid -gt 0) {
            $gp = Get-Process -Id $gamePid -ErrorAction SilentlyContinue
            if ($gp) { $gp.WaitForExit() }
        } elseif ($proc -and $proc.PSObject.Properties['WaitForExit']) {
            $proc.WaitForExit()
        }
        Write-Log '游戏已退出。' 'OK'
    } else {
        Write-Log '已启动。若没看到窗口，请检查：是否在远程桌面会话里、日志 logs\latest.log。' 'OK'
        Write-Host ''
        if (Test-NeedSoftwareGl) {
            Write-Host '  提示：这台机器没有可用显卡，正在用 CPU 软渲染，1080p 大概只有几帧到十几帧。' -ForegroundColor DarkGray
            Write-Host '        F3 里显卡应该显示 llvmpipe / Mesa。' -ForegroundColor DarkGray
        } else {
            Write-Host '  提示：正在使用显卡渲染，F3 里能看到显卡型号。' -ForegroundColor DarkGray
        }
    }
}

# =====================================================================
if ($SelfTest) {
    $code = Invoke-SelfTest
    exit $code
}

if ($SpeedTest) {
    $script:Config = Read-IniFile (Join-Path $script:Root 'config.ini')
    Ensure-Directory $script:StateDir
    Ensure-Directory $script:LogDir
    $null = Import-SettingsToConfig
    $script:GameDir = Resolve-FullPath (Get-Cfg 'minecraft_dir' '.minecraft')
    $code = Invoke-SpeedTest
    exit $code
}

try {
    Main
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace 'ERROR' }
    Write-Host ''
    Write-Host '  运行失败，详见上面的错误信息。' -ForegroundColor Red
    exit 1
}
