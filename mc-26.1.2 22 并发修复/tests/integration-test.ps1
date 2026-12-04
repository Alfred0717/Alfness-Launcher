# 集成测试：把 McLauncher.ps1 的函数装载进来，用「和真实 26.1.2 同结构」的版本 JSON 验证
# 类路径拼装、参数展开、inheritsFrom 合并。不联网。
$ErrorActionPreference = 'Stop'

$root     = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $root 'McLauncher.ps1'
$work     = Join-Path $env:TEMP ('mcltest_' + [guid]::NewGuid().ToString('N'))
$game     = Join-Path $work '.minecraft'
New-Item -ItemType Directory -Path $game -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $work 'runtime') -Force | Out-Null

# --- 装载被测脚本（去掉末尾的 Main 调用，只留函数定义）---
$src = Get-Content -LiteralPath $launcher -Raw -Encoding UTF8
$m = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
if (-not $m.Success) { throw '找不到 SelfTest 分界点，测试脚本需要更新' }
$defs = $src.Substring(0, $m.Index)
$defsPath = Join-Path $work 'defs.ps1'
[System.IO.File]::WriteAllText($defsPath, $defs, (New-Object System.Text.UTF8Encoding($true)))
. $defsPath
$script:SkipSourceProbe = $true

$script:Root     = $work
$script:GameDir  = $game
$script:StateDir = Join-Path $work 'state'
$script:Arch     = 'x86_64'
New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
$script:Config = @{
    'username'      = 'TestPlayer'
    'max_memory_mb' = '6144'
    'min_memory_mb' = '1024'
}

