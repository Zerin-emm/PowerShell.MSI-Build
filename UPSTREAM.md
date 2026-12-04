# 上游锚点

本仓库跟随上游**版本**，但**不跟随**上游的打包方式变化 —— 官方从 7.7.0 起删掉了 MSI，
所以我们把「提供 MSI 的那份 WiX 源」锚死在最后一个带 MSI 的 tag 上。

## 当前锚点

| 项 | 值 |
|---|---|
| 上游仓库 | `PowerShell/PowerShell` |
| 二进制来源 | 每个版本自己的 `PowerShell-<ver>-win-x64.zip` + 同 release 的 `hashes.sha256` |
| WiX 源锚点 | `WIX_SOURCE_TAG = v7.6.10`（最后一个带 `assets/wix/Product.wxs` 的版本） |
| 跟踪的 tag 形态 | `vX.Y.Z`，且 `prerelease == false`；`-preview.N` / `-rc.N` 一律跳过 |
| 本仓库 release tag | `v<version>`（与上游同名） |
| 构建架构 | `x64` `x86` `arm64`（矩阵并行；上游缺某个架构的 zip 时该架构自行跳过） |
| 官方 UpgradeCode | 按架构三套，见下方「各架构 UpgradeCode」 |

## 官方 MSI 构建链（`New-MSIPackage`，v7.6.10 的 `tools/packaging/packaging.psm1`）

```text
heat  dir <staging> -dr VersionFolder -cg ApplicationFiles -ag -sfrag -srd -scom -sreg \
      -out Fragment.wxs -var var.ProductSourcePath <各 -d 宏>
candle Product.wxs Fragment.wxs -ext WixUIExtension -ext WixUtilExtension -ext WixBalExtension \
      -arch <arch> -out <dir>\ <各 -d 宏>
light -sval -sice:ICE61 -sice:ICE40 -sice:ICE57 -out <name>.msi -pdbout <name>.wixpdb *.wixobj <同样是那三个 -ext>
```

`-d` 宏共 9 个：`IsPreview` `ProductSourcePath` `ProductName` `ProductVersion`
`SimpleProductVersion` `ProductSemanticVersion` `ProductVersionWithName`
`ProductProgFilesDir` `FileArchitecture`。

两个不明显的约束（踩过）：

1. `candle` 传两个源文件时 `-out` **必须给目录且以 `\` 结尾**，否则报
   `CNDL0001: Cannot specify more than one source file with single output file`；
2. `candle`/`light` 必须在 `assets\` 的**父目录**执行 —— `Product.wxs` 里的
   `$(var.IconPath) = assets\Powershell_black.ico` 和 `WixVariable ... assets\wix\*.png` 都是相对路径。

构建时会出现三条 `candle` 警告，都属于预期：

| 警告 | 说明 |
|---|---|
| `CNDL1091 Package/@Id attribute has been set` | 我们显式指定 PackageCode（载荷哈希派生），官方用 `Id="*"` 才不报。留着是有意的 |
| `CNDL1077 WixShellExecTarget` | 官方模板原文，7.6.10 的 MSI 同样存在 |
| `CNDL1138 RegistryKey/@Action deprecated` | 同上，官方模板未更新 |

## 各架构 UpgradeCode（以及 ARM64 的大小写坑）

`Product.wxs` 按 `sys.BUILDARCH` 分成三支，每支一组 UpgradeCode：

| 架构 | 正式版 | 预览版 |
|---|---|---|
| `x64` | `31ab5147-9a97-4452-8443-d9709f0516e1` | `39243d76-adaf-42b1-94fb-16ecf83237c8` |
| `ARM64` | `75c68ab2-09d8-46b8-b697-d829bdd4c94f` | `f064cf16-97b7-4550-b392-ce0f4a6823a3` |
| 其余（x86） | `1d00683b-0f84-4db8-a64f-2f98ad42fe06` | `86abcfbd-1ccc-4a88-b8b2-0facfde29094` |

**坑**：模板里写的是 `<?elseif $(sys.BUILDARCH) = "ARM64"?>`（大写），那是给官方那套
`Arm Support WiX Toolset` 用的（官方 `Get-WixPath` 对 arm64 会去找 `Arm Support WiX Toolset *`）。
我们固定用官方仓库发布的 WiX **3.14.1**，它对 `-arch arm64` 给出的 `$(sys.BUILDARCH)` 是**小写 `arm64`**，
字符串比较区分大小写 → 直接掉进 x86 分支，产出 `PowerShell 7-arm64` 但 UpgradeCode 变成 x86 的那个
（实测：`{1D00683B-…}`）。`scripts/prepare-wix.ps1` 因此把该分支改写成

```
<?elseif $(sys.BUILDARCH) = "ARM64" or $(sys.BUILDARCH) = "arm64"?>
```

并断言原文只出现 1 次。MSI 的 `Template` 摘要属性不受影响（3.14.1 本身就产出 `Arm64;1033`）。

## 身份派生（`scripts/prepare-wix.ps1`）

| 属性 | 派生种子 | 语义 |
|---|---|---|
| `ProductCode` | `PowerShell.MSI-Build\|product\|<version>\|<arch>` | 产品身份：同版本重建不变，跨版本必变 |
| `PackageCode` | `PowerShell.MSI-Build\|package\|<version>\|<arch>\|<payload sha256>` | 文件身份：载荷变了才变 |

算法是 SHA-256 前 16 字节按 RFC 4122 v5 布局写回，`Guid::new(bytes)` 格式化，全大写。

## 版本号换算（等价于官方 `Get-WindowsNames`）

| 输入 | ProductVersion（MSI 4 段） | SimpleProductVersion（目录） | IsPreview |
|---|---|---|---|
| `7.7.0` | `7.7.0.0` | `7` | false |
| `7.7.0-preview.2` | `7.7.0.2` | `7-preview` | true |

`SimpleProductVersion` 就是 `%ProgramFiles%\PowerShell\` 下的子目录名，所以 8.0.0 会自动落到 `PowerShell\8`。

## 各层职责

| 路径 | 生命周期 |
|---|---|
| `scripts/prepare-wix.ps1` | 唯一接触上游 WiX 源的地方：下载 + 形态断言 + `Id="*"` → 确定性 GUID |
| `scripts/build-msi.ps1` | 完全独立：只读 zip 与 `wix-src/`，只写 `out/`，结尾读回 MSI 属性自检 |
| `.github/workflows/build.yml` | resolve → build → publish |

## 升级步骤

1. 看上游有没有新正式版：

   ```bash
   gh api "repos/PowerShell/PowerShell/releases?per_page=60" \
     --jq '[.[] | select(.prerelease == false) | select(.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | .tag_name]' \
     | sort -V | tail -n 1
   ```

2. 本地试跑（Windows，需要 WiX 3.14）：

   ```powershell
   ./scripts/prepare-wix.ps1 -WixSourceTag v7.6.10 -Version 7.7.0 -Arch x64 -OutDir wix-src
   ./scripts/build-msi.ps1 -Version 7.7.0 -Arch x64 -ZipPath .\PowerShell-7.7.0-win-x64.zip `
     -AssetsRoot wix-src -WixBin 'C:\Program Files (x86)\WiX Toolset v3.14\bin' -OutDir out
   ```

   受限网络下 `prepare-wix.ps1` 可加 `-RawBase https://gh-proxy.org/https://raw.githubusercontent.com`。

