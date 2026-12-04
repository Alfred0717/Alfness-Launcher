# 测试：OptiFine 下载页解析 + 向导设置生效
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('oftest_' + [guid]::NewGuid().ToString('N'))
$script:StateDir = Join-Path $work 'state'
$script:Root     = $work
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
$script:Config = @{}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

# ---------- 1. 下载页解析（用真实页面结构的片段）----------
$html = @'
<html><body><span class="downloads"><h2>Minecraft 26.3</h2>
<a class="spoilerLink" id="link1" href="javascript:showSpoiler()">+ Preview versions</a>
<div id="preview1"><table class="downloadTable"><tbody>
<tr class="downloadLine downloadLinePreview"><td class="colFile">OptiFine HD U K3 pre1</td><td class="colDownload"><a href="http://adfoc.us/serve/sitelinks/?id=475250&amp;url=http://optifine.net/adloadx?f=preview_OptiFine_26.3_HD_U_K3_pre1.jar&amp;x=e7a1">Download</a></td><td class="colMirror"><a href="http://optifine.net/adloadx?f=preview_OptiFine_26.3_HD_U_K3_pre1.jar">(Mirror)</a></td><td class="colDate">26.11.2026</td></tr>
</tbody></table></div><table class="downloadTable mainTable"></table>
<h2>Minecraft 26.1.2</h2>
<div id="preview2"><table class="downloadTable"><tbody>
<tr class="downloadLine downloadLinePreview"><td class="colFile">OptiFine HD U K1 pre2</td><td class="colDownload"><a href="http://adfoc.us/serve/sitelinks/?id=475250&amp;url=http://optifine.net/adloadx?f=preview_OptiFine_26.1.2_HD_U_K1_pre2.jar&amp;x=e7a1">Download</a></td><td class="colMirror"><a href="http://optifine.net/adloadx?f=preview_OptiFine_26.1.2_HD_U_K1_pre2.jar">(Mirror)</a></td><td class="colDate">22.06.2026</td></tr>
<tr class="downloadLine downloadLinePreview"><td class="colFile">OptiFine HD U K1 pre1</td><td class="colDownload"><a href="http://adfoc.us/serve/sitelinks/?id=475250&amp;url=http://optifine.net/adloadx?f=preview_OptiFine_26.1.2_HD_U_K1_pre1.jar&amp;x=e7a1">Download</a></td><td class="colMirror"><a href="http://optifine.net/adloadx?f=preview_OptiFine_26.1.2_HD_U_K1_pre1.jar">(Mirror)</a></td><td class="colDate">09.06.2026</td></tr>
</tbody></table></div>
<h2>Minecraft 1.21.11</h2>
<table class="downloadTable mainTable"><tbody>
<tr class="downloadLine downloadLineMain"><td class="colFile">OptiFine HD U J9</td><td class="colDownload"><a href="http://adfoc.us/serve/sitelinks/?id=475250&amp;url=http://optifine.net/adloadx?f=OptiFine_1.21.11_HD_U_J9.jar&amp;x=e7a1">Download</a></td><td class="colMirror"><a href="http://optifine.net/adloadx?f=OptiFine_1.21.11_HD_U_J9.jar">(Mirror)</a></td><td class="colDate">05.02.2026</td></tr>
</tbody></table></span></body></html>
'@
$cache = Join-Path $script:StateDir 'optifine_downloads.html'
[System.IO.File]::WriteAllText($cache, $html, (New-Object System.Text.UTF8Encoding($false)))

Write-Host '=== OptiFine 下载页解析 ===' -ForegroundColor Cyan
$c2612 = @(Get-OptiFineCatalog -McVersion '26.1.2')
Ck '26.1.2 找到 2 个'        ($c2612.Count -eq 2) "实际 $($c2612.Count)"
Ck '第一个是 K1 pre2'         ($c2612.Count -ge 1 -and $c2612[0].file -eq 'preview_OptiFine_26.1.2_HD_U_K1_pre2.jar') $c2612[0].file
Ck 'label 解析正确'           ($c2612.Count -ge 1 -and $c2612[0].label -eq 'OptiFine HD U K1 pre2') $c2612[0].label
Ck '日期解析正确'             ($c2612.Count -ge 1 -and $c2612[0].date -eq '22.06.2026') $c2612[0].date
Ck '没有串到 26.3 的行'       (-not ($c2612.file -match '26\.3'))
Ck '没有串到 1.21.11 的行'    (-not ($c2612.file -match '1\.21\.11'))

$c2111 = @(Get-OptiFineCatalog -McVersion '1.21.11')
Ck '1.21.11 找到 1 个'        ($c2111.Count -eq 1)
Ck '1.21.11 文件名正确'       ($c2111[0].file -eq 'OptiFine_1.21.11_HD_U_J9.jar') $c2111[0].file

$cNone = @(Get-OptiFineCatalog -McVersion '99.9.9')
Ck '不存在的版本返回空'        ($cNone.Count -eq 0)

# ---------- 2. 向导结果覆盖 config.ini ----------
Write-Host '=== 设置持久化 ===' -ForegroundColor Cyan
$script:Config = @{ username = 'Steve'; mc_version = '26.1.2'; use_optifine = 'false'; optifine_file = 'old.jar' }
$settings = [ordered]@{ username = 'Zhang_3'; mc_version = '26.2'; use_optifine = $true; optifine_file = 'preview_OptiFine_26.2_HD_U_K2_pre5.jar' }
Save-Settings $settings
$loaded = Import-SettingsToConfig
Ck 'settings 能读回'          ($loaded -eq $true)
Ck '名字被覆盖'               ($script:Config['username'] -eq 'Zhang_3') $script:Config['username']
Ck '版本被覆盖'               ($script:Config['mc_version'] -eq '26.2')
Ck 'OptiFine 开关被覆盖'      ((Get-CfgBool 'use_optifine' $false) -eq $true)
Ck 'OptiFine 文件名被覆盖'    ($script:Config['optifine_file'] -eq 'preview_OptiFine_26.2_HD_U_K2_pre5.jar')

# 空值不应该覆盖已有配置
$script:Config = @{ username = 'Steve' }
Save-Settings ([ordered]@{ username = ''; mc_version = '26.2' })
$null = Import-SettingsToConfig
Ck '空字符串不覆盖旧值'        ($script:Config['username'] -eq 'Steve') $script:Config['username']
Ck '非空仍然生效'             ($script:Config['mc_version'] -eq '26.2')

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host 'OptiFine 解析与设置持久化全部通过' -ForegroundColor Green
exit 0