$fails = 0
function Assert([string]$Name, [bool]$Cond, [string]$Detail = '') {
    if ($Cond) { Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Name  $Detail" -ForegroundColor Red; $script:fails++ }
}

# --- 造一个和官方 26.1.2.json 同结构的最小版本 ---
$libs = @(
    @{ name = 'com.google.guava:guava:33.5.0-jre'; path = 'com/google/guava/guava/33.5.0-jre/guava-33.5.0-jre.jar' }
    @{ name = 'org.lwjgl:lwjgl:3.4.1'; path = 'org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1.jar' }
    @{ name = 'org.lwjgl:lwjgl:3.4.1:natives-windows'; path = 'org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows.jar'; os = 'windows' }
    @{ name = 'org.lwjgl:lwjgl:3.4.1:natives-windows-x86'; path = 'org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows-x86.jar'; os = 'windows' }
    @{ name = 'org.lwjgl:lwjgl:3.4.1:natives-windows-arm64'; path = 'org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows-arm64.jar'; os = 'windows' }
    @{ name = 'org.lwjgl:lwjgl:3.4.1:natives-linux'; path = 'org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-linux.jar'; os = 'linux' }
    @{ name = 'ca.weblite:java-objc-bridge:1.1'; path = 'ca/weblite/java-objc-bridge/1.1/java-objc-bridge-1.1.jar'; os = 'osx' }
)

$libJson = New-Object System.Collections.ArrayList
foreach ($l in $libs) {
    $obj = [ordered]@{
        name      = $l.name
        downloads = @{ artifact = @{ path = $l.path; sha1 = 'x'; size = 1; url = 'https://libraries.minecraft.net/' + $l.path } }
    }
    if ($l.ContainsKey('os')) { $obj['rules'] = @(@{ action = 'allow'; os = @{ name = $l.os } }) }
    [void]$libJson.Add($obj)
}

$versionObj = [ordered]@{
    id        = '26.1.2'
    type      = 'release'
    mainClass = 'net.minecraft.client.main.Main'
    javaVersion = @{ component = 'java-runtime-epsilon'; majorVersion = 25 }
    assetIndex = @{ id = '30'; sha1 = 'x'; size = 1; url = 'https://piston-meta.mojang.com/30.json' }
    assets     = '30'
    downloads  = @{ client = @{ sha1 = 'x'; size = 1; url = 'https://piston-data.mojang.com/client.jar' } }
    logging    = @{ client = @{ argument = '-Dlog4j.configurationFile=${path}'; type = 'log4j2-xml'; file = @{ id = 'client-1.21.2.xml'; sha1 = 'x'; size = 1; url = 'https://x' } } }
    arguments  = @{
        'default-user-jvm' = @(
            @{ value = @('-Xms2G', '-Xmx4G', '-XX:+UseCompactObjectHeaders', '-XX:+AlwaysPreTouch', '-XX:+UseStringDeduplication') }
            @{ rules = @(@{ action = 'allow'; os = @{ name = 'windows'; versionRange = @{ min = '10.0.17134' } } }); value = @('-XX:+UseZGC') }
            @{ rules = @(@{ action = 'allow'; os = @{ name = 'windows'; versionRange = @{ max = '10.0.17134' } } }); value = @('-XX:+UnlockExperimentalVMOptions') }
        )
        jvm = @(
            @{ rules = @(@{ action = 'allow'; os = @{ name = 'osx' } }); value = @('-XstartOnFirstThread') }
            @{ rules = @(@{ action = 'allow'; os = @{ name = 'windows' } }); value = '-XX:HeapDumpPath=MojangTricksIntelDriversForPerformance_javaw.exe_minecraft.exe.heapdump' }
            @{ rules = @(@{ action = 'allow'; os = @{ name = 'windows'; arch = 'x86' } }); value = @('-Xss1M', '-XX:-UseBASE64Intrinsics') }
            '--sun-misc-unsafe-memory-access=allow'
            '--enable-native-access=ALL-UNNAMED'
            '-Djava.library.path=${natives_directory}'
            '-Dorg.lwjgl.system.SharedLibraryExtractPath=${natives_directory}'
            '-Dminecraft.launcher.brand=${launcher_name}'
            '-cp'
            '${classpath}'
        )
        game = @(
            '--username', '${auth_player_name}', '--version', '${version_name}',
            '--gameDir', '${game_directory}', '--assetsDir', '${assets_root}',
            '--assetIndex', '${assets_index_name}', '--uuid', '${auth_uuid}',
            '--accessToken', '${auth_access_token}', '--clientId', '${clientid}',
            '--xuid', '${auth_xuid}', '--versionType', '${version_type}',
            @{ rules = @(@{ action = 'allow'; features = @{ is_demo_user = $true } }); value = '--demo' }
            @{ rules = @(@{ action = 'allow'; features = @{ has_custom_resolution = $true } }); value = @('--width', '${resolution_width}') }
        )
    }
    libraries = $libJson
}
$versionObj | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $game 'versions\26.1.2\26.1.2.json') -Encoding UTF8 -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path (Join-Path $game 'versions\26.1.2') -Force | Out-Null
$versionObj | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $game 'versions\26.1.2\26.1.2.json') -Encoding UTF8

# 造出所有依赖文件 + 客户端 jar + 日志配置
New-Item -ItemType File -Path (Join-Path $game 'versions\26.1.2\26.1.2.jar') -Force | Out-Null
foreach ($l in $libs) {
    $p = Join-Path $game ('libraries\' + $l.path.Replace('/', '\'))
    New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
    New-Item -ItemType File -Path $p -Force | Out-Null
}
New-Item -ItemType Directory -Path (Join-Path $game 'assets\log_configs') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $game 'assets\log_configs\client-1.21.2.xml') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $game 'assets\indexes') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $game 'assets\indexes\30.json') -Value '{"objects":{}}' -Encoding UTF8

$jdkFake = Join-Path $work 'runtime\jdk25'
New-Item -ItemType Directory -Path (Join-Path $jdkFake 'bin') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $jdkFake 'bin\javaw.exe') -Force | Out-Null

Write-Host '--- 1. 原版 26.1.2 启动计划 ---' -ForegroundColor Cyan
$launch = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
$args1 = $launch.Arguments

