# 测试：设置向导（目录 -> 启动/下载 -> 版本/OptiFine -> 登录配置）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('wiz_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{ username = 'Steve'; mc_version = '26.1.2'; use_optifine = 'false'; optifine_file = 'x.jar' }

foreach ($v in @('26.3', '1.21.11', '26.1.2-OptiFine_K1_pre2')) {
    $d = Join-Path $script:GameDir "versions\$v"
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    '{"id":"x"}' | Set-Content -LiteralPath (Join-Path $d "$v.json") -Encoding UTF8
}

@{
    latest   = @{ release = '26.3'; snapshot = '26.4-pre-2' }
    versions = @(
        @{ id = '26.3';        type = 'release';  url = 'https://x/1.json'; releaseTime = '2026-09-15T11:23:02+00:00' }
        @{ id = '26.1.2';      type = 'release';  url = 'https://x/2.json'; releaseTime = '2026-04-09T10:12:23+00:00' }
        @{ id = '26.4-pre-2';  type = 'snapshot'; url = 'https://x/3.json'; releaseTime = '2026-11-27T10:00:38+00:00' }
    )
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:StateDir 'version_manifest_v2.json') -Encoding UTF8

$html = @'
<h2>Minecraft 26.3</h2><table class="downloadTable"><tbody>
<tr class="downloadLine downloadLinePreview"><td class="colFile">OptiFine HD U K3 pre1</td><td class="colMirror"><a href="http://optifine.net/adloadx?f=preview_OptiFine_26.3_HD_U_K3_pre1.jar">(Mirror)</a></td><td class="colDate">26.11.2026</td></tr>
</tbody></table>
<h2>Minecraft 26.1.2</h2><table class="downloadTable"><tbody>
<tr class="downloadLine downloadLinePreview"><td class="colFile">OptiFine HD U K1 pre2</td><td class="colMirror"><a href="http://optifine.net/adloadx?f=preview_OptiFine_26.1.2_HD_U_K1_pre2.jar">(Mirror)</a></td><td class="colDate">22.06.2026</td></tr>
</tbody></table>
'@
[System.IO.File]::WriteAllText((Join-Path $script:StateDir 'optifine_downloads.html'), $html, (New-Object System.Text.UTF8Encoding($false)))

$global:Answers = New-Object System.Collections.Queue
function Read-Host {
    param([string]$Prompt)
    if ($global:Answers.Count -eq 0) { throw "Read-Host 被多调用（$Prompt）" }
    $a = [string]$global:Answers.Dequeue()
    Write-Host ("    <mock> {0} => '{1}'" -f ($Prompt -replace '\s+', ' '), $a) -ForegroundColor DarkGray
    return $a
}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

Write-Host '=== A. 第一次：目录有版本，直接启动，名字存成配置1 ===' -ForegroundColor Cyan
$global:Answers.Enqueue('')       # 目录
$global:Answers.Enqueue('1')      # 启动已下载
$global:Answers.Enqueue('')       # 列表回车
$global:Answers.Enqueue('999')    # 第一次的名字
Invoke-SetupWizard
$s = Read-Settings
$prof = @(Get-Profiles)
Ck '版本 = 26.1.2-OptiFine_K1_pre2' ($s.mc_version -eq '26.1.2-OptiFine_K1_pre2') $s.mc_version
Ck 'OptiFine 开启'                  ($s.use_optifine -eq $true)
Ck '玩家名 = 999'                   ($s.username -eq '999') $s.username
Ck '自动存成 1 套配置'              ($prof.Count -eq 1) "实际 $($prof.Count)"
Ck '配置1 名字对'                   ($prof[0].name -eq '配置1' -and $prof[0].username -eq '999')

