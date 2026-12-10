# MacTool 插件包与宿主端到端验收报告（T56）

> 对应任务：[插件平台开发任务拆解](plugin-implementation-tasks.md) T56「完成包与宿主的端到端验收」
> 验收用例：`MacToolCoreTests/Platform/PluginPackageEndToEndAcceptanceTests.swift`（7 个测试方法）
> 验收日期：2026-12-10（本机静态验收；完整构建与测试运行由父终端执行）

## 1 验收范围与诚实口径

本报告记录 T56 的自动验收用例覆盖面与证据所在。执行约束如下，全程遵守：

- 本波次未运行 `xcodegen generate` 或 `xcodebuild`（父终端统一执行完整构建与测试）；新测试文件仅以只读 `swiftc -parse` 做语法自检，结论为解析通过。用例的运行时通过结论以父终端构建执行结果为准，本报告不预先宣称运行通过。
- 打包动作以核心 API 等价面执行（`DirectoryPackageFileSystemBackend` 枚举 + `PackageFileEntry` 摘要 + `PackageIntegrityManifest.canonicalSignedBytes` 假签名 + `integrity.json` 写出，格式与 `MacToolPluginTool/PackageToolIntegrityJSON.swift` 同口径）。原因：`MacToolPlatformTests` 目标不直编 `MacToolPluginTool` 源码（`project.yml` 中由独立的 `MacToolPluginToolTests` 目标承载），且本波次禁止修改 `project.yml`，故不以进程方式调用打包工具，而是调用其核心等价面；等价面与 T36 工具内部实现共用同一枚举/摘要/编码口径。
- 签名均为确定性假签名（`fake-ed25519` 夹具：签名等于「`valid-signature:` + 被签名字节 SHA-256」），不实现也不冒充真实发布者密码学签名。
- 子进程仅沿 T21 既有夹具先例：测试期以 SPM 源码编译的真实独立可执行文件，经既有 `TextToolsExternalProcessBuilder` / 会话适配器直启（不经 shell）、结束回收；测试代码未另造进程通道。
- 全部写入只落 `TemporaryPluginStorage` 临时根（独立命名空间 + UUID 子目录）；另设控制存储代表生产命名空间，全程断言零写入（注入基目录对比）。未访问真实用户目录。
- 期限与同步全部走 TestKit `VirtualClock` / `TaskBarrier`，无真实 `Task.sleep`（文件内仅注释提及该禁令）。

## 2 链路验收表

结果口径统一为「用例已就绪，待父终端完整构建运行确认」；逐行列明测试方法与关键断言证据。测试文件后文简称为「验收用例」。