Assert '主类正确'        ($args1 -match 'net\.minecraft\.client\.main\.Main')
Assert '未混入 macOS 参数' (-not ($args1 -match 'XstartOnFirstThread'))
Assert '未混入 32 位专属参数' (-not ($args1 -match 'UseBASE64Intrinsics'))
Assert '未混入 Linux natives' (-not ($args1 -match 'natives-linux'))
Assert '未混入 x86 natives'   (-not ($args1 -match 'natives-windows-x86\.jar'))
Assert '未混入 arm64 natives' (-not ($args1 -match 'natives-windows-arm64\.jar'))
Assert '包含 x64 natives'     ($args1 -match 'lwjgl-3\.4\.1-natives-windows\.jar')
Assert 'ZGC 生效（Win10+）'   ($args1 -match 'UseZGC')
Assert '旧系统 G1 分支未生效'  (-not ($args1 -match 'UnlockExperimentalVMOptions'))
Assert '内存按 config 覆盖'    (($args1 -match '-Xmx6144M') -and ($args1 -match '-Xms1024M'))
Assert '内存未保留 JSON 默认'  (-not ($args1 -match '-Xmx4G'))
Assert 'log4j 配置已注入'      ($args1 -match '-Dlog4j\.configurationFile=')
Assert '品牌名 = Alfness-Launcher' ($args1 -match [regex]::Escape('-Dminecraft.launcher.brand=Alfness-Launcher'))
Assert '离线 token 占位'       ($args1 -match '--accessToken 0')
Assert '用户名已替换'          ($args1 -match '--username TestPlayer')
Assert '资源索引 id 正确'      ($args1 -match '--assetIndex 30')
Assert 'demo 参数未注入'       (-not ($args1 -match '--demo'))
Assert '自定义分辨率未注入'     (-not ($args1 -match '--width'))
Assert '主类在 -cp 之后'       ($args1.IndexOf(' -cp ') -lt $args1.IndexOf('net.minecraft.client.main.Main'))

$uuid = Get-OfflineUuid 'TestPlayer'
Assert 'UUID 已注入' ($args1 -match [regex]::Escape($uuid))

Write-Host '--- 2. OptiFine 风格 inheritsFrom 合并 ---' -ForegroundColor Cyan
$child = [ordered]@{
    id          = '26.1.2-OptiFine_26.1.2_HD_U_K1_pre2'
    inheritsFrom = '26.1.2'
    mainClass   = 'net.minecraft.launchwrapper.Launch'
    libraries   = @(
        @{ name = 'optifine:OptiFine:26.1.2_HD_U_K1_pre2' }   # 故意不带 downloads，测试 Maven 推导
    )
    arguments   = @{ game = @('--tweakClass', 'optifine.OptiFineTweaker') }
}
$childDir = Join-Path $game 'versions\26.1.2-OptiFine_26.1.2_HD_U_K1_pre2'
New-Item -ItemType Directory -Path $childDir -Force | Out-Null
$child | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $childDir '26.1.2-OptiFine_26.1.2_HD_U_K1_pre2.json') -Encoding UTF8
$optiJar = Join-Path $game 'libraries\optifine\OptiFine\26.1.2_HD_U_K1_pre2\OptiFine-26.1.2_HD_U_K1_pre2.jar'
New-Item -ItemType Directory -Path (Split-Path -Parent $optiJar) -Force | Out-Null
New-Item -ItemType File -Path $optiJar -Force | Out-Null

