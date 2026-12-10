# MacTool 插件平台任务分派记录

> 开发分支：`codex/plugin-platform-development`  
> 调度要求：仓库 `AGENTS.md` 与 `hc --skill` 手册  
> 接手记录：由 Codex（`t1q`，已达用量限制）交接至 Antigravity（`t24`）继续推进；`t24` 于 Wave D1 期间因用量额度进入 error，由 OpenCode（`t3v`）接管继续推进  
> 当前批次：H5（T60 发布检查与文档同步，执行中）；T01–T59 已全部验收，各批次状态与计数见下文记录

## 当前分派

| 任务 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- |
| T01 模块与构建边界 | 已完成 | `oc-t01-a8bfaa21`（已清理） | 无 |
| T02 基础类型与版本 | 已完成 | `oc-t02-8bd86800`（已清理） | T01 验收通过 |
| T03 JSON 与 Schema | 已完成 | `oc-t03-97af3e2d`（已清理） | T02 验收通过 |
| T04 清单与 workflow 校验 | 已完成 | `oc-t04-e0a27f31`（已清理） | T02、T03 验收通过 |
| T05 协议 DTO 与向量 | 已完成 | `oc-t05-186e0788`（已清理） | T02、T03 验收通过 |
| T06 公开 SDK | 已完成 | `oc-t06-4f7477e5`（已清理） | T02、T04、T05 验收通过 |
| T07 TestKit | 已完成 | `oc-t07-84fb426e`（已清理） | T02、T06 验收通过 |

首批任务 T01–T07 已全部通过独立验收并清理对应 helper 终端：`Scripts/check-module-boundaries.sh --self-test`（7 正例 + 12 负例 + 生成工程构建图）通过，`PluginPlatform` 独立测试（`MacToolPlatformTests`）累计 **314/314** 用例通过，宿主核心测试（`MacToolCoreTests`）**175/175** 用例通过。

## 第二批次：B 阶段原生内核与首个示例（T08–T15，达成 G1）

- 策略：互不依赖的写入任务在严格隔离目录与独立测试文件中并行推进（最多 3 个并发 helper），由协调者 `t24` 统一执行 `xcodegen generate`、边界检查与 `PluginPlatform` 测试。
- 模型策略：简单/直接任务（T08、T13、T15）使用 `opencode-go/muse-ember-1.1-free`；复杂并发/状态机/路由任务（T09、T10、T11、T12、T14）使用 `opencode-go/glm-5.3-flash`。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T08 描述目录与注册事务 | Wave 1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t08-1e7cda5c`（已清理） | T04、T06 验收通过 |
| T09 作用域与统一资源回收 | Wave 1 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t09-62071053`（已清理） | T06、T07 验收通过 |
| T13 插件设置存储 | Wave 1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t13-a3d15dd1`（已清理） | T03、T06、T07 验收通过 |
| T10 插件生命周期状态机 | Wave 2 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t10-life01`（已清理） | T08、T09 验收通过 |
| T11 操作与终态协调器 | Wave 2 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t11-oper01`（已清理） | T02、T06、T07、T09 验收通过 |
| T12 命令路由与原生执行器 | Wave 3 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t12-exec01`（已清理） | T03、T08、T10、T11 验收通过 |
| T14 依赖解析与服务注册表 | Wave 3 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t14-serv01`（已清理） | T04、T08、T10、T11 验收通过 |
| T15 文本整理共享业务与原生示例 | Wave 4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t15-text01`（已清理） | T07、T12、T13 验收通过 |

B 阶段任务 T08–T15（含 **G1 原生内核与首个原生示例里程碑** 及 T14 依赖服务注册表）已全部通过独立验收并清理所有 helper 终端：`xcodegen generate --spec project.yml` 与 `Scripts/check-module-boundaries.sh --self-test` 通过，`PluginPlatform` 独立测试（`MacToolPlatformTests`）**407/407** 用例全部通过，宿主核心测试（`MacToolCoreTests`）**175/175** 用例全部通过。