Write-Host '=== B. 选下载：多问一步登录配置 ===' -ForegroundColor Cyan
$global:Answers.Enqueue('')
$global:Answers.Enqueue('2')      # 下载
$global:Answers.Enqueue('1')      # 26.3
$global:Answers.Enqueue('1')      # OptiFine K3
$global:Answers.Enqueue('')       # Fabric?
$global:Answers.Enqueue('')       # Forge?
$global:Answers.Enqueue('1')      # 登录配置 1
Invoke-SetupWizard
$s2 = Read-Settings
Ck '版本 = 26.3'                  ($s2.mc_version -eq '26.3') $s2.mc_version
Ck 'OptiFine 文件对上'            ($s2.optifine_file -eq 'preview_OptiFine_26.3_HD_U_K3_pre1.jar') $s2.optifine_file
Ck '沿用了配置1 的名字'           ($s2.username -eq '999') $s2.username

Write-Host '=== C. 空目录：直接进下载流程 ===' -ForegroundColor Cyan
$emptyDir = Join-Path $work ('empty_' + [guid]::NewGuid().ToString('N'))
$global:Answers.Enqueue('3')
$global:Answers.Enqueue($emptyDir)
$global:Answers.Enqueue('2')      # 26.1.2
$global:Answers.Enqueue('0')      # 不要 OptiFine
$global:Answers.Enqueue('')       # Fabric?
$global:Answers.Enqueue('')       # Forge?
$global:Answers.Enqueue('1')      # 登录配置
Invoke-SetupWizard
$s3 = Read-Settings
Ck '目录 = 手输的空目录'          ($s3.minecraft_dir -eq [System.IO.Path]::GetFullPath($emptyDir)) $s3.minecraft_dir
Ck '版本 = 26.1.2'                ($s3.mc_version -eq '26.1.2') $s3.mc_version

Write-Host '=== D. 启动列表按 b 返回 -> 落到下载流程 ===' -ForegroundColor Cyan
$global:Answers.Enqueue('')
$global:Answers.Enqueue('1')
$global:Answers.Enqueue('b')
$global:Answers.Enqueue('1')
$global:Answers.Enqueue('0')
$global:Answers.Enqueue('')       # Fabric?
$global:Answers.Enqueue('')       # Forge?
$global:Answers.Enqueue('1')
Invoke-SetupWizard
$s4 = Read-Settings
Ck 'b 之后落到下载流程'            ($s4.mc_version -eq '26.3') $s4.mc_version

Write-Host '=== E. 新建配置（名字不合法要重问）===' -ForegroundColor Cyan
$global:Answers.Enqueue('')
$global:Answers.Enqueue('1')
$global:Answers.Enqueue('')
$global:Answers.Enqueue('2')      # 菜单：新建配置
$global:Answers.Enqueue('ab')     # 太短
$global:Answers.Enqueue('Extra_1')# 合法
Invoke-SetupWizard
$s5 = Read-Settings
$prof5 = @(Get-Profiles)
Ck '新配置被采用'                  ($s5.username -eq 'Extra_1') $s5.username
Ck '配置数变成 2'                  ($prof5.Count -eq 2) "实际 $($prof5.Count)"
Ck '新配置叫配置2'                 (@($prof5 | Where-Object { $_.name -eq '配置2' -and $_.username -eq 'Extra_1' }).Count -eq 1)

Write-Host '=== F. 切回配置1 ===' -ForegroundColor Cyan
$global:Answers.Enqueue('')
$global:Answers.Enqueue('1')
$global:Answers.Enqueue('')
$global:Answers.Enqueue('1')      # 菜单：配置1
Invoke-SetupWizard
$s6 = Read-Settings
Ck '切回 999'                     ($s6.username -eq '999') $s6.username
Ck '配置数还是 2（没被搞乱）'      ((@(Get-Profiles)).Count -eq 2)

Write-Host '=== G. 新建同名配置不会重复 ===' -ForegroundColor Cyan
$global:Answers.Enqueue('')
$global:Answers.Enqueue('1')
$global:Answers.Enqueue('')
$global:Answers.Enqueue('3')      # 菜单：新建
$global:Answers.Enqueue('999')    # 已有的名字
Invoke-SetupWizard
Ck '同名不新增配置'               ((@(Get-Profiles)).Count -eq 2) "实际 $((@(Get-Profiles)).Count)"

Ck '答案队列正好用完'             ($global:Answers.Count -eq 0) "剩 $($global:Answers.Count)"

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '设置向导 + 登录配置全部通过' -ForegroundColor Green
exit 0
