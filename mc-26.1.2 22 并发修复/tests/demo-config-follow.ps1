# 演示：bat 启动时实际会用哪个 options.txt（资源包就记在这里面）
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m   = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('d_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$script:GameDir = 'D:\Minecraft\.minecraft'
$script:Config  = @{}
$script:IsoCache = @{}

foreach ($v in @('26.1.2-OptiFine_K1_pre2', '1.19.3', '1.21.11-Fabric 0.19.2')) {
    $g = Get-VersionGameDir $v
    $iso = Get-VersionIsolation $v
    "版本: $v"
    "  隔离判断 : $(if($iso){'隔离'}else{'公用'})"
    "  --gameDir: $g"
    $opt = Join-Path $g 'options.txt'
    if (Test-Path -LiteralPath $opt) {
        $line = Get-Content -LiteralPath $opt -Encoding UTF8 | Where-Object { $_ -match '^resourcePacks:' } | Select-Object -First 1
        "  options  : $opt"
        "  资源包   : $line"
    } else {
        "  options  : $opt （还不存在，游戏会新建默认配置）"
    }
    ""
}
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