## 第三批次：C 阶段外部进程与通信闭环（T16–T21，达成 G2）

- 策略：单任务波次（T16、T17、T20、T21）由执行器完成单测跑通再汇报；Wave C3（T18 + T19）严格目录隔离并行、由 `t24` 统一构建验证。
- 模型策略：简单/直接任务（T16、T19、T21）使用 `opencode-go/muse-ember-1.1-free`；复杂 RPC/进程/桥接任务（T17、T18、T20）使用 `opencode-go/glm-5.3-flash`。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T16 帧解析与串行编码 | Wave C1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t16-fram01`（已清理） | T03、T05、T07 验收通过 |
| T17 双向 RPC 与控制调度 | Wave C2 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t17-rpc001`（已清理） | T05、T16 验收通过 |
| T18 进程管理与握手 | Wave C3 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t18-proc01`（已清理） | T04、T05、T07、T17 验收通过 |
| T19 Swift 外部插件入口 | Wave C3 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t19-entry1`（已清理） | T06、T09、T17 验收通过 |
| T20 外部执行器与内核桥接 | Wave C4 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t20-brid01`（已清理） | T10–T14、T18、T19 验收通过 |
| T21 文本整理外部示例 | Wave C5 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t21-ext001`（已清理） | T13、T15、T19、T20 验收通过 |

C 阶段任务 T16–T21（达成 **G2 外部进程示例闭环里程碑**）已全部通过独立验收并清理全部 helper 终端：`xcodegen generate --spec project.yml` 与 `Scripts/check-module-boundaries.sh --self-test` 通过，`PluginPlatform` 独立测试（`MacToolPlatformTests`）**478/478** 用例全部通过，宿主核心测试（`MacToolCoreTests`）**175/175** 用例全部通过。

## 第四批次：D 阶段完整 SDK 与平台能力（T22–T29）

- 策略：按严格目录边界并行 2–3 路任务，统一由协调者执行 `xcodegen generate`、`Scripts/check-module-boundaries.sh --self-test` 与全套 `MacToolPlatformTests`（Wave D1 由 `t24` 启动、`t3v` 接管验收）；所有系统适配测试使用可注入假后端与 TestKit（零真实网络/剪贴板/TCC 弹窗/`Task.sleep`）。
- 模型策略：Wave D2 起停用 `glm-5.3-flash`，按任务使用 `opencode-go/hy4-flash`、`opencode-go/deepseek-v4.1-flash`、`opencode-go/muse-spark-1.3-contributor` 及免费模型 `opencode-go/muse-ember-1.1-free`；自用户 2026-12-10 指令起，后续新启动的 helper 统一使用 `opencode-go/muse-ember-1.1-free`（在途任务不重启）。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T22 流式通道与背压 | Wave D1 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t22-strm01`（已清理） | T05、T07、T11、T17、T20 通过 |
| T23 资源对象与租约 | Wave D1 | `opencode-go/glm-5.3-flash` | 已完成 | `oc-t23-res001`（已清理） | T02、T07、T09、T11 通过 |
| T29 OCR/翻译/上传契约与名单 | Wave D1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t29-cntr01`（已清理） | T03、T05、T06 通过 |
| T24 分块资源通信 | Wave D2 | `opencode-go/deepseek-v4.1-flash` | 已完成 | `oc-t24-chnk01`（已清理） | T05、T17、T20、T23 通过 |
| T25 能力授权与代理路由 | Wave D2 | `opencode-go/muse-spark-1.3-contributor` | 已完成 | `oc-t25-cap001`（已清理） | T06、T11、T14、T20 通过 |
| T28 诊断与健康治理 | Wave D2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t28-diag01`（已清理） | T07、T09、T10、T11、T18 通过 |
| T26 文件网络与凭据能力 | Wave D3 | `opencode-go/hy4-flash` | 已完成 | `oc-t26-file01`（已清理） | T13、T23、T25 通过 |
| T27-01 原生监听与权限状态适配 | Wave D3 | `opencode-go/deepseek-v4.1-flash` | 已完成 | `oc-t27-adapt01`（已清理） | T09、T10、T25 通过 |
| T27-02 热键注册及冲突检测 | Wave D4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t2702-hot01`（已清理） | T27-01 通过 |
| T27-03 输入 Tap 与事件投递 | Wave D4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t2703-tap01`（已清理） | T27-01 通过 |
| T27-04 屏幕采集与受管窗口原语 | Wave D4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t2704-scr01`（已清理） | T27-01 通过 |
| T27-05 应用发现、上下文与激活原语 | Wave D5 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t2705-appl01`（已清理） | T27-01 通过 |
| T27-06 系统剪贴板访问与变化原语 | Wave D5 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t2706-clip01`（已清理） | T27-01 通过 |

