# MacTool 发布就绪报告（T60）

> 对应任务：[插件平台开发任务拆解](plugin-implementation-tasks.md) T60「完成发布检查与文档同步」
> 执行分支：`codex/plugin-platform-development`（未切换、未提交、未推送）
> 本波次约束：单任务文档与检查脚本；未运行 `xcodegen generate` 或 `xcodebuild`，完整构建与全量测试由父终端 `t3v` 执行。本报告不宣称已发布：生产签名、公证与真实发布渠道均不在本机执行范围内，相关项如实记为待办（见第 3 节）。
> 2026-12-11 复核：下表 L6、L7、L9、L10 已关闭（凭据清除已真实实现、工作流输出通道已通、CI 已含工具测试、HEAD 已至 v2.0.6 并发布）；L1 代码通道已落地（Ed25519 真实签名/验签，待配置密钥）；第 1、2 节为 v1.1.1 时点实跑记录，仅作历史证据，不代表当前工作树状态。

## 1 发布检查实跑记录（本波次实际执行）

以下五项为本波次实际运行的只读检查，逐项记录命令、退出码与关键输出行。`Scripts/release-readiness.sh` 已先通读确认：仅调用版本校验并以 `gh secret list` 读取 production 环境的密钥**名称**（不读值），无构建、签名或上传副作用，故按只读检查执行。

| # | 命令 | 退出码 | 关键输出行 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | `bash -n make-dmg.sh Scripts/*.sh` | `0` | （无输出，语法检查通过） | 通过 |
| 2 | `./Scripts/test-verify-release-version.sh` | `0` | `PASS` 共 9 项（无 tag 本地构建、预发布 tag 接受、App 版本匹配/不匹配、稳定 tag 接受、beta tag 拒绝、非 semver tag 忽略、两段版本拒绝）；末行 `All version verification checks passed` | 通过 |
| 3 | `./Scripts/verify-release-version.sh` | `0` | `版本校验通过：tag v1.1.1 == project.yml MARKETING_VERSION 1.1.1` | 通过 |
| 4 | `./make-dmg.sh --ad-hoc --dry-run` | `0` | `版本校验通过：tag v1.1.1 == project.yml MARKETING_VERSION 1.1.1`；`dry-run：发布前校验通过，未执行打包。` | 通过（仅预检，未打包、未签名） |
| 5 | `./Scripts/release-readiness.sh` | `1` | `缺少：MACTOOL_CERTIFICATE_B64`、`缺少：MACTOOL_CERTIFICATE_PASSWORD`、`缺少：MACTOOL_NOTARY_KEY_B64`、`缺少：MACTOOL_NOTARY_KEY_ID`、`缺少：MACTOOL_NOTARY_ISSUER`；`正式发布尚不可用：请在仓库 Settings → Environments → production 中配置以上 5 项。` | 未通过（预期内诚实结论：`Martinsuper/MacTool` 的 `production` 环境 5 项生产密钥名称均未配置；免证书版不需要这些配置） |

失败项处置：第 5 项为生产凭据缺失，属配置侧问题，本波次只登记不擅自配置（亦无权在本机注入真实凭据）；接入点见第 3 节 L2。其余四项无失败项，无需定位不一致处。

## 2 发布检查清单总表

