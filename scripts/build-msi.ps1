# 用官方 WiX 源把 PowerShell 官方 win-<arch>.zip 打成 MSI。
#
# 步骤与官方 New-MSIPackage 一致（见 UPSTREAM.md 的「官方 MSI 构建链」）：
#   heat dir <staging> -dr VersionFolder -cg ApplicationFiles -ag -sfrag -srd -scom -sreg -var var.ProductSourcePath
#   candle Product.wxs Fragment.wxs -ext WixUIExtension -ext WixUtilExtension -ext WixBalExtension -arch <arch>
#   light  -sval -sice:ICE61 -sice:ICE40 -sice:ICE57
#
# 与官方脚本的差异只有一处：Product.wxs 的 ProductCode/PackageCode 已被
# scripts/prepare-wix.ps1 换成确定性 GUID（官方是 Id="*" 随机生成）。
[CmdletBinding()]
param(
  # 要打包的版本，如 7.7.0 或 7.7.0-preview.1
  [Parameter(Mandatory)][string]$Version,
  [ValidateSet('x64', 'x86', 'arm64')][string]$Arch = 'x64',
  # 官方 PowerShell-<ver>-win-<arch>.zip
  [Parameter(Mandatory)][string]$ZipPath,
  # 含 assets\wix\Product.wxs 与 assets\*.ico 的目录（scripts/prepare-wix.ps1 的 -OutDir）
  [Parameter(Mandatory)][string]$AssetsRoot,
  # WiX 3.14 的 bin 目录
  [Parameter(Mandatory)][string]$WixBin,
  [Parameter(Mandatory)][string]$OutDir,
  # 产物文件名，默认 PowerShell-win-<arch>.msi（固定名，releases/latest/download 才是稳定直链）
  [string]$MsiFileName,
  # 构建后自检：UpgradeCode 必须与官方一致，否则「装 8.0.0 替换 7.x」的语义就断了。
  # 留空则按架构 + 是否预览取官方表（见下方 $OfficialUpgradeCodes）。
  [string]$ExpectedUpgradeCode,
  # 构建后自检：ProductCode 必须是 prepare-wix.ps1 派生出来的那个
  [string]$ExpectedProductCode
)

$ErrorActionPreference = 'Stop'
if (-not $MsiFileName) { $MsiFileName = "PowerShell-win-$Arch.msi" }

# 官方 Product.wxs 里按 sys.BUILDARCH 分叉的三组 UpgradeCode（x64 / ARM64 / 其余=x86）。
# 主版本升级靠它识别「同一个产品」，所以自检必须对得上，不能只对 x64 一个值。
$OfficialUpgradeCodes = @{
  stable = @{
    x64   = '31ab5147-9a97-4452-8443-d9709f0516e1'
    x86   = '1d00683b-0f84-4db8-a64f-2f98ad42fe06'
    arm64 = '75c68ab2-09d8-46b8-b697-d829bdd4c94f'
  }
  preview = @{
    x64   = '39243d76-adaf-42b1-94fb-16ecf83237c8'
    x86   = '86abcfbd-1ccc-4a88-b8b2-0facfde29094'
    arm64 = 'f064cf16-97b7-4550-b392-ce0f4a6823a3'
  }
}
$channel = if ($Version -match '-') { 'preview' } else { 'stable' }
if (-not $ExpectedUpgradeCode) { $ExpectedUpgradeCode = $OfficialUpgradeCodes[$channel][$Arch] }
if (-not $ExpectedUpgradeCode) { throw "没有 $channel/$Arch 的官方 UpgradeCode，请用 -ExpectedUpgradeCode 显式指定" }

# 相对路径按 PowerShell 当前位置转绝对：candle/light 要走 Push-Location，混用相对路径容易错位。
function Resolve-FullPath([string]$Path) {
  if ([IO.Path]::IsPathRooted($Path)) { return $Path }
  Join-Path (Get-Location).ProviderPath $Path
}
$OutDir = Resolve-FullPath $OutDir
$AssetsRoot = Resolve-FullPath $AssetsRoot
$ZipPath = Resolve-FullPath $ZipPath
$WixBin = Resolve-FullPath $WixBin

# ---- 1. 版本换算：等价于官方 Get-WindowsNames / Get-PackageVersionAsMajorMinorBuildRevision ----
$IsPreview = $Version -match '-'
if ($Version -match '^(\d+\.\d+\.\d+)$') {
  $base = $Matches[1]
  $ProductVersion = "$base.0"
}
elseif ($Version -match '^(\d+\.\d+\.\d+)-(.+)$') {
  $base = $Matches[1]
  $pre = $Matches[2]
  $build = if ($pre -match '\d+') { $Matches[0] } else { '' }
  $ProductVersion = if ($build) { "$base.$build" } else { $base }
}
else { throw "无法识别的版本号：$Version（期望 X.Y.Z 或 X.Y.Z-<qualifier>）" }

$ProductSemanticVersion = $Version
$SimpleProductVersion = ($base -split '\.')[0]
if ($IsPreview) { $SimpleProductVersion += '-preview' }
$ProductVersionWithName = "PowerShell_$ProductVersion"

$ProductProgFilesDir = if ($Arch -eq 'x86') { 'ProgramFilesFolder' } else { 'ProgramFiles64Folder' }
$FileArchitecture = switch ($Arch) { 'x86' { 'x86' } 'arm64' { 'arm64' } default { 'amd64' } }

