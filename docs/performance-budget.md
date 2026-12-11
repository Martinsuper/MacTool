# 性能与资源预算基线（T58）

> 任务：T58 完成性能与资源预算验收（`docs/plugin-implementation-tasks.md` T58）
> 预算用例：`MacToolCoreTests/Platform/PerformanceBudgetTests.swift`
> 状态：**已验收（2026-12-10，父终端 t3v 实测回填）**——预算套件
> `PerformanceBudgetTests` 7/7 通过，下列「实测值」为本机 Debug 构建
> 单跑墙钟与计数结论（阈值于运行前固定，未放宽）。

## 1 预算表

阈值在运行前固定（防事后放宽）；墙钟仅用于测量已完成
`bootstrap()` 工作的耗时上界，不用于同步等待；全部时序等待由
`TaskBarrier`/`VirtualClock` 确定性推进，严禁真实 `Task.sleep`。
冷启动阈值宽限系数：假激活/假核验路径下本地预期为毫秒级，
10s 阈值保留两个数量级以上余量，防 CI 调度抖动偶发失败；
其余计数/字节类断言为精确恒等，无宽限。

| 编号 | 指标 | 阈值 | 测量方法 | 对应用例 | 实测值 | 结论口径 |
| --- | --- | --- | --- | --- | --- | --- |
| B1 | 空宿主冷启动 `bootstrap()` 墙钟 | < 10s | `Date()` 仅包围已完成的 `bootstrap()` 调用（夹具写包不计入），虚拟时钟不参与墙钟 | `testColdStartEmptyHostWithinBudgetAndShutdownClearsCounters` | 0.003s（整用例墙钟） | < 10s 且激活/核验计数为 0、跳过为空则通过 |
| B2 | 50 插件宿主冷启动墙钟与计数 | < 10s；激活 50、核验 50、任务计数 50 | 同 B1；激活/核验/任务以假激活器、假验证器与 `ResourceCounter` 公开计数核对 | `testColdStartFiftyPluginHostWithinBudgetAndShutdownClearsCounters` | 0.081s（整用例墙钟，50 插件） | < 10s 且三项计数恒等 50、跳过为空；`shutdown` 后任务计数与激活集合归零 |
| B3 | 空闲残留（任务/租约/存储计数） | 3 轮 `bootstrap+shutdown` 每轮归零 | `ResourceCounter.assertNoLeaks()` 全类别断言 + 分类别 `activeCount` 复核 | `testIdleRoundsLeaveNoObservableResidue` | 通过（整用例 0.011s 内 3 轮归零） | 任一轮非零即不通过（以泄漏报告定位类别） |
| B4 | 空闲活跃操作 | 协调器活跃操作为 0 | 操作观察者记账 + `OperationCoordinator.activeOperationCount` 公开面 | `testIdleRoundsLeaveNoObservableResidue`（第三轮） | 通过（同 B3 用例第三轮） | 3 操作全部终态后计数为 0 |
| B5 | 空闲流注册表 | 关闭后流数为 0 | `StreamRegistry.streamCount/streamIDs` 公开面 | `testIdleRoundsLeaveNoObservableResidue`（第三轮）、`testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty`（辅路） | 通过（0.011s 用例内关闭后为 0；取消风暴用例 0.003s 辅证） | `close` 后计数与标识列表均空 |
| B6 | 空闲资源存储用量 | 释放后全局/每插件用量为 0；密封期用量等于实际字节 | `ResourceObjectStore.globalUsageBytes/usageBytes` 与快照；租约走 `KernelResourceAccess` 引擎并以观察者映射 `.lease` 计数（1→0） | `testIdleRoundsLeaveNoObservableResidue`（第三轮） | 通过（释放后全局用量与租约计数为 0） | 释放后全局用量 0、租约计数 0 |
| B7 | 大计数慢消费者在途与字节账本 | 在途块 ≤ 容量 3；背压点在途恰 3；已入队−已交付 ≤ 4；字节账本 ≤ 48 B（3×16 B） | 首块屏障挂起慢消费者；生产者每次入队返回后采样 `pendingBufferCount×块字节` 峰值；发 120 块定长 16 B 小块（不真实分配大内存） | `testLargeCountSlowConsumerBoundedBufferZeroLossAndByteLedgerCap` | 通过（整用例 0.001s，峰值不越界断言成立） | 交付总数与发送总数相等（120）、保序、`finish` 后缓冲与等待队列为 0、采样峰值不越界 |
| B8 | 资源配额账本恒等 | 全局预留全程精确：80→80→（失败不变）→密封 50→120→销毁归零 | 存储直用面逐阶段断言 `globalUsageBytes/usageBytes/快照 reservedBytes`；失败路径断言 `quotaExceeded/invalidState` 且账本不变、无快照 | `testResourceQuotaLedgerIdentityAcrossLifecycleAndFailurePaths` | 通过（整用例 0.001s，逐阶段账本恒等） | 任一阶段账本偏差即不通过（与 T23 租约用例互补，不重复其内部细节） |
| B9 | 取消风暴后等待队列 | 挂起 6 → 取消后 0；取消不产生新入队（已入队恒 2） | 容量 1、首块屏障；`onProducerBlocked` 确定性计数 6 个背压等待者后批量 `Task.cancel()`；以 `CancellationError/Class` 分计成功 2、取消 6 | `testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty` | 通过（整用例 0.003s，队列归零） | 等待队列归零且放行后仅 2 块交付、`finish` 收敛 |
| B10 | 诊断时间线环形上限 | 计数恒 ≤ 容量 8；40 条写入后仅存序号 33–40 | `PluginTimelineStore.count/capacity/allEvents/recentEvents` 公开面（T28） | `testTimelineRingStaysBoundedAcrossMultipleWraps` | 通过（整用例 0.002s，计数恒 8、序列 33–40） | 五圈覆写后计数为 8 且序列精确为最近 8 条 |
| B11 | 空闲 CPU / 常驻内存数值 | 本波次不设数值阈值，以 B3–B6 计数归零为通过门槛；真实 CPU/RSS 由父终端采样定标 | 父终端在第 4 节记录环境下以系统工具采样后回填 | 无直接用例（计数代理） | 未采样：计数代理通过为准，CPU/RSS 阈值待后续定标 | 计数全零 + 父终端采样值回填后由父终端定标；**不得**以计数结论冒充 CPU/RSS 数值结论 |

