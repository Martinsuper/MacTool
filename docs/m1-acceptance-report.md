# MacTool M1 回归与验收报告（合入后复跑版）

> 历史报告（2026-11-28）。L1 已由 `idle-energy.md` 补测，L3 已由 `ui-smoke-ocr-upload.md` 补齐；
> L2 的证书发布不再是必需路径，2026-12-01 起默认免证书版。当前收尾状态见 [后续任务完成记录](followup-completion.md)。

> 议题：PASI-105（M1-4 测试与验收）｜迭代：PASI-101（P1-1 / P1-2）
> 执行日期：2026-11-28 08:57–09:01 CST
> 测试对象：`origin/main` @ `296b57b`（PR #9，含 #7 截图 / #8 架构文档 / #9 剪贴板）
> 报告分支：`agent/agent/pasi-105`（在 `90c17fd` 之上，仅文档与数据改动）
> 环境：Apple M4｜macOS 27.2.1｜Xcode 27.2｜SwiftLint 0.65.1｜SwiftFormat 0.64.7（按 `check.yml` 固定版本获取）

## 一、总体结论

**可验收（附 2 项遗留）。**

上一轮结论为「需返工」，其未通过项主要源于当时测试的是尚未合入开发 PR 的分支起点 `90c17fd`。本轮在**合入后的 `main`（`296b57b`）**上重跑全部门禁：核心测试 117/117、UI 冒烟 7/7、SwiftLint 0 违规、SwiftFormat 0 文件待格式化、5000 条含图大库 FTS5 检索 p95 2.84ms（阈值 100ms）。P1-1 / P1-2 共 10 项 AC 中 9 项通过、1 项部分通过，无空项、无未通过项。

两项遗留不阻塞 M1 功能验收，但需在终审时明确处置：**L1 监听「空闲采样次数下降」缺数据支撑**（口径与设计不符）；**L2 beta 发布流水线验证待 PM 确认 tag 名并改造版本校验**（当前 `v1.1.0-beta.1` 无法通过 `release.yml`）。详见第六节。

## 二、测试对象与方法

- 不使用本机 `/Users/duanluyao/claude-workspace/MacTool`（停在 v1.0.5 旧提交且有未提交改动）；从 `origin/main` 检出独立临时工作区，确保与合入后 `main` 字节一致。
- 合并内容核验：PR #7 `db60835`（截图进阶）、PR #8 `f507c53`（架构文档）、PR #9 `296b57b`（剪贴板效率闭环，含 `0a7806d` 的 SwiftLint 拆分）。
- 门禁命令与 CI `check.yml` 同命令（linters 为 CI 固定版本，本地按同版本获取后执行）。

## 三、回归门禁

| 门禁 | 命令 / 入口 | 结果 | 跳过 |
| --- | --- | --- | --- |
| SwiftLint | `swiftlint lint --strict` | 72 文件，**0 violations**（含 0 serious） | — |
| SwiftFormat | `swiftformat --lint .` | **0/72 files require formatting**（3 files skipped） | — |
| 核心测试 | `xcodebuild ... -only-testing:MacToolCoreTests test` | **Executed 117，0 failures（0 unexpected）**，`** TEST SUCCEEDED **` | 0 |
| UI 冒烟 | `./Scripts/run-ui-smoke.sh` | **Executed 7，0 failures**，150.428s，`** TEST SUCCEEDED **` | 0 |

**上一轮 lint 误判已修正**：GitHub `main` 上 `.swiftlint.yml` 与 `.swiftformat` 均存在，`check.yml` 含 `Install linters`（SwiftLint 0.65.1 / SwiftFormat 0.64.7）、`swiftlint lint --strict`、`swiftformat --lint .` 与 core tests 步骤。上一轮「本机无 swiftlint / 仓库无配置 / CI 无 lint 步骤」的结论源于过期检出目录，作废。

核心测试共 17 个测试类，覆盖剪贴板 FTS5 检索/归档/备份/批量粘贴、截图标注渲染与撤销重做、OCR 结果工具、上传签名、恢复导出等；源码中无 `XCTSkip` / `skip()`，日志无 skipped test（仅有 AppIntents 元数据提取 warning，与用例无关）。

UI 冒烟 7 例：`testSettingsPagesAreReachable`、`testUnifiedPermissionCenterAndOverview`、`testQuickPhraseManagement`、`testSettingsVisualAudit`、`testMenuBarPanelVisualAudit`、`testScreenshotEditorOpensWithAnImage`、`testAboutPageCopiesDiagnostics`。日志与 xcresult 留档在临时工作区 `DerivedData/ui-smoke-logs/ui-smoke-20261128-085816.*`（本机留档，不随分支交付）。

## 四、性能基准

### 4.1 口径与入口