Write-Host "version=$Version  ProductVersion=$ProductVersion  VersionFolder=$SimpleProductVersion  arch=$Arch"

# ---- 2. staging：zip 内容 + 官方也会塞进去的 assets\*.ico ----
$staging = Join-Path $OutDir 'staging'
Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $staging -Force | Out-Null
& tar.exe -xf $ZipPath -C $staging
if ($LASTEXITCODE -ne 0) { Expand-Archive -LiteralPath $ZipPath -DestinationPath $staging -Force }

foreach ($required in @('pwsh.exe', 'pwsh.dll', 'System.Management.Automation.dll')) {
  if (-not (Test-Path (Join-Path $staging $required))) { throw "zip 里缺少 $required，载荷不是官方 win-$Arch 包" }
}
New-Item -ItemType Directory (Join-Path $staging 'assets') -Force | Out-Null
Copy-Item (Join-Path $AssetsRoot 'assets\*.ico') (Join-Path $staging 'assets') -Force

# ---- 3. heat：生成 ApplicationFiles 组件组 ----
$fragment = Join-Path $OutDir 'Fragment.wxs'
$defs = @(
  "-dIsPreview=$IsPreview"
  "-dProductSourcePath=$staging"
  '-dProductName=PowerShell'
  "-dProductVersion=$ProductVersion"
  "-dSimpleProductVersion=$SimpleProductVersion"
  "-dProductSemanticVersion=$ProductSemanticVersion"
  "-dProductVersionWithName=$ProductVersionWithName"
  "-dProductProgFilesDir=$ProductProgFilesDir"
  "-dFileArchitecture=$FileArchitecture"
)
Write-Host '== heat =='
& (Join-Path $WixBin 'heat.exe') dir $staging -dr VersionFolder -cg ApplicationFiles -ag -sfrag -srd -scom -sreg `
  -out $fragment -var var.ProductSourcePath @defs
if ($LASTEXITCODE -ne 0) { throw "heat 失败（exit $LASTEXITCODE）" }

$ext = @('-ext', 'WixUIExtension', '-ext', 'WixUtilExtension', '-ext', 'WixBalExtension')
$msi = Join-Path $OutDir $MsiFileName
$pdb = Join-Path $OutDir ([IO.Path]::GetFileNameWithoutExtension($MsiFileName) + '.wixpdb')
Remove-Item $msi, $pdb -Force -ErrorAction SilentlyContinue

# ---- 4. candle / light：必须在 assets\ 的父目录执行（Product.wxs 里 assets\... 是相对路径）----
Push-Location $AssetsRoot
try {
  Write-Host '== candle =='
  # 两个源文件时 -out 必须以 \ 结尾（传的是输出目录）
  & (Join-Path $WixBin 'candle.exe') (Join-Path $AssetsRoot 'assets\wix\Product.wxs') $fragment `
    -out "$OutDir\" $ext -arch $Arch @defs
  if ($LASTEXITCODE -ne 0) { throw "candle 失败（exit $LASTEXITCODE）" }

  Write-Host '== light =='
  & (Join-Path $WixBin 'light.exe') -sval -sice:ICE61 -sice:ICE40 -sice:ICE57 -out $msi -pdbout $pdb `
    (Join-Path $OutDir 'Product.wixobj') (Join-Path $OutDir 'Fragment.wixobj') $ext
  if ($LASTEXITCODE -ne 0) { throw "light 失败（exit $LASTEXITCODE）" }
}
finally { Pop-Location }

Remove-Item (Join-Path $OutDir '*.wixobj') -Force -ErrorAction SilentlyContinue
if (-not (Test-Path $msi)) { throw "没有产出 MSI：$msi" }

# ---- 5. 自检：读回 MSI 的身份，身份错了宁可不发布 ----
$wi = New-Object -ComObject WindowsInstaller.Installer
$db = $wi.OpenDatabase($msi, 0)
$view = $db.OpenView('SELECT Property, Value FROM Property')
$view.Execute()
$props = @{}
while ($null -ne ($rec = $view.Fetch())) { $props[$rec.StringData(1)] = $rec.StringData(2) }

$checks = [ordered]@{
  ProductName    = "PowerShell $SimpleProductVersion-$Arch"
  ProductVersion = $ProductVersion
  UpgradeCode    = '{' + $ExpectedUpgradeCode.ToUpperInvariant() + '}'
}
foreach ($k in $checks.Keys) {
  $actual = $props[$k]
  if ($actual -ne $checks[$k]) { throw "MSI 自检失败：$k='$actual'，期望 '$($checks[$k])'" }
  Write-Host "check $k = $actual"
}
if ($ExpectedProductCode) {
  $want = '{' + $ExpectedProductCode.ToUpperInvariant() + '}'
  if ($props['ProductCode'] -ne $want) { throw "MSI 自检失败：ProductCode='$($props['ProductCode'])'，期望 '$want'" }
  Write-Host "check ProductCode = $($props['ProductCode'])"
}

$f = Get-Item $msi
"MSI: {0} ({1:N0} 字节)" -f $f.FullName, $f.Length
"SHA256: " + (Get-FileHash $msi -Algorithm SHA256).Hash.ToLower()
