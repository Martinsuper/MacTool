# 剪贴板性能基准

由 `Scripts/benchmark-clipboard.sh` 生成，2026-11-28 05:36 CST，
设备：Apple M4，27.2.1，Xcode 27.2。

| 指标 | 结果 |
| --- | --- |
| poll-latency-legacy | mean 330.00 ms, 140 wakeups / 70 s |
| poll-latency-adaptive | mean 67.50 ms, 478 wakeups / 70 s |
| poll-wakeups-idle-legacy | 260 / 130 s |
| poll-wakeups-idle-adaptive | 469 / 130 s |
| capture-legacy-reload | mean 2.80 ms |
| capture-incremental-insert | mean 0.07 ms |
| capture-saved | 97.44 % of main-thread work per copy |
| poll-changecount-read | 0.59 µs per read (checksum 308000) |
| seed | 5000 entries (1000 images) in 270.87 ms |
| search[剪贴板性能] | mean 3.06 ms, max 3.33 ms |
| search[会议] | mean 3.18 ms, max 3.28 ms |
| search[纪要] | mean 2.66 ms, max 2.80 ms |
| search[第 100 条] | mean 0.15 ms, max 0.22 ms |
| search[release] | mean 2.60 ms, max 2.72 ms |
| search[benchmark] | mean 3.13 ms, max 5.42 ms |
| search[alpha] | mean 2.53 ms, max 2.69 ms |
| search[截图] | mean 0.75 ms, max 0.87 ms |
| search[不存在的词条] | mean 0.03 ms, max 0.03 ms |
| search-all | n=90 mean 2.01 ms, p50 2.57 ms, p95 3.26 ms |
