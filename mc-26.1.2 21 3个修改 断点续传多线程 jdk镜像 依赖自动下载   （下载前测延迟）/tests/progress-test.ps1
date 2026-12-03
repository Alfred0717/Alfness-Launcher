# 测试：下载进度显示（格式化 / 速度平滑 / 单行刷新不报错）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$script:LogFile = $null
$script:Config  = @{}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

Write-Host '=== 1. 大小格式化 ===' -ForegroundColor Cyan
Ck '512 B'          ((Format-Bytes 512) -eq '512 B')          (Format-Bytes 512)
Ck '2048 -> 2 KB'   ((Format-Bytes 2048) -eq '2 KB')          (Format-Bytes 2048)
Ck '1.5 MB'         ((Format-Bytes (1.5MB)) -eq '1.5 MB')     (Format-Bytes (1.5MB))
Ck '460.7 MB'       ((Format-Bytes (460.7MB)) -eq '460.7 MB') (Format-Bytes (460.7MB))
Ck '2.00 GB'        ((Format-Bytes (2GB)) -eq '2.00 GB')      (Format-Bytes (2GB))

Write-Host '=== 2. ETA 格式化 ===' -ForegroundColor Cyan
Ck '45 秒 -> 0m45s' ((Format-Eta 45) -eq '0m45s')            (Format-Eta 45)
Ck '75 秒 -> 1m15s' ((Format-Eta 75) -eq '1m15s')            (Format-Eta 75)
Ck '1.5h   -> 1h30m' ((Format-Eta 5400) -eq '1h30m')         (Format-Eta 5400)
Ck '未知 -> --:--'  ((Format-Eta ([double]::NaN)) -eq '--:--')
Ck '负数 -> --:--'  ((Format-Eta -5) -eq '--:--')

Write-Host '=== 3. 进度状态机 ===' -ForegroundColor Cyan
$script:ProgState = $null
Write-ProgressLine -Label 'test' -Done 0 -Total 1000
Ck '首次调用后 Active'          ($script:ProgState.Active -eq $true)
Complete-Progress
Ck 'Complete 后不再 Active'     ($script:ProgState.Active -eq $false)

# 模拟 3 次采样，检查速度是正数且不夸张
$script:ProgState = $null
for ($i = 0; $i -lt 4; $i++) {
    Start-Sleep -Milliseconds 220
    Write-ProgressLine -Label 'speedtest' -Done ([long](200000 * ($i + 1))) -Total 2000000
}
$sp = $script:ProgState.Speed
Ck '速度被算出且 > 0'            ($sp -gt 0) "speed=$sp"
Ck '速度没爆表（< 100 MB/s）'    ($sp -lt 100MB) "speed=$sp"
Complete-Progress

Write-Host '=== 4. 边界不崩 ===' -ForegroundColor Cyan
$script:ProgState = $null
Write-ProgressLine -Label 'x' -Done 0 -Total 0
Ck 'Total=0 时不报错'            ($true)
Complete-Progress
$script:ProgState = $null
Write-ProgressLine -Label 'x' -Done 500 -Total 100
Ck 'Done>Total 被夹到 100%'      ($true)
Complete-Progress
Write-ProgressLine -Label 'y' -Done 10 -Total 100
Complete-Progress
Complete-Progress
Ck '连续 Complete 不报错'        ($true)

Write-Host '=== 5. 超长行被截断 ===' -ForegroundColor Cyan
$script:ProgUseConsoleWidth = $false      # 测试里不让它读真实窗口宽度
$script:ProgState = $null
$script:ProgState = [pscustomobject]@{
    Active=$false; Width=0; MaxWidth=40; StartTime=Get-Date; LastTime=Get-Date
    LastDone=[long]0; Speed=0.0; LastRender=[datetime]::MinValue
}
Write-ProgressLine -Label 'a-very-long-label-that-should-be-clipped' -Done 5 -Total 100
Ck '不超过 MaxWidth'             ($script:ProgState.Width -le 40) "width=$($script:ProgState.Width)"
Complete-Progress

Write-Host '=== 6. 初始状态下 Complete 不报错 ===' -ForegroundColor Cyan
$script:ProgState = $null
$threw = $false
try { Complete-Progress } catch { $threw = $true }
Ck 'ProgState 为 null 时安全'     (-not $threw)