- 入口：合入后 `main` 的 `Scripts/benchmark-clipboard.sh`，驱动 `MacToolCoreTests/ClipboardPerformanceTests`。
- 数据集：`ClipboardLibrary(persistent: false)`，5000 条记录，其中 1000 条图片条目；播种 259.20ms。
- 检索：FTS5 索引路径，9 组查询（含中文、前缀、无空格片段、不命中）× 10 次 = 90 个样本；p50/p95 取排序后索引。
- 阈值：p95 < 100ms（PASI-103 AC）。

### 4.2 实测数据

| 指标 | 本轮实测 | 上一轮（requester 本机） | 阈值 / 说明 |
| --- | ---: | ---: | --- |
| 检索 p50 | 2.28 ms | 2.30 ms | — |
| 检索 p95 | 2.84 ms | 2.96 ms | **< 100 ms，达标** |
| 检索 mean（n=90） | 1.74 ms | — | — |
| 单查询 max | 2.99 ms（「会议」） | — | 最慢查询 |
| 播种 5000 条（含 1000 图） | 259.20 ms | — | — |
| 检测延迟：旧固定轮询 → 自适应 | 330.00 → **67.50 ms** | 330 → 67.5 ms | 下降 79.5% |
| 活动期唤醒次数（70s） | 140 → 478 | — | 换取低延迟 |
| 稀疏复制场景空闲唤醒（130s） | 260 → **469** | — | **上升，见 L1** |
| 单次复制主线程开销 | 2.50 → **0.04 ms** | 2.53 → 0.04 ms | 节省 98.45% |
| 单次 `changeCount` 读取 | 0.56 µs | — | checksum 336000 |

数据文件：`docs/performance/m1-merged-main-benchmark.json`（含环境、命令、逐查询数据与结论）；脚本原生输出留档 `docs/clipboard-benchmark.md`。上一轮 `docs/performance/clipboard-search-5000.json` 为「内存字符串过滤」路径的历史数据，已被本轮 FTS5 数据取代，仅作对照。

## 五、AC 逐项结论

口径：`通过` = 合入后 `main` 上有本次运行证据且满足；`部分通过` = 主项达标但有子项缺证据；`未通过` = 缺功能/数据；`豁免` 需写明理由。责任子议题按 PASI-101 分工填写。

### 5.1 P1-1 剪贴板效率闭环（PASI-103）

| # | 验收标准 | 结论 | 证据 | 责任 |
| --- | --- | --- | --- | --- |
| 1 | 5000 条含图库搜索 < 100ms；压测口径与脚本随 PR 提交并附数据 | 通过 | p95 2.84ms；`Scripts/benchmark-clipboard.sh` + `docs/performance/m1-merged-main-benchmark.json` | — |
| 2 | 导出后重新导入，历史/固定/集合/短语完全可还原 | 通过 | `ClipboardArchiveTests.testExportImportRoundTripRestoresEverything`：2 条记录（含图片与多 format）、固定、集合与成员关系、短语逐项断言；重复导入不重复；不支持版本被拒绝；备份调度与保留份数有测试 | — |
| 3 | 监听改造前后延迟与能耗对比数据随 PR 提交 | **部分通过** | 延迟 330→67.5ms、单次复制 2.50→0.04ms 有实测数据；但 AC 中「空闲状态单位时间采样次数下降」无数据支持：`ClipboardPollPolicy.idleInterval = max(0.5, configured)`，真正空闲时与旧 0.5s 定时**持平**；基准的稀疏复制场景唤醒 260→469/130s 反而上升。详见 L1 | PASI-103 |
| 4 | `xcodebuild test` 核心门禁全绿；SwiftLint 无新增告警 | 通过 | 117 tests / 0 failures / 0 skips；`swiftlint lint --strict` 0 violations；`swiftformat --lint .` 0 文件 | — |
| 5 | PR 合入 `main`，PR 描述写明范围、结果与实测数据 | 通过 | PR #9 合入 `296b57b`，CI success；合并处置见父议题 PASI-101 说明 | — |

### 5.2 P1-2 截图标注进阶（PASI-104）

