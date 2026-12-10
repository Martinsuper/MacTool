# MacTool 插件兼容矩阵

> 每个数值后注明源码常量出处（文件路径），便于漂移核查。开发者操作路径见 [插件开发者指南](plugin-developer-guide.md)。版本恒以代码常量为准，文档与代码不一致时改文档。

## 1 版本常量总表

| 项目 | 当前值 | 源码出处 |
| --- | --- | --- |
| 通信协议版本（整数主版本） | `1`（`ProtocolVersion.v1`，`major` 为正整数） | `MacTool/CoreTypes/ProtocolVersion.swift` |
| 清单模式版本 | `1`（`ManifestSpecVersion.v1`） | `MacTool/PluginSDK/Manifest/PluginManifestModels.swift` |
| 工作流版本 | `1`（`WorkflowSpecVersion.v1`） | `MacTool/PluginSDK/Manifest/WorkflowModels.swift` |
| 宿主 API 兼容范围 | `>=1.0.0 <2.0.0` | 派生规则见第 2 节，代码在 `MacToolPluginTool/PackageToolTypes.swift` |
| 模板插件版本 | `0.1.0` | `MacToolPluginTool/PackageToolTemplates.swift`（模板清单的 `version` 字段） |
| 最低 macOS（部署目标） | `14.0` | `project.yml` |
| Swift 语言版本设置 | `5`（`SWIFT_VERSION` 的字符串 `"5"`，即 Swift 5 语言模式设置，不是工具链补丁号） | `project.yml` |

## 2 hostAPI 范围派生规则

派生代码 `PackageToolVersionLock.makeHostAPI()`（`MacToolPluginTool/PackageToolTypes.swift`）的规则为：取 `ProtocolVersion.v1.major`（现为 `1`，出处 `MacTool/CoreTypes/ProtocolVersion.swift`）作主版本号，下界取 `<主>.0.0`（现 `1.0.0`）、上界取 `<主+1>.0.0`（现 `2.0.0`），组为版本范围比较器 `>=下界 <上界`。范围表达式的规范输出为比较器以空格连接（出处 `MacTool/CoreTypes/VersionRange.swift` 的 `description`）。

VersionRange 语义（出处 `MacTool/CoreTypes/VersionRange.swift`）：空格分隔的比较器 AND 组合，运算符为 `>=`、`>`、`<=`、`<`、`=`，裸版本等价于 `=`；`^`、`~`、`*`、`||`、逗号等语法明确拒绝；预发布版本须由三元组一致且自身带预发布的比较器显式命中。语义版本本身按 SemVer 实现，三段核心、预发布与构建元数据规则见 `MacTool/CoreTypes/SemanticVersion.swift`。

锁定文件的生成口径：`plugin.lock` 四行依次为 `manifestVersion`、`protocolVersion`（取主版本整数）、`hostAPI`（范围表达式）、`workflowVersion`，值全部来自上行常量派生（出处 `MacToolPluginTool/PackageToolTemplates.swift` 的锁定文本生成与 `MacToolPluginTool/PackageToolTypes.swift` 的锁定枚举）。

## 3 三服务契约

| 契约 | 契约 ID | 版本 | 方法 | 副作用类别 | 源码出处 |
| --- | --- | --- | --- | --- | --- |
| OCR | `mactool.service.ocr` | `1.0.0` | `recognize` | `pure` | `MacTool/ServiceContracts/OCR/OCRContract.swift` |
| 翻译 | `mactool.service.translation` | `1.0.0` | `translate` | `pure` | `MacTool/ServiceContracts/Translation/TranslationContract.swift` |
| 上传 | `mactool.service.upload` | `1.0.0` | `upload-object` | `remoteMutation`（严格冻结，禁止自动重放） | `MacTool/ServiceContracts/Upload/UploadContract.swift` |

契约关键额度（均为各契约文件的冻结常量）：OCR 像素尺寸上限 `1000000`、语言列表上限 `16` 项（出处 `MacTool/ServiceContracts/OCR/OCRContract.swift`）；翻译源文本上限 `100000` 码点、提示上限 `256` 码点、术语提示上限 `64` 项、单增量帧上限 `32768` 码点（出处 `MacTool/ServiceContracts/Translation/TranslationContract.swift`）；上传对象键上限 `1024` 码点、自动重放恒禁止（出处 `MacTool/ServiceContracts/Upload/UploadContract.swift`）。

