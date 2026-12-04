# 测试：版本隔离识别（PCL2 标记 / 目录特征 / 手动覆盖）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('iso_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work 'mc'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{}

function New-Ver([string]$name) {
    $d = Join-Path $script:GameDir "versions\$name"
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    '{"id":"x"}' | Set-Content -LiteralPath (Join-Path $d "$name.json") -Encoding UTF8
    return $d
}
function New-PclIni([string]$dir, [string[]]$lines) {
    $p = Join-Path $dir 'PCL'
    New-Item -ItemType Directory -Path $p -Force | Out-Null
    $lines | Set-Content -LiteralPath (Join-Path $p 'Setup.ini') -Encoding UTF8
}

# A: PCL 标记 V2=True -> 隔离
$dA = New-Ver 'A-iso-pcl'
New-PclIni $dA @('VersionVanilla:19.0.3','VersionArgumentIndieV2:True','VersionArgumentIndie:0')

# B: PCL 标记 V2=False -> 不隔离（即使有 mods 文件夹也别翻车）
$dB = New-Ver 'B-shared-pcl'
New-PclIni $dB @('VersionVanilla:17.0.1','VersionArgumentIndieV2:False')
New-Item -ItemType Directory -Path (Join-Path $dB 'mods') -Force | Out-Null

# C: 老式 PCL 标记 Indie:1 -> 隔离
$dC = New-Ver 'C-iso-old'
New-PclIni $dC @('VersionArgumentIndie:1')

# D: 没有 PCL，但有 mods 目录 -> 兜底判定隔离
$dD = New-Ver 'D-iso-mods'
New-Item -ItemType Directory -Path (Join-Path $dD 'mods') -Force | Out-Null

# E: 什么都没有 -> 不隔离（用公共 mods）
$dE = New-Ver 'E-shared'

# F: 有 resourcepacks -> 隔离
$dF = New-Ver 'F-iso-rp'
New-Item -ItemType Directory -Path (Join-Path $dF 'resourcepacks') -Force | Out-Null

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

Write-Host '=== 1. auto：PCL 标记优先 ===' -ForegroundColor Cyan
Ck 'V2=True 判为隔离'            ((Get-VersionIsolation 'A-iso-pcl') -eq $true)
Ck 'V2=False 判为不隔离'         ((Get-VersionIsolation 'B-shared-pcl') -eq $false)
Ck 'V2=False 时 mods 目录不误判' ((Get-VersionIsolation 'B-shared-pcl') -eq $false)
Ck '老式 Indie:1 判为隔离'       ((Get-VersionIsolation 'C-iso-old') -eq $true)

Write-Host '=== 2. auto：目录特征兜底 ===' -ForegroundColor Cyan
Ck '有 mods 判为隔离'            ((Get-VersionIsolation 'D-iso-mods') -eq $true)
Ck '什么都没有判为不隔离'        ((Get-VersionIsolation 'E-shared') -eq $false)
Ck '有 resourcepacks 判为隔离'   ((Get-VersionIsolation 'F-iso-rp') -eq $true)

Write-Host '=== 3. 全局覆盖 ===' -ForegroundColor Cyan
$script:Config['version_isolation'] = 'always'
Ck 'always 时 E 也隔离'          ((Get-VersionIsolation 'E-shared') -eq $true)
$script:Config['version_isolation'] = 'never'
Ck 'never 时 A 也不隔离'         ((Get-VersionIsolation 'A-iso-pcl') -eq $false)
$script:Config['version_isolation'] = 'auto'

Write-Host '=== 4. --gameDir 决策 ===' -ForegroundColor Cyan
$gIso = Get-VersionGameDir 'A-iso-pcl'
Ck '隔离版本 gameDir 指向版本目录' ($gIso -eq (Join-Path $script:GameDir 'versions\A-iso-pcl')) $gIso
$gShare = Get-VersionGameDir 'E-shared'
Ck '非隔离版本 gameDir 是根目录'    ($gShare -eq $script:GameDir) $gShare
Ck '不存在的版本回退根目录'         ((Get-VersionGameDir 'NOPE') -eq $script:GameDir)

Write-Host '=== 5. 版本列表不预算隔离状态 ===' -ForegroundColor Cyan
$list = @(Get-InstalledBaseVersions)
Ck '列出 6 个版本'                ($list.Count -eq 6) "实际 $($list.Count)"
Ck '列表项不再携带隔离状态'       (-not ($list[0].PSObject.Properties['Isolated']))
Ck '选中后仍能读到正确状态'       ((Get-VersionIsolation 'A-iso-pcl') -eq $true)
Ck '缓存不改变判定结果'           ((Get-VersionIsolation 'E-shared') -eq (Get-VersionIsolation 'E-shared'))

Write-Host '=== 6. 手动标记（与启动器无关，任何电脑都能纠错）===' -ForegroundColor Cyan
$dG = New-Ver 'G-no-mark'
New-Item -ItemType Directory -Path (Join-Path $dG 'mods') -Force | Out-Null
Ck 'G 有 mods，自动判为隔离'      ((Get-VersionIsolation 'G-no-mark') -eq $true)
Set-VersionIsolationOverride -VersionId 'G-no-mark' -Isolated $false
Ck '手动标为公用后覆盖自动判定'    ((Get-VersionIsolation 'G-no-mark') -eq $false)
Ck '标记文件内容正确'             (((Get-Content -LiteralPath (Join-Path $dG '.mclauncher-isolation') -Raw).Trim()) -eq 'shared')
Set-VersionIsolationOverride -VersionId 'G-no-mark' -Isolated $true
Ck '再标回隔离'                   ((Get-VersionIsolation 'G-no-mark') -eq $true)

$dH = New-Ver 'H-empty'
Set-VersionIsolationOverride -VersionId 'H-empty' -Isolated $true
Ck '毫无特征的目录也能手动标隔离'  ((Get-VersionIsolation 'H-empty') -eq $true)

$script:Config['version_isolation'] = 'never'
Ck '全局 never 压过手动标记'      ((Get-VersionIsolation 'H-empty') -eq $false)
$script:Config['version_isolation'] = 'auto'

Write-Host '=== 7. HMCL 的 hmcl.json ===' -ForegroundColor Cyan
$dI = New-Ver 'I-hmcl'
$dJ = New-Ver 'J-hmcl'
@{
    versionConfigs = @(
        @{ id = 'I-hmcl'; independent = $true }
        @{ id = 'J-hmcl'; independent = $false }
    )
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:GameDir 'hmcl.json') -Encoding UTF8
$script:HmclIsoCache = $null
Ck 'HMCL independent=true -> 隔离'  ((Get-VersionIsolation 'I-hmcl') -eq $true)
Ck 'HMCL independent=false -> 公用' ((Get-VersionIsolation 'J-hmcl') -eq $false)

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '版本隔离判定全部通过' -ForegroundColor Green
exit 0
