# 测试：下载源切换（官方 / BMCLAPI 镜像）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('src_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir, $script:LogDir, $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{}

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

Write-Host '=== A. 官方模式：地址不动 ===' -ForegroundColor Cyan
$script:Config = @{ download_source = 'official' }
$script:SourceMode = $null
$script:MirrorChecked = $true   # 测试里跳过联网探测
Ck '模式识别为 official' ((Get-SourceMode) -eq 'official')
$u1 = 'https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1.jar'
Ck '官方模式不改写'       ((ConvertTo-SourceUrl $u1) -eq $u1)
$u2 = 'https://resources.download.minecraft.net/ab/abcdef'
Ck '官方模式资源不动'     ((ConvertTo-SourceUrl $u2) -eq $u2)

Write-Host '=== B. 镜像模式：各类地址映射 ===' -ForegroundColor Cyan
$script:Config = @{ download_source = 'mirror' }
$script:SourceMode = $null
$script:MirrorChecked = $true   # 测试里跳过联网探测
Ck '模式识别为 mirror' ((Get-SourceMode) -eq 'mirror')

$cases = @(
    @{ n = 'libraries'; i = 'https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1.jar'
       e = 'https://bmclapi2.bangbang93.com/maven/org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1.jar' },
    @{ n = 'resources'; i = 'https://resources.download.minecraft.net/ab/abcdef0123456789'
       e = 'https://bmclapi2.bangbang93.com/assets/ab/abcdef0123456789' },
    @{ n = 'piston-meta'; i = 'https://piston-meta.mojang.com/mc/game/version_manifest_v2.json'
       e = 'https://bmclapi2.bangbang93.com/mc/game/version_manifest_v2.json' },
    @{ n = 'piston-data'; i = 'https://piston-data.mojang.com/v1/objects/abc/client.jar'
       e = 'https://bmclapi2.bangbang93.com/v1/objects/abc/client.jar' },
    @{ n = 'launchermeta'; i = 'https://launchermeta.mojang.com/mc/game/version_manifest.json'
       e = 'https://bmclapi2.bangbang93.com/mc/game/version_manifest.json' },
    @{ n = 'fabric meta'; i = 'https://meta.fabricmc.net/v2/versions/loader/1.21.8'
       e = 'https://bmclapi2.bangbang93.com/fabric-meta/v2/versions/loader/1.21.8' },
    @{ n = 'fabric maven'; i = 'https://maven.fabricmc.net/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar'
       e = 'https://bmclapi2.bangbang93.com/maven/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar' }
)
foreach ($c in $cases) {
    $got = ConvertTo-SourceUrl $c.i
    Ck ('映射 ' + $c.n) ($got -eq $c.e) "得到 $got"
}

Write-Host '=== C. 非 Mojang 的地址不该被改写 ===' -ForegroundColor Cyan
foreach ($u in @(
    'https://api.adoptium.net/v3/binary/latest/21/ga/windows/x64/jdk/hotspot/normal/eclipse',
    'https://api.modrinth.com/v2/project/fabric-api/version',
    'https://optifine.net/adloadx?f=x.jar'
)) {
    Ck ('不改写 ' + ([uri]$u).Host) ((ConvertTo-SourceUrl $u) -eq $u)
}

Write-Host '=== D. 空值与畸形输入 ===' -ForegroundColor Cyan
Ck '空地址返回空'     ((ConvertTo-SourceUrl '') -eq '')
Ck 'null 不崩'        ([string]::IsNullOrEmpty((ConvertTo-SourceUrl $null)))
Ck '相对路径不动'     ((ConvertTo-SourceUrl 'abc/def') -eq 'abc/def')

Write-Host '=== E. 默认镜像：只有显式 official 才走官方 ===' -ForegroundColor Cyan
foreach ($v in @('auto','mirror','', '瞎写')) {
    $script:Config = @{ download_source = $v }
    $script:SourceMode = $null
$script:MirrorChecked = $true   # 测试里跳过联网探测
    Ck ("[{0}] 走镜像" -f $v) ((Get-SourceMode) -eq 'mirror')
}

Write-Host '=== G. 延迟选源规则 ===' -ForegroundColor Cyan
Ck '镜像 20ms / 官方 80ms -> 镜像'   ((Select-SourceByLatency -MirrorMs 20 -OfficialMs 80)  -eq 'mirror')
Ck '镜像 120ms / 官方 40ms -> 官方'  ((Select-SourceByLatency -MirrorMs 120 -OfficialMs 40) -eq 'official')
Ck '镜像连不上 -> 官方'              ((Select-SourceByLatency -MirrorMs -1 -OfficialMs 50)  -eq 'official')
Ck '官方连不上 -> 镜像'              ((Select-SourceByLatency -MirrorMs 50 -OfficialMs -1)  -eq 'mirror')
Ck '都连不上 -> 镜像（默认）'        ((Select-SourceByLatency -MirrorMs -1 -OfficialMs -1)  -eq 'mirror')
Ck '一样快 -> 镜像（默认）'          ((Select-SourceByLatency -MirrorMs 50 -OfficialMs 50)  -eq 'mirror')
Ck '官方只快 1ms 也切'               ((Select-SourceByLatency -MirrorMs 50 -OfficialMs 49)  -eq 'official')

Write-Host '=== F. 模式缓存 ===' -ForegroundColor Cyan
$script:Config = @{ download_source = 'mirror' }
$script:SourceMode = $null
$script:MirrorChecked = $true   # 测试里跳过联网探测
$m1 = Get-SourceMode
$script:Config = @{ download_source = 'official' }   # 已缓存，不应该再读配置
$m2 = Get-SourceMode
Ck '同一进程内只决定一次' ($m1 -eq $m2)

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host '下载源测试全部通过' -ForegroundColor Green
exit 0