## 4 提供方目录计数

冻结名单出处为 `MacTool/ServiceContracts/ProviderCatalog/ProviderCatalog.swift` 的 `FrozenServiceProviderList.frozen`（文件注记为首批 `3` 项加扩展 `17` 项、共 `20` 项）。全部条目的支持版本范围统一钉在 `>=1.0.0 <2.0.0`（同文件构造辅助 `makeEntry`）；本地优先条目共 `3` 项（Apple Vision OCR、Apple Translation、Ollama 本地视觉 OCR），其余 `17` 项非本地优先。

逐类计数（首项是首批各一，扩展逐类计）：

| 契约 | 首批数 | 扩展数（任务号） | 逐类合计 |
| --- | --- | --- | --- |
| OCR（`mactool.service.ocr`） | `1`（T51） | `7`（T55-01 至 T55-07） | `8` |
| 翻译（`mactool.service.translation`） | `1`（T52） | `6`（T55-08 至 T55-13） | `7` |
| 上传（`mactool.service.upload`） | `1`（T53） | `4`（T55-14 至 T55-17） | `5` |
| 合计 | `3` | `17` | `20` |

与目录条目总数复算：`8 + 7 + 5 = 20`，且 `3 + 17 = 20`，三处一致。

条目清单（Provider ID，供逐条对账）：

| # | Provider ID | 阶段/任务 | 本地优先 |
| --- | --- | --- | --- |
| 1 | `mactool.provider.ocr.apple-vision` | 首批 T51 | 是 |
| 2 | `mactool.provider.translation.apple` | 首批 T52 | 是 |
| 3 | `mactool.provider.upload.amazon-s3` | 首批 T53 | 否 |
| 4 | `mactool.provider.ocr.baidu` | 扩展 T55-01 | 否 |
| 5 | `mactool.provider.ocr.tencent` | 扩展 T55-02 | 否 |
| 6 | `mactool.provider.ocr.google-vision` | 扩展 T55-03 | 否 |
| 7 | `mactool.provider.ocr.azure-vision` | 扩展 T55-04 | 否 |
| 8 | `mactool.provider.ocr.ocrspace` | 扩展 T55-05 | 否 |
| 9 | `mactool.provider.ocr.openai-compatible` | 扩展 T55-06 | 否 |
| 10 | `mactool.provider.ocr.ollama` | 扩展 T55-07 | 是 |
| 11 | `mactool.provider.translation.deepl` | 扩展 T55-08 | 否 |
| 12 | `mactool.provider.translation.deeplx` | 扩展 T55-09 | 否 |
| 13 | `mactool.provider.translation.openai` | 扩展 T55-10 | 否 |
| 14 | `mactool.provider.translation.deepseek` | 扩展 T55-11 | 否 |
| 15 | `mactool.provider.translation.claude` | 扩展 T55-12 | 否 |
| 16 | `mactool.provider.translation.custom` | 扩展 T55-13 | 否 |
| 17 | `mactool.provider.upload.aliyun-oss` | 扩展 T55-14 | 否 |
| 18 | `mactool.provider.upload.tencent-cos` | 扩展 T55-15 | 否 |
| 19 | `mactool.provider.upload.qiniu-kodo` | 扩展 T55-16 | 否 |
| 20 | `mactool.provider.upload.cloudflare-r2` | 扩展 T55-17 | 否 |

全部条目的测试夹具只含假端点占位（`.invalid` 或 localhost）与假账户配置提示，不含真实凭据（出处同上，`TestAccountFixtureGuide` 的校验）。

## 5 模块依赖图（逐边）

依赖声明出处为 `project.yml` 各目标段；全图单向无环，箭头为「依赖于」：