冷启动口径说明：B1/B2 的激活器与验证器为测试替身，测得的是
宿主组装编排（目录注册、依赖计划、逐插件激活分发）的墙钟，
不包含真实包核验（T30）与真实子进程启动（T18）成本；真实成本
数值由父终端在真实组装路径另行采样回填时必须标注口径，不得
与 B1/B2 混算。

## 2 开启/停用效果对比（计数证据）

以公开计数表述「开启（激活）后增加、停用/终态后归零」，不以
像素级计时表述：

| 面 | 开启/活跃时计数 | 停用/终态后计数 | 证据用例 |
| --- | --- | --- | --- |
| 宿主插件任务（`.task`） | 50 插件激活后为 50；2 插件每轮激活后为 2 | `shutdown` 后为 0，激活集合为空 | `testColdStartFiftyPluginHostWithinBudgetAndShutdownClearsCounters`、`testIdleRoundsLeaveNoObservableResidue` |
| 操作协调器活跃操作 | 每创建 1 操作经观察者登记 1 `.task` | 终态提交后逐个核销，活跃操作为 0 | `testIdleRoundsLeaveNoObservableResidue`（第三轮，3 操作） |
| 资源租约（`.lease`） | 引擎创建后为 1 | 最后一个持有者释放后为 0，存储全局用量同步归 0 | `testIdleRoundsLeaveNoObservableResidue`（第三轮） |
| 流通道在途/等待 | 背压点在途 3、等待生产者 1（大计数）；取消风暴挂起 6（容量 1） | 交付并 `finish` 后在途/等待均为 0；取消后等待为 0 | `testLargeCountSlowConsumerBoundedBufferZeroLossAndByteLedgerCap`、`testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty` |
| 流注册表 | 分配后流数 ≥ 1 | `close` 后为 0、标识列表为空 | `testIdleRoundsLeaveNoObservableResidue`、`testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty` |
| 资源存储账本（字节） | 预留 80；密封收敛 50；第二对象后全局 120 | 逐对象销毁精确返还，最终全局与内存工作集为 0 | `testResourceQuotaLedgerIdentityAcrossLifecycleAndFailurePaths` |
| 临时存储（`.storage`） | 每夹具登记 1 | `cleanup()` 后核销，最终 `assertNoLeaks()` 全零 | 全部宿主夹具用例结尾 |

停用语义边界：`PluginPlatformHost.shutdown` 在本组用例中以
立即完成的假停用驱动逆序停用；停用超时强行放弃行为已由
`PluginPlatformHostTests.testShutdown_timeoutAbandonsHangingPluginAndReturns`
覆盖，本预算不重复该项。真实子进程停用/回收以 T18、T56 既有
证据为准，本组无真实进程创建。

## 3 无无限队列/等待/残留进程逐项证据映射