Wave D1（T22、T23、T29）已由 `t3v` 接管完成统一验收并清理全部 helper 终端（`t3q`、`t3r`、`t3s`）：`xcodegen generate` 与 `Scripts/check-module-boundaries.sh --self-test` 通过，`StreamingBackpressureTests` 6/6 连跑 3 次全过，`MacToolPlatformTests` **520/520** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：① T22 交付泵入队泛醒误退出死锁（生产修复 `BoundedStreamChannel.nextChunkForDelivery` 循环重查，诊断见 `oc-t22-strm01-diagnosis.md`）与进度节流用例虚拟时钟未达窗口末尾的测试修复；② T23 复核确认 `ResourceObjectStore.append` 逐块 SHA-256 校验为规格必需的生产修复（`invalidState` 先于配额检查）；③ T29 上传方法冻结为 `upload-object`（驼峰与 `MethodID` 命名空间规则冲突，已在契约与测试中注明）。Wave D2（T24、T25、T28）已启动三路并行，完成后由 `t3v` 统一验证。

Wave D2（T24、T25、T28）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t41`、`t42`、`t43`）：`check-module-boundaries.sh --self-test` 通过，`MacToolPlatformTests` **546/546** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：T25 测试文件一处类型误用（`ProviderID` 改为 `PluginID`，第 341 行错误为级联推断失败），无生产代码改动。

Wave D3（T26、T27-01）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t47`、`t48`）：`check-module-boundaries.sh --self-test` 通过，`MacToolPlatformTests` **567/567** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：① `NetworkEgressResponse` 补公共初始化器；② `CredentialUse` 补遮蔽描述防止默认反射泄漏秘密；③ 测试假后端补父目录创建、网络用户信息用例改为断言校验拒绝。自本波次起后续新启动 helper 统一使用 `opencode-go/muse-ember-1.1-free`。

Wave D4（T27-02、T27-03、T27-04）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t4d`、`t4f`、`t4g`）：`check-module-boundaries.sh --self-test` 通过，`MacToolPlatformTests` **603/603** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：T27-02 测试假后端成员重名（存储属性改名 `registerCalls`），无生产代码改动。

Wave D5（T27-05、T27-06）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t4k`、`t4m`）：`check-module-boundaries.sh --self-test` 通过，`MacToolPlatformTests` **642/642** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：T27-05 测试 `XCTUnwrap` 异步自动闭包改为两步解包，无生产代码改动。

**Phase D（T22–T29）至此全部完成**：T22 流式背压、T23 资源租约、T24 分块资源通信、T25 能力授权、T26 文件网络凭据、T27-01~06 原生监听与系统原语、T28 诊断健康、T29 服务契约均已验收，平台测试累计 642/642。本批次未提交、未推送；下一阶段（T30 起）待规划。

## 第五批次：E 阶段插件包与开发工具（T30–T38，分波次推进）