| 检查项 | 结论 | 证据来源（可复核出处） |
| --- | --- | --- |
| 应用版本与构建号 | `MARKETING_VERSION` 为 `1.1.1`、`CURRENT_PROJECT_VERSION` 为 `10` | `project.yml` 第 15–16 行（单一事实源） |
| 版本与 tag 口径 | HEAD 提交 `aa64925` 位于 tag `v1.1.1` 上，tag 与 `MARKETING_VERSION` 逐字一致；本波次实跑第 3、4 项均输出该一致结论 | `git tag --points-at HEAD` → `v1.1.1`；`Scripts/verify-release-version.sh` 实跑输出（第 1 节） |
| 当前工作树与 tag 的关系 | **未发布口径**：插件平台代码为当前分支未提交工作树内容（相对 HEAD 大量未提交/未跟踪文件），tag `v1.1.1` 指向提交 `aa64925` 而非当前工作树；正式发布须先由父终端决定提交与打标，本波次禁提交故只登记（见 L10） | `git status`（本波次执行时点）；`git log` HEAD 为 `aa64925 chore(release): prepare MacTool v1.1.1` |
| DMG 干跑 | `--ad-hoc --dry-run` 预检通过（版本校验 + 发布前校验），未执行打包 | 第 1 节第 4 项实跑输出；`make-dmg.sh` 第 54–57 行 dry-run 分支仅校验后退出 |
| DMG 正式打包门槛 | 正式打包要求 Release 通用二进制同时含 `arm64` 与 `x86_64`，缺少任一架构直接失败；该校验在打包脚本内强制，本波次未执行正式打包 | `make-dmg.sh` 第 62–68 行 |
| 应用签名现状 | 开发/免证书路径：默认临时（ad-hoc）签名，不经公证；Debug 关闭 Hardened Runtime，Release 开启 | `project.yml` 第 18 行（Debug 关）、第 24–28 行（Release 开）；`make-dmg.sh` 第 50–52 行（非 production 时签名身份恒为 `-`）；[README](../README.md)「安装与升级」节 |
| 生产签名/公证密钥 | **未配置**：5 项 production 密钥名称全部缺失，正式发布通道当前不可用 | 第 1 节第 5 项实跑（退出码 `1`）；密钥名称清单同 [README](../README.md)「打包与发布」节与 `Scripts/release-readiness.sh` 第 12 行 |
| 插件包签名现状 | 默认未签名包（开发模式），真实发布者签名生成与验签为待接入面，绝不冒充已签名 | [插件开发者指南](plugin-developer-guide.md) 第 1、6、7 节；代码出处见 L1 |
| CPU 架构声明 | 分发包声明同时含 Apple Silicon 与 Intel；本机运行证据为 arm64（父终端在 Apple M4 上执行全量测试，见第 4 节口径），x86_64 运行时证据本波次无、通用二进制打包由脚本与发布工作流的 `ARCHS="arm64 x86_64"` 配置强制但未在本波次执行 | [README](../README.md) 第 7 行架构声明；`make-dmg.sh` 第 63–68 行；`.github/workflows/release.yml` 第 64–67 行；arm64 证据来源为 [性能与资源预算基线](performance-budget.md) 第 4 节（父终端 `t3v` 实测环境） |
| CI 门禁构成 | `check` 工作流依次执行：SwiftLint `--strict` + SwiftFormat `--lint`（固定版本 0.65.1 / 0.64.7）→ 发布脚本语法与版本校验自测 + DMG 干跑 → 核心测试 `MacToolCoreTests` → 模块边界 `--self-test` → 插件平台独立测试 `MacToolPlatformTests`；工具测试目标 `MacToolPluginToolTests` 不在该工作流内（见 L9） | `.github/workflows/check.yml` 第 12–14 行（版本固定）、第 36–45 行（lint 与发布脚本）、第 46–55 行（核心测试）、第 58–61 行（边界）、第 64–70 行（平台测试）；标签发布工作流见 `.github/workflows/release.yml` |
| 部署目标与语言基线 | macOS `14.0`；Swift 语言模式设置字符串 `"5"` | `project.yml` 第 4–5、11–12 行；同 [兼容矩阵](compatibility-matrix.md) 第 1、6 节 |
| 最近全量验证口径 | 平台测试 `MacToolPlatformTests` 1046/1046、工具测试 `MacToolPluginToolTests` 42/42、核心测试 `MacToolCoreTests` 175/175（父终端运行结论；本波次静态函数计数复核同为 1046 / 18+15+9=42 / 175，见第 5 节） | [任务分派记录](plugin-task-dispatch.md) Wave H3/H4 行；完整构建与测试未在本波次执行 |

## 3 已知限制总表（各波次诚实边界汇总）

每条注明影响与后续接入点；「状态」统一为未完成/待接入，不得以离线夹具或假后端结果冒充通过。

