# 用启动器的校验逻辑，离线体检指定的游戏目录
# 用法：powershell -File verify-game-dir.ps1 -Dirs "D:\a","D:\b"
param([string[]]$Dirs = @())

$ErrorActionPreference = 'Stop'
# 兼容 -Dirs "a","b" 和 -Dirs "a,b" 两种写法
$Dirs = @($Dirs | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ -ne '' })
$baseDir = 'C:\Users\Alfredchen\Documents\deepseek-harness\default-workspace'
$src  = Get-Content -LiteralPath (Join-Path $baseDir 'mc-26.1.2\McLauncher.ps1') -Raw -Encoding UTF8
$m    = [regex]::Match($src, '(?m)^if \(\$SelfTest\) \{')
$defs = Join-Path $env:TEMP ('defs_' + [guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($defs, $src.Substring(0, $m.Index), (New-Object System.Text.UTF8Encoding($true)))
. $defs
$script:SkipSourceProbe = $true

$script:Arch     = 'x86_64'
$script:Config   = @{}
$script:Root     = $baseDir
$script:LogDir   = Join-Path $env:TEMP 'mclog'
$script:StateDir = Join-Path $env:TEMP 'mcstate'
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
$script:LogFile = Join-Path $script:LogDir 'verify.log'

function Get-DirSizeMB($p) {
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        $s = (Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue |
              Measure-Object -Property Length -Sum).Sum
        if (-not $s) { return 0 }
        return [math]::Round($s / 1MB, 1)
    } catch { return -1 }
}

foreach ($root in $Dirs) {
    "=" * 78
    "游戏目录: $root"
    if (-not (Test-Path -LiteralPath $root)) { "  [错误] 不存在"; continue }

    $script:GameDir = $root
    $script:IsoCache = @{}
    $script:HmclIsoCache = $null

    # ---------- 1. 版本 ----------
    $vd = Join-Path $root 'versions'
    if (-not (Test-Path -LiteralPath $vd)) {
        "  [错误] 没有 versions 目录"
    } else {
        $vers = @(Get-ChildItem -LiteralPath $vd -Directory -ErrorAction SilentlyContinue | Sort-Object Name)
        "`n  [1] 版本目录 $($vers.Count) 个"
        $okCount = 0
        $badCount = 0
        foreach ($v in $vers) {
            $sameName = Join-Path $v.FullName ($v.Name + '.json')

            # 启动器只认「目录名\目录名.json」，名字对不上就加载不到
            if (-not (Test-Path -LiteralPath $sameName)) {
                $jsons = @(Get-ChildItem -LiteralPath $v.FullName -Filter *.json -File -ErrorAction SilentlyContinue)
                if ($jsons.Count -eq 0) {
                    '      {0,-30} 空目录（没有 json），启动器不会列出' -f $v.Name
                    $badCount++
                    continue
                }
                $innerId = $v.Name
                try {
                    $jj = Read-JsonFile $jsons[0].FullName
                    if ($jj.PSObject.Properties['id']) { $innerId = [string]$jj.id }
                } catch { }
                '      {0,-30} [异常] 目录名和 json 名对不上' -f $v.Name
                '      {0,-30}        json 里的 id = {1}' -f '', $innerId
                '      {0,-30}        启动器按「目录名.json」找文件，这个版本加载不到' -f ''
                '      {0,-30}        修法：把目录重命名为 {1}' -f '', $innerId
                $badCount++
                continue
            }

            $plan = $null
            try {
                $plan = Build-Classpath (Resolve-VersionChain $v.Name)
            } catch {
                '      {0,-30} [错误] 解析失败：{1}' -f $v.Name, $_.Exception.Message
                $badCount++
                continue
            }
            $miss = @($plan.Missing)
            $iso  = Get-VersionIsolation $v.Name
            $tag  = '公用'
            if ($iso) { $tag = '隔离' }
            $hasJar = Test-Path -LiteralPath (Join-Path $v.FullName ($v.Name + '.jar'))
            if ($miss.Count -eq 0) {
                '      {0,-30} OK    {1,3} 个库   jar={2,-5} {3}' -f $v.Name, @($plan.Classpath).Count, $hasJar, $tag
                $okCount++
            } else {
                '      {0,-30} 缺 {1} 个文件  {2}' -f $v.Name, $miss.Count, $tag
                $miss | Select-Object -First 3 | ForEach-Object { '          - ' + $_.Substring($root.Length).TrimStart('\') }
                if ($miss.Count -gt 3) { '          …… 还有 ' + ($miss.Count - 3) + ' 个' }
                $badCount++
            }
        }
        "      小计：可用 $okCount 个，有问题 $badCount 个"
    }

    # ---------- 2. 资源 ----------
    "`n  [2] 资源"
    $idxDir = Join-Path $root 'assets\indexes'
    $objDir = Join-Path $root 'assets\objects'
    if (-not (Test-Path -LiteralPath $idxDir)) {
        "      [错误] 没有 assets\indexes"
    } else {
        $indexes = @(Get-ChildItem -LiteralPath $idxDir -Filter *.json -File -ErrorAction SilentlyContinue | Sort-Object Name)
        "      索引文件 $($indexes.Count) 个：$((($indexes | Select-Object -First 6 | ForEach-Object { $_.BaseName }) -join ', '))"
        $totalMissing = 0
        $totalObjects = 0
        foreach ($ix in $indexes) {
            try { $j = Read-JsonFile $ix.FullName } catch { continue }
            if (-not $j.PSObject.Properties['objects']) { continue }
            $objPrefix = $objDir.TrimEnd('\') + '\'
            foreach ($p in $j.objects.PSObject.Properties) {
                $h = [string]$p.Value.hash
                $totalObjects++
                if (-not [System.IO.File]::Exists($objPrefix + $h.Substring(0,2) + '\' + $h)) { $totalMissing++ }
            }
        }
        if ($totalObjects -eq 0) {
            "      索引里没有对象（可能是空目录）"
        } else {
            "      资源对象 $totalObjects 个，缺失 $totalMissing 个"
        }
        "      assets 体积: $(Get-DirSizeMB (Join-Path $root 'assets')) MB"
    }

    # ---------- 3. 库 ----------
    $libDir = Join-Path $root 'libraries'
    "`n  [3] 库目录: $(Get-DirSizeMB $libDir) MB"

    # ---------- 4. 存档 ----------
    "`n  [4] 存档"
    $saves = Join-Path $root 'saves'
    if (-not (Test-Path -LiteralPath $saves)) {
        "      没有 saves 目录"
    } else {
        $worlds = @(Get-ChildItem -LiteralPath $saves -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        if ($worlds.Count -eq 0) { "      saves 里没有存档" }
        foreach ($w in $worlds) {
            $lvl = Join-Path $w.FullName 'level.dat'
            $reg = Join-Path $w.FullName 'region'
            $regCount = 0
            if (Test-Path -LiteralPath $reg) { $regCount = @(Get-ChildItem -LiteralPath $reg -Filter *.mca -File -ErrorAction SilentlyContinue).Count }
            $ok = Test-Path -LiteralPath $lvl
            $flag = 'OK'
            if (-not $ok) { $flag = '损坏（缺 level.dat）' }
            '      {0,-24} {1,-22} 区域文件 {2,4} 个  {3} MB  {4}' -f $w.Name, $w.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $regCount, (Get-DirSizeMB $w.FullName), $flag
        }
    }

    # ---------- 5. 其它 ----------
    "`n  [5] 其它"
    "      mods: $(@(Get-ChildItem -LiteralPath (Join-Path $root 'mods') -Filter *.jar -File -ErrorAction SilentlyContinue).Count) 个 jar"
    "      resourcepacks: $(@(Get-ChildItem -LiteralPath (Join-Path $root 'resourcepacks') -File -ErrorAction SilentlyContinue).Count) 个"
    "      shaderpacks: $(@(Get-ChildItem -LiteralPath (Join-Path $root 'shaderpacks') -File -ErrorAction SilentlyContinue).Count) 个"
    $rt = Join-Path $root 'runtime'
    if (Test-Path -LiteralPath $rt) {
        $jre = @(Get-ChildItem -LiteralPath $rt -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        "      runtime: $($jre -join ', ')"
    }
    "      整个目录: $(Get-DirSizeMB $root) MB"
}

Remove-Item -LiteralPath $defs -Force -ErrorAction SilentlyContinue
