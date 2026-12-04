# 诊断：对任意 .minecraft 目录列出所有可启动版本、隔离判定、gameDir 指向
# 用法：powershell -File check-real-dir.ps1 -McDir "D:\Minecraft\.minecraft"
param([string]$McDir = 'D:\Minecraft\.minecraft')

$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

if (-not (Test-Path -LiteralPath $McDir)) { "找不到目录：$McDir"; exit 1 }

$script:GameDir  = $McDir
$script:Config   = @{}
$script:Root     = $baseDir
$script:LogDir   = Join-Path $env:TEMP 'mclog'
$script:StateDir = Join-Path $env:TEMP 'mcstate'
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 'x.log'

$list = @(Get-InstalledBaseVersions)
'{0,-36} {1,-10} {2}' -f '版本', '隔离', '标记'
'-' * 60
foreach ($v in ($list | Sort-Object Name)) {
    $iso = Get-VersionIsolation $v.Name
    '{0,-36} {1,-10} {2}' -f $v.Name, $(if ($iso) { '隔离' } else { '公用' }), $(if ($v.HasOptiFine) { 'OptiFine' } else { '' })
}
$isoCount = 0
foreach ($v in $list) { if (Get-VersionIsolation $v.Name) { $isoCount++ } }
"`n共 $($list.Count) 个可启动版本；隔离 $isoCount 个"
"`n--- 抽 3 个看 gameDir 会指到哪 ---"
foreach ($n in @('26.1.2-OptiFine_K1_pre2', '1.19.3', '1.17.1')) {
    if (@($list | Where-Object { $_.Name -eq $n }).Count -gt 0) {
        "  {0,-30} -> {1}" -f $n, (Get-VersionGameDir $n)
    }
}

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
