# 剪贴板效率闭环：实现说明与实测数据

对应议题：PASI-103（M1-2 开发）。范围：FTS5 检索、监听降延迟降能耗、批量/序列粘贴、历史导入导出与定时备份。

> 说明：Stage 1 架构议题 PASI-102 的 `docs/` 方案文档在本次开工时尚未产出（该议题仍为 `todo`）。本文件记录了实现阶段采用的数据模型、关键流程与回退路径，作为实现契约；若 PASI-102 方案落地后存在差异，以本文件中标注的「可替换点」为准做对齐。

## 一、FTS5 检索

### 1.1 为什么不是默认分词器

SQLite 的 `unicode61` 把一整段连续汉字当作一个 token，`MATCH '效率'` 查不到 `剪贴板效率闭环`。系统 SQLite 不保证编译 ICU，因此采用**写入侧按字切分**：

- 索引列 `entry.search`：小写化；汉字/假名/谚文每个字符之间插入空格；标点折叠为空格；拉丁词保持完整。
  `剪贴板效率` → `剪 贴 板 效 率`，`release notes` → `release notes`。
- 查询侧 `ClipboardSearchTokenizer.matchExpression`：
  - 连续汉字 → 有序短语 + 末字前缀：`"剪 贴 板"*`，因此支持子串与输入中的前缀（`剪贴`、`贴板` 均可命中）；
  - 拉丁词 → 前缀：`"rele"*`；
  - 只放行字母数字，FTS5 语法字符（`"`、`*`、`OR`、`NEAR`）不会进入 MATCH 表达式，避免语法错误与误命中。

### 1.2 表结构与一致性

```sql
CREATE TABLE entry (..., search TEXT NOT NULL DEFAULT '');
CREATE VIRTUAL TABLE entry_fts USING fts5(
    search, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
);
-- entry_ai / entry_ad / entry_au 三个触发器同步索引
```

- 外部内容表（external content）不复制正文，索引与 `entry` 由触发器保持同步；删除、裁剪（`trim`）、导入都无需手动维护 FTS 行。
- `PRAGMA user_version` 1 → 2 迁移：新增 `search` 列、建表建触发器、逐行回填并重建索引；旧库（含从 MacTool 旧版 AppKit 数据库导入的数据）打开后即可搜索。
- **可替换点**：若后续引入 ICU/自定义分词器，只需替换 `ClipboardSearchTokenizer.indexed` 与 `matchExpression`，表结构不变。

### 1.3 失败路径

MATCH 表达式为空（纯符号查询）时返回空结果；MATCH 执行报错时回退到 `instr(lower(title), lower(query))` 子串扫描，保证搜索框不会因为 SQLite 报错而失效。

### 1.4 实测

5000 条（其中 1000 条带 32 KB PNG）内存库，9 类查询 × 10 次：

| 查询 | 平均 | 最慢 |
| --- | --- | --- |
| `剪贴板性能` | 3.06 ms | 3.33 ms |
| `会议` | 3.18 ms | 3.28 ms |
| `纪要` | 2.66 ms | 2.80 ms |
| `第 100 条` | 0.15 ms | 0.22 ms |
| `release` / `benchmark` / `alpha` | ≈2.6 ms | ≈2.7 ms |
| `截图` | 0.75 ms | 0.87 ms |
| `不存在的词条` | 0.03 ms | 0.03 ms |

整体 n=90：平均 2.01 ms，p50 2.57 ms，p95 3.26 ms，远低于 100 ms 门禁。压测脚本：`Scripts/benchmark-clipboard.sh`（生成 `docs/clipboard-benchmark.md`），测试：`MacToolCoreTests/ClipboardPerformanceTests.swift`。

## 二、监听降延迟、降能耗

### 2.1 改造点

1. **自适应轮询**（`ClipboardPollPolicy`）：`NSPasteboard` 没有变更通知，只能轮询 `changeCount`。固定 0.5 s 的重复 Timer 换成一次性 Timer + 每轮重新计算间隔：
   - 活跃 0.15 s；检测到变更后 1.5 s 内 0.1 s 快轮询，连续复制不再等满一个周期；
   - 10 s 无变更回到 0.5 s（与旧版一致），长期空闲不会持续快轮询。
