# 演示：把 Write-ProgressLine 每次渲染的帧抓出来（正常运行是同一行原地刷新）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$global:Frames = New-Object System.Collections.ArrayList
function Write-Host {
    param($Object, [switch]$NoNewline, $ForegroundColor)
    if ($null -ne $Object) {
        $s = [string]$Object
        $s = $s -replace "`r", '' -replace '^\s+', ''
        if ($s.Trim()) { [void]$global:Frames.Add($s.TrimEnd()) }
    }
}

# 模拟下载 38.1 MB 的 client.jar：每 200ms 推进约 1.2MB（≈6 MB/s）
$script:ProgState = $null
$total = 39950000
$chunk = 1200000
$done  = 0
Write-Host '  --- 第 1 秒 ---'
for ($i = 0; $i -lt 5; $i++) {
    Start-Sleep -Milliseconds 200
    $done += $chunk
    Write-ProgressLine -Label 'client.jar' -Done $done -Total $total
}

Write-Host '  --- 网络变慢（每 200ms 只 300KB，≈1.5 MB/s）---'
for ($i = 0; $i -lt 5; $i++) {
    Start-Sleep -Milliseconds 200
    $done += 300000
    Write-ProgressLine -Label 'client.jar' -Done $done -Total $total
}

Write-Host '  --- 恢复速度，准备收尾 ---'
for ($i = 0; $i -lt 8; $i++) {
    Start-Sleep -Milliseconds 200
    $done = [Math]::Min($done + 1500000, $total)
    Write-ProgressLine -Label 'client.jar' -Done $done -Total $total
}
Complete-Progress

# 还原真正的 Write-Host，否则下面自己的输出也会被吞掉
Remove-Item Function:\Write-Host -Force

Write-Host ''
Write-Host '=== 抓到的渲染帧 ===' -ForegroundColor Cyan
$snapshot = $global:Frames.ToArray()
$n = 0
foreach ($f in $snapshot) {
    $n++
    Write-Host ('{0,2}. {1}' -f $n, $f)
}
Write-Host ''
Write-Host ("共 {0} 帧" -f $snapshot.Count) -ForegroundColor Green

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
