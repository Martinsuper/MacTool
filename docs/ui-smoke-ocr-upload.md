# L3 · OCR / 上传端到端 UI 用例（PASI-127）

> 范围：PASI-127 L3。在 `Scripts/run-ui-smoke.sh` 已有 7 例基础上补 2 例，覆盖
> OCR 结果页三入口（翻译 / 复制 / 搜索）与上传进度、上传历史。

## 新增用例

| 用例 | 交互路径 | 断言 |
| --- | --- | --- |
| `testOCRResultToolsEndToEnd` | 启动带确定性 OCR 文本的结果页 → 复制 → 开始翻译 → 回写译文 → 恢复原文 → 搜索 | 剪贴板文本等于原文；译文出现且「已回写译文」可见；恢复后回到原文；搜索引擎与查询写入测试日志（`bing\t…`） |
| `testUploadProgressAndHistoryEndToEnd` | 编辑器 → 测试上传 → 观察进度 → 结果页 → 关闭 → 上传历史 | 进度条出现且 AX value > 0；结果页显示链接；历史列表含文件名与链接；关闭成功 |

两条用例默认包含在 `./Scripts/run-ui-smoke.sh`（无参数运行整个 `MacToolUITests`）。

## 测试接缝

为避免 CI/本机依赖 Vision、网络、真实浏览器和用户数据，UI smoke 使用仅在
`AppRuntime.isRunningUITest`（`--ui-test-mode`）下生效的接缝：

- `--ui-test-open-ocr`：打开编辑器并把结果页填入固定文本，直接驱动真实按钮；
- `ScreenshotSearch.testOpenHandler`：点击「搜索」不再 `NSWorkspace.open`，而是把
  `engine<TAB>query` 写进 `--ui-test-search-log` 指定的文件供断言；URL 构造仍由
  `ScreenshotResultToolsTests` 单测覆盖；
- `ScreenshotSession.startUITestUpload()`：本地回调模拟进度与成功结果，走与真实上传相同的
  `uploadProgress → UploadHistory.append → 结果页` 路径；上传历史写入 app 自身的临时文件，
  不读写用户 `upload-history.json`；
- 辅助 accessibilityIdentifier 只用于定位（`ocr-*`、`screenshot-upload-progress`、
  `screenshot-uitest-*`、`upload-history-row`），不改变生产交互。

未覆盖：真实云端上传、Vision 识别质量、真实浏览器打开行为。这三项分别由
`UploadSignatureTests` / `ScreenshotCoreTests`、`ScreenshotResultToolsTests` 与人工验收覆盖。

## 执行结果（2026-11-29，Apple M4 / macOS 27.2.1 / Xcode 27.2）

```
./Scripts/run-ui-smoke.sh
  Executed 9 tests, with 0 failures (0 unexpected) in 166.974 seconds
  日志: DerivedData/ui-smoke-logs/ui-smoke-20261129-113612.log
  grep -c skipped -> 0；源码无 XCTSkip / skip()
xcodebuild ... -only-testing:MacToolCoreTests test
  Executed 120 tests, with 0 failures (0 unexpected)
swiftlint lint --strict
  0 violations, 0 serious in 73 files
swiftformat --lint .
  0/73 files require formatting
```

UI 测试入口见 `Scripts/run-ui-smoke.sh`；单用例复跑：
`./Scripts/run-ui-smoke.sh testOCRResultToolsEndToEnd`、
`./Scripts/run-ui-smoke.sh testUploadProgressAndHistoryEndToEnd`。
