# Alfness-Launcher 角标
#   在 Minecraft 窗口右下角贴一个透明可穿透的文字层，位置跟着游戏窗口走。
#   默认：主菜单（单人游戏/多人游戏）出来后自动隐藏。
param(
    [int]$GamePid = 0,
    [string]$Text = 'Alfness-Launcher',
    [string]$LogPath = '',
    [switch]$HideOnMenu,
    [int]$TimeoutSeconds = 600,
    [string]$DebugLog = ''
)

$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not ('AlfWin' -as [type])) {
    Add-Type -Namespace AlfWin -Name Api -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }
[StructLayout(LayoutKind.Sequential)]
public struct POINT { public int X, Y; }

[DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);
[DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd, ref POINT lpPoint);
[DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
[DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
'@
}

function Write-Dbg([string]$m) {
    if ($DebugLog) {
        try { Add-Content -LiteralPath $DebugLog -Value ((Get-Date -Format 'HH:mm:ss') + ' ' + $m) -Encoding UTF8 } catch { }
    }
}

# ---------- 1. 等游戏窗口出现 ----------
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$game = $null
while ((Get-Date) -lt $deadline) {
    if ($GamePid -gt 0) {
        $p = Get-Process -Id $GamePid -ErrorAction SilentlyContinue
        if (-not $p) { Write-Dbg 'game gone before window'; exit }
        if ($p.MainWindowHandle -ne [IntPtr]::Zero) { $game = $p; break }
    } else { exit }
    Start-Sleep -Milliseconds 400
}
if (-not $game) { Write-Dbg 'no window in time'; exit }

Start-Sleep -Milliseconds 1000
Write-Dbg ('window found: ' + $game.MainWindowTitle)

# ---------- 2. 造悬浮层 ----------
$fontSize = 9
$font = New-Object System.Drawing.Font('Consolas', $fontSize, [System.Drawing.FontStyle]::Bold)
$padX = 8
$padY = 4

$measure = [System.Windows.Forms.TextRenderer]::MeasureText($Text, $font)
$w = $measure.Width + $padX * 2
$h = $measure.Height + $padY * 2

$key = [System.Drawing.Color]::FromArgb(255, 1, 2, 3)

$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition   = [System.Windows.Forms.FormStartPosition]::Manual
$form.ShowInTaskbar   = $false
$form.TopMost         = $true
$form.BackColor       = $key
$form.TransparencyKey = $key
$form.Width  = $w
$form.Height = $h

$shadow = New-Object System.Windows.Forms.Label
$shadow.Text = $Text
$shadow.Font = $font
$shadow.ForeColor = [System.Drawing.Color]::FromArgb(200, 0, 0, 0)
$shadow.BackColor = [System.Drawing.Color]::Transparent
$shadow.AutoSize = $false
$shadow.Location = New-Object System.Drawing.Point ($padX + 1), ($padY + 1)
$shadow.Size = New-Object System.Drawing.Size $w, $h
$shadow.TextAlign = 'MiddleCenter'

$label = New-Object System.Windows.Forms.Label
$label.Text = $Text
$label.Font = $font
$label.ForeColor = [System.Drawing.Color]::FromArgb(235, 235, 235)
$label.BackColor = [System.Drawing.Color]::Transparent
$label.AutoSize = $false
$label.Location = New-Object System.Drawing.Point $padX, $padY
$label.Size = New-Object System.Drawing.Size $w, $h
$label.TextAlign = 'MiddleCenter'

$form.Controls.Add($shadow)
$form.Controls.Add($label)
$form.ShowWithoutActivation = $true
$form.Visible = $false
$form.Show()

$ex = [AlfWin.Api]::GetWindowLong($form.Handle, -20)
[void][AlfWin.Api]::SetWindowLong($form.Handle, -20, ($ex -bor 0x20 -bor 0x80000 -bor 0x08000000))

function Get-GameRect {
    $r = New-Object AlfWin.Api+RECT
    if (-not [AlfWin.Api]::GetClientRect($game.MainWindowHandle, [ref]$r)) { return $null }
    $pt = New-Object AlfWin.Api+POINT
    $pt.X = 0; $pt.Y = 0
    if (-not [AlfWin.Api]::ClientToScreen($game.MainWindowHandle, [ref]$pt)) { return $null }
    return [pscustomobject]@{ X = $pt.X; Y = $pt.Y; W = ($r.Right - $r.Left); H = ($r.Bottom - $r.Top) }
}

# ---------- 3. 主菜单检测 ----------
# 主菜单没有专门日志行，用两个信号：
#   a) Realms 可用性检查（进主菜单才会跑）
#   b) 资源加载完成后日志停止增长（游戏停在主菜单，无事可记）
$showTime   = Get-Date
$lastSize   = -1
$lastChange = Get-Date
$hidden     = $false
$hideReason = ''

function Test-MenuMark {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $len = $fs.Length
            $readLen = [Math]::Min(4096, $len)
            [void]$fs.Seek(($len - $readLen), 'Begin')
            $buf = New-Object byte[] $readLen
            [void]$fs.Read($buf, 0, $readLen)
            $tail = [System.Text.Encoding]::UTF8.GetString($buf)
        } finally { $fs.Dispose() }
    } catch { return $false }
    return ($tail -match 'RealmsAvailability|Realms authentication error|Couldn''t connect to realms')
}