| 编号 | 限制 | 当前口径与证据 | 影响 | 后续接入点 |
| --- | --- | --- | --- | --- |
| L1 | 插件包真实签名生成与验签 | **实现已落地（2026-12-11），密钥待配置**：Ed25519 签名/验签由 `PluginKernel/Packages/PackageSigning.swift` 真实实现（`PackageSigning.signer/verifier`）；打包工具经环境变量 `MACTOOL_PLUGIN_SIGNING_KEY_HEX` 注入私钥签名、`MACTOOL_PLUGIN_PUBLIC_KEY_HEX` 注入验签器；宿主在 Info.plist 注入 `MacToolPluginPublicKey`（构建设置 `MACTOOL_PLUGIN_PUBLIC_KEY_HEX`）后自动切换 release 强制验签，未注入保持 development。密钥对生成：`Scripts/generate-plugin-signing-key.swift`；发布流水线已透传可选 secrets | 代码通道已通：配置两项 secret 后打包即签名、宿主强制验签；未配置时维持现状（未签名 + 开发模式诊断），不冒充已签名。`PackageToolCommandTests.testEd25519SignedPackageVerifiesAndTamperFails` 覆盖往返/错钥/篡改 | 在仓库 production 环境配置 `MACTOOL_PLUGIN_SIGNING_KEY_HEX` 与 `MACTOOL_PLUGIN_PUBLIC_KEY_HEX`（用生成脚本一次性生成） |
| L2 | 生产 App 签名与公证凭据 | `production` 环境 5 项密钥名称全部缺失（第 1 节实测退出码 `1`） | 只能走免证书（ad-hoc、未公证）分发；Developer ID + 公证路径当前不可用 | 在仓库 `Settings → Environments → production` 配置 5 项密钥后，经 `.github/workflows/release.yml` 的 `developer-id` 路径或 `./make-dmg.sh --production` 执行（见 README「打包与发布」节） |
| L3 | 真实服务账户验收（20 项 Provider） | 目录与测试只含假端点（`.invalid`/localhost）、假账户与假传输；真实调用一律经注入缝隙，测试默认假后端 | 17 项扩展 Provider 与首批 3 项的线上兼容性、真实凭据形态均未证 | 逐 Provider 以测试账户执行真实验收（任务 T55 验收范围）；夹具口径见 `ProviderCatalog.swift` 的 `TestAccountFixtureGuide` 与兼容矩阵第 4 节 |
| L4 | TCC 与真实系统人工验收 | 屏幕录制、输入监控、真实热键注册、真实菜单点击与窗口呈现、真实应用激活六项均未在本机执行 | 模拟权限通过只证明降级逻辑，真实授权流程、真实采集与真实事件改写未证 | 隔离测试账户人工走查（[业务回归报告](business-regression-report.md) 第 4 节逐项步骤） |
| L5 | 原生插件重建装配（`dev` 工具） | CLI 默认原生重建器恒拒绝，类别 `unconfigured` | `dev` 对 `inProcess` 形态在当前 CLI 装配下必失败，工具明确拒绝不冒充已重建宿主 | 宿主侧装配真实重建（构建并重启开发宿主）后经协议注入 `DevNativeRebuilding` 实现（替换 `MacToolPluginTool/DevSessionProduction.swift` 的未配置实现）；指南第 9 节 |
| L6 | 生产插件凭据清除设施 | **已关闭（2026-12-11 复核）**：`ManagementPageHandler.swift` 的 `ManagementPageCredentialPurge` 已改为真实实现，调用 `KeychainPluginCredentialVault().purgeCredentials(for:)` 清除钥匙串凭据；设置清除同样为真实实现 | 已解除：管理页「清除数据并卸载」在生产环境可真实清除凭据 | 无 |
| L7 | 生产命令执行面与工作流输出通道 | **已关闭（2026-12-11 复核）**：生产激活器已实现带结果的 `executeCommand(pluginID:commandID:input:options:)`（原生/进程经命令路由、声明式经工作流执行器），`HostWorkflowNodeExecutor` 直接返回其 JSONValue 输出；已有真实输出测试（`ProductionPluginPlatformTests.testWorkflowNodeForwardsParamsAndReturnsRealOutput` 等）。旧注释与本行原口径已同步修正 | 已解除：声明式工作流可端到端返回真实输出。剩余仅协议缺省实现对未重写激活器的兼容拒绝（生产装配不受影响） | 无 |
| L8 | 空闲 CPU / RSS 数值阈值 | 未采样：以计数归零（任务/租约/流/存储全零）为通过门槛，CPU/RSS 无数值结论 | 不得宣称任何 CPU 或常驻内存数值达标 | 父终端以系统工具采样后回填定标（[性能与资源预算基线](performance-budget.md) B11 与第 4、5 节） |
| L9 | CI 未覆盖工具测试目标 | **已关闭（2026-12-11 复核）**：`check.yml` 已增设 `MacToolPluginTool` scheme 的 `MacToolPluginToolTests` 测试步骤；同批另增插件 Target 同构校验（`Scripts/check-plugin-target-parity.py`）与 x86_64 编译切片验证 | 已解除：工具回归进入 CI 门禁 | 无 |
| L10 | 当前工作树未提交、未打标 | **已关闭（2026-12-11 复核）**：HEAD 为 `748a331`（v2.0.6，Build 17），插件平台代码已随 2.0.x 系列发布；当前工作树另有一批设置页统一化改动未提交，发布前仍须先提交并打标 | 历史项已解除；未提交改动不得宣称已随 v2.0.6 发布 | 提交在途改动后按版本流程打标 |
| L11 | 设计文档早期示例已被实际行为 supersede | [开发与测试规范](plugin-development.md) 第 9 节仍为设计期命令写法（如 `--template process-swift`、`test . --suite …`、单文件包名），其开篇与 SDK 协议开篇仍为目标规范口径；[架构设计](architecture.md) 为 `aa64925` 基线快照（目标三 Target、无插件机制口径） | 只读设计文档会误判当前工具面与工程形态 | 以[插件开发者指南](plugin-developer-guide.md)（实际命令面）、[兼容矩阵](compatibility-matrix.md)（常量）与代码为准；设计文档口径本波次按约束不改写，后续修订轮次再同步 |
| L12 | 外部包 x86_64 入口未真实执行 | 验收夹具中 `macos-x86_64` 入口为占位字节，本机 arm64 宿主仅真实执行 arm64 入口（全部声明入口仍须通过完整性登记核验） | Intel 上的真实进程握手/执行证据缺失 | 在 Intel 机器或 CI 通用构建后执行对应入口（[端到端验收报告](plugin-acceptance-report.md)「已知覆盖限制」节） |
| L13 | Swift 模板仅为入口桩 | 模板只含模块名/入口符号两常量与入口函数，不含业务 `PluginModule`/`CommandHandler` | 用模板验证通过不等于插件可运行，真实原生插件须按 SDK 实现并与宿主共同构建 | 开发者按 SDK 补齐实现（指南第 3.1 节诚实边界） |
| L14 | JSON Schema 子集交叉校验未实现项 | `enum`/`const` 与声明 `type` 的一致性交叉校验未实现（2020-12 不强制） | 个别不一致的 schema 可能在解码层才暴露 | 如需在 T05 夹具阶段补交叉校验（T03 报告登记项） |

