# 测试：从镜像目录页里挑最新 JDK 包（离线，用真实页面的结构做样本）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('d_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

# 真实 TUNA 页面片段（节选）
$html = @'
<table>
<tr><td><a href="../">Parent directory/</a></td></tr>
<tr><td><a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.msi">OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.msi</a></td></tr>
<tr><td><a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.zip">OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.zip</a></td></tr>
</table>
'@

Write-Host '=== A. 基本解析 ===' -ForegroundColor Cyan
Ck '挑出 zip 而不是 msi'  ((Select-NewestJdkZip -Html $html -Major 25) -eq 'OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.zip')

Write-Host '=== B. 版本号按数值排序（不是字典序）===' -ForegroundColor Cyan
$html2 = @'
<a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.zip">a</a>
<a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.10_1.zip">b</a>
<a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.9_3.zip">c</a>
'@
Ck '25.0.10 比 25.0.5 新' ((Select-NewestJdkZip -Html $html2 -Major 25) -eq 'OpenJDK25U-jdk_x64_windows_hotspot_25.0.10_1.zip')

Write-Host '=== C. build 号参与比较 ===' -ForegroundColor Cyan
$html3 = @'
<a href="OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_11.zip">a</a>
<a href="OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_12.zip">b</a>
'@
Ck '同版本取 build 大的' ((Select-NewestJdkZip -Html $html3 -Major 21) -eq 'OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_12.zip')

Write-Host '=== D. 只挑对应主版本 ===' -ForegroundColor Cyan
$html4 = @'
<a href="OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_11.zip">a</a>
<a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.1_1.zip">b</a>
'@
Ck '要 25 时不会挑到 21' ((Select-NewestJdkZip -Html $html4 -Major 25) -eq 'OpenJDK25U-jdk_x64_windows_hotspot_25.0.1_1.zip')
Ck '要 21 时不会挑到 25' ((Select-NewestJdkZip -Html $html4 -Major 21) -eq 'OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_11.zip')

Write-Host '=== E. 边界 ===' -ForegroundColor Cyan
Ck '空页面返回空'        ($null -eq (Select-NewestJdkZip -Html '' -Major 25))
Ck '只有 msi 返回空'     ($null -eq (Select-NewestJdkZip -Html '<a href="OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.msi">x</a>' -Major 25))
Ck '乱七八糟返回空'      ($null -eq (Select-NewestJdkZip -Html '<html><body>404</body></html>' -Major 25))

Write-Host '=== F. 两段式版本号也能处理 ===' -ForegroundColor Cyan
$html5 = '<a href="OpenJDK8U-jdk_x64_windows_hotspot_8u442b06.zip">x</a>'
Ck '8u 那种命名不匹配时不崩' ($null -eq (Select-NewestJdkZip -Html $html5 -Major 8))

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host 'JDK 镜像解析测试全部通过' -ForegroundColor Green
exit 0
