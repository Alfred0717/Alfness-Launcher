# 给 Alfness-Launcher.exe 签名
#
#   不带参数 = 用自签名证书（免费，只有本机信；适合自己用）
#   带 -PfxPath / -PfxPassword = 用你买的正式证书
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File sign.ps1
#   powershell -ExecutionPolicy Bypass -File sign.ps1 -PfxPath D:\cert\mycert.pfx -PfxPassword 密码
param(
    [string]$Exe = '',
    [string]$Subject = 'CN=Alfness Launcher, O=Alfness, C=CN',
    [string]$PfxPath = '',
    [string]$PfxPassword = '',
    [string]$TimestampServer = 'http://timestamp.digicert.com'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

if (-not $Exe) { $Exe = Join-Path $root 'Alfness-Launcher.exe' }
if (-not (Test-Path -LiteralPath $Exe)) { throw "找不到要签名的文件：$Exe" }

Write-Host ('目标: ' + $Exe)

# ---------- 1. 准备证书 ----------
if ($PfxPath) {
    if (-not (Test-Path -LiteralPath $PfxPath)) { throw "找不到证书文件：$PfxPath" }
    Write-Host '导入正式证书...'
    $pwd = ConvertTo-SecureString -String $PfxPassword -AsPlainText -Force
    $signable = Import-PfxCertificate -FilePath $PfxPath -CertStoreLocation Cert:\CurrentUser\My -Password $pwd -Exportable
    Write-Host ('  指纹: ' + $signable.Thumbprint)
} else {
    $signable = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert -ErrorAction SilentlyContinue |
                Where-Object { $_.Subject -eq $Subject -and $_.HasPrivateKey } |
                Select-Object -First 1
    if (-not $signable) {
        Write-Host '生成自签名代码签名证书（5 年）...'
        $signable = New-SelfSignedCertificate `
            -Type CodeSigningCert -Subject $Subject -KeyUsage DigitalSignature `
            -KeyAlgorithm RSA -KeyLength 2048 -CertStoreLocation Cert:\CurrentUser\My `
            -NotAfter (Get-Date).AddYears(5)
        Write-Host ('  指纹: ' + $signable.Thumbprint)
    } else {
        Write-Host ('复用已有证书: ' + $signable.Thumbprint)
    }

    # 自签证书要导入「受信任的根」，本机才会认为签名有效
    $cerPath = Join-Path $root 'Alfness-Launcher.cer'
    Export-Certificate -Cert $signable -FilePath $cerPath -Force | Out-Null
    $inRoot = Get-ChildItem Cert:\CurrentUser\Root | Where-Object { $_.Thumbprint -eq $signable.Thumbprint }
    if (-not $inRoot) {
        Import-Certificate -FilePath $cerPath -CertStoreLocation Cert:\CurrentUser\Root | Out-Null
        Write-Host ('  已把证书导入「受信任的根证书颁发机构」：' + $cerPath)
    }
}

# ---------- 2. 签名 ----------
Write-Host '签名中...'
$sig = Set-AuthenticodeSignature -FilePath $Exe -Certificate $signable -TimestampServer $TimestampServer
Write-Host ('  结果: ' + $sig.Status + '  ' + $sig.StatusMessage)

# ---------- 3. 验证 ----------
$check = Get-AuthenticodeSignature -FilePath $Exe
Write-Host ''
Write-Host '=== 验证 ==='
Write-Host ('  状态  : ' + $check.Status)
Write-Host ('  签名者: ' + $check.SignerCertificate.Subject)
Write-Host ('  时间戳: ' + $check.TimeStamperCertificate.Subject)

if ($check.Status -ne 'Valid') {
    Write-Host ''
    Write-Host '签名不是 Valid，常见原因：' -ForegroundColor Yellow
    Write-Host '  - 自签证书还没进「受信任的根」（重跑本脚本会导入）' -ForegroundColor Yellow
    Write-Host '  - 正式证书链缺中间证书（用 signtool 加 /ac 指定）' -ForegroundColor Yellow
    exit 1
}
Write-Host ''
Write-Host '签名完成。' -ForegroundColor Green
