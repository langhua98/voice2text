# 在 Windows 上做 iOS 签名材料（不需要 Mac），然后存进 GitHub 仓库的 Secrets
#   第 1 步: .\signing.ps1 csr       生成私钥和 CSR，拿 CSR 去苹果开发者网站申请证书
#   第 2 步: .\signing.ps1 p12       把下载的 .cer 和私钥合成 .p12
#   第 3 步: .\signing.ps1 secrets   把 .p12 和描述文件存进 GitHub Secrets（要先装好 gh 并登录）
# 所有文件放在 ios\signing\ 里，这个文件夹不会被传到 GitHub
param([Parameter(Mandatory)][ValidateSet('csr', 'p12', 'secrets')][string]$Step)

$ErrorActionPreference = 'Stop'
$dir = Join-Path $PSScriptRoot 'signing'
New-Item -ItemType Directory -Force $dir | Out-Null
$openssl = 'C:\msys64\ucrt64\bin\openssl.exe'
if (-not (Test-Path $openssl)) { $openssl = (Get-Command openssl).Source }
$key = Join-Path $dir 'ios.key'

switch ($Step) {
  'csr' {
    if (Test-Path $key) { Write-Host "私钥已经有了，不重新生成：$key" }
    else { & $openssl genrsa -out $key 2048 }
    $email = Read-Host '苹果开发者账号的邮箱'
    $csr = Join-Path $dir 'ios.csr'
    & $openssl req -new -key $key -out $csr -subj "/emailAddress=$email/CN=iOS Signing/C=US"
    Write-Host ""
    Write-Host "CSR 已生成：$csr"
    Write-Host "去 https://developer.apple.com/account/resources/certificates/add"
    Write-Host "  选 Apple Distribution（上架/TestFlight）或 Apple Development（自己手机调试）"
    Write-Host "  上传这个 CSR，下载得到的 .cer 放进 $dir，然后运行  .\signing.ps1 p12"
  }
  'p12' {
    $cer = Get-ChildItem $dir -Filter *.cer | Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $cer) { throw "在 $dir 里没找到 .cer 文件" }
    $pem = Join-Path $dir 'ios_cert.pem'
    & $openssl x509 -inform DER -in $cer.FullName -out $pem
    $pw = Read-Host '给 .p12 设一个密码（第 3 步还要用）'
    $p12 = Join-Path $dir 'ios.p12'
    # 用老的加密方式，Mac 的钥匙串才能导入
    & $openssl pkcs12 -export -inkey $key -in $pem -out $p12 -passout "pass:$pw" `
      -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1
    Write-Host ""
    Write-Host ".p12 已生成：$p12"
    Write-Host "接着去 https://developer.apple.com/account/resources/identifiers/add/bundleId 注册 Bundle ID"
    Write-Host "  再去 https://developer.apple.com/account/resources/profiles/add 建描述文件（类型和证书对应）"
    Write-Host "  下载的 .mobileprovision 放进 $dir，然后运行  .\signing.ps1 secrets"
  }
  'secrets' {
    $p12 = Join-Path $dir 'ios.p12'
    $prof = Get-ChildItem $dir -Filter *.mobileprovision | Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not (Test-Path $p12)) { throw "没找到 $p12，先运行 p12 那一步" }
    if (-not $prof) { throw "在 $dir 里没找到 .mobileprovision" }
    $pw = Read-Host '.p12 的密码'
    Push-Location (Split-Path $PSScriptRoot)
    try {
      gh secret set BUILD_CERTIFICATE_BASE64 --body ([Convert]::ToBase64String([IO.File]::ReadAllBytes($p12)))
      gh secret set BUILD_PROVISION_PROFILE_BASE64 --body ([Convert]::ToBase64String([IO.File]::ReadAllBytes($prof.FullName)))
      gh secret set P12_PASSWORD --body $pw
      $p8 = Get-ChildItem $dir -Filter AuthKey_*.p8 | Select-Object -First 1
      if ($p8) {
        # 可选：App Store Connect API Key，有了它编译完自动传 TestFlight
        gh secret set ASC_KEY_P8_BASE64 --body ([Convert]::ToBase64String([IO.File]::ReadAllBytes($p8.FullName)))
        gh secret set ASC_KEY_ID --body ($p8.BaseName -replace '^AuthKey_', '')
        gh secret set ASC_ISSUER_ID --body (Read-Host 'App Store Connect 的 Issuer ID')
      }
    } finally { Pop-Location }
    Write-Host "Secrets 已存好。去 GitHub 仓库的 Actions 页面点 iOS 编译 -> Run workflow"
  }
}