| 风险项 | 证据用例 | 断言要点 |
| --- | --- | --- |
| 无限队列（在途缓冲无界） | `testLargeCountSlowConsumerBoundedBufferZeroLossAndByteLedgerCap` | 缓冲计数恒 ≤ 容量 3；采样字节峰值 ≤ 48 B；120 块全程不丢 |
| 无限等待队列（背压等待者泄漏） | `testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty` | 批量取消 6 个挂起等待者后 `waitingProducerCount` 为 0，取消不新增入队 |
| 无限历史增长（诊断时间线） | `testTimelineRingStaysBoundedAcrossMultipleWraps` | 40 条写入每步 `count ≤ 8`，最终仅最近 8 条存活 |
| 编辑历史栈深越界（T54 面） | 既有 `ScreenshotEditorTests.testUndoStackDepthCapDropsOldest`（不重复） | 深度上限 3 时仅最近 3 次变更可撤销；本预算不复制其重型会话夹具 |
| 无限等待（同步等待原语） | 全部用例 + 既有 T39 关闭用例 | 无真实 `Task.sleep`；挂起以 `TaskBarrier`/continuation 推进；关闭期限以 `VirtualClock` 驱动且必返回 |
| 残留任务/租约/订阅痕迹 | `testIdleRoundsLeaveNoObservableResidue` | 三轮启停后 `ResourceCounter` 全类别归零（任务/租约/存储），无后台任务残留迹象以计数证明 |
| 残留流登记 | `testIdleRoundsLeaveNoObservableResidue`、`testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty` | 注册表关闭后流数为 0 |
| 配额预留泄漏 | `testResourceQuotaLedgerIdentityAcrossLifecycleAndFailurePaths` | 超限/失败密封/超预留写入后账本不变，销毁后归零 |
| 残留进程 | 本组无真实子进程（假激活器口径）；真实进程回收见 T18/T56 既有证据 | 不以本组计数冒充进程级证据，父终端回填时须区分口径 |

## 4 机器与构建配置记录（父终端实测回填，2026-12-10）

| 项 | 实测值 |
| --- | --- |
| 机器型号 / 芯片 | Apple M4（arm64） |
| macOS 版本 | 27.2.1 |
| Xcode / Swift 版本 | Xcode 27.2（27B52） |
| 构建配置（Debug/Release）与构建命令 | Debug；`xcodebuild test -scheme PluginPlatform -destination 'platform=macOS,arch=arm64'` |
| 测试命令与筛选（`PerformanceBudgetTests`） | `-only-testing:MacToolPlatformTests/PerformanceBudgetTests`，7/7 通过（0.102s） |
| 执行日期与执行人 | 2026-12-10，父终端 `t3v` |
| 失败/抖动记录（空宿主与 50 插件墙钟实测、重跑次数） | 空宿主整用例 0.003s、50 插件整用例 0.081s，阈值 10s 余量两个数量级以上；本组首轮全量验证另确认平台套件 1039/1039、工具 42/42、核心 175/175 |
| 空闲 CPU / RSS 采样方法与数值（如采样） | 未采样：以计数归零为通过门槛（B11），CPU/RSS 数值阈值待后续定标，不得以计数结论冒充数值结论 |

## 5 结论口径

- 计数值结论：B3–B10 全部断言通过即为通过；任一失败须按
  泄漏报告/账本差值定位后最小修复，不得放宽阈值掩盖。
- 墙钟结论：B1/B2 实测 < 10s 为通过；实测值只反映替身口径
  的组装编排耗时（见第 1 节冷启动口径说明）。
- 数值定标结论：B11 的 CPU/RSS 数值结论只能由父终端采样
  回填后给出；回填前本文件不声称任何 CPU/内存数值达标。
- 基线采样（2026-12-11，Apple M4，macOS 27.2.1，
  `Scripts/sample-runtime-footprint.sh` 2 次采样均值）：宿主
  MacTool RSS ≈106.7MB、空闲 %CPU ≈0.00；插件
  VoiceInputPlugin ≈61.0MB、MacToolClipboard ≈66.2MB、
  MacToolLauncherP ≈38.1MB、MacToolPassVault ≈65.0MB、
  MacToolScreensho ≈39.0MB、MacToolInputPlug ≈38.1MB，
  空闲 %CPU 均 ≈0（VoiceInput 瞬时 1.00）。该批为升级前安装的
  全量运行时构建；插件运行时隔离（仅含自身 Feature 代码）后
  应在同一台机器复采再定阈值，本节仅登记基线，不据此宣称达标。
- 缺陷处置：子终端自检未暴露真实泄漏/无界缺陷，生产代码
  无改动；若父终端运行暴露缺陷，按「最小修复 + 回归用例名」
  登记于本节下方后重新回填。