| 链路 | 验收点 | 对应测试方法 | 结果口径 | 证据所在（关键断言） |
| --- | --- | --- | --- | --- |
| 打包 | 以文本整理示例包为源（`manifest.json` + 双架构入口 + 资源文件），经完整性清单构建产出包目录 | `testPackagingMatchesEnumerationAndTamperInterceptedBeforeInstall` | 用例就绪，待父终端执行 | 完整性条目路径/字节数/SHA-256 与包枚举逐项一致；条目集恰为 4 文件；`integrity.json` 不登记于自身清单 |
| 校验基线 | 完整性验证通过基线（发布口径、假签名已验签） | 同上 | 用例就绪，待父终端执行 | 报告 `fileCount == 4`、签名状态 `.verified(algorithm:)`、模式 `.release` |
| 篡改拦截 | 篡改一字节（同长异字节）被拒且错误不回显正文；经安装事务在激活前拦截（目录/记录/暂存零落盘、无管理文件） | 同上 | 用例就绪，待父终端执行 | 验证错误含相对路径、不含篡改正文；`catalog.isEmpty`、记录为空集、暂存为空、管理文件不存在 |
| 增删拦截 | 增文件（未登记）被拒、删文件（已登记缺失）被拒；恢复基线后安装成功 | 同上 | 用例就绪，待父终端执行 | 未登记路径/缺失路径分别在错误信息中定位；恢复后报告 `fileCount == 4`，安装记录落盘且依赖计划含本插件 |
| 安装落盘 | 经安装事务落盘管理记录、依赖解析通过 | 同上；`testExternalPackagedBinaryHandshakeExecuteCancelAndExit` | 用例就绪，待父终端执行 | 安装后 `store.record == outcome.record`、启用意图为 `false`、管理文件存在；重读新存储实例记录一致（原生用例） |
| 原生激活 | 宿主 `bootstrap()` 真实核验打包目录并激活原生插件（真实生命周期管理器 + 命令路由装配） | `testNativeInstallBootstrapExecuteAndCancelEndToEnd` | 用例就绪，待父终端执行 | 报告已激活 `[com.example.text-tools]`、无跳过项；管理器状态 `.active`、代次序号 1、工厂只建 1 实例；签名已验签不标记开发未签名 |
| 原生命令 | 命令调用成功（宿主命令入口缝隙经真实路由 + 类型化直调含组合字符 Unicode） | 同上 | 用例就绪，待父终端执行 | 桥执行输出 `["hello\n"]`；类型化输出标量序列与期望一致、`changed == true` |
| 原生取消 | 长任务取消后结构化 `.cancelled` 终态、无残留操作 | 同上 | 用例就绪，待父终端执行 | `cancel()` 返回 `.accepted` 非终态；`result()` 抛 `.cancelled`；活跃操作归零；协调器已提交 `cancelled` 终态；停用后令牌归零 |
| 外部进程 | 打包内真实子进程二进制完成握手/执行/健康/优雅停用（沿 T21 先例，不另造通道） | `testExternalPackagedBinaryHandshakeExecuteCancelAndExit` | 用例就绪，待父终端执行 | 握手摘要插件 ID/版本/协议/特性与清单交叉一致；健康状态 `.active` 且在途操作 0；停用后子进程退出码 0 且 `kill(pid,0) == -1/ESRCH`、stderr 独立捕获启动诊断 |
| 外部取消 | 长任务经 `task.cancel` 取消：确认非终态后放行门闩交付 `.cancelled`，会话仍可执行 | 同上 | 用例就绪，待父终端执行 | 挂起时断言非终态、活跃操作 1；放行后抛 `.cancelled`、活跃操作归零；随后普通命令仍成功 |
| 合法更新 | 升级切换版本并保留启用意图/授权快照/配置元数据，日志清除 | `testLegalUpdatePreservesIntentAndAuthorization` | 用例就绪，待父终端执行 | 新记录版本 `1.1.0`、意图 `true`、授权与元数据标记不变；健康检查调用 1 次；目录清单为新版；日志为空；跨实例重读一致 |
| 更新失败恢复 | 健康检查失败整单回滚（逐字节还原）；目录切换后崩溃注入经新实例恢复收敛旧版且重复恢复幂等 | `testFailedUpdateHealthFailureAndCrashRecoverOldExactly` | 用例就绪，待父终端执行 | 健康失败后清单/记录/落盘字节与更新前完全一致、日志清除；崩溃冻结态日志阶段 `.directorySwitched`；恢复处置 `.rolledBack` 并逐字节还原，二次恢复为空结果 |
| 保留卸载 | 保留模式卸载后目录/记录/贡献/包目录无残留，保留条目可查询且可恢复复安装 | `testRetainUninstallLeavesNoResidueAndRestoreAfterReinstall` | 用例就绪，待父终端执行 | 清零断言五项齐备；清除缝隙零调用；重登记清单后恢复记录逐字段一致（时间戳以恢复时钟刷新） |
| 清除卸载 | 清除模式凭据/设置清除缝隙被调用、既有保留条目移除、包与记录无残留 | `testPurgeUninstallCallsClearSeamsAndLeavesNoResidue` | 用例就绪，待父终端执行 | 双缝隙调用记录均为本插件 ID；保留条目为 `nil`；目录命令查询为空；包目录已删 |
| 数据隔离 | 全程断言生产命名空间未被触碰（控制存储零写入 + 注入目录均在临时根之下对比） | 全部 7 个测试方法（`assertIsolation` / `finish`） | 用例就绪，待父终端执行 | 每用例收尾断言控制存储内容为空、平台/管理/日志目录前缀均为注入根；资源计数归零 |

## 3 待凭据与测试账户项（非通过，如实标记）

以下验收项本机未执行，统一标记为「待凭据与测试账户」，不得以离线 Mock/夹具结果冒充通过：

| 验收项 | 状态 | 说明 |
| --- | --- | --- |
| 真实账户与真实网络服务（OCR/翻译/上传等 Provider 真实账户验收） | 待凭据与测试账户 | 属 T55 逐 Provider 验收范围；本波次仅用确定性夹具与假能力，不发真实网络请求 |
| 真实发布者签名与信任链（真实密码学签名、证书信任、发布模式真实验签） | 待凭据与测试账户 | 验收全程使用确定性假签名夹具；真实算法与信任根由注入验签器承担，不在本波次范围 |
| TCC 人工验收（真实系统授权、热键/输入监听、屏幕录制、完整桌面交互） | 待凭据与测试账户 | 依据开发规范第 10 节：模拟权限通过只证明降级逻辑；真实权限须在隔离测试账户人工或交互验收（T57 范围） |
| 干净账户真实桌面安装与用户流程走查 | 待凭据与测试账户 | 本波次以隔离临时命名空间自动验收替代；真实干净账户的手工安装/使用/卸载走查待测试账户执行后补记 |

已知覆盖限制（如实记录）：

- 外部包内 `macos-x86_64` 入口为占位字节（本机为 arm64 宿主，仅 arm64 入口被真实执行；全部声明入口仍须通过完整性清单登记核验）。
- 声明式工作流形态未纳入本波次端到端链路（原生与外部两形态已覆盖；声明式执行器属 T43 既有覆盖）。

## 4 缺陷登记

- 验收中发现的生产缺陷：无。
- 生产代码修复：无（本波次未修改任何生产文件；新增文件仅 `MacToolCoreTests/Platform/PluginPackageEndToEndAcceptanceTests.swift` 与本报告）。
- 说明：因完整构建与测试运行由父终端执行，若运行暴露真实缺陷，应按「文件、缺陷、修复、对应回归用例名」逐项补登本节，并将对应链路行状态更新为处置后口径；在此之前本报告不宣称任何链路已运行通过。
