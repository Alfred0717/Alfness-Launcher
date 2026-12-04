# 量一下真实版本的启动命令行有多长（cmd 上限 8191）
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m   = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('d_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$script:Config = @{}; $script:Arch = 'x86_64'
$game = 'D:\Minecraft\.minecraft'
$script:GameDir = $game
$script:IsoCache = @{}

foreach ($v in @('26.1.2-OptiFine_K1_pre2', '1.19.3', '1.21.11-Fabric 0.19.2')) {
    $j = Join-Path $game "versions\$v\$v.json"
    if (-not (Test-Path -LiteralPath $j)) { continue }
    $json = Read-JsonFile $j
    $cp = New-Object System.Collections.ArrayList
    foreach ($lib in @($json.libraries)) {
        if (-not (Test-LibraryAllowed $lib)) { continue }
        $rel = $null
        if ($lib.PSObject.Properties['downloads'] -and $lib.downloads.PSObject.Properties['artifact']) { $rel = [string]$lib.downloads.artifact.path }
        if (-not $rel) { $rel = Get-MavenRelativePath ([string]$lib.name) }
        if (-not $rel) { continue }
        [void]$cp.Add((Join-Path $game ('libraries\' + $rel.Replace('/', '\'))))
    }
    [void]$cp.Add((Join-Path $game "versions\$v\$v.jar"))
    $cpStr = ($cp -join ';')
    "版本: $v"
    "  类路径条目 : $(@($cp).Count)"
    "  类路径长度 : $($cpStr.Length) 字符"
    "  加引号后   : $($cpStr.Length + 2) 字符"
    "  估算总命令行（含其它参数约 600）: $($cpStr.Length + 600) 字符"
    "  cmd 上限 8191 : $(if (($cpStr.Length + 600) -gt 8191) { '超了！' } else { '没超' })"
    ""
}
Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