- 策略：按依赖分波次（E1: T30+T31 并行；E2: T32 安装事务；其后 T33/T34、T35、T36、T37、T38 依次解锁），严格目录隔离，统一由 `t3v` 执行完整性/边界/全套测试；真实签名、真实系统能力与真实安装目录均经可注入缝隙，测试默认使用假后端与临时目录。
- 模型策略：后续新启动 helper 统一使用 `opencode-go/muse-ember-1.1-free`。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T30 包完整性与发布者验证 | Wave E1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t30-pkg001`（已清理） | T04、T05、T07 通过 |
| T31 插件管理数据持久化 | Wave E1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t31-mgmt01`（已清理） | T08、T13 通过 |
| T32 安装与首次激活事务 | Wave E2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t32-inst01`（已清理） | T30、T31 通过 |
| T33 更新与数据恢复事务 | Wave E3 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t33-upd001`（已清理） | T32 通过 |
| T34 卸载与数据保留 | Wave E3 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t34-unin01`（已清理） | T32 通过 |
| T35 独立开发宿主与 profile | Wave E4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t35-devhost`（已清理） | T12、T13、T20、T25 通过 |
| T36 创建校验与打包工具 | Wave E5 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t36-pkgtool`（已清理） | T30 通过 |
| T37 开发调试与重载工具 | Wave E6 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t37-dev001`（已清理） | T35、T36 通过 |
| T38 合规测试运行器 | Wave E7 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t38-runner01`（已清理） | T36 通过 |

Wave E1（T30、T31）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t4q`、`t4r`）：`check-module-boundaries.sh --self-test` 通过，`MacToolPlatformTests` **680/680** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：`DirectoryPackageFileSystemBackend` 补 `PackageFileSystemBackend` 协议一致性声明（生产修复）。

Wave E2（T32）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t4w`）：`MacToolPlatformTests` **695/695** 用例全部通过，宿主核心测试 **175/175** 用例全部通过，本波次无接管修复。

Wave E5（T36）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t56`）：`MacToolPlatformTests` 736/736、`MacToolPluginToolTests` 18/18、宿主核心测试 175/175 全部通过，工具二进制冒烟（new→validate→package→verify→篡改拒绝）通过，模块边界自验证通过。接管集成记录：工具测试改为独立测试束直编核心源（排除 `@main`）并从平台测试目标排除该文件；补 `ManifestFixtures` 入新目标源；同轮修复 T22 慢消费用例的交付序号断言竞态（移至 `finish` 之后）。

Wave E6（T37）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t5f`）：`MacToolPlatformTests` 736/736、`MacToolPluginToolTests` 33/33、宿主核心测试 175/175 全部通过，工具冒烟（help 含 dev、无参报错、原生未配置诚实拒绝）符合口径。接管记录：新测试文件加入平台测试排除名单；`UnconfiguredDevNativeRebuilder` 改为最终类；修正一处日志期望文案。

Wave E7（T38）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t5k`）：`MacToolPlatformTests` 736/736、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过，工具二进制冒烟：`test` 三模（native/external/all）真实子进程 5/5 双模一致全过、隐藏入口不出现在帮助且拒绝参数。接管集成记录：保留测试目标依赖增行；新测试文件加入平台测试排除名单；工具文件编译修复（Equatable 一致性、泛型 Box 外移、MainActor 装配、模块构造 `try`、JSONNumber 编码）。

**Phase E（T30–T38）至此全部完成**：包完整性、管理持久化、安装/更新/卸载事务、开发宿主、打包工具、开发重载、合规运行器均已验收。下一阶段 F（T39–T43 宿主界面与声明式扩展）待启动。

Wave F1（T39）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t5s`）：`MacToolPlatformTests` **747/747**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过（其一轮核心测试的性能预算失败经单跑复验确认为机器负载偶发），模块边界自验证通过。接管集成记录：生产激活器补 `@MainActor`；修复 `PipeFrameTransport` 既有潜伏崩溃（并发关闭时 `availableData` 抛异常，改 POSIX 错误返回式读取）；修正 T39 超时用例假激活器同步（取消前登记复查 + 停用已进入等待）。

Wave F2（T40、T42）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t6b`、`t69`）：`MacToolPlatformTests` **783/783**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过，模块边界自验证通过。接管集成记录：MacTool target 补 `PluginUI` 依赖；修复菜单键掩码属性名与 App 激活标签、两测试文件隔离/await 闭包编译问题；修复既有外部桥接取消用例的屏障等待竞态（夹具屏蔽取消 + 等待后显式检查）。

