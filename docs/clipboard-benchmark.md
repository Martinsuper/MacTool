# 剪贴板性能基准

由 `Scripts/benchmark-clipboard.sh` 在合入后的 `main`（`296b57b`，含 PR #7 / #8 / #9）上生成，2026-11-28 09:00 CST。
设备：Apple M4，macOS 27.2.1，Xcode 27.2。证据详情见 `docs/performance/m1-merged-main-benchmark.json`。

| 指标 | 结果 |
| --- | --- |
| poll-latency-legacy | mean 330.00 ms, 140 wakeups / 70 s |
| poll-latency-adaptive | mean 67.50 ms, 478 wakeups / 70 s |
| poll-wakeups-idle-legacy | 260 / 130 s |
| poll-wakeups-idle-adaptive | 469 / 130 s |
| capture-legacy-reload | mean 2.50 ms |
| capture-incremental-insert | mean 0.04 ms |
| capture-saved | 98.45 % of main-thread work per copy |
| poll-changecount-read | 0.56 µs per read (checksum 336000) |
| seed | 5000 entries (1000 images) in 259.20 ms |
| search[剪贴板性能] | mean 2.70 ms, max 2.87 ms |
| search[会议] | mean 2.84 ms, max 2.99 ms |
| search[纪要] | mean 2.42 ms, max 2.48 ms |
| search[第 100 条] | mean 0.14 ms, max 0.16 ms |
| search[release] | mean 2.28 ms, max 2.30 ms |
| search[benchmark] | mean 2.28 ms, max 2.32 ms |
| search[alpha] | mean 2.32 ms, max 2.43 ms |
| search[截图] | mean 0.69 ms, max 0.73 ms |
| search[不存在的词条] | mean 0.03 ms, max 0.03 ms |
| search-all | n=90 mean 1.74 ms, p50 2.28 ms, p95 2.84 ms |

阈值：FTS5 检索 p95 < 100 ms —— **达标**。
