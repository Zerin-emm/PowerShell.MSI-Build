# 从固定的上游 tag 取回官方 WiX 源，并把 Product/Package 的 `Id="*"` 换成按
# (版本, 架构) 派生的固定 GUID。
#
# 为什么需要这一步：
#   1. 官方从 7.7.0 起删掉了 assets/wix/Product.wxs，MSI 打包链只剩 v7.6.10 及以前有；
#   2. Product.wxs 里 `<Product Id="*">` / `<Package Id="*">` 会让每次构建生成新的
#      ProductCode，企业检测规则、`msiexec /x {ProductCode}`、winget manifest 全部无法对齐。
#      这里改成确定性 GUID：同一版本重建 = 同一身份，不同版本 = 不同身份。
#
# 失败即中止（每个断言都带匹配数），不做“尽力而为”的容错。
[CmdletBinding()]
param(
  # 提供 assets/wix/Product.wxs 的上游 tag（锚点，见 UPSTREAM.md）
  [Parameter(Mandatory)][string]$WixSourceTag,
  # 要打包的 PowerShell 版本，如 7.7.0；只参与 GUID 派生
  [Parameter(Mandatory)][string]$Version,
  [ValidateSet('x64', 'x86', 'arm64')][string]$Arch = 'x64',
  [Parameter(Mandatory)][string]$OutDir,
  # 官方 zip 的 sha256。给了就按内容派生 PackageCode（MSI 语义：PackageCode 标识「这个 .msi 文件」，
  # 载荷变了就该变）；不给则退回按 (版本, 架构) 派生。
  [string]$PayloadSha256,
  # 换成镜像前缀（如 https://gh-proxy.org/https://raw.githubusercontent.com）以便在受限网络下取源
  [string]$RawBase = 'https://raw.githubusercontent.com',
  [string]$UpstreamRepo = 'PowerShell/PowerShell'
)

$ErrorActionPreference = 'Stop'

# 相对路径一律按 PowerShell 当前位置转成绝对路径：后面用 .NET 静态 API 写文件，
# 那是按进程 CWD 解析的，和 Get-Location 不一定是同一个目录。
function Resolve-FullPath([string]$Path) {
  if ([IO.Path]::IsPathRooted($Path)) { return $Path }
  Join-Path (Get-Location).ProviderPath $Path
}
$OutDir = Resolve-FullPath $OutDir

$assets = @(
  'assets/wix/Product.wxs'
  'assets/wix/WixUIBannerBmp.png'
  'assets/wix/WixUIDialogBmp.png'
  'assets/wix/WixUIInfoIco.png'
  'assets/Powershell_black.ico'
  'assets/Powershell_av_colors.ico'
  'assets/ps_black_32x32.ico'
)

