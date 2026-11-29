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

    $line = '  {0} [{1}] {2,5:0.0}%   {3}   {4}/s   ETA {5}{6}' -f $Label, $bar, $pct, $sizeTxt, (Format-Bytes $st.Speed), $eta, $Extra
    if ($line.Length -gt $st.MaxWidth) { $line = $line.Substring(0, $st.MaxWidth) }
    if ($line.Length -lt $st.Width) { $line = $line + (' ' * ($st.Width - $line.Length)) } else { $st.Width = $line.Length }

    Write-Host ("`r" + $line) -NoNewline
}

# 单文件下载：流式读取，边下边显示速度；带重试和 SHA1 校验
function Save-RemoteFile {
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

    # ---------- 3. 需要下载的话，再问版本和 OptiFine ----------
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
    }

    # ---------- 4. 登录配置 ----------
    $playerName = Select-Profile -Current '' -AlwaysAsk

    # ---------- 保存 ----------
    $settings = [ordered]@{
        minecraft_dir = $gameDir
        username      = $playerName
        mc_version    = $mcVer
        use_optifine  = $useOf
        optifine_file = $ofFile
        saved_at      = (Get-Date).ToString('o')
    }
    Save-Settings $settings
    $script:Config['minecraft_dir'] = $gameDir
    $script:Config['username']     = $playerName
    $script:Config['mc_version']   = $mcVer
    $script:Config['use_optifine'] = $(if ($useOf) { 'true' } else { 'false' })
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

function Install-Jdk {
    param([int]$Major = 25)

    # 1) 先找现成的，不无脑下载
    $found = Find-CompatibleJdk -Major $Major
    if ($found) { return $found }

    $jdkDir = Resolve-FullPath ("runtime\jdk" + $Major)
    Write-Step ("第 1 步 / 下载并安装 JDK " + $Major + "（Adoptium Temurin）")
    if ($DryRun) {
        Write-Log "DryRun：跳过 JDK 下载（预期路径 $jdkDir）" 'WARN'
        return $jdkDir
    }

    $url = "https://api.adoptium.net/v3/binary/latest/$Major/ga/windows/x64/jdk/hotspot/normal/eclipse"
    $zip = Join-Path $env:TEMP ("temurin" + $Major + '_' + [guid]::NewGuid().ToString('N') + '.zip')
    Write-Log "下载：$url"
    try {
        Save-RemoteFile -Url $url -Destination $zip -Retries 3 -Label ("JDK " + $Major + " (Temurin)")
    } catch {
        throw "JDK 下载失败：$($_.Exception.Message)`n可手动装一个 Java $Major（Oracle 或 OpenJDK 都行），脚本会自动检测。"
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
function Invoke-DownloadPlan {
    param([object[]]$Files, [int]$BatchSize = 48)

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
    Write-Log ("需要下载 {0} 个文件，共 {1}" -f $total, (Format-Bytes $totalBytes))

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

    $fails = New-Object System.Collections.ArrayList
    if ($smallFiles.Count -gt 0) {
        Add-Type -AssemblyName System.Net.Http
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.MaxConnectionsPerServer = 32
        $client  = New-Object System.Net.Http.HttpClient($handler)
        $client.Timeout = [TimeSpan]::FromSeconds(600)

        try {
            for ($i = 0; $i -lt $smallFiles.Count; $i += $BatchSize) {
                $end   = [Math]::Min($i + $BatchSize - 1, $smallFiles.Count - 1)
                $batch = @($smallFiles[$i..$end])
                $tasks = @()
                foreach ($f in $batch) {
                    $t = $client.GetByteArrayAsync($f.url)
                    $tasks += [pscustomobject]@{ Task = $t; File = $f }
                }
                foreach ($item in $tasks) {
                    try {
                        $item.Task.Wait()
                        $bytes = $item.Task.Result
                        if ($item.File.sha1 -and (Get-BytesSha1 $bytes) -ne $item.File.sha1) { throw 'SHA1 不匹配' }
                        $abs = Join-Path $script:GameDir $item.File.path.Replace('/', '\')
                        Ensure-Directory (Split-Path -Parent $abs)
                        [System.IO.File]::WriteAllBytes($abs, $bytes)
                        $doneBytes += $bytes.Length
                        $doneCount++
                    } catch {
                        [void]$fails.Add($item.File)
                    }
                }
                Write-ProgressLine -Label ("原版文件 {0}/{1}" -f $doneCount, $total) -Done $doneBytes -Total $totalBytes
            }
        } finally {
            $client.Dispose()
        }
        Complete-Progress
    }

    if ($fails.Count -gt 0) {
        Write-Log ("{0} 个文件批量下载失败，逐个重试" -f $fails.Count) 'WARN'
        foreach ($f in $fails) {
            $abs = Join-Path $script:GameDir $f.path.Replace('/', '\')
            Save-RemoteFile -Url $f.url -Destination $abs -Sha1 $f.sha1 -Size $f.size -Label (Split-Path -Leaf $f.path)
            if ($f.size -gt 0) { $doneBytes += [long]$f.size }
            $doneCount++
        }
    }
    Write-Log ("资源下载完成：{0} 个文件，{1}" -f $total, (Format-Bytes $doneBytes)) 'OK'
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
        'launcher_name'     = 'mc-launcher'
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
function Invoke-SelfTest {
    Write-Host '=== 自检 ===' -ForegroundColor Cyan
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
                $who = Select-Profile -Current (Get-Cfg 'username' '')
                Update-Settings @{ mc_version = $nv; use_optifine = [bool]$of.use; optifine_file = [string]$of.file; username = [string]$who }
                Write-Log ("已选择下载 {0}，玩家 {1}，开始准备文件" -f $nv, $who) 'OK'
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
        Write-Step ("第 2 步 / 下载原版 Minecraft " + $mcVersion + "（官方 piston-meta / piston-data）")
        Write-Log ("需要 {0} 个文件，其中资源对象来自 resources.download.minecraft.net" -f $plan.files.Count)
        Invoke-DownloadPlan -Files $plan.files
        Save-InstallManifest -Plan $plan
        Write-Log '原版安装完成' 'OK'
    }

    if (-not $needInstall) { Write-Step '第 3 步 / 检查 OptiFine 与运行环境' }

    $null = Install-MesaSoftwareGl -JdkDir $jdkDir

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
                $optiVersion = Install-OptiFineProfile -JdkDir $jdkDir -McVersion $mcVersion
            } else {
                $optiVersion = Get-InstalledOptiFineVersion $mcVersion
                if (-not $optiVersion) {
                    Write-Log '没有检测到 OptiFine 安装，开始安装……' 'WARN'
                    $optiVersion = Install-OptiFineProfile -JdkDir $jdkDir -McVersion $mcVersion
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

    # 游戏窗口右下角的 Alfness-Launcher 角标（进主菜单后隐藏）
    if (Get-CfgBool 'badge' $true) {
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

try {
    Main
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace 'ERROR' }
    Write-Host ''
    Write-Host '  运行失败，详见上面的错误信息。' -ForegroundColor Red
    exit 1
}
