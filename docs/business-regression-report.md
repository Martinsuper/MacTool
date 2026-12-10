# MacTool 四类业务插件回归报告（T57）

> 对应任务：[插件平台开发任务拆解](plugin-implementation-tasks.md) T57「完成四类业务插件回归」
> 回归用例：`MacToolCoreTests/Platform/BusinessPluginRegressionTests.swift`（7 个测试方法）
> 报告日期：2026-12-10（本机静态回归；完整构建与测试运行由父终端执行）

## 1 范围与诚实口径

本报告记录 T57 四类业务插件（启动器、输入增强、剪贴板面板、截图链）回归用例覆盖面与证据所在。执行约束如下，全程遵守：

- 本波次单任务，未运行 `xcodegen generate` 或 `xcodebuild`（父终端统一执行完整构建与测试）；新测试文件仅以只读 `swiftc -parse` 做语法自检，结论为解析通过。用例的运行时通过结论以父终端构建执行结果为准，本报告不预先宣称运行通过。
- 全部用例经公开面驱动、假缝隙注入：假应用目录后端、假权限供给、假事件投递、假观察/假写入/假呈现、假枚举/假采集/假覆盖呈现、假编解码与资源引擎、共享枢纽 OCR 假提供方、宿主假激活器均沿既有套件替身模式复刻（`T57` 前缀隔离命名），未新造通道。
- 未触发真实系统权限弹窗、真实菜单点击、真实进程拉起与真实等待；期限与同步走 TestKit `VirtualClock` / `TaskBarrier`。
- 生产代码零改动：本波次新增文件仅 `MacToolCoreTests/Platform/BusinessPluginRegressionTests.swift` 与本报告；静态审读与逐项签名核对未发现需修复的生产缺陷（见第 5 节）。

## 2 自动化证据（按验收维度映射）

结果口径统一为「用例已就绪，待父终端完整构建运行确认」；逐维度列明回归用例方法名与既有套件证据。回归文件后文简称为「回归用例」。