## 4 文档同步审计登记

审计范围：[兼容矩阵](compatibility-matrix.md) 与[插件开发者指南](plugin-developer-guide.md) 的全部常量（协议/清单/工作流版本、hostAPI 派生、契约版本、提供方计数、模块依赖边、部署目标、Swift 版本、工具子命令与退出码、测试计数口径）、[任务分派记录](plugin-task-dispatch.md) 波次计数、[README](../README.md) 版本/功能/链接。代码单一事实源为 `project.yml` 与各常量定义文件。结论：兼容矩阵与指南常量逐项核对**无漂移**（提供方 `3+17=20`、本地优先 3 项、13 类结构化错误、默认架构映射、模板文件清单与 `plugin.lock` 四行生成、契约额度、依赖逐边均与代码一致，`docs/examples/` 三文件与锁定常量一致）；以下为发现的漂移与处置。

| 编号 | 位置 | 类型 | 处置（原值 → 新值 → 出处） |
| --- | --- | --- | --- |
| D1 | `docs/plugin-task-dispatch.md` 头部「当前批次」行 | 漂移（已修正） | 原：`当前批次：T01–T07；按依赖逐项启动，每个任务使用独立 helper` → 新：`当前批次：H5（T60 发布检查与文档同步，执行中）；T01–T59 已全部验收，各批次状态与计数见下文记录` → 出处：同文档第八批次表（T56–T59 已完成、T60 执行中）与第 5 节计数口径 |
| D2 | `README.md`「打包与发布」节 | 同步增补（已修正） | 在 `release-readiness.sh` 只读检查句后增补指向本报告的链接句：`发布检查清单、已知限制与最终任务索引见 [发布就绪报告](docs/release-readiness.md)。` → 出处：本报告即该节发布检查结论的完整记录 |
| D3 | `docs/performance-budget.md` 第 4 节「失败/抖动记录」行平台套件 `1039/1039` | 历史口径（登记不改） | 该数为 H3 首轮全量验证（新增预算 7 例之前）的记录，与同节最终结论 1046/1046 及分派记录 H3 行不矛盾，属时点记录，本波次不回改 |
| D4 | `docs/plugin-acceptance-report.md`、`docs/business-regression-report.md` 结果口径「待父终端完整构建运行确认」 | 历史口径（登记不改） | 父终端运行通过结论已记录于分派文档 Wave H1（1032/1032）、H2（1039/1039）行；两报告为各波次交付时点文档，不回溯改写，以分派记录为最新运行结论出处 |
| D5 | `docs/architecture.md`（基线 `aa64925` 快照：三 Target、无插件机制）、`docs/plugin-development.md` 第 9 节设计期命令、`docs/plugin-sdk-protocol.md` 目标规范开篇 | 设计口径（登记不改） | 按本波次硬约束禁止改动设计口径与既有结论（见 L11），实际行为以指南与兼容矩阵为准 |
| D6 | `.github/workflows/check.yml` 未包含工具测试目标 | 配置侧登记（不擅改） | 见 L9 |