$launch2 = Build-LaunchCommandLine -VersionId '26.1.2-OptiFine_26.1.2_HD_U_K1_pre2' -JdkDir $jdkFake
$args2 = $launch2.Arguments
Assert '子版本主类覆盖父版本' ($args2 -match 'net\.minecraft\.launchwrapper\.Launch')
Assert '父版本主类不再出现'   (-not ($args2 -match 'net\.minecraft\.client\.main\.Main'))
Assert 'OptiFine 库进类路径'  ($args2 -match 'OptiFine-26\.1\.2_HD_U_K1_pre2\.jar')
Assert '父版本依赖仍保留'      ($args2 -match 'guava-33\.5\.0-jre\.jar')
Assert '父版本游戏参数仍保留'  ($args2 -match '--username TestPlayer')
Assert 'tweakClass 参数生效'   ($args2 -match 'optifine\.OptiFineTweaker')

Write-Host '--- 3. 安装清单完整性校验 ---' -ForegroundColor Cyan
$files = @(
    (New-FileItem 'https://x/a' 'assets/objects/ab/abcdef' 'sha1aa' 10)
    (New-FileItem 'https://x/b' 'assets/objects/cd/cdef01' 'sha1bb' 20)
)
$plan = [pscustomobject]@{ versionId = '26.1.2'; assetIndex = '30'; files = $files }
Save-InstallManifest -Plan $plan
$man = Read-InstallManifest
Assert '清单可读写' ($null -ne $man -and @($man.files).Count -eq 2)

$res0 = Test-InstallIntegrity -Manifest $man -Deep $false
Assert '文件缺失能被发现' (($res0.Ok -eq $false) -and $res0.Missing.Count -eq 2)

