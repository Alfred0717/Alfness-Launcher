# 测试：断点续传/重试时仍然是并发批量，不是逐个串行
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('d_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('resume_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir, $script:LogDir, $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{ download_threads_official = '64'; download_threads_mirror = '16' }
$script:SourceMode = 'official'

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

# 让重试不用真等
function Start-Sleep { param($Seconds, $Milliseconds) }
function Complete-Progress { }
function Write-ProgressLine { param($Label, [long]$Done, [long]$Total, $Extra) }

# 伪造 Save-FileBatch：第 1 轮模拟断网（全部失败），第 2 轮全成功
$global:BatchCalls = @()
function Save-FileBatch {
    param([object[]]$Files, [int]$Threads = 0, [string]$Label, [hashtable]$Stats, [int]$Total, [long]$TotalBytes)

    $n = @($Files).Count
    $global:BatchCalls += [pscustomobject]@{ Round = $global:BatchCalls.Count + 1; Count = $n; Threads = $Threads }

    $out = New-Object System.Collections.ArrayList
    if ($global:BatchCalls.Count -eq 1) {
        # 断网：全部失败
        foreach ($f in $Files) { [void]$out.Add($f) }
    } else {
        # 第二轮：全部成功
        foreach ($f in $Files) {
            $Stats.Bytes = [long]$Stats.Bytes + [long]$f.size
            $Stats.Count = [int]$Stats.Count + 1
        }
    }
    foreach ($x in $out) { $x }
}

# 200 个「缺失」的小文件
$files = @()
for ($i = 0; $i -lt 200; $i++) {
    $files += [pscustomobject]@{
        path = ('assets/x/f{0:D3}' -f $i)
        url  = ('https://resources.download.minecraft.net/aa/f{0:D3}' -f $i)
        sha1 = ''
        size = 100
    }
}

Write-Host '=== 断网后重试 ===' -ForegroundColor Cyan
Invoke-DownloadPlan -Files $files

Ck '总共调用了 2 轮批量下载'        ($global:BatchCalls.Count -eq 2) "实际 $($global:BatchCalls.Count)"
Ck '第 1 轮传入 200 个文件'         ($global:BatchCalls[0].Count -eq 200) "实际 $($global:BatchCalls[0].Count)"
Ck '第 2 轮仍传入 200 个（不是单个）' ($global:BatchCalls[1].Count -eq 200) "实际 $($global:BatchCalls[1].Count)"
Ck '第 2 轮不是 200 次单文件调用'    ($global:BatchCalls.Count -lt 200)
Ck '重试时线程数仍为 64'            ($global:BatchCalls[1].Threads -eq 64) "实际 $($global:BatchCalls[1].Threads)"

Write-Host '=== 部分失败 ===' -ForegroundColor Cyan
$global:BatchCalls = @()
$global:FailLeft = 60
function Save-FileBatch {
    param([object[]]$Files, [int]$Threads = 0, [string]$Label, [hashtable]$Stats, [int]$Total, [long]$TotalBytes)
    $n = @($Files).Count
    $global:BatchCalls += [pscustomobject]@{ Round = $global:BatchCalls.Count + 1; Count = $n; Threads = $Threads }
    $out = New-Object System.Collections.ArrayList
    $left = [Math]::Min($global:FailLeft, $n)
    for ($i = 0; $i -lt $n; $i++) {
        if ($i -lt $left) { [void]$out.Add($Files[$i]) }
        else {
            $Stats.Bytes = [long]$Stats.Bytes + [long]$Files[$i].size
            $Stats.Count = [int]$Stats.Count + 1
        }
    }
    $global:FailLeft = $global:FailLeft - $left
    if ($global:FailLeft -lt 0) { $global:FailLeft = 0 }
    foreach ($x in $out) { $x }
}
Invoke-DownloadPlan -Files $files
Ck '部分失败会多轮收敛'            ($global:BatchCalls.Count -ge 2) "实际 $($global:BatchCalls.Count)"
Ck '每轮文件数递减'                ($global:BatchCalls[-1].Count -lt $global:BatchCalls[0].Count)

Write-Host '=== 连续 3 次失败数量不变 -> 换单线程 ===' -ForegroundColor Cyan
$global:BatchCalls = @()
$global:SerialCalls = 0
$global:Stuck = @()          # 每次批量调用后剩余的失败数（固定 60，模拟"重试也没用"）

# 批量：永远返回同样这 60 个
function Save-FileBatch {
    param([object[]]$Files, [int]$Threads = 0, [string]$Label, [hashtable]$Stats, [int]$Total, [long]$TotalBytes)
    $global:BatchCalls += [pscustomobject]@{ Round = $global:BatchCalls.Count + 1; Count = @($Files).Count; Threads = $Threads }
    $out = New-Object System.Collections.ArrayList
    $take = [Math]::Min(60, @($Files).Count)
    for ($i = 0; $i -lt $take; $i++) { [void]$out.Add($Files[$i]) }
    foreach ($x in $out) { $x }
}

# 单线程补下：全部成功
function Save-RemoteFile {
    param([string]$Url, [string]$Destination, [string]$Sha1 = '', [long]$Size = 0, [int]$Retries = 3, [string]$Label = '')
    $global:SerialCalls++
}

Invoke-DownloadPlan -Files $files

Ck '卡住 3 次后不再并发'     ($global:BatchCalls.Count -eq 3) "批量调用了 $($global:BatchCalls.Count) 次"
Ck '改成了单线程逐个补下'     ($global:SerialCalls -eq 60) "单线程调用 $($global:SerialCalls) 次"
Ck '单线程只处理剩下的 60 个'  ($global:SerialCalls -eq 60)

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '断点续传并发测试全部通过' -ForegroundColor Green
exit 0