README 其余核对结论：第 7 行 macOS 14 与架构声明、SwiftLint 0.65.1 / SwiftFormat 0.64.7 固定版本（与 `check.yml` 第 13–14 行一致）、打包与 tag 校验描述（与 `make-dmg.sh`、`release.yml` 一致）均无漂移；全仓相对链接在本波次以脚本枚举核查无失效链接。

## 5 测试计数口径复核

- 最近全量验证（父终端 `t3v` 运行结论，分派记录 Wave H3/H4）：`MacToolPlatformTests` 1046/1046、`MacToolPluginToolTests` 42/42、`MacToolCoreTests` 175/175。
- 本波次静态复核（只读计数测试函数，不运行构建）：`MacToolCoreTests/Platform` 排除三工具测试文件后测试函数数为 1046；三工具测试文件分别为 18、15、9 例，合计 42；`MacToolCoreTests` 非 Platform 部分为 175。三项与父终端运行计数逐一相等，佐证调度文档计数口径无漂移（静态计数仅为佐证，运行通过结论以父终端为准）。
- 分派文档各波次计数自 T01 起单调递增（314 → 407 → 478 → 520 → 546 → 567 → 603 → 642 → 680 → 695 → 726 → 736 → 747 → 783 → 798 → 822 → 859 → 905 → 923 → 940 → 958 → 1001 → 1014 → 1025 → 1032 → 1039 → 1046），工具计数 18 → 33 → 42，核心计数恒 175，内部一致。

## 6 最终任务记录索引（T01–T60）

状态与分派文档一致：T01–T59 已完成（各有独立报告 `oc-t*-report.md`，共 64 份含 T27 六子任务各一份）；T60 本报告交付完成、待父终端 `t3v` 验收后由其更新调度状态。轮次出处为[任务分派记录](plugin-task-dispatch.md)。