| # | 验收标准 | 结论 | 证据 | 责任 |
| --- | --- | --- | --- | --- |
| 1 | 新标注工具可撤销/重做，导出图片与屏幕所见一致 | 通过 | `ScreenshotAnnotationTests` 对箭头/序号/马赛克/模糊的 marks、undo/redo 与 `render()` 像素一致性断言（undo/redo 前后 `pixels()` 相等）；导出证据 `docs/evidence/pasi-104-annotation-export.png` 随 PR #7 合入 | — |
| 2 | OCR 结果页三个入口可用，翻译回写路径走通 | 通过 | `ScreenshotPreferences.swift:222`「搜索」入口（:226 引擎切换）、:246「恢复原文」、:277「回写译文」；`ScreenshotResultToolsTests` 覆盖搜索 URL 百分号编码/512 截断/空文本禁用、`writeBackTranslation` / `revertToOriginal` / `copyDisplayed` / 空白译文忽略 | — |
| 3 | 上传进度展示与上传历史列表可用 | 通过 | `ScreenshotPreferences.swift:385`、`ScreenshotEditor.swift:344` 的 `ProgressView(value:)`；进度来自 `ScreenshotServices.swift:127` `didSendBodyData`；`UploadHistory` 上限/最近项/0600 原子写/损坏文件隔离与恢复均有测试 | — |
| 4 | `xcodebuild test` 核心门禁全绿；SwiftLint 无新增告警 | 通过 | 同 5.1-4 | — |
| 5 | PR 合入 `main`，PR 描述写明范围、结果与截图证据 | 通过 | PR #7 合入 `db60835`，CI 全绿，附标注导出证据图 | — |

**统计（P1-1 / P1-2 共 10 项）**：通过 9 / 部分通过 1 / 未通过 0 / 豁免 0，无空项。

### 5.3 PM 补充的 M1 里程碑项

| 项 | 验收标准 | 结论 | 证据 / 说明 | 责任 |
| --- | --- | --- | --- | --- |
| B1 | beta 发布流水线验证：打 beta tag 触发 `release.yml`，签名+公证通过，run 链接留档 | **待确认（未执行）** | 见 L2：tag 名未在议题确认；仓库无 beta tag（最新 `v1.0.5`）；按现有版本校验逻辑，`v1.1.0-beta.1` 会被拒绝 | PM + 发布流水线 |

## 六、遗留清单

| 编号 | 遗留项 | 现状与证据 | 建议动作 | 责任 |
| --- | --- | --- | --- | --- |
| L1 | 「空闲采样次数下降」缺数据支撑 | `ClipboardMonitoring.swift` 的 `idleInterval = max(0.5, configured)`，注释明确目标是「空闲成本与旧版持平」；基准稀疏场景 260→469/130s 为上升 | 二选一：①补真正空闲（>10s 无复制）场景数据并说明口径；②将 AC 口径修正为「空闲采样次数不高于现状」并引用持平数据。属口径对齐，非功能缺陷 | PASI-103 + PM 定口径 |
| L2 | beta 发布流水线无法按建议 tag 执行 | `project.yml` `MARKETING_VERSION: 1.0.6`；`verify-release-version.sh --require-tag` 要求 HEAD tag 规范化后**等于** `1.0.6`，且版本正则不接受 `1.1.0-beta.1` 这类预发布后缀；`release.yml` 构建步骤再次校验 `GITHUB_REF_NAME == v$version` | PM 先在议题确认 tag 名；再由发布流水线支持预发布 tag（或改用 `v1.0.6` 正式 tag）后打 tag、取 CI run 链接留档。涉及版本/流水线改造，另开议题处理 | PM + 发布流水线 |
| L3 | UI 用例尚未覆盖 OCR 三入口与上传进度/历史的端到端交互 | 合入后 UI 冒烟 7 例仅验证到截图编辑器可打开；OCR/上传 AC 依据为单元测试 + 代码核验 | 后续补 UI 用例（搜索按钮、回写译文、上传进度条与历史面板），不阻塞本次验收 | PASI-104 / 后续迭代 |

## 七、交付物

- `docs/m1-acceptance-report.md`：本报告（合入后复跑版）。
- `docs/performance/m1-merged-main-benchmark.json`：合入后 `main` 的性能基准数据（含逐查询样本摘要与结论）。
- `docs/clipboard-benchmark.md`：`Scripts/benchmark-clipboard.sh` 原生输出留档。
- 上一轮分支上的 `Scripts/run-clipboard-benchmark.sh`、`MacToolCoreTests/ClipboardPerformanceBenchmark.swift`、`MacToolCoreTests/AnnotationUndoRedoTests.swift` 为旧代码状态下的门禁产物，已被合入后 `main` 的 `Scripts/benchmark-clipboard.sh` 与 `ClipboardPerformanceTests` / `ScreenshotAnnotationTests` 取代，保留仅作历史记录。

## 八、复现命令

```bash
# 在 origin/main（296b57b）的干净工作区：
xcodegen generate --spec project.yml
swiftlint lint --strict                 # 0.65.1
swiftformat --lint .                    # 0.64.7
xcodebuild -project MacTool.xcodeproj -scheme MacTool \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='-' -parallel-testing-enabled NO \
  -only-testing:MacToolCoreTests test
./Scripts/run-ui-smoke.sh
./Scripts/benchmark-clipboard.sh docs/clipboard-benchmark.md
```
