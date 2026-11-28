# 剪贴板性能基准

由 `Scripts/benchmark-clipboard.sh` 生成，2026-11-28 08:44 CST，
设备：Apple M4，27.2.1，Xcode 27.2。

| 指标 | 结果 |
| --- | --- |
| poll-latency-legacy | mean 330.00 ms, 140 wakeups / 70 s |
| poll-latency-adaptive | mean 67.50 ms, 478 wakeups / 70 s |
| poll-wakeups-idle-legacy | 260 / 130 s |
| poll-wakeups-idle-adaptive | 469 / 130 s |
| capture-legacy-reload | mean 2.53 ms |
| capture-incremental-insert | mean 0.04 ms |
| capture-saved | 98.37 % of main-thread work per copy |
| poll-changecount-read | 0.63 µs per read (checksum 324000) |
| seed | 5000 entries (1000 images) in 260.28 ms |
| search[剪贴板性能] | mean 2.81 ms, max 2.97 ms |
| search[会议] | mean 2.95 ms, max 3.10 ms |
| search[纪要] | mean 2.49 ms, max 2.54 ms |
| search[第 100 条] | mean 0.15 ms, max 0.18 ms |
| search[release] | mean 2.33 ms, max 2.38 ms |
| search[benchmark] | mean 2.29 ms, max 2.31 ms |
| search[alpha] | mean 2.29 ms, max 2.30 ms |
| search[截图] | mean 0.70 ms, max 0.73 ms |
| search[不存在的词条] | mean 0.03 ms, max 0.03 ms |
| search-all | n=90 mean 1.78 ms, p50 2.30 ms, p95 2.96 ms |