| ID | 任务 | 状态 | 执行者 / 报告 |
| --- | --- | --- | --- |
| T01 | 模块与构建边界 | 已完成 | `oc-t01-a8bfaa21` |
| T02 | 基础类型与版本 | 已完成 | `oc-t02-8bd86800` |
| T03 | JSON 与 Schema | 已完成 | `oc-t03-97af3e2d` |
| T04 | 清单与 workflow 校验 | 已完成 | `oc-t04-e0a27f31` |
| T05 | 协议 DTO 与向量 | 已完成 | `oc-t05-186e0788` |
| T06 | 公开 SDK | 已完成 | `oc-t06-4f7477e5` |
| T07 | TestKit | 已完成 | `oc-t07-84fb426e` |
| T08 | 描述目录与注册事务 | 已完成 | `oc-t08-1e7cda5c` |
| T09 | 作用域与统一资源回收 | 已完成 | `oc-t09-62071053` |
| T10 | 插件生命周期状态机 | 已完成 | `oc-t10-life01` |
| T11 | 操作与终态协调器 | 已完成 | `oc-t11-oper01` |
| T12 | 命令路由与原生执行器 | 已完成 | `oc-t12-exec01` |
| T13 | 插件设置存储 | 已完成 | `oc-t13-a3d15dd1` |
| T14 | 依赖解析与服务注册表 | 已完成 | `oc-t14-serv01` |
| T15 | 文本整理共享业务与原生示例 | 已完成 | `oc-t15-text01` |
| T16 | 帧解析与串行编码 | 已完成 | `oc-t16-fram01` |
| T17 | 双向 RPC 与控制调度 | 已完成 | `oc-t17-rpc001` |
| T18 | 进程管理与握手 | 已完成 | `oc-t18-proc01` |
| T19 | Swift 外部插件入口 | 已完成 | `oc-t19-entry1` |
| T20 | 外部执行器与内核桥接 | 已完成 | `oc-t20-brid01` |
| T21 | 文本整理外部示例 | 已完成 | `oc-t21-ext001` |
| T22 | 流式通道与背压 | 已完成 | `oc-t22-strm01` |
| T23 | 资源对象与租约 | 已完成 | `oc-t23-res001` |
| T24 | 分块资源通信 | 已完成 | `oc-t24-chnk01` |
| T25 | 能力授权与代理路由 | 已完成 | `oc-t25-cap001` |
| T26 | 文件网络与凭据能力 | 已完成 | `oc-t26-file01` |
| T27 | 原生监听与系统能力（含 T27-01～06 六子任务，均已完成） | 已完成 | `oc-t27-adapt01`、`oc-t2702-hot01`、`oc-t2703-tap01`、`oc-t2704-scr01`、`oc-t2705-appl01`、`oc-t2706-clip01` |
| T28 | 诊断与健康治理 | 已完成 | `oc-t28-diag01` |
| T29 | OCR/翻译/上传契约与名单 | 已完成 | `oc-t29-cntr01` |
| T30 | 包完整性与发布者验证 | 已完成 | `oc-t30-pkg001` |
| T31 | 插件管理数据持久化 | 已完成 | `oc-t31-mgmt01` |
| T32 | 安装与首次激活事务 | 已完成 | `oc-t32-inst01` |
| T33 | 更新与数据恢复事务 | 已完成 | `oc-t33-upd001` |
| T34 | 卸载与数据保留 | 已完成 | `oc-t34-unin01` |
| T35 | 独立开发宿主与 profile | 已完成 | `oc-t35-devhost` |
| T36 | 创建校验与打包工具 | 已完成 | `oc-t36-pkgtool` |
| T37 | 开发调试与重载工具 | 已完成 | `oc-t37-dev001` |
| T38 | 合规测试运行器 | 已完成 | `oc-t38-runner01` |
| T39 | 宿主组装与应用生命周期 | 已完成 | `oc-t39-host01` |
| T40 | 动态菜单快捷键与命令入口 | 已完成 | `oc-t40-menu01` |
| T41 | 设置与声明式工具界面 | 已完成 | `oc-t41-decl01` |
| T42 | 插件管理页面 | 已完成 | `oc-t42-mgmtpg01` |
| T43 | 声明式工作流执行器 | 已完成 | `oc-t43-workflow01` |
| T44 | 启动器插件接入 | 已完成 | `oc-t44-launch01` |
| T45 | 输入增强插件接入 | 已完成 | `oc-t45-input01` |
| T46 | 剪贴板领域与存储接口 | 已完成 | `oc-t46-clipdom01` |
| T47 | 剪贴板界面与命令接入 | 已完成 | `oc-t47-clippanel01` |
| T48 | 截图采集与会话边界 | 已完成 | `oc-t48-shot001` |
| T49 | 截图编辑与图像导入接口（含 T49-01～04 四子任务，随父任务一并验收） | 已完成 | `oc-t49-editor01` |
| T50 | 长截图钉图与 Finder 工具接入 | 已完成 | `oc-t50-longshot01` |
| T51 | 首个 OCR Provider | 已完成 | `oc-t51-ocr01` |
| T52 | 首个翻译 Provider | 已完成 | `oc-t52-trans01` |
| T53 | 首个上传 Provider 与协调器 | 已完成 | `oc-t53-upload01` |
| T54 | 全部截图服务入口接通 | 已完成 | `oc-t54-entrances01` |
| T55 | Provider 名单补齐（目录扩至 20 项：首批 3 + 扩展 17，真实账户验收待凭据就绪见 L3） | 已完成 | `oc-t55-directory01` |
| T56 | 包与宿主端到端验收 | 已完成 | `oc-t56-e2e01` |
| T57 | 四类业务插件回归 | 已完成 | `oc-t57-regression01` |
| T58 | 性能与资源预算验收 | 已完成 | `oc-t58-perfbudget01` |
| T59 | 开发者交付包 | 已完成 | `oc-t59-delivery01` |
| T60 | 发布检查与文档同步 | 本波次交付完成，待父终端验收 | `oc-t60-release01`（`t9g`），本报告 |

里程碑口径：G1（原生示例闭环）、G2（外部示例闭环）、G3（可安装可开发）、G4（产品功能就绪）已按分派记录达成；G5（平台发布就绪）以本报告与父终端最终验收为准，其中真实签名、真实账户与 TCC 人工验收仍为第 3 节登记的待办，不在本机声明通过。