Wave F3（T41）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t6r`）：`MacToolPlatformTests` **798/798**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：解码器控制字符判断改标量值域（`isControl` 属性不存在）。

## 第六批次：F 阶段宿主界面与声明式扩展（T39–T43，分波次推进）

- 策略：F1 T39 宿主组装单任务（核心逻辑入 PluginKernel 可测，生产 App 薄接线）；F2 T40 与 T42 并行（均依赖 T39，目录隔离）；F3 T41（依赖 T39）；F4 T43（依赖 T41）。
- 模型策略：后续新启动 helper 统一使用 `opencode-go/muse-ember-1.1-free`。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T39 宿主组装与应用生命周期 | Wave F1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t39-host01`（已清理） | T12、T14、T20、T25、T31 通过 |
| T40 动态菜单快捷键与命令入口 | Wave F2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t40-menu01`（已清理） | T39 通过 |
| T42 插件管理页面 | Wave F2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t42-mgmtpg01`（已清理） | T39 通过 |
| T41 设置与声明式工具界面 | Wave F3 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t41-decl01`（已清理） | T39 通过 |
| T43 声明式工作流执行器 | Wave F4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t43-workflow01`（已清理） | T41 通过 |

Phase F（T39–T43）至此全部完成：宿主组装、动态菜单、设置声明式界面、管理页面、工作流执行器均已验收。下一阶段 G（T44–T55 业务插件与 Provider 接入）按波次推进。

## 第七批次：G 阶段业务插件与 Provider 接入（T44–T55，分波次推进）

- 策略：G1 并行 T46（剪贴板领域）+ T48（截图会话）；G2 并行 T44+T45（启动器/输入增强原生插件模块）；G3 T47（剪贴板界面接线）；G4 T49-01~04（截图编辑接口四子任务并行）；G5 T50；G6 并行 T51+T52+T53（首批 OCR/翻译/上传 Provider，真实服务经注入后端缝隙+本地适配器，测试默认假后端）；G7 T54（截图服务入口接线）；G8 T55（Provider 名单其余实现以数据驱动注册表+全名单契约一致性测试收敛，真实账户验收留待凭据就绪后另行执行并如实标注）。
- 模型策略：后续新启动 helper 统一使用 `opencode-go/muse-ember-1.1-free`。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T46 剪贴板领域与存储接口 | Wave G1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t46-clipdom01`（已清理） | T07、T13、T23、T25 通过 |
| T48 截图采集与会话边界 | Wave G1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t48-shot001`（已清理） | T11、T23、T27、T39、T40 通过 |
| T44 启动器插件接入 | Wave G2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t44-launch01`（已清理） | T41 通过 |
| T45 输入增强插件接入 | Wave G2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t45-input01`（已清理） | T41 通过 |
| T47 剪贴板界面与命令接入 | Wave G3 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t47-clippanel01`（已清理） | T46 通过 |
| T49 截图编辑与图像导入接口 | Wave G4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t49-editor01`（已清理） | T48 通过 |
| T50 长截图钉图与 Finder 工具接入 | Wave G5 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t50-longshot01`（已清理） | T49 通过 |
| T51 首个 OCR Provider | Wave G6 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t51-ocr01`（已清理） | T29 通过 |
| T52 首个翻译 Provider | Wave G6 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t52-trans01`（已清理） | T29 通过 |
| T53 首个上传 Provider 与协调器 | Wave G6 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t53-upload01`（已清理） | T29 通过 |
| T54 全部截图服务入口接通 | Wave G7 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t54-entrances01`（已清理） | T50、T51、T52、T53 通过 |
| T55 Provider 名单补齐 | Wave G8 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t55-directory01`（已清理） | T51、T52、T53 通过 |