New-Item -ItemType Directory $OutDir -Force | Out-Null
foreach ($rel in $assets) {
  $dest = Join-Path $OutDir ($rel -replace '/', '\')
  New-Item -ItemType Directory (Split-Path $dest) -Force | Out-Null
  $uri = '{0}/{1}/{2}/{3}' -f $RawBase.TrimEnd('/'), $UpstreamRepo, $WixSourceTag, $rel
  Write-Host "fetch $uri"
  # 用 -OutFile 而不是把 Content 写出去：二进制在 PS7 里 Content 是字符串，会写坏。
  Invoke-WebRequest -Uri $uri -OutFile $dest -UseBasicParsing
  if ((Get-Item $dest).Length -lt 512) { throw "文件过小，疑似不是真实资源：$dest" }
}

$wxsPath = Join-Path $OutDir 'assets\wix\Product.wxs'
$text = Get-Content -Raw -LiteralPath $wxsPath

# 锚点校验：模板换了就停下，别悄悄产出一个身份不对的 MSI。
# 三套架构（x64 / ARM64 / x86）各有一组 UpgradeCode，全部都要在，少一组说明分支被改过。
$expectedUpgradeCodes = @(
  '31ab5147-9a97-4452-8443-d9709f0516e1'   # x64 正式
  '39243d76-adaf-42b1-94fb-16ecf83237c8'   # x64 预览
  '75c68ab2-09d8-46b8-b697-d829bdd4c94f'   # arm64 正式
  'f064cf16-97b7-4550-b392-ce0f4a6823a3'   # arm64 预览
  '1d00683b-0f84-4db8-a64f-2f98ad42fe06'   # x86 正式
  '86abcfbd-1ccc-4a88-b8b2-0facfde29094'   # x86 预览
)
foreach ($code in $expectedUpgradeCodes) {
  if ($text -notmatch [regex]::Escape($code)) {
    throw "Product.wxs@$WixSourceTag 里缺少 UpgradeCode $code，上游的架构分支已被改，需人工确认"
  }
}
if ($text -notmatch 'Name="PowerShell \$\(var\.SimpleProductVersion\)-\$\(sys\.BUILDARCH\)"') {
  throw "Product.wxs@$WixSourceTag 的 Product/@Name 形态已变（期望 Name=`"PowerShell `$(var.SimpleProductVersion)-`$(sys.BUILDARCH)`"）"
}
if ($text -notmatch 'Id="VersionFolder" Name="\$\(var\.SimpleProductVersion\)"') {
  throw "Product.wxs@$WixSourceTag 的 VersionFolder 形态已变（期望 Name=`$(var.SimpleProductVersion)），主版本目录不再自动跟随"
}

$idCount = ([regex]::Matches($text, 'Id="\*"')).Count
if ($idCount -ne 2) {
  throw "Product.wxs 里 Id=`"*`" 出现 $idCount 次（期望 2：Product 一处、Package 一处），模板已变"
}

# 官方模板写的是 `= "ARM64"`（大写），那是给官方那套 "Arm Support WiX Toolset" 用的；
# 官方仓库里的 WiX 3.14.1（我们固定用这个版本）对 -arch arm64 给出的是小写 `arm64`，
# 字符串比较区分大小写 → 会掉进 x86 分支，从而拿到 x86 的 UpgradeCode。
# 这里把该分支改成同时接受两种写法，保证 arm64 的 MSI 用官方 arm64 UpgradeCode。
$armBranch = '<?elseif $(sys.BUILDARCH) = "ARM64"?>'
$armCount = ([regex]::Matches($text, [regex]::Escape($armBranch))).Count
if ($armCount -ne 1) {
  throw "Product.wxs 里 ARM64 分支（$armBranch）出现 $armCount 次（期望 1），上游模板已变"
}
$text = $text.Replace($armBranch, '<?elseif $(sys.BUILDARCH) = "ARM64" or $(sys.BUILDARCH) = "arm64"?>')

# 确定性 GUID：SHA-256 前 16 字节，按 RFC 4122 v5 布局打标。
# 同一 (版本, 架构) 永远得到同一对 GUID；重建是同身份，跨版本是不同身份。
function New-DeterministicGuid([string]$Seed) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Seed)) } finally { $sha.Dispose() }
  $b = [byte[]]$h[0..15]
  $b[6] = [byte](($b[6] -band 0x0F) -bor 0x50)
  $b[8] = [byte](($b[8] -band 0x3F) -bor 0x80)
  ([Guid]::new($b)).ToString().ToUpperInvariant()
}

$productCode = New-DeterministicGuid "PowerShell.MSI-Build|product|$Version|$Arch"
# ProductCode 跟版本走（产品身份），PackageCode 跟载荷走（文件身份）。
$packageSeed = if ($PayloadSha256) { "PowerShell.MSI-Build|package|$Version|$Arch|$($PayloadSha256.ToLowerInvariant())" }
else { "PowerShell.MSI-Build|package|$Version|$Arch" }
$packageCode = New-DeterministicGuid $packageSeed

$index = 0
$patched = [regex]::Replace($text, 'Id="\*"', {
    param($m)
    $script:index++
    switch ($script:index) {
      1 { 'Id="{0}"' -f $productCode }
      2 { 'Id="{0}"' -f $packageCode }
      default { throw "意外的第 $script:index 处 Id=`"*`"" }
    }
  })

if (([regex]::Matches($patched, 'Id="\*"')).Count -ne 0) { throw 'Product.wxs 仍残留 Id="*"' }
[IO.File]::WriteAllText($wxsPath, $patched, (New-Object Text.UTF8Encoding($false)))

Write-Host "ProductCode = $productCode"
Write-Host "PackageCode = $packageCode"

# 供 workflow 直接读用（本地运行没有 GITHUB_ENV，跳过）
if ($env:GITHUB_ENV) {
  "PRODUCT_CODE=$productCode" | Out-File -Append -FilePath $env:GITHUB_ENV
  "PACKAGE_CODE=$packageCode" | Out-File -Append -FilePath $env:GITHUB_ENV
}
"PRODUCT_CODE=$productCode"
