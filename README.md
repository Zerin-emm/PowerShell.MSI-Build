# PowerShell.MSI-Build

个人构建。官方 PowerShell 从 **7.7.0 起不再发布 MSI**（GitHub Release 里只剩 zip / msixbundle，
源码侧 `assets/wix/Product.wxs` 与 `Start-PSPackage -Type msi` 一并删除）。本仓库用
**官方已发布的 win-{x64,x86,arm64} zip + 官方 WiX 源**重新打出 MSI，自动跟踪上游稳定版并发布。

本仓库**只发 MSI**，release 正文留空。版本只体现在 tag 与标题里。

## 发布物

| 文件 | 说明 |
|---|---|
| `PowerShell-win-x64.msi` | x64；安装目录默认 `%ProgramFiles%\PowerShell\<主版本>` |
| `PowerShell-win-x86.msi` | x86（32 位） |
| `PowerShell-win-arm64.msi` | ARM64 |
| `PowerShell-win-<arch>.msi.sha256` | 对应架构的哈希，`sha256sum -c` 可直接用 |

固定文件名是为了 `https://github.com/<owner>/PowerShell.MSI-Build/releases/latest/download/PowerShell-win-x64.msi`
（把 `x64` 换成 `x86` / `arm64` 同理）永远是「最新那版」的稳定直链；要看具体版本看 tag（`v7.7.0`）。

安装：

```bat
msiexec /i PowerShell-win-x64.msi /qn /norestart
```

装到别处（安装器会把这个选择记进 `HKLM\Software\Microsoft\PowerShellCore\InstallerProperties\InstallFolder`，
后续升级沿用）：

```bat
msiexec /i PowerShell-win-x64.msi /qn INSTALLFOLDER="D:\Tools\PowerShell\7"
```

卸载（ProductCode 由版本+架构确定性派生，见下）：

```bat
msiexec /x {ProductCode} /qn
```

> 三种架构是**各自独立的产品**（UpgradeCode 不同，和官方一致），可以在同一台机器上并存，
> 也可以只装其中一个。

## 自动跟踪上游

| 触发 | 行为 |
|---|---|
| `schedule`（`0 0 * * *`，00:00 UTC = **每天北京时间 08:00**） | 取上游版本号最大的**正式版**（`vX.Y.Z`，跳过 preview/rc），本仓库没有对应 release 才构建 |
| `workflow_dispatch` | 可手填 `tag`（如 `v7.7.0`）重跑 |

「取版本号最大」而不是「取最新发布」：上游同时维护 7.4/7.5/7.6/7.7 多条线，7.7.0 之后再来一个
7.6.11 补丁时，不该把本仓库的最新版顶回去。

构建按 `matrix: [x64, x86, arm64]` 并行；某个架构在上游没有对应 zip（历史上少数版本如此）时
该 job 自行跳过，不影响另外两个。

## 身份策略

| 项 | 值 | 为什么 |
|---|---|---|
| `UpgradeCode` | 官方常量，按架构三选一（见下表） | 与官方 MSI 一致 → 能就地升级/替换官方同架构安装；将来 8.0.0 也按官方语义替换 7.x |
| `ProductCode` | 由 `(版本, 架构)` 派生 | 官方模板是 `Id="*"`（每次构建换 GUID）；固定后企业检测规则、`msiexec /x`、winget manifest 才能对齐 |
| `PackageCode` | 由载荷 zip 的 sha256 派生 | MSI 语义：PackageCode 标识「这个 .msi 文件」。载荷没变 → 同身份可复用；载荷变了 → 自动换新 |
| 安装目录 | `%ProgramFiles%\PowerShell\<主版本>` | 与官方一致；主版本号自动跟随（7.7.0 → `\7`，8.0.0 → `\8`） |

| 架构 | 正式版 UpgradeCode | 预览版 UpgradeCode |
|---|---|---|
| x64 | `{31AB5147-9A97-4452-8443-D9709F0516E1}` | `{39243D76-ADAF-42B1-94FB-16ECF83237C8}` |
| x86 | `{1D00683B-0F84-4DB8-A64F-2F98AD42FE06}` | `{86ABCFBD-1CCC-4A88-B8B2-0FACFDE29094}` |
| arm64 | `{75C68AB2-09D8-46B8-B697-D829BDD4C94F}` | `{F064CF16-97B7-4550-B392-CE0F4A6823A3}` |

## 目录

| 路径 | 作用 |
|---|---|
| `scripts/prepare-wix.ps1` | 从锚点 tag 取官方 WiX 源，校验模板形态（6 个 UpgradeCode / VersionFolder / 两处 `Id="*"` / ARM64 分支），换成确定性 GUID，并修正 ARM64 分支的大小写比较；任一断言失配即中止 |
| `scripts/build-msi.ps1` | 复刻官方 `New-MSIPackage`：heat → candle → light，最后读回 MSI 属性自检 ProductName / ProductVersion / UpgradeCode / ProductCode |
| `.github/workflows/build.yml` | resolve → build（三架构矩阵）→ publish |
| [`UPSTREAM.md`](UPSTREAM.md) | 上游锚点、官方 MSI 构建链原文、升级与排障顺序 |

## 本仓库不含上游代码

每次构建现取：

```
上游 vX.Y.Z 的 win-<arch>.zip（校验 sha256）
    + 上游 v7.6.10 的 assets/wix/Product.wxs 与图标
    → heat/candle/light → PowerShell-win-<arch>.msi
```

载荷里的 `pwsh.exe`、`*.dll` 都是微软签名原件，**只有 MSI 包本身是新做的**：没有代码签名时
UAC / 智能屏会显示未知发布者（配置 `PFX_BASE64` + `PFX_PASSWORD` secrets 后会自动签名）。

这不是微软官方发行版，仅供内部分发、离线安装、以及需要 MSI 的部署/资产工具使用。
