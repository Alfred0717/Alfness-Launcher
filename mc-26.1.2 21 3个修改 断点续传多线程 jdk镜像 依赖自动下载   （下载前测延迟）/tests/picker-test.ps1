# 测试：启动前的「启动已下载 / 下载新版本」两级菜单
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('pick_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work 'mc'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{ mc_version = '26.1.2'; use_optifine = 'false'; optifine_file = 'x.jar' }

# 本地已下载的版本（不带 PCL 标记，全都是公用）
foreach ($v in @('26.1.2', '1.21.11', '26.1.2-OptiFine_K1_pre2')) {
    $d = Join-Path $script:GameDir "versions\$v"
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    '{"id":"x"}' | Set-Content -LiteralPath (Join-Path $d "$v.json") -Encoding UTF8
}

# 官方清单缓存（26.3 本地没有，用来测「下载」分支）
@{
    latest   = @{ release = '26.3'; snapshot = '26.4-pre-2' }
    versions = @(
        @{ id = '26.3';   type = 'release';  url = 'https://x/1.json'; releaseTime = '2026-09-15T11:23:02+00:00' }
        @{ id = '26.1.2'; type = 'release';  url = 'https://x/2.json'; releaseTime = '2026-04-09T10:12:23+00:00' }
        @{ id = '1.21.11'; type = 'release'; url = 'https://x/3.json'; releaseTime = '2025-12-09T12:23:30+00:00' }
    )
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:StateDir 'version_manifest_v2.json') -Encoding UTF8

$global:Answers = New-Object System.Collections.Queue
function Read-Host {
    param([string]$Prompt)
    if ($global:Answers.Count -eq 0) { throw "Read-Host 被多调用（$Prompt）" }
    $a = [string]$global:Answers.Dequeue()
    Write-Host ("        <mock> {0} => '{1}'" -f ($Prompt -replace '\s+', ' '), $a) -ForegroundColor DarkGray
    return $a
}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

Write-Host '=== 1. 本地已下载列表 ===' -ForegroundColor Cyan
$inst = @(Get-InstalledBaseVersions)
Ck '列出 3 个已下载版本'        ($inst.Count -eq 3) "实际 $($inst.Count)"
Ck 'OptiFine 版本有标记'        ([bool](@($inst | Where-Object { $_.Name -match 'OptiFine' -and $_.HasOptiFine }).Count))
Ck '列表项不预算隔离状态'       (-not ($inst[0].PSObject.Properties['Isolated']))

Write-Host '=== 2. 选已下载的版本 ===' -ForegroundColor Cyan
$global:Answers.Enqueue('')
$r = Select-InstalledVersion -Current '26.1.2' -Installed $inst
Ck '回车 -> 当前版本'           ($r.version -eq '26.1.2') $r.version

$global:Answers.Enqueue('2')
$r2 = Select-InstalledVersion -Current '26.1.2' -Installed $inst
Ck '序号 2 -> 另一个版本'       ($r2.version -eq '1.21.11') $r2.version

$global:Answers.Enqueue('x'); $global:Answers.Enqueue('99'); $global:Answers.Enqueue('3')
$r3 = Select-InstalledVersion -Current '26.1.2' -Installed $inst
Ck '无效输入后仍能选第 3 项'    ($r3.version -eq '26.1.2-OptiFine_K1_pre2') $r3.version

$global:Answers.Enqueue('26.1.2-OptiFine_K1_pre2')
$r4 = Select-InstalledVersion -Current '26.1.2' -Installed $inst
Ck '直接输版本名也能选中'       ($r4.version -eq '26.1.2-OptiFine_K1_pre2') $r4.version

$global:Answers.Enqueue('b')
$r5 = Select-InstalledVersion -Current '26.1.2' -Installed $inst
Ck 'b -> 返回（null）'          ($null -eq $r5)

$r6 = Select-InstalledVersion -Current '26.1.2' -Installed @()
Ck '本地没版本时直接返回 null'  ($null -eq $r6)

Write-Host '=== 3. 主菜单：启动 vs 下载 ===' -ForegroundColor Cyan
# 3a 下载一个新版本（26.3 本地没有）
$global:Answers.Enqueue('2'); $global:Answers.Enqueue('1')
$c1 = Invoke-StartChoice -Current '26.1.2'
Ck '选下载 -> 26.3'             ($c1.action -eq 'download' -and $c1.version -eq '26.3') "$($c1.action)/$($c1.version)"

# 3b 下载列表里挑一个已经下过的 -> 直接启动
$global:Answers.Enqueue('2'); $global:Answers.Enqueue('2')
$c2 = Invoke-StartChoice -Current '26.1.2'
Ck '挑已装版本 -> 直接启动'     ($c2.action -eq 'launch' -and $c2.version -eq '26.1.2') "$($c2.action)/$($c2.version)"

# 3c 下载列表按 b 返回主菜单，再回车启动当前
$global:Answers.Enqueue('2'); $global:Answers.Enqueue('b'); $global:Answers.Enqueue('')
$c3 = Invoke-StartChoice -Current '26.1.2'
Ck 'b 返回主菜单 -> 启动当前'   ($c3.action -eq 'launch' -and $c3.version -eq '26.1.2') "$($c3.action)/$($c3.version)"

# 3d 主菜单直接回车 = 启动已下载
$global:Answers.Enqueue('')
$c4 = Invoke-StartChoice -Current '26.1.2'
Ck '主菜单回车 -> 启动当前'     ($c4.action -eq 'launch' -and $c4.version -eq '26.1.2') "$($c4.action)/$($c4.version)"

# 3e 进「启动已下载」列表按 b 回主菜单
$global:Answers.Enqueue('1'); $global:Answers.Enqueue('b'); $global:Answers.Enqueue('')
$c5 = Invoke-StartChoice -Current '26.1.2'
Ck '启动列表 b 回主菜单'        ($c5.action -eq 'launch' -and $c5.version -eq '26.1.2') "$($c5.action)/$($c5.version)"

# 3f 重新设置
$global:Answers.Enqueue('s')
$c6 = Invoke-StartChoice -Current '26.1.2'
Ck 's -> setup'                 ($c6.action -eq 'setup')

Ck '答案队列用完（没有多余提示）' ($global:Answers.Count -eq 0) "还剩 $($global:Answers.Count)"

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '启动菜单全部通过' -ForegroundColor Green
exit 0