| 验收维度 | 回归覆盖（方法名） | 关键断言证据 | 既有套件证据 |
| --- | --- | --- | --- |
| 权限 | `testInputEnhancerHitStopPassthroughRevokeDegradeReactivateChain` | 假权限供给切换驱动：撤回后降级直通 + 退订归零 + 诊断 `permissionRevoked`；恢复授权不自动续跑，显式再激活恢复 | `InputEnhancerPluginTests.testActivationRejectedForEveryNonGrantedStatusWithoutSubscribing`、`testPermissionRevocationDegradesAndExplicitReactivationRestores` |
| 权限 | `testScreenshotCancelCaptureConvergesWithoutFrame`；`testIndependentEnableDisableMatrixOthersUnaffected` | 截图建会/采集须先过权限门禁（假供给授权）；矩阵中撤回截图权限后建会以 `permissionDenied` 被拒 | `ScreenshotSessionBoundaryTests.testCreateSessionDeniedForEveryNonGrantedStatusWithZeroBackendCalls`、`testCaptureAfterPermissionRevokedRejectedAndSessionStaysCreated` |
| 窗口 | `testScreenshotCaptureEditExportOCRLeaseSurvivesSessionClose` | 覆盖令牌随采集会话结束恰关一次（`closeCallCount == 1`）；编辑会话导出后收敛关闭、关闭后编辑命令被拒而租约存活 | `ScreenshotSessionBoundaryTests.testEndSessionIdempotentClosesOverlayTokenExactlyOnce`、`ScreenshotEditorTests.testExportPNGWithConsumerLeaseSurvivesSessionClose` |
| 窗口 | `testLauncherSearchLaunchDeactivateSnapshotDisabledReactivateChain` | 停用后菜单快照命令禁用（`pluginNotActivated`）且诊断计数为 1；对照已激活构建同命令启用 | `PluginMenuSnapshotTests.testNotActivatedEntryRetainedDisabled`、`LauncherPluginTests.testManifestMenuContributionConsumableBySnapshotBuilder` |
| 热键 | `testMainCommandFallbackDormantActivationViaMenuSnapshotCommand` | 快照命令 ID 即菜单/热键共用触发面：休眠态经宿主入口先激活后执行（假激活器次序断言），已激活二次调用不重复激活 | `PluginMenuSnapshotTests.testKeyEquivalentNormalization`、`testShortcutConflictFirstWins`、`testShortcutNotConsumedByInactivePlugin`、`testInvoke_dormantActivatesThenExecutes` |
| 输入 | `testInputEnhancerHitStopPassthroughRevokeDegradeReactivateChain` | 规则命中输出合成重映射且恰计命中；停用双停只退订一次、处理面直通、投递面迟到只丢弃计数；合成事件零命中、回流不二次变换 | `InputEnhancerPluginTests.testSyntheticEventsBypassRulesAndCountFiltered`、`testStopIsIdempotentLateDeliveryDroppedAndProcessPassthrough`、`testNativePluginEnabledSettingsActivatesEngineAndDeactivateStops` |
| 输入 | `testClipboardCollectDeactivateRetainReactivatePasteArchiveRoundTrip` | 采集开启入存储、停用停订阅且数据保留、重新激活续采；粘贴写入缝隙收到与存储条目逐项一致整表格式集 | `ClipboardPanelPluginTests.testCollectionRecordsNewSnapshotAndSameChangeCountFiltered`、`testDeactivateStopsSubscriptionPreservesStoreAndLatePushDropped`、`testPasteWritesWholeFormatSetAndFavoriteDoesNotAlterContent` |
| 图像输出 | `testScreenshotCaptureEditExportOCRLeaseSurvivesSessionClose` | 导出 PNG 密封字节/摘要/像素尺寸/元素数与编解码输入一致；双会话关闭后消费者租约读出密封字节，末次释放后资源销毁、全局占用归零 | `ScreenshotEditorTests.testExportJPEGProducerLeaseReadbackAndRelease`（导出与租约读回口径）、`testExportFailuresKeepSessionEditable` |
| 图像输出 | `testScreenshotCancelCaptureConvergesWithoutFrame` | 任务屏障挂起采集中取消：收敛 `.cancelled`、无帧滞留、覆盖恰关一次；终态不改判、同目标可再建 | `ScreenshotSessionBoundaryTests.testCaptureTaskCancelledWhileInFlightConvergesCancelledWithoutFrame`、`testCancelSessionDuringCaptureDiscardsLateFrame` |
| 服务覆盖 | `testScreenshotCaptureEditExportOCRLeaseSurvivesSessionClose` | 经共享枢纽 OCR 假提供方识别：请求绑定导出密封资源与像素尺寸，响应左上原点归一化坐标 `(0.25,0.25,0.5,0.5)×(1920×1080)` 换算断言为像素矩形 `(480,270,960,540)`；在途计数归零 | `ScreenshotServiceHubTests.testThreeContractsForwardDtosUnchanged`、`testEntranceConsistencyAcrossThreeEntrances`、`OCRProviderTests` / `TranslationProviderTests` / `UploadProviderCoordinatorTests` / `ProviderDirectoryConformanceTests`（契约与目录面） |
| 服务覆盖 | `testClipboardCollectDeactivateRetainReactivatePasteArchiveRoundTrip` | 归档导出字节与 T46 存储面导出逐字节一致；整替导入后目标条目与短语集同源逐项一致 | `ClipboardDomainStorageTests.testArchiveRoundTripAndReplaceSemantics`、`ClipboardPanelPluginTests.testArchiveCommandsRoundTripAndImportModes` |

启动链补充证据（同属输入/图像外维度）：`testLauncherSearchLaunchDeactivateSnapshotDisabledReactivateChain` 断言搜索恰一次列表调用、启动「预查→激活→复查」后端次序、未知目标 `dependencyUnavailable` 结构化拒绝且零激活、停用后重新激活（新代次）再启动输出与首次一致；既有证据为 `LauncherPluginTests.testSearchRanksFourTiersWithDeterministicOrdering`、`testLaunchUnknownTargetRejectedWithZeroActivation`、`testNativePluginLifecycleRecordsIdentityAndDeactivatesIdempotently`。

## 3 四功能独立启停矩阵结果（逐类列明）

矩阵用例：`testIndependentEnableDisableMatrixOthersUnaffected`（四类子系统各自独立构造、全量激活基线后逐类循环停用→断言其余三类核心命令成功→再启用→断言被停类恢复）。结果口径：矩阵断言面已就绪，逐类运行结论待父终端执行确认。

