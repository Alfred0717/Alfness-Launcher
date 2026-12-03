# 冒烟测试：角标脚本能不能等到窗口、算出位置、并正常退出
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$overlay = Join-Path $baseDir 'mc-26.1.2\AlfnessOverlay.ps1'

$dbg = Join-Path $env:TEMP ('badge_' + [guid]::NewGuid().ToString('N') + '.log')

# 假"游戏"：一个有窗口的 cmd，活 15 秒
$fake = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" `
    -ArgumentList '/c', 'title FakeMC & ping -n 15 127.0.0.1 >nul' -PassThru
Write-Host ("假游戏 PID: " + $fake.Id)

Start-Sleep -Seconds 2
$fake.Refresh()
Write-Host ("有 MainWindowHandle: " + ($fake.MainWindowHandle -ne [IntPtr]::Zero) + "  标题: [" + $fake.MainWindowTitle + "]")

$p = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden -ArgumentList @(
    '-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden',
    '-File', ('"' + $overlay + '"'),
    '-GamePid', [string]$fake.Id,
    '-Text', 'Alfness-Launcher',
    '-DebugLog', ('"' + $dbg + '"')
)
Write-Host ("角标进程 PID: " + $p.Id)

Start-Sleep -Seconds 6
Write-Host ''
Write-Host '=== 角标调试日志 ==='
if (Test-Path $dbg) { Get-Content -LiteralPath $dbg | ForEach-Object { '  ' + $_ } }
else { Write-Host '  （没有日志，脚本可能没跑起来）' }

Write-Host ''
Write-Host ("角标进程还活着（应该在跟随窗口）: " + (-not $p.HasExited))

# 结束假游戏，看角标是否自己退出
try { $fake.Kill() } catch { }
Start-Sleep -Seconds 2
Write-Host ("游戏退出后，角标进程还活着: " + (-not $p.HasExited) + "（期望 False）")

try { $p.Kill() } catch { }
Remove-Item -LiteralPath $dbg -Force -ErrorAction SilentlyContinue