| 目标 | 依赖目标（逐边） | 出处 |
| --- | --- | --- |
| `CoreTypes` | （无） | `project.yml` |
| `ServiceContracts` | `CoreTypes` | `project.yml` |
| `PluginSDK` | `ServiceContracts`、`CoreTypes` | `project.yml` |
| `PluginKernel` | `PluginSDK` | `project.yml` |
| `PluginUI` | `PluginSDK` | `project.yml` |
| `PlatformServices` | `PluginSDK` | `project.yml` |
| `ExtensionTransport` | `PluginSDK` | `project.yml` |
| `MacTool`（应用） | `PluginKernel`、`PluginSDK`、`PlatformServices`、`ExtensionTransport`、`CoreTypes`、`ServiceContracts`、`PluginUI` | `project.yml` |
| `MacToolDevHost` | `PlatformServices`、`PluginKernel`、`PluginSDK`、`CoreTypes`、`ServiceContracts` | `project.yml` |
| `MacToolPluginTool` | `PluginKernel`、`PluginSDK`、`CoreTypes`、`ServiceContracts`、`PlatformServices`、`ExtensionTransport` | `project.yml` |
| `MacToolPlatformTests` | `CoreTypes`、`ServiceContracts`、`PluginSDK`、`PluginKernel`、`PluginUI`、`PlatformServices`、`ExtensionTransport` | `project.yml` |
| `MacToolPluginToolTests` | `CoreTypes`、`ServiceContracts`、`PluginSDK`、`PluginKernel`、`PlatformServices`、`ExtensionTransport` | `project.yml` |
| `MacToolCoreTests` | `MacTool` | `project.yml` |
| `MacToolUITests` | `MacTool` | `project.yml` |

平台模块注释口径（`project.yml` 插件平台段注记）：`CoreTypes ← ServiceContracts ← PluginSDK ← {PluginKernel, PluginUI, PlatformServices, ExtensionTransport}`；SDK 链不使用 AppKit/SwiftUI，`PluginUI` 允许 AppKit/SwiftUI，`PlatformServices` 允许 AppKit 作系统适配（均同出处注记）。

## 6 平台与语言基线

| 项目 | 值 | 源码出处 |
| --- | --- | --- |
| 部署目标（options） | macOS `14.0` | `project.yml` 的 `deploymentTarget` |
| 部署目标（构建设置） | `MACOSX_DEPLOYMENT_TARGET` 为 `14.0`，且应用 `LSMinimumSystemVersion` 引其值 | `project.yml` |
| Swift 语言版本 | 设置字符串 `"5"` | `project.yml` 的 `SWIFT_VERSION` |
| Swift 模板清单的平台最低版本 | `14.0`（`platform.minimumVersion`，仅 Swift 模板清单含此字段） | `MacToolPluginTool/PackageToolTemplates.swift` |
| 宿主默认架构标识 | `macos-arm64`（arm64 进程）、`macos-x86_64`（x86_64 进程）、其余 `macos-unknown` | `MacToolPluginTool/PackageToolCore.swift` 的默认架构映射 |

## 7 工具子命令与退出码总表

分发面出处：参数解析与用法文本在 `MacToolPluginTool/PackageToolCore.swift`，子命令枚举在 `MacToolPluginTool/PackageToolTypes.swift`，主入口退出逻辑在 `MacToolPluginTool/MacToolPluginToolMain.swift`。统一口径：成功摘要写标准输出并以 `0` 退出；结构化错误写标准错误（`error: [<类别>] ...`）并以 `1` 退出；未预期错误以固定类别文案退出 `1`，不回显底层描述。`ComplianceReport.exitCode` 的属性口径同为全通过 `0`、任一失败 `1`（出处 `MacToolPluginTool/ComplianceRunner.swift`），CLI 层经抛错收敛为同一退出码。

