# 测试：角标进主菜单后会不会隐藏
#   A) 日志停止增长（游戏停在主菜单）  -> 约 8 秒后隐藏
#   B) 日志里出现 Realms 检查         -> 立刻隐藏
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$overlay = Join-Path $baseDir 'mc-26.1.2\AlfnessOverlay.ps1'

function Test-Case([string]$name, [string]$logContent, [int]$waitSec) {
    Write-Host ("=== " + $name + " ===") -ForegroundColor Cyan
    $tmp = Join-Path $env:TEMP ('bt_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $tmp 'logs') -Force | Out-Null
    $log = Join-Path $tmp 'logs\latest.log'
    Set-Content -LiteralPath $log -Value $logContent -Encoding UTF8
    $dbg = Join-Path $tmp 'badge.log'

    # 假游戏窗口
    $fake = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" `
        -ArgumentList '/c', 'title FakeMC & ping -n 40 127.0.0.1 >nul' -PassThru
    Start-Sleep -Seconds 2

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden',
        '-File', ('"' + $overlay + '"'),
        '-GamePid', [string]$fake.Id,
        '-Text', 'Alfness-Launcher',
        '-LogPath', ('"' + $log + '"'),
        '-HideOnMenu',
        '-DebugLog', ('"' + $dbg + '"')
    )

    # 等它自己退出（隐藏后 -HideOnMenu 会结束进程）
    $deadline = (Get-Date).AddSeconds($waitSec)
    while ((Get-Date) -lt $deadline -and -not $p.HasExited) { Start-Sleep -Milliseconds 200 }
    $sw.Stop()

    $exited = $p.HasExited
    Write-Host ("  进程在 {0:N1} 秒后退出: {1}（期望 True）" -f $sw.Elapsed.TotalSeconds, $exited)
    if (Test-Path $dbg) {
        Get-Content -LiteralPath $dbg | ForEach-Object { '    ' + $_ }
    } else { Write-Host '    （没有调试日志）' }

    try { $p.Kill() } catch { }
    try { $fake.Kill() } catch { }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host ''
}

# A) 日志静态不动 = 资源加载完成、游戏停在主菜单
$staticLog = @(
    '[21:59:21] [Render thread/INFO]: Sound engine started'
    '[21:59:24] [Render thread/INFO]: Created: 8192x4096x4 minecraft:textures/atlas/blocks.png-atlas'
    '[22:00:11] [Render thread/INFO]: [OptiFine] Disable Forge light pipeline'
) -join "`r`n"
Test-Case 'A 日志静止（模拟停在主菜单）' $staticLog 20

# B) 日志里出现 Realms 检查
$realmsLog = @(
    '[21:59:21] [Render thread/INFO]: Sound engine started'
    '[22:00:13] [IO-Worker-1/ERROR]: Couldn''t connect to realms'
    'com.mojang.realmsclient.exception.RealmsServiceException: Realms authentication error'
) -join "`r`n"
Test-Case 'B 出现 Realms 检查' $realmsLog 20