**Phase G（T44–T55）至此全部完成**：启动器/输入增强原生插件、剪贴板领域与面板、截图会话与编辑接口、长截图钉图、首批三 Provider、截图服务枢纽、其余 17 个 Provider 数据驱动补齐均已验收（真实账户验收待凭据就绪后另行执行，代码内均冻结诚实边界）。下一阶段 H（T56–T60 平台交付验收）按波次推进。

## 第八批次：H 阶段平台交付验收（T56–T60，分波次串行）

- 策略：H1 T56 端到端验收（自动化用例 + 验收报告）；H2 T57 业务回归（四类插件回归用例 + 报告）；H3 T58 性能与资源预算（预算测试 + 基线文档）；H4 T59 开发者交付包（指南/兼容矩阵文档）；H5 T60 发布检查与文档同步（全量复验 + 发布就绪报告）。各波次单任务串行，统一由 `t3v` 验证。
- 模型策略：后续新启动 helper 统一使用 `opencode-go/muse-ember-1.1-free`。

| 任务 | 波次 | 模型 | 状态 | 执行者 | 解锁条件 |
| --- | --- | --- | --- | --- | --- |
| T56 包与宿主端到端验收 | Wave H1 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t56-e2e01`（已清理） | T33、T34、T38、T40、T41、T42 通过 |
| T57 四类业务插件回归 | Wave H2 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t57-regression01`（已清理） | T56 通过 |
| T58 性能与资源预算验收 | Wave H3 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t58-perfbudget01`（已清理） | T57 通过 |
| T59 开发者交付包 | Wave H4 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t59-delivery01`（已清理） | T56 通过 |
| T60 发布检查与文档同步 | Wave H5 | `opencode-go/muse-ember-1.1-free` | 已完成 | `oc-t60-release01`（已清理） | T57、T58、T59 通过 |

Wave G8（T55）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t8r`）：`MacToolPlatformTests` **1025/1025**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：测试断言 await 绑定化（约 30 处）与集合期望修正，无生产语义改动。

Wave G1（T46、T48）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t71`、`t72`）：`MacToolPlatformTests` **859/859**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：两测试文件断言自动闭包内 await 改为先绑定再断言，无生产代码改动。

Wave G2（T44、T45）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t77`、`t78`）：`MacToolPlatformTests` **905/905**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：T45 测试断言辅助自动闭包求值方式修正（生产工厂校验经探针验证无缺陷）；同轮修复既有 ExternalExecutorBridgeTests 取消夹具竞态（屏蔽取消等待 + 显式检查）。

Wave G3（T47）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t7k`）：`MacToolPlatformTests` **923/923**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：控制器任务泛型推断显式化；测试断言 await 绑定化（约 40 处）与集合期望修正，无核心语义改动。

Wave G5（T50）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t7z`）：`MacToolPlatformTests` **958/958**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：溢出加法标签误用修正（3 处）；测试断言 await 绑定化（约 30 处），无核心语义改动。

Wave G6（T51、T52、T53）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t85`、`t86`、`t87`）：`MacToolPlatformTests` **1001/1001**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：三测试文件断言 await 绑定化与集合/可选期望修正、目的地入参补 `Set` 包装，无生产语义改动。首批 Provider 真实服务调用仍经注入缝隙（测试假后端），真实账户验收待凭据就绪。

Wave G7（T54）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t8f`）：`MacToolPlatformTests` **1014/1014**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：枢纽耗时截断改四舍五入（生产修复）；测试断言 await 绑定化与补 `try`（约 50 处）。

Wave G4（T49）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t7t`）：`MacToolPlatformTests` **940/940**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：测试断言 await 绑定化（约 10 处）；夹具租约观察者改强持有（弱引用致签发通知丢失），无生产代码改动。

