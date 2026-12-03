# 校验 Test-JarFile：只认 zip（PK 头）+ 大于 200KB
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('jarchk_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work -Force | Out-Null

# 1) 合法 jar：PK 开头 + 300KB
$good = Join-Path $work 'good.jar'
$buf = New-Object byte[] 307200
$buf[0] = 0x50; $buf[1] = 0x4B; $buf[2] = 0x03; $buf[3] = 0x04
[System.IO.File]::WriteAllBytes($good, $buf)

# 2) 广告页：HTML 且很小
$html = Join-Path $work 'ad.html'
[System.IO.File]::WriteAllText($html, '<html><body>Please wait...</body></html>')

# 3) 大文件但不是 zip
$notzip = Join-Path $work 'notzip.bin'
$buf2 = New-Object byte[] 307200
[System.IO.File]::WriteAllBytes($notzip, $buf2)

$fails = 0
function Ck([string]$n, [bool]$c) {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green } else { Write-Host "  [FAIL] $n" -ForegroundColor Red; $script:fails++ }
}
Write-Host '=== Test-JarFile ===' -ForegroundColor Cyan
Ck 'PK 头 + 300KB -> 认作 jar'  (Test-JarFile $good)
Ck 'HTML 广告页 -> 拒绝'         (-not (Test-JarFile $html))
Ck '大文件但非 zip -> 拒绝'       (-not (Test-JarFile $notzip))
Ck '不存在的路径 -> 拒绝'         (-not (Test-JarFile (Join-Path $work 'nope.jar')))

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host 'jar 识别逻辑通过' -ForegroundColor Green
exit 0
