# 显卡判定逻辑测试：验证 icpu 版「认到真显卡就不装 Mesa」是否成立
$ErrorActionPreference = 'Stop'
$ps1 = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace\mc-26.1.2\McLauncher.ps1'
$src = Get-Content -LiteralPath $ps1 -Raw -Encoding UTF8
$m = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
if (-not $m.Success) { throw 'split point not found' }
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$global:FakeGpu = ''
function Get-GpuInfo { return $global:FakeGpu }

$fails = 0
$cases = @(
    @{ gpu = 'Intel(R) UHD Graphics 630';            want = $false; why = 'Intel 核显 -> 用显卡' }
    @{ gpu = 'Intel(R) Iris(R) Xe Graphics';        want = $false; why = 'Intel Xe 核显 -> 用显卡' }
    @{ gpu = 'AMD Radeon(TM) Graphics';             want = $false; why = 'AMD APU -> 用显卡' }
    @{ gpu = 'NVIDIA GeForce RTX 4060';             want = $false; why = 'NVIDIA 独显 -> 用显卡' }
    @{ gpu = 'ASPEED Graphics Family';              want = $true;  why = '服务器 BMC -> 软渲染' }
    @{ gpu = 'Microsoft Basic Display Adapter';     want = $true;  why = '无驱动 -> 软渲染' }
    @{ gpu = 'Microsoft Hyper-V Video';             want = $true;  why = '虚拟机 -> 软渲染' }
    @{ gpu = '';                                    want = $true;  why = '查不到 -> 软渲染' }
    @{ gpu = 'Intel(R) UHD Graphics 630 / NVIDIA GeForce MX250'; want = $false; why = '双显卡 -> 用显卡' }
)

Write-Host '=== software_gl = auto 判定 ===' -ForegroundColor Cyan
foreach ($c in $cases) {
    $global:FakeGpu = $c.gpu
    $script:NeedSoftGlCache = $null
    $script:Config = @{ 'software_gl' = 'auto' }
    $got = Test-NeedSoftwareGl
    if ($got -eq $c.want) { Write-Host ("  [PASS] {0,-42} {1}" -f $c.why, $got) -ForegroundColor Green }
    else { Write-Host ("  [FAIL] {0,-42} want={1} got={2}" -f $c.why, $c.want, $got) -ForegroundColor Red; $fails++ }
}

Write-Host '=== 显式开关 ===' -ForegroundColor Cyan
foreach ($mode in @(@{v='never'; w=$false}, @{v='always'; w=$true})) {
    $global:FakeGpu = 'Intel(R) UHD Graphics 630'
    $script:NeedSoftGlCache = $null
    $script:Config = @{ 'software_gl' = $mode.v }
    $got = Test-NeedSoftwareGl
    if ($got -eq $mode.w) { Write-Host ("  [PASS] software_gl={0} -> {1}" -f $mode.v, $got) -ForegroundColor Green }
    else { Write-Host ("  [FAIL] software_gl={0}" -f $mode.v) -ForegroundColor Red; $fails++ }
}

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails 项" -ForegroundColor Red; exit 1 }
Write-Host '显卡判定全部通过' -ForegroundColor Green
exit 0