3. 手工触发：Actions → *Build PowerShell MSI* → Run workflow，填 `vX.Y.Z`。

## 锚点失配时的排查顺序

`prepare-wix.ps1` 的每条断言都带匹配数，失配即 `exit 1`。按这个顺序查：

1. **`UpgradeCodeRelease` 找不到** → 上游改了这个常量。先确认是不是换了 UpgradeCode：
   若换了，`-ExpectedUpgradeCode` 与 README 的身份表要一起改（否则装 8.x 不会替换 7.x）。
2. **`Product/@Name` 或 `VersionFolder` 形态变了** → 目录不再自动跟随主版本，需要人工改 `build-msi.ps1` 的换算，
   不能只换 `WIX_SOURCE_TAG`。
3. **`Id="*"` 不是 2 处** → 模板新增/删除了 `Product`/`Package` 的 Id，确定性 GUID 的替换点需要重新定位。
4. **`build-msi.ps1` 的 `MSI 自检失败：ProductVersion/UpgradeCode/ProductCode`** → 说明 `-d` 宏没传对，
   或 `prepare-wix.ps1` 的替换没落到 `Product` 上；看 `out\Product.wixobj` 对应的 `wix-src\assets\wix\Product.wxs`。
   **arm64 的自检报 UpgradeCode 是 `{1D00683B-…}`（x86 那个）** → ARM64 分支大小写修正没生效，见上一节。
5. **`zip 里缺少 pwsh.exe / pwsh.dll / System.Management.Automation.dll`** → 上游换了 Windows 包布局，
   先去 release 页面看文件名是否还叫 `PowerShell-<ver>-win-x64.zip`。

## 需要注意的上游事实

- 7.7.0 的 `AppxManifest.xml` 只声明了 `pwsh.exe` 执行别名，所以官方 MSIX **没有** Explorer 右键、
  没有 `.ps1` 右键、不改 PATH、不写 `App Paths` / `InstalledVersions`；这些能力只有 MSI 有，
  本仓库打的 MSI 全部保留。
- 官方从 6.x 起就要求 UpgradeCode 跨版本不变（`Product.wxs` 里有明确注释），所以主版本升级是
  **替换**而不是并存：装 8.0.0 会移除 7.x，目录也随之从 `PowerShell\7` 变成 `PowerShell\8`。
