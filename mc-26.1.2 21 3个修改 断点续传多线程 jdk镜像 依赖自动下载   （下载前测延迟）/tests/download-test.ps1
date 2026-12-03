# 测试：滚动窗口批量下载（本地起一个最小 HTTP 服务，不需要外网）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('dl_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir, $script:LogDir, $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{ download_threads = '32' }

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

# 选一个空闲端口
$probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()

# 最小 HTTP 服务：任何路径都返回 4096 字节，带一点延迟
$server = Start-Job -ArgumentList $port -ScriptBlock {
    param($port)
    $body = [System.Text.Encoding]::ASCII.GetBytes(('X' * 4096))
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
    $l.Start(300)
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        if (-not $l.Pending()) { Start-Sleep -Milliseconds 5; continue }
        try {
            $c = $l.AcceptTcpClient()
            $s = $c.GetStream()
            $buf = New-Object byte[] 8192
            [void]$s.Read($buf, 0, 8192)
            Start-Sleep -Milliseconds 15          # 模拟网络耗时
            $head = "HTTP/1.1 200 OK`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n"
            $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
            $s.Write($hb, 0, $hb.Length)
            $s.Write($body, 0, $body.Length)
            $s.Flush(); $c.Close()
        } catch { }
    }
    $l.Stop()
}

Start-Sleep -Seconds 1

try {
    # 统计 Write-ProgressLine 被调用的次数（覆盖掉，避免刷屏）
    $script:progCall = 0
    function Write-ProgressLine { param($Label, [long]$Done, [long]$Total, $Extra) $script:progCall++ }
    function Complete-Progress { }

    $n = 60
    $files = @()
    for ($i = 0; $i -lt $n; $i++) {
        $files += [pscustomobject]@{
            path = ('assets/obj/f{0:D3}.bin' -f $i)
            url  = ("http://127.0.0.1:$port/f$i")
            sha1 = ''
            size = 4096
        }
    }

    Write-Host '=== 下载 60 个小文件（32 线程）===' -ForegroundColor Cyan
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-DownloadPlan -Files $files
    $sw.Stop()

    $ok = 0
    foreach ($f in $files) {
        $abs = Join-Path $script:GameDir ($f.path -replace '/', '\')
        if ((Test-Path -LiteralPath $abs) -and (Get-Item -LiteralPath $abs).Length -eq 4096) { $ok++ }
    }
    Ck '60 个文件全部下载成功'        ($ok -eq $n) "实际 $ok"
    Ck '进度至少刷新了 20 次（实时感）' ($script:progCall -ge 20) "实际 $($script:progCall) 次"
    Ck '不是每批只刷新一次'           ($script:progCall -gt ($n / 32)) "实际 $($script:progCall) 次"
    Write-Host ("  耗时 {0:N1}s（每文件服务端延迟 15ms，32 并发下应远快于 {1:N1}s 串行）" -f $sw.Elapsed.TotalSeconds, ($n * 0.015))

} finally {
    Stop-Job $server -ErrorAction SilentlyContinue
    Remove-Job $server -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '并发下载测试全部通过' -ForegroundColor Green
exit 0