2. **去掉每次复制后的全量 reload**：旧路径每次捕获后读取整库 `entries + collections + membership + phrases` 并重建 SwiftUI 列表；新路径只做一次插入，标记 `entriesStale`，面板打开时再一次性加载。
3. **裁剪按需执行**：`record` 先 `count(*)` 判断是否超过上限，只有真的超限或有按天保留策略时才跑排序删除，正常情况下捕获就是一条 INSERT。

### 2.2 实测

| 指标 | 改造前 | 改造后 |
| --- | --- | --- |
| 检测延迟（12 次复制，均匀到达） | 平均 330 ms | 平均 67.5 ms |
| 单次复制的主线程工作 | 2.80 ms（全量 reload） | 0.07 ms（单条 INSERT） |
| 单次复制主线程工作降幅 | — | 97.4% |
| 一次轮询开销 | 读 `changeCount` | 0.57 µs |

能耗影响：每次复制节省约 2.5 ms CPU；轮询本身即使保持 0.15 s 快节奏，`changeCount` 读取也只约 4 µs/s（单核 0.01% 量级），远小于被移除的 reload 开销。长期空闲（>10 s 无复制）回到旧节奏。

轮询数说明：活跃窗口内唤醒次数增加（约 7 次/秒 vs 2 次/秒；每 30 s 复制一次的场景下 130 s 内 469 次 vs 260 次），单次唤醒只读一个整数，`poll-changecount-read` 实测 0.59 µs，增量约 0.9 µs/s；总 CPU 仍由「每次复制的 reload」主导，改造后显著下降。

## 三、批量 / 序列粘贴

- `ClipboardPastePlanner.orderedSelection`：按面板顺序（固定项在前、最近使用排序）过滤所选记录，不按 Set 的哈希顺序。
- **批量粘贴**：所选文字记录按 `\n` 合并为一条，走 `copyText`，一次 ⌘V 粘贴。
- **序列粘贴**：按顺序逐条写入剪贴板并粘贴到之前的应用，间隔可配（默认 0.6 s，范围 0.1–5 s）；每次粘贴前确认目标应用在前台，失败重试一次，不满足则跳过并继续下一条。
- 入口：完整历史面板「操作」菜单，选中 ≥2 条时可用。

## 四、历史导入导出与定时备份

### 4.1 归档格式

JSON（`ClipboardArchive`），`version` 当前为 1：

```
entries[]      id、title、source、created、lastUsed、pinned、kind、fingerprint、formats[[uti: base64]]
collections[]  id、name
membership[]   collection、entry
phrases[]      id、trigger、values
```

- 导出包含剪贴板原始载荷（图片/RTF/HTML），因此可完整还原，代价是文件体积约为图片原始大小的 1.33 倍（base64）。**本期不做**压缩包/增量导出。
- 导入以 `id` 为键 UPSERT：同一 id 覆盖标题、固定状态与载荷；重新导入同一文件不会产生重复记录。`fingerprint` 冲突时先清空旧行的 fingerprint，避免 UNIQUE 约束导致失败。
- 成员关系仅在集合和目标记录都存在时插入，防止 `foreign_keys=ON` 下的孤立引用。
- 版本号大于支持范围时拒绝导入并提示，不修改现有数据。

### 4.2 定时备份

- 策略（`ClipboardBackupSchedule`）：间隔默认 24 h（0 = 关闭），启动时与每 5 分钟检查一次是否到期；用 `SQLiteBackup`（`sqlite3_backup` API）生成一致性快照，包含 WAL 中未 checkpoint 的数据。
- 文件写入 `~/Library/Application Support/MacTool/Clipboard Backups/Auto-yyyyMMdd-HHmmss.sqlite`，按文件名排序保留最近 N 份（默认 7），多余删除。
- 备份在 utility 优先级的后台任务执行，不阻塞主线程；失败写入 `operationError` 并在设置页提示。

## 五、范围与不做项

- 不做云端同步、跨设备合并（路线图未列入本期）。
- 不做搜索结果高亮、分词词典/自定义词库（FTS5 按字切分已满足中文子串与前缀）。
- 不做压缩归档、增量导出；归档只保证版本 1 的自洽。
- 不改变旧版数据库 `Clipboard.sqlite` 的迁移行为，只在其后追加 FTS 索引。