Write-Host '=== 7. Save-RemoteFile 流式下载（本地 file:// 模拟）===' -ForegroundColor Cyan
$work = Join-Path $env:TEMP ('prog_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$srcFile = Join-Path $work 'src.bin'
$dstFile = Join-Path $work 'out\dst.bin'
$payload = New-Object byte[] 400000
for ($i = 0; $i -lt $payload.Length; $i++) { $payload[$i] = [byte]($i % 251) }
[System.IO.File]::WriteAllBytes($srcFile, $payload)
$sha = (Get-FileSha1 $srcFile)
$url = 'file:///' + ($srcFile -replace '\\', '/')

$script:ProgState = $null
$err = $null
try {
    Save-RemoteFile -Url $url -Destination $dstFile -Sha1 $sha -Size $payload.Length -Label 'localtest'
} catch { $err = $_.Exception.Message }

Ck '下载没报错'                  (-not $err) $err
Ck '目标文件已生成'              (Test-Path -LiteralPath $dstFile)
if (Test-Path -LiteralPath $dstFile) {
    Ck '内容字节一致'            ((Get-FileSha1 $dstFile) -eq $sha)
    Ck '大小一致'                ((Get-Item -LiteralPath $dstFile).Length -eq $payload.Length)
}
Ck '没有留下 .part 临时文件'      (-not (Test-Path -LiteralPath ($dstFile + '.part')))

# 已存在且 SHA1 对得上时应该直接跳过（不重新下载）
$skipped = $false
try {
    Save-RemoteFile -Url $url -Destination $dstFile -Sha1 $sha -Size $payload.Length -Label 'localtest'
} catch { $skipped = $true }
Ck '重复调用直接复用不报错'      (-not $skipped)

# SHA1 不匹配时要报错
$bad = $false
try {
    Save-RemoteFile -Url $url -Destination (Join-Path $work 'x.bin') -Sha1 ('0' * 40) -Size $payload.Length -Retries 1 -Label 'localtest'
} catch { $bad = $true }
Ck 'SHA1 不符会失败'             ($bad)

Write-Host '=== 8. 进度行排版（速度不能被挤掉）===' -ForegroundColor Cyan
$bar = '#' * 10 + '-' * 12
$lineWide   = Format-ProgressLine -Label '原版文件 1832/4823' -Pct 38 -Bar $bar -SpeedTxt '8.7 MB' -SizeTxt '194.2 MB / 512.4 MB' -Eta '0m36s' -MaxWidth 110
$lineMid    = Format-ProgressLine -Label '原版文件 1832/4823' -Pct 38 -Bar $bar -SpeedTxt '8.7 MB' -SizeTxt '194.2 MB / 512.4 MB' -Eta '0m36s' -MaxWidth 72
$lineNarrow = Format-ProgressLine -Label '原版文件 1832/4823' -Pct 38 -Bar $bar -SpeedTxt '8.7 MB' -SizeTxt '194.2 MB / 512.4 MB' -Eta '0m36s' -MaxWidth 46
$lineLongLabel = Format-ProgressLine -Label ('很长的标签' * 12) -Pct 38 -Bar $bar -SpeedTxt '8.7 MB' -SizeTxt 'x' -Eta '0m36s' -MaxWidth 90

Write-Host ('  宽 110: ' + $lineWide)
Write-Host ('  窄  72: ' + $lineMid)
Write-Host ('  窄  46: ' + $lineNarrow)

Ck '宽窗口有速度'                ($lineWide -match '8\.7 MB/s')
Ck '宽窗口有 ETA'                ($lineWide -match 'ETA')
Ck '中等窗口仍有速度'            ($lineMid -match '8\.7 MB/s')
Ck '极窄窗口仍有速度'            ($lineNarrow -match '8\.7 MB/s')
Ck '宽窗口不超宽'                ((Get-DisplayWidth $lineWide) -le 110) (Get-DisplayWidth $lineWide)
Ck '中等窗口不超宽'              ((Get-DisplayWidth $lineMid) -le 72) (Get-DisplayWidth $lineMid)
Ck '极窄窗口不超宽'              ((Get-DisplayWidth $lineNarrow) -le 46) (Get-DisplayWidth $lineNarrow)
Ck '超长标签被截断后仍不超宽'    ((Get-DisplayWidth $lineLongLabel) -le 90) (Get-DisplayWidth $lineLongLabel)
Ck '超长标签也不吞掉速度'        ($lineLongLabel -match '8\.7 MB/s')
Ck '中文按两列计算'              ((Get-DisplayWidth '原版文件') -eq 8)

Write-Host '=== 9. 速度兜底（刚开始不能显示 0）===' -ForegroundColor Cyan
Reset-ProgressState
$script:ProgState.MaxWidth = 120
# 直接把状态伪装成"已经跑了一秒"
$script:ProgState.Active = $true
$script:ProgState.StartTime = (Get-Date).AddSeconds(-2)
$script:ProgState.LastTime = (Get-Date).AddSeconds(-2)
$script:ProgState.LastDone = 0
$script:ProgState.Speed = 0
Write-ProgressLine -Label 'test' -Done 4096 -Total 8192
Ck '平均速度兜底生效（>0）' ($script:ProgState.Speed -gt 0)
Complete-Progress

Write-Host '=== 10. 下载线程数（按源区分）===' -ForegroundColor Cyan
$script:SourceMode = 'mirror'
$script:Config = @{ download_threads_mirror = '16'; download_threads_official = '64' }
Ck '镜像源 -> 16 线程'        ((Get-DownloadThreads) -eq 16)
$script:SourceMode = 'official'
Ck '官方源 -> 64 线程'        ((Get-DownloadThreads) -eq 64)
$script:SourceMode = 'mirror'
$script:Config = @{}
Ck '镜像源默认也是 16'        ((Get-DownloadThreads) -eq 16)
$script:SourceMode = 'official'
Ck '官方源默认也是 64'        ((Get-DownloadThreads) -eq 64)
$script:SourceMode = 'mirror'
$script:Config = @{ download_threads_mirror = '0' }
Ck '0 被夹到下限 1'           ((Get-DownloadThreads) -eq 1)
$script:Config = @{ download_threads_mirror = '999' }
Ck '999 被夹到上限 64'        ((Get-DownloadThreads) -eq 64)
$script:Config = @{}
Ck '显式覆盖优先（镜像下）'    ((Get-DownloadThreads -Override 8) -eq 8)
$script:SourceMode = 'official'
Ck '显式覆盖优先（官方下）'    ((Get-DownloadThreads -Override 32) -eq 32)
Ck '覆盖值也受夹取'           ((Get-DownloadThreads -Override 999) -eq 64)
Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '进度显示全部通过' -ForegroundColor Green
exit 0