$shown = $false
$logOnce = $false
$logSeen = $false

while ($true) {
    [System.Windows.Forms.Application]::DoEvents()

    $p = Get-Process -Id $GamePid -ErrorAction SilentlyContinue
    if (-not $p) { Write-Dbg 'game exited'; break }

    # 定位（最小化时隐藏）
    if ($p.MainWindowHandle -eq [IntPtr]::Zero -or [AlfWin.Api]::IsIconic($p.MainWindowHandle) -or (-not [AlfWin.Api]::IsWindowVisible($p.MainWindowHandle))) {
        if ($shown -and -not $hidden) { $form.Visible = $false; $shown = $false }
        Start-Sleep -Milliseconds 300
        continue
    }
    if (-not $hidden) {
        $r = Get-GameRect
        if ($r) {
            $form.Left = $r.X + $r.W - $w - 4
            $form.Top  = $r.Y + $r.H - $h - 3
            if (-not $shown) { $form.Visible = $true; $shown = $true }
            if (-not $logOnce) { Write-Dbg ('placed at ' + $form.Left + ',' + $form.Top); $logOnce = $true }
        }
    }

    # 主菜单判断
    if (-not $hidden) {
        if ($LogPath -and (Test-Path -LiteralPath $LogPath)) {
            $logSeen = $true
            $len = (Get-Item -LiteralPath $LogPath -ErrorAction SilentlyContinue).Length
            if ($null -ne $len) {
                if ($len -ne $lastSize) { $lastSize = $len; $lastChange = Get-Date }
            }
        }
        $elapsed = ((Get-Date) - $showTime).TotalSeconds
        $idle    = ((Get-Date) - $lastChange).TotalSeconds

        if (Test-MenuMark $LogPath) {
            $hidden = $true; $hideReason = 'realms-check'
        } elseif ($logSeen -and $elapsed -ge 8 -and $idle -ge 3) {
            $hidden = $true; $hideReason = ('idle ' + [math]::Round($idle,1) + 's')
        } elseif ((-not $logSeen) -and $elapsed -ge 120) {
            # 日志一直没出现，兜底 2 分钟后收掉
            $hidden = $true; $hideReason = 'no-log-timeout'
        }

        if ($hidden) {
            $form.Visible = $false
            $shown = $false
            Write-Dbg ('hidden: ' + $hideReason)
            if ($HideOnMenu) {
                Start-Sleep -Milliseconds 300
                break
            }
        }
    }

    Start-Sleep -Milliseconds 250
}

$form.Visible = $false
$form.Close()
$form.Dispose()
