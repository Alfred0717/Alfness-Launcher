# 对比：列表阶段是否还会读隔离状态（用真实目录 D:\Minecraft\.minecraft）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$script:GameDir  = 'D:\Minecraft\.minecraft'
$script:Config   = @{}
$script:Root     = $baseDir
$script:LogDir   = Join-Path $env:TEMP 'mclog'
$script:StateDir = Join-Path $env:TEMP 'mcstate'
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 'x.log'

# --- 现在的行为：只读文件名 ---
$script:IsoCache = @{}
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$list = @(Get-InstalledBaseVersions)
$sw.Stop()
"列表阶段耗时      : $($sw.ElapsedMilliseconds) ms"
"期间读了几次隔离  : $($script:IsoCache.Count) 次   <- 应该是 0"
"版本数            : $($list.Count)"

# --- 旧行为：每个版本都查一遍（模拟） ---
$script:IsoCache = @{}
$sw2 = [System.Diagnostics.Stopwatch]::StartNew()
foreach ($v in $list) { $null = Get-VersionIsolation $v.Name }
$sw2.Stop()
"全量预读耗时      : $($sw2.ElapsedMilliseconds) ms（$($list.Count) 次文件系统扫描）"

# --- 现在：只查真正要启动的那一个 ---
$script:IsoCache = @{}
$sw3 = [System.Diagnostics.Stopwatch]::StartNew()
$iso = Get-VersionIsolation '1.19.3'
$sw3.Stop()
"选中后只读 1 个   : $($sw3.ElapsedMilliseconds) ms  -> 1.19.3 隔离=$iso"

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