| 被停类 | 类级停用面（公开面） | 其余三类核心命令断言 | 再启用恢复断言 | 自身停用对照 |
| --- | --- | --- | --- | --- |
| 启动器 | `LauncherNativePlugin.deactivate(reason:)`（运行身份清空） | 输入规则命中、剪贴板采集入存储、截图建会采集均成功 | 新代次重新激活后搜索+启动成功 | 菜单快照禁用原因在启动器回归方法内断言（见第 2 节窗口行） |
| 输入增强 | 引擎 `stop()`（双停幂等只退订一次） | 启动器搜索启动、剪贴板采集、截图采集均成功 | 显式 `activate()` 再订阅后规则命中恢复 | 停用后处理面原样直通（矩阵内对照断言） |
| 剪贴板 | 控制器 `deactivate()`（订阅取消、`isCollecting == false`） | 启动器搜索启动、输入规则命中、截图采集均成功 | `activate(collectionEnabled: true)` 重订阅后续采入存储 | 存储数据保留、迟到零记录在剪贴板回归方法内断言 |
| 截图链 | 权限供给撤回（截图类无常驻插件开关，权限门禁即其启用面） | 启动器搜索启动、输入规则命中、剪贴板采集均成功 | 恢复授权后建会采集成功 | 被停期间建会以 `permissionDenied` 被拒（矩阵内断言） |

说明：截图链历史形态为会话边界（T48）+ 编辑协调器（T49）+ 服务枢纽入口（T54），公开面无独立常驻启停开关；矩阵以权限供给切换代表类级启停，并如实登记于此，不冒称存在插件级开关。启动器原生插件停用仅清空运行身份（既有设计），其宿主内建命令 Handler 路径在再启动阶段验证可用（见第 2 节）。

## 4 待人工/真实账户验收（非通过，如实标记）

以下验收项本机未执行，统一标记为「待人工/真实账户验收」，不得以离线夹具结果冒充通过：

| 验收项 | 状态 | 具体人工步骤 |
| --- | --- | --- |
| 屏幕录制授权与真实采集 | 待人工/真实账户验收 | 在隔离测试账户为宿主授予系统「屏幕录制」权限；对真实主/副显示器与真实窗口各执行一次截图采集，核对多显示器目标、取消收敛与覆盖窗口呈现/关闭；未授权时核对拒绝文案与无采集动作 |
| 输入监控授权与真实事件改写 | 待人工/真实账户验收 | 授予系统「输入监控」权限后，在目标应用中触发已配置的重映射规则并核对结果键位；撤回授权核对自动降级直通且无事件丢失提示错位；重新授权后显式恢复规则生效 |
| 真实热键注册与冲突 | 待人工/真实账户验收 | 在干净账户注册至少两个真实系统级热键（分别触发剪贴板面板与截图命令），核对注册成功、冲突时拒绝、无冲突时触发到达，停用对应插件后热键注销且不再触发 |
| 真实服务账户烟雾（OCR/翻译/上传） | 待人工/真实账户验收 | 以测试账户凭据为首批 Provider 各执行一次烟雾：小图 OCR 识别核对文本与坐标、短文本翻译核对译文与完成状态、小文件上传核对对象键与去重；网络未知态核对历史不误记成功 |
| 真实菜单点击与窗口呈现 | 待人工/真实账户验收 | 在真实桌面环境点击工具菜单中休眠插件命令，核对宿主休眠激活后执行；剪贴板面板真实呈现、用户关闭后核对在途搜索/粘贴结果不回填 |
| 真实应用激活 | 待人工/真实账户验收 | 启动器搜索真实已安装应用并启动，核对前台切换与重复触发一致；未知应用名核对拒绝提示 |

## 5 缺陷登记

- 回归中发现的生产缺陷：无（静态审读、签名逐项核对与 `swiftc -parse` 层面零缺陷）。
- 生产代码修复：无（本波次未修改任何生产文件；新增文件仅回归用例与本报告）。
- 说明：因完整构建与测试运行由父终端执行，若运行暴露真实缺陷，应按「文件、缺陷、修复、对应回归用例名」逐项补登本节，并将第 2、3 节对应行状态更新为处置后口径；在此之前本报告不宣称任何维度已运行通过。
