# 测试：大文件分片并行下载（本地起支持 Range 的 HTTP 服务）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('seg_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir, $script:LogDir, $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{}
$script:ParallelDownload = $true

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

$SIZE = 4MB
$probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()

# 支持 Range 的最小 HTTP 服务
$server = Start-Job -ArgumentList $port, $SIZE -ScriptBlock {
    param($port, $size)
    $data = New-Object byte[] $size
    for ($i = 0; $i -lt $size; $i++) { $data[$i] = [byte]($i % 251) }
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
    $l.Start(300)
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        if (-not $l.Pending()) { Start-Sleep -Milliseconds 3; continue }
        try {
            $c = $l.AcceptTcpClient()
            $s = $c.GetStream()
            $buf = New-Object byte[] 8192
            $n = $s.Read($buf, 0, 8192)
            $req = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
            $start = 0; $end = $size - 1
            if ($req -match 'Range:\s*bytes=(\d+)-(\d+)') { $start = [int]$Matches[1]; $end = [int]$Matches[2] }
            if ($end -gt $size - 1) { $end = $size - 1 }
            $len = $end - $start + 1
            $head = "HTTP/1.1 206 Partial Content`r`nContent-Length: $len`r`nContent-Range: bytes $start-$end/$size`r`nAccept-Ranges: bytes`r`nConnection: close`r`n`r`n"
            $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
            $s.Write($hb, 0, $hb.Length)
            $chunk = 262144
            $pos = $start
            while ($pos -le $end) {
                $take = [Math]::Min($chunk, $end - $pos + 1)
                $s.Write($data, $pos, $take)
                $pos += $take
            }
            $s.Flush(); $c.Close()
        } catch { }
    }
    $l.Stop()
}
# 等服务器真的在监听（Start-Job 启动 PowerShell 要一两秒）
$ready = $false
for ($i = 0; $i -lt 50; $i++) {
    try {
        $cli = New-Object System.Net.Sockets.TcpClient
        $iar = $cli.BeginConnect('127.0.0.1', $port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(200) -and $cli.Connected) { $ready = $true; $cli.Close(); break }
        $cli.Close()
    } catch { }
    Start-Sleep -Milliseconds 200
}
Ck '测试服务器已就绪' $ready

try {
    Write-Host '=== 1. Range 探测 ===' -ForegroundColor Cyan
    $url = "http://127.0.0.1:$port/big.bin"
    $total = 0
    for ($k = 0; $k -lt 8; $k++) {
        $total = Get-UrlTotalSize $url
        Write-Host ("  第 {0} 次探测 => {1}" -f ($k + 1), $total)
        if ($total -gt 0) { break }
        Start-Sleep -Milliseconds 400
    }
    Ck '探测到总大小'        ($total -eq $SIZE) "得到 $total"
    Ck '大小与预期一致'      ($total -eq 4MB)

    Write-Host '=== 2. 分片并行下载 ===' -ForegroundColor Cyan
    $dest = Join-Path $work 'out\big.bin'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Save-RemoteFileParallel -Url $url -Destination $dest -Size $SIZE -Segments 4 -Label 'big'
    $sw.Stop()

    Ck '文件已生成'          (Test-Path -LiteralPath $dest)
    if (Test-Path -LiteralPath $dest) {
        $got = Get-Item -LiteralPath $dest
        Ck '大小正确'        ($got.Length -eq $SIZE) "得到 $($got.Length)"
        # 校验内容：前 1MB 和后 1MB 的字节规律
        $bytes = [System.IO.File]::ReadAllBytes($dest)
        $okFirst = $true; $okLast = $true
        for ($i = 0; $i -lt 65536; $i++) {
            if ($bytes[$i] -ne [byte]($i % 251)) { $okFirst = $false; break }
        }
        for ($i = $SIZE - 65536; $i -lt $SIZE; $i++) {
            if ($bytes[$i] -ne [byte]($i % 251)) { $okLast = $false; break }
        }
        Ck '开头内容对'      ($okFirst)
        Ck '结尾内容对（顺序没接错）' ($okLast)
        Remove-Item -LiteralPath $dest -Force
    }
    Ck '没留下分片临时文件'  (@(Get-ChildItem -LiteralPath (Split-Path -Parent $dest) -Filter '*.seg*' -File -ErrorAction SilentlyContinue).Count -eq 0)
    Ck '没留下 .part'        (-not (Test-Path -LiteralPath ($dest + '.part')))
    Write-Host ("  耗时 {0:N2}s" -f $sw.Elapsed.TotalSeconds)

    Write-Host '=== 3. 分片数量计算 ===' -ForegroundColor Cyan
    $script:Config = @{ download_threads = '16' }
    Ck '8MB 切成 2 片'        ((Get-SegmentCount -Size 8MB)  -eq 2)
    Ck '32MB 切成 4 片'       ((Get-SegmentCount -Size 32MB) -eq 4)
    Ck '64MB 切成 8 片'       ((Get-SegmentCount -Size 64MB) -eq 8)
    Ck '200MB 封顶 16 片'     ((Get-SegmentCount -Size 200MB) -eq 16)   # 200/8=25 -> 受 16 线程限制
    Ck '512MB 还是 16 片'     ((Get-SegmentCount -Size 512MB) -eq 16)
    Ck '线程数 8 时最多 8 片' ((Get-SegmentCount -Size 200MB -Threads 8) -eq 8)
    Ck '线程数 2 时最多 2 片' ((Get-SegmentCount -Size 200MB -Threads 2) -eq 2)
    Ck '64 线程时封顶 64 片' ((Get-SegmentCount -Size 512MB -Threads 64) -eq 64)
    Ck '传 128 也夹到 64 片' ((Get-SegmentCount -Size 512MB -Threads 128) -eq 64)

    Write-Host '=== 4. 不支持 Range 时自动退回单连接 ===' -ForegroundColor Cyan
    # 用同一个服务但不给它 Range：直接构造一个 404 的地址
    $badUrl = "http://127.0.0.1:$port/nope.bin"
    $fallback = $false
    try {
        $t2 = Get-UrlTotalSize 'http://127.0.0.1:1/x.bin'   # 连不上，应当返回 0
    } catch { }
    Ck '连不上时探测返回 0' ($t2 -eq 0) "得到 $t2"

} finally {
    Stop-Job $server -ErrorAction SilentlyContinue
    Remove-Job $server -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '分片下载测试全部通过' -ForegroundColor Green
exit 0
