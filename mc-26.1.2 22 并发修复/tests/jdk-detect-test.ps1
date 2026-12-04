# 测试：JDK 本机检测（本机确实装了 Oracle JDK 21/25 和官方启动器 runtime）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('jdkt_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:LogDir   = Join-Path $work 'logs'
$script:GameDir  = Join-Path $work 'mc'
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

Write-Host '=== 1. 版本号解析 ===' -ForegroundColor Cyan
$oracle25 = 'C:\Program Files\Java\jdk-25.0.4.1'
$oracle21 = 'C:\Program Files\Java\jdk-21'
if (Test-Path -LiteralPath $oracle25) {
    $v = Get-JavaMajorVersion $oracle25
    Ck "Oracle jdk-25.0.4.1 -> 25（实际 $v）" ($v -eq 25)
} else { Write-Host '  [SKIP] 本机没有 jdk-25.0.4.1' -ForegroundColor DarkGray }

if (Test-Path -LiteralPath $oracle21) {
    $v = Get-JavaMajorVersion $oracle21
    Ck "Oracle jdk-21 -> 21（实际 $v）" ($v -eq 21)
}

# 关键回归：ErrorActionPreference=Stop 时 java 的 stderr 不能把检测打挂
Ck 'Stop 模式下仍能读出（不被 stderr 打断）' ((Get-JavaMajorVersion $oracle21) -eq 21)

Ck '不存在的目录 -> 0'        ((Get-JavaMajorVersion (Join-Path $work 'nope')) -eq 0)
Ck '空路径 -> 0'               ((Get-JavaMajorVersion '') -eq 0)

# 假 java.exe（不能执行）也要安全返回 0
$fake = Join-Path $work 'fake\bin'
New-Item -ItemType Directory -Path $fake -Force | Out-Null
[System.IO.File]::WriteAllBytes((Join-Path $fake 'java.exe'), (New-Object byte[] 10))
Ck '假的 java.exe -> 0（不崩）' ((Get-JavaMajorVersion (Join-Path $work 'fake')) -eq 0)

Write-Host '=== 2. 候选路径扫描 ===' -ForegroundColor Cyan
$cands = @(Get-JdkCandidatePaths)
Ck '能扫出一批候选'            ($cands.Count -gt 0) "数量 $($cands.Count)"
Ck '候选里有 Program Files\Java 下的' ([bool](@($cands | Where-Object { $_ -like 'C:\Program Files\Java\*' }).Count))
Ck '候选路径去重了'            ($cands.Count -eq (@($cands | Select-Object -Unique).Count))

Write-Host '=== 3. 按版本找 ===' -ForegroundColor Cyan
$h25 = Find-CompatibleJdk -Major 25
Ck '找到 Java 25'              ([bool]$h25) "结果 '$h25'"
if ($h25) {
    Ck '找到的确实是 25'        ((Get-JavaMajorVersion $h25) -eq 25) $h25
    Ck '上一条会打印检测日志'    ((Get-Content -LiteralPath $script:LogFile -Raw) -match '检测到本机已有的 Java 25')
}

$h21 = Find-CompatibleJdk -Major 21
if (Test-Path -LiteralPath $oracle21) {
    Ck '找到 Java 21'          ((Get-JavaMajorVersion $h21) -eq 21) $h21
}

$h99 = Find-CompatibleJdk -Major 99
Ck '找不到 Java 99 时返回空'   ($null -eq $h99)

Write-Host '=== 4. 不会再无脑下载 ===' -ForegroundColor Cyan
if ($h25) {
    $jdk = Install-Jdk -Major 25
    Ck 'Install-Jdk 直接复用本机 25' ($jdk -eq $h25) "得到 $jdk"
} else {
    Write-Host '  [SKIP] 本机没有 Java 25' -ForegroundColor DarkGray
}

Write-Host '=== 5. 版本 JSON 的 javaMajor ===' -ForegroundColor Cyan
$vd = Join-Path $script:GameDir 'versions\26.1.2'
New-Item -ItemType Directory -Path $vd -Force | Out-Null
'{"id":"26.1.2","javaVersion":{"component":"java-runtime-epsilon","majorVersion":25}}' |
    Set-Content -LiteralPath (Join-Path $vd '26.1.2.json') -Encoding UTF8
Ck '从版本 JSON 读出 25'       ((Get-JavaMajorFromVersion '26.1.2') -eq 25)
Ck '不存在的版本返回 0'        ((Get-JavaMajorFromVersion '9.9.9') -eq 0)

$vd2 = Join-Path $script:GameDir 'versions\1.20.1'
New-Item -ItemType Directory -Path $vd2 -Force | Out-Null
'{"id":"1.20.1"}' | Set-Content -LiteralPath (Join-Path $vd2 '1.20.1.json') -Encoding UTF8
Ck '没有 javaVersion 字段返回 0' ((Get-JavaMajorFromVersion '1.20.1') -eq 0)

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host 'JDK 检测全部通过' -ForegroundColor Green
exit 0
