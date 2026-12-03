# 测试：额外组件（Fabric / Fabric API / Forge）的询问与识别
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('extra_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $script:GameDir 'versions') -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

$global:Answers = New-Object System.Collections.Queue
function Read-Host { param([string]$Prompt) if ($global:Answers.Count -eq 0) { throw "多调用:$Prompt" }; return [string]$global:Answers.Dequeue() }

Write-Host '=== A. Read-YesNo ===' -ForegroundColor Cyan
$global:Answers.Enqueue('');    Ck '回车 -> 默认(否)' (-not (Read-YesNo -Prompt 'x'))
$global:Answers.Enqueue('y');   Ck 'y -> 是'        (Read-YesNo -Prompt 'x')
$global:Answers.Enqueue('N');   Ck 'N -> 否'        (-not (Read-YesNo -Prompt 'x'))
$global:Answers.Enqueue('YES'); Ck 'YES -> 是'      (Read-YesNo -Prompt 'x')
$global:Answers.Enqueue('是');  Ck '是 -> 是'       (Read-YesNo -Prompt 'x')
$global:Answers.Enqueue('随便'); $global:Answers.Enqueue('n')
Ck '乱输会重问' (-not (Read-YesNo -Prompt 'x'))
$global:Answers.Enqueue('')
Ck '默认值可以是是' (Read-YesNo -Prompt 'x' -Default $true)

Write-Host '=== B. Ask-ExtraComponents 全不装 ===' -ForegroundColor Cyan
$global:Answers.Enqueue(''); $global:Answers.Enqueue('')
$ex = Ask-ExtraComponents -McVersion '1.21.8' -OptiFineInUse $true
Ck 'fabric 否'        (-not $ex.fabric)
Ck 'fabricApi 否'     (-not $ex.fabricApi)
Ck 'forge 否'         (-not $ex.forge)
Ck '不踢掉 OptiFine'  (-not $ex.dropOptiFine)

Write-Host '=== C. 装 Fabric + API，且原本选了 OptiFine ===' -ForegroundColor Cyan
$global:Answers.Enqueue('y'); $global:Answers.Enqueue(''); $global:Answers.Enqueue('n')
$ex2 = Ask-ExtraComponents -McVersion '1.21.8' -OptiFineInUse $true
Ck 'fabric 是'         ($ex2.fabric)
Ck 'fabricApi 默认是'  ($ex2.fabricApi)
Ck 'forge 否'          (-not $ex2.forge)
Ck 'OptiFine 被踢掉'   ($ex2.dropOptiFine)

Write-Host '=== D. 只装 Forge ===' -ForegroundColor Cyan
$global:Answers.Enqueue('n'); $global:Answers.Enqueue('y')
$ex3 = Ask-ExtraComponents -McVersion '1.20.1' -OptiFineInUse $false
Ck 'forge 是'          ($ex3.forge)
Ck '没选 OptiFine 就不踢' (-not $ex3.dropOptiFine)

Write-Host '=== E. 已装 Fabric 的识别 ===' -ForegroundColor Cyan
$vdir = Join-Path $script:GameDir 'versions'
New-Item -ItemType Directory -Path (Join-Path $vdir 'fabric-loader-0.16.5-1.21.8') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $vdir '1.21.8') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $vdir '26.1.2') -Force | Out-Null
Ck '找得到 1.21.8 的 Fabric'  ((Find-FabricVersion '1.21.8') -eq 'fabric-loader-0.16.5-1.21.8')
Ck '26.1.2 找不到（没装）'   ($null -eq (Find-FabricVersion '26.1.2'))

Write-Host '=== F. 没开任何开关时什么都不装 ===' -ForegroundColor Cyan
$script:Config = @{ extra_fabric = 'false'; extra_fabric_api = 'false'; extra_forge = 'false' }
$r = Install-ExtraComponents -McVersion '1.21.8' -JdkDir 'C:\nope'
Ck '返回对象且无版本'     ($null -ne $r -and $null -eq $r.Version -and -not $r.Fabric -and -not $r.Api -and -not $r.Forge)

Write-Host '=== G. 答案队列用完 ===' -ForegroundColor Cyan
Ck '没有多余提问' ($global:Answers.Count -eq 0) "剩 $($global:Answers.Count)"

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '额外组件测试全部通过' -ForegroundColor Green
exit 0
