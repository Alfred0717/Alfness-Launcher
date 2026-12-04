# 测试：OptiFine 当 Mod 安装（不弹安装器）
$ErrorActionPreference = 'Stop'
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('d_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$work = Join-Path $env:TEMP ('of_' + [guid]::NewGuid().ToString('N'))
$script:Root     = $work
$script:StateDir = Join-Path $work 'state'
$script:GameDir  = Join-Path $work '.minecraft'
$script:LogDir   = Join-Path $work 'logs'
New-Item -ItemType Directory -Path $script:StateDir, $script:LogDir, $script:GameDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 't.log'
$script:Config  = @{}
$script:ReinstallOptiFine = $false
$script:DryRun = $false

$fails = 0
function Ck([string]$n, [bool]$c, [string]$d = '') {
    if ($c) { Write-Host "  [PASS] $n" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $n   $d" -ForegroundColor Red; $script:fails++ }
}

# 伪造一个 OptiFine 安装包（只需要文件存在）
$jarName = 'preview_OptiFine_26.1.2_HD_U_K1_pre2.jar'
$jarPath = Join-Path $work $jarName
[System.IO.File]::WriteAllBytes($jarPath, (New-Object byte[] 2048))

Write-Host '=== A. 生成版本 JSON ===' -ForegroundColor Cyan
$id = Install-OptiFineAsVersion -McVersion '26.1.2' -OptiFineJar $jarPath
Ck '版本 id 含 OptiFine'            ($id -match 'OptiFine') "得到 $id"
Ck '版本 id 以基础版本开头'          ($id -like '26.1.2-*') "得到 $id"

$vjson = Join-Path $script:GameDir ("versions\$id\$id.json")
Ck '版本 JSON 已生成'                (Test-Path -LiteralPath $vjson)

$j = Get-Content -LiteralPath $vjson -Raw -Encoding UTF8 | ConvertFrom-Json
Ck 'inheritsFrom 指回原版'           ($j.inheritsFrom -eq '26.1.2') $j.inheritsFrom
Ck '只有一个库'                      (@($j.libraries).Count -eq 1)
Ck '库名是 optifine:OptiFine:<ver>'  ($j.libraries[0].name -match '^optifine:OptiFine:') $j.libraries[0].name
Ck '库路径指向 libraries 下'          ($j.libraries[0].downloads.artifact.path -match '^optifine/OptiFine/.+/OptiFine-.+\.jar$') $j.libraries[0].downloads.artifact.path
Ck '游戏参数带 tweakClass'           (@($j.arguments.game) -contains '--tweakClass')
Ck 'tweakClass 是 OptiFineTweaker'   (@($j.arguments.game) -contains 'optifine.OptiFineTweaker')

Write-Host '=== B. jar 被放到 libraries ===' -ForegroundColor Cyan
$libRel = $j.libraries[0].downloads.artifact.path
$libAbs = Join-Path $script:GameDir ('libraries\' + ($libRel -replace '/', '\'))
Ck '库 jar 存在'                     (Test-Path -LiteralPath $libAbs) $libAbs
Ck '内容复制正确（2048 字节）'        ((Get-Item -LiteralPath $libAbs).Length -eq 2048)
Ck 'Maven 路径规则一致'              ((Get-MavenRelativePath $j.libraries[0].name) -eq $libRel) (Get-MavenRelativePath $j.libraries[0].name)

Write-Host '=== C. 换一种文件名 ===' -ForegroundColor Cyan
$jar2 = Join-Path $work 'OptiFine-1.21.8_HD_U_J6_pre16.jar'
[System.IO.File]::WriteAllBytes($jar2, (New-Object byte[] 1024))
$id2 = Install-OptiFineAsVersion -McVersion '1.21.8' -OptiFineJar $jar2
Ck '第二种命名也能解析'              ($id2 -match '1\.21\.8_HD_U_J6_pre16') "得到 $id2"
Ck '两个版本互不覆盖'                ($id2 -ne $id)

Write-Host '=== D. 重复安装幂等 ===' -ForegroundColor Cyan
$id3 = Install-OptiFineAsVersion -McVersion '26.1.2' -OptiFineJar $jarPath
Ck '重复调用得到同一个 id'           ($id3 -eq $id)

Write-Host '=== E. 非法文件名要报错 ===' -ForegroundColor Cyan
$bad = Join-Path $work 'random.jar'
[System.IO.File]::WriteAllBytes($bad, (New-Object byte[] 10))
$threw = $false
try { $null = Install-OptiFineAsVersion -McVersion '26.1.2' -OptiFineJar $bad } catch { $threw = $true }
Ck '解析不出文件名会抛异常'          ($threw)

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -gt 0) { Write-Host "失败 $fails" -ForegroundColor Red; exit 1 }
Write-Host 'OptiFine Mod 安装测试全部通过' -ForegroundColor Green
exit 0
