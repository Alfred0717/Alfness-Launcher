# 用真实版本生成 run-last.cmd 并实际执行，抓输出
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m   = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('d_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$tmp = Join-Path $env:TEMP 'realrun'
if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $tmp 'state') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $tmp 'logs') -Force | Out-Null
$script:StateDir = Join-Path $tmp 'state'
$script:Root = $tmp
$script:LogDir = Join-Path $tmp 'logs'
$script:LogFile = Join-Path $tmp 'logs\x.log'
$script:GameDir = 'D:\Minecraft\.minecraft'
$script:IsoCache = @{}
$script:NeedSoftGlCache = $false
$script:Arch = 'x86_64'
$script:Config = @{ log_window = 'true'; software_gl = 'never'; username = '999' }

$jdk = 'C:\Program Files\Java\jdk-25.0.4.1'
$ver = '26.1.2-OptiFine_K1_pre2'

try {
    $launch = Build-LaunchCommandLine -VersionId $ver -JdkDir $jdk
} catch {
    Write-Host "[FAIL] 构建启动命令失败: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
Write-Host ("Exe       : {0}" -f $launch.Exe)
Write-Host ("命令行长度: {0}" -f $launch.Arguments.Length)
Write-Host ("工作目录  : {0}" -f $launch.WorkingDir)
Write-Host ("主类出现在: {0}" -f $launch.Arguments.IndexOf('net.minecraft.launchwrapper.Launch'))
Write-Host ("tweakClass: {0}" -f ($launch.Arguments -match 'OptiFineTweaker'))

$runner = New-GameRunnerCmd -Launch $launch
Write-Host ("`n脚本: {0}" -f $runner)

$outF = Join-Path $tmp 'out.txt'
$errF = Join-Path $tmp 'err.txt'
$p = Start-Process -FilePath 'cmd.exe' `
     -ArgumentList @('/c', ('"' + $runner + '"')) `
     -RedirectStandardOutput $outF -RedirectStandardError $errF `
     -PassThru -NoNewWindow

Write-Host "`n运行中，等 25 秒……（游戏可能真的会弹窗）"
Start-Sleep -Seconds 25
$alive = -not $p.HasExited
Write-Host ("25 秒后 java 还活着: {0}" -f $alive)
if ($alive) { try { $p.Kill() } catch { } } else { Write-Host ("退出码: {0}" -f $p.ExitCode) }
Get-Process javaw,java -ErrorAction SilentlyContinue | Where-Object { $_.Path -like '*jdk-25*' } | ForEach-Object { try { $_.Kill() } catch { } }

Write-Host "`n--- 标准输出（前 40 行）---"
if (Test-Path $outF) { Get-Content -LiteralPath $outF | Select-Object -First 40 | ForEach-Object { '  > ' + $_ } }
Write-Host "`n--- 标准错误（前 40 行）---"
if (Test-Path $errF) { Get-Content -LiteralPath $errF | Select-Object -First 40 | ForEach-Object { '  ! ' + $_ } }

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