| 子命令 | 语法 | 成功退出 `0` 口径 | 失败退出 `1` 主要类别 |
| --- | --- | --- | --- |
| 帮助 | `--help`、`help`、`-h`（亦可用于 `validate`/`verify`/`dev`/`test` 的单独帮助参数） | 输出用法文本 | 帮助带额外参数时报参数错误 |
| 新建 | `new <outDir> --template swift\|declarative`（亦支持 `--template=` 形式） | `new: ok template=... files=...` | `argumentError`、`destinationNotEmpty`、`ioFailed` |
| 校验 | `validate <dir>` | `validate: ok <ID>@<版本> execution=... entries=...` | `directoryNotFound`、`notDirectory`、`missingManifest`、`invalidManifest`、`invalidPath`、`missingEntrypoint`、`argumentError` |
| 打包 | `package <srcDir> <outDir> [--arch <a>]`（亦支持 `--arch=` 形式，单值） | `package: ok ... arch=... files=... signature=...` | 同校验类别，另加 `destinationNotEmpty`、输出为源自身/祖先的 `argumentError` |
| 核验 | `verify <dir>` | `verify: ok ... files=... signature=...` | `integrityMissing`、`integrityInvalid`、`verificationFailed`、清单类错误 |
| 开发重载 | `dev <dir>` | 信号（`SIGINT`/`SIGTERM`）停会话后以 `0` 退出 | 启动/校验失败：清单类或带内嵌类别的 `ioFailed` |
| 合规测试 | `test [--mode native\|external\|all]`（缺省 `all`，亦支持 `--mode=` 形式） | 五场景全通过且（双模时）一致，退出 `0` | 任一失败/不一致，类别 `verificationFailed` |
| 合规夹具（隐藏） | `compliance-fixture`（无参数，不在帮助文本） | 进程标准输入结束（EOF）后干净以 `0` 退出 | 描述符不可用时固定文案退出 `1`；仅供测试子进程装配，不供开发者直接调用 |

结构化错误类别全集（十三类，`category` 与报错首段逐字对应，出处 `MacToolPluginTool/PackageToolTypes.swift`）：`argumentError`、`unknownCommand`、`directoryNotFound`、`notDirectory`、`missingManifest`、`invalidManifest`、`invalidPath`、`missingEntrypoint`、`destinationNotEmpty`、`integrityMissing`、`integrityInvalid`、`verificationFailed`、`ioFailed`。除上表主入口的 `0`/`1` 外，工具分发面没有其他退出码。

## 8 模板与验证模式对照

| 项 | 口径 | 源码出处 |
| --- | --- | --- |
| Swift 模板文件 | `manifest.json`、`plugin.lock`、`README.md`、`Sources/ExamplePlugin.swift` | `MacToolPluginTool/PackageToolTemplates.swift` |
| 声明式模板文件 | `manifest.json`、`plugin.lock`、`README.md`、`workflows/main.json` | 同上 |
| 模板 JSON 序列化 | 排序键、美化打印、末尾换行 | 同上 `encodeJSON` |
| 默认签名闭包 | 恒返回未签名（`nil`） | `MacToolPluginTool/PackageToolCore.swift` 的默认装配 |
| 默认验签器 | 恒拒绝，原因「未配置签名验证器」 | `MacToolPluginTool/PackageToolTypes.swift` 的 `UnconfiguredPackageSignatureVerifier` |
| 验证模式选择 | 包内无签名走开发模式，有签名走发布模式（CLI 无模式参数） | `MacToolPluginTool/PackageToolCore.swift` 的 `verifyPackage` |
| 开发模式未签名状态 | `unsignedDevelopment`，展示名「开发模式未签名」 | `MacTool/PluginKernel/Packages/PackageIntegrityTypes.swift` |
| 发布模式签名缺失 | 拒绝，原因 `signatureMissing` | `MacTool/PluginKernel/Packages/PackageIntegrityVerifier.swift` |
| 原生重建默认实现 | 恒拒绝，类别 `unconfigured` | `MacToolPluginTool/DevSessionProduction.swift` |
| 开发日志保留容量 | 默认 `200` 条（有界环形、写入脱敏） | `MacToolPluginTool/DevSessionTypes.swift` 的 `DevLogStore.defaultCapacity` |

## 9 漂移核查清单

任一常量变更时，须在同一次变更内同步核对本矩阵的对应行、指南第 10 节的锁定表，以及 `docs/examples/` 的 `manifest.json`、`workflows/main.json`、`plugin.lock` 三文件；只改代码不改文档、或只改文档不改代码，都视为漂移。清单式核对：协议主版本变 → `hostAPI` 上下界与 `plugin.lock` 两处随之变；清单/工作流版本变 → 模板生成字段、锁定文件与示例包同步变；契约版本或方法变 → 第 3 节与提供方范围同步变；提供方增删 → 第 4 节逐类计数、合计与条目清单同步重算（三处合计须一致）；模块增删边 → 第 5 节逐边表同步；部署目标或 Swift 设置变 → 第 1、6 节同步；子命令增删或退出语义变 → 第 7 节总表同步。