# 造出大小正确的文件
foreach ($f in $files) {
    $p = Join-Path $game $f.path.Replace('/', '\')
    New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
    [System.IO.File]::WriteAllBytes($p, (New-Object byte[] $f.size))
}
$res1 = Test-InstallIntegrity -Manifest $man -Deep $false
Assert '齐了以后快速校验通过' ($res1.Ok -eq $true)

$res2 = Test-InstallIntegrity -Manifest $man -Deep $true
Assert 'SHA1 不符时报损坏' ($res2.Ok -eq $false -and $res2.Corrupt.Count -eq 2)

Write-Host '--- 4. 配置解析 ---' -ForegroundColor Cyan
$ini = Join-Path $work 'config.ini'
Set-Content -LiteralPath $ini -Value @(
    '# comment line', 'minecraft_dir = .minecraft', 'max_memory_mb=8192',
    'username="Zhang San"', 'software_gl = always', 'empty_val = ', 'keep_console = true'
) -Encoding UTF8
$cfg = Read-IniFile $ini
$script:Config = $cfg
Assert '注释被忽略'        (-not $cfg.ContainsKey('# comment line'))
Assert '等号两侧空格处理'   ($cfg['max_memory_mb'] -eq '8192')
Assert '引号被剥离'        ($cfg['username'] -eq 'Zhang San')
Assert '布尔解析'          ((Get-CfgBool 'keep_console' $false) -eq $true)

Write-Host '--- 5. 版本隔离影响 --gameDir ---' -ForegroundColor Cyan
$before = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
Assert '默认不隔离：工作目录是根目录' ($before.WorkingDir -eq $game) $before.WorkingDir
Assert '默认不隔离：--gameDir 是根目录' ($before.Arguments.Contains($game))
Assert '默认 Isolated=false' ($before.Isolated -eq $false)

# 造一个 PCL2 的隔离标记
$pclDir = Join-Path $game 'versions\26.1.2\PCL'
New-Item -ItemType Directory -Path $pclDir -Force | Out-Null
Set-Content -LiteralPath (Join-Path $pclDir 'Setup.ini') -Value @('VersionVanilla:26.1.2','VersionArgumentIndieV2:True') -Encoding UTF8

# 隔离状态在进程内会被缓存（一次运行内不会变），这里模拟「下一次运行」
$script:IsoCache = @{}

$after = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
$expectDir = Join-Path $game 'versions\26.1.2'
Assert '隔离后工作目录指向版本目录' ($after.WorkingDir -eq $expectDir) $after.WorkingDir
Assert '隔离后 --gameDir 也指向版本目录' ($after.Arguments.Contains($expectDir))
Assert '隔离后 Isolated=true' ($after.Isolated -eq $true)
Assert '类路径仍是公共 libraries' ($after.Arguments.Contains((Join-Path $game 'libraries\com\google\guava')))

Write-Host '--- 6. 窗口大小参数 ---' -ForegroundColor Cyan
$script:Config['window_width'] = '1280'
$script:Config['window_height'] = '720'
$script:IsoCache = @{}
$w1 = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
Assert '配置了尺寸就带 --width'  ($w1.Arguments -match '--width 1280')
Assert '配置了尺寸就带 --height' ($w1.Arguments -match '--height 720')

$script:Config['window_width'] = '0'
$script:Config['window_height'] = '0'
$script:IsoCache = @{}
$w2 = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
Assert '为 0 时不带 --width'     (-not ($w2.Arguments -match '--width'))

Write-Host '--- 7. 日志窗口用的 cmd 启动脚本 ---' -ForegroundColor Cyan
$fakeLaunch = [pscustomobject]@{
    Exe         = 'C:\jdk25\bin\java.exe'
    Arguments   = '-cp "C:\a b\libraries\x.jar" -Dfoo=50% net.minecraft.client.main.Main --username Bob'
    WorkingDir  = $game
    NativesDir  = (Join-Path $game 'natives\26.1.2')
    JavaHome    = 'C:\jdk25'
    GameDir     = $game
    Isolated    = $false
    VersionName = '26.1.2'
}
$runnerPath = New-GameRunnerCmd -Launch $fakeLaunch
Assert '生成 run-last.cmd'            (Test-Path -LiteralPath $runnerPath) $runnerPath
$rc = Get-Content -LiteralPath $runnerPath -Raw
Assert '带 @echo off'                 ($rc -match '@echo off')
Assert '标题带版本号'                 ($rc -match 'title Minecraft 26\.1\.2')
Assert '自己切到游戏目录'             ($rc -match [regex]::Escape('cd /d "' + $game + '"'))
Assert '调用了 java.exe'              ($rc -match [regex]::Escape('"C:\jdk25\bin\java.exe"'))
Assert '保留了完整参数（含空格引号）' ($rc -match [regex]::Escape('-cp "C:\a b\libraries\x.jar"'))
Assert '百分号被转义成 %%'            ($rc -match '-Dfoo=50%%')
Assert '退出码被记进变量'            ($rc -match 'set "MC_EXIT=%ERRORLEVEL%"')
Assert '报错时用 ping 停留 60 秒'    ($rc -match 'ping -n 61')
Assert '正常退出只停 3 秒'           ($rc -match 'ping -n 4')
Assert '不用会失效的 pause/timeout'  (-not ($rc -match '(?m)^\s*(pause|timeout)\b'))

Write-Host '--- 8. log_window 决定用 java 还是 javaw ---' -ForegroundColor Cyan
$script:Config['log_window'] = 'true'
$script:Config['keep_console'] = 'false'
$l1 = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
Assert 'log_window=true 用 java.exe'  ($l1.Exe -like '*\java.exe') $l1.Exe
$script:Config['log_window'] = 'false'
$script:Config['keep_console'] = 'false'
$l2 = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
Assert 'log_window=false 用 javaw.exe' ($l2.Exe -like '*\javaw.exe') $l2.Exe
$script:Config['keep_console'] = 'true'
$l3 = Build-LaunchCommandLine -VersionId '26.1.2' -JdkDir $jdkFake
Assert 'keep_console=true 也回 java.exe' ($l3.Exe -like '*\java.exe') $l3.Exe
$script:Config['log_window'] = 'true'
$script:Config['keep_console'] = 'false'

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
if ($fails -gt 0) { Write-Host "集成测试失败：$fails 项" -ForegroundColor Red; exit 1 }
Write-Host '集成测试全部通过' -ForegroundColor Green
exit 0