Wave F4（T43）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t6w`）：`MacToolPlatformTests` **822/822**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：测试辅助参数次序与汇点输出期望修正，无生产代码改动。

Wave E3（T33、T34）已完成并通过 `t3v` 统一验收、清理全部 helper 终端（`t4z`、`t50`）：`check-module-boundaries.sh --self-test` 通过，`MacToolPlatformTests` **726/726** 用例全部通过，宿主核心测试 **175/175** 用例全部通过。接管修复记录：T33 测试辅助断言在恢复前误判日志状态（增加 `expectJournalEmpty` 参数），无生产代码改动。

Wave E4（T35）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t53`）：`MacToolPlatformTests` **736/736** 用例全部通过，宿主核心测试 **175/175** 用例全部通过，`MacToolDevHost` 应用构建成功。接管修复记录：开发宿主 target 补依赖 `CoreTypes`、`ServiceContracts`（静态链接传递符号）。

Wave H1（T56）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t8y`）：`MacToolPlatformTests` **1032/1032**（新增端到端验收 7 例全过）、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：验收测试三处断言自动闭包内 await 改为先绑定，无生产代码改动（端到端链路零缺陷通过）。

Wave H2（T57）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t92`）：`MacToolPlatformTests` **1039/1039**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：回归测试类补 `@MainActor` 与断言 await 绑定化（约 10 处），无生产代码改动（四类业务零缺陷通过）。

Wave H3（T58）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t98`）：`MacToolPlatformTests` **1046/1046**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过。接管修复记录：测试断言 await 绑定化（约 40 处）；预算文档实测值由父终端回填（Apple M4 / macOS 27.2.1 / Xcode 27.2，50 插件冷启动整用例 0.081s）。

Wave H4（T59）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t9d`）：`MacToolPlatformTests` 1046/1046、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过，示例包 `validate` 冒烟通过（declarative 示例 `com.example.declarative-template@0.1.0`），模块边界自验证通过。本波次无接管修复。

Wave H5（T60）已完成并通过 `t3v` 统一验收、清理 helper 终端（`t9g`）：`MacToolPlatformTests` **1046/1046**、`MacToolPluginToolTests` 42/42、宿主核心测试 175/175 全部通过，模块边界自验证通过；发布检查独立复跑确认——脚本语法与版本校验自测全过、版本校验 v1.1.1 一致、DMG 干跑通过、`release-readiness.sh` 退出 1（production 5 项密钥缺失，诚实未通过）、构建产物 arm64 已核。本波次无接管修复。

**Phase H（T56–T60）与全部规划任务（T01–T60）至此全部完成**：最终验证基线为平台测试 1046/1046、工具测试 42/42、宿主核心测试 175/175。遗留待办均为诚实边界而非未完成实现：生产签名/公证密钥配置、真实服务账户验收、TCC 人工验收、CPU/RSS 数值定标——详见 `docs/release-readiness.md`。CI 工具测试门禁已补齐。tag `v1.1.1` 仍指向 `aa64925`，是否重新打标由主线决定。

## 交接材料

- [完整任务清单](plugin-implementation-tasks.md)
- T01 下发任务书（内部任务文档，不随仓库公开）
- 完整执行报告约定写入 `oc-t01-a8bfaa21-report.md`，收到后核对代码与验证结果。

## 执行边界

T01 可修改 `project.yml`、独立模块源码、必要测试入口、构建检查与 CI，不修改 README、设计文档和四类业务功能。已有未提交内容保留，不提交、不推送、不自行换分支。

执行者完成后发送五行摘要和报告路径。协调者读取报告、检查文件与差异，必要时另派独立 opencode 审阅或验证。只有证据符合任务验收条件才完成任务并启动依赖任务；完成的 helper 在收集结果后清理。最多三个并发 helper，不使用规定以外的模型。

## T01 首轮验收

已独立读取 `.xcresult`：平台测试 6/6、原核心测试 175/175 通过。边界脚本在临时副本中未检出 `@_exported import AppKit`，待修正。平台适配层 AppKit 允许范围与自引用测试同时交由独立 helper `oc-review-d2ec10d0` 审阅；T02 暂不启动。
