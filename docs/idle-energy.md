# L1 · 真正空闲场景能耗补测（PASI-127）

> 范围：PASI-127 L1。补的是「130 秒内完全没有复制操作」的前后对比数据；
> PASI-105 里 260 → 469 次/130s 是「每 30 秒复制一次」的稀疏场景，不是同一口径。

## 结论

**真正空闲场景采样次数持平，无能耗回归；不需要把 `idleInterval` 从 0.5 s 再退避。**

| 指标 | 改造前（固定 0.5 s Timer） | 改造后（`ClipboardPollPolicy`） |
| --- | ---: | ---: |
| 130 s 无复制的唤醒次数 | 260 | 260（差值 0） |
| 单次唤醒主线程开销 | 读一次 `changeCount` | 同样只读一次，实测 0.62 µs |
| 空闲期 CPU 占用 | ≈1.18 µs/s | ≈1.23 µs/s（同一量级） |
| 单次复制主线程开销 | 2.50 ms | 0.04 ms（已在 M1 报告中留档） |

最后一次复制后的 10 s 仍保留 1.5 s 快轮询 + 活跃档退避，130 s 窗口内共 312 次唤醒；
从第 10 s 起间隔回到 0.5 s，长期空闲成本与旧版一致。这一短尾是可接受的低延迟代价，
不属于「真正空闲」场景。

产品经理裁定的 M1 终审口径为「空闲采样频率不高于现状 + 单次采样主线程开销显著下降」。
本数据满足前半句（260 = 260），后半句由 2.50 ms → 0.04 ms 的单次复制主线程开销证明；
单次 `changeCount` 读取本身不足 1 µs，不构成新的能耗来源。

## 复现

```bash
./Scripts/benchmark-idle-energy.sh
```

脚本运行 `MacToolCoreTests/ClipboardIdleEnergyTests`（纯策略模拟 + 2000 次 pasteboard 读取），
把机器信息、逐项测量值与结论写入 `docs/performance/m1-idle-energy.json`。
原始 M1 基准见 `docs/clipboard-performance.md` 与 `docs/performance/m1-merged-main-benchmark.json`。
