//
// ChunkedTransferGate.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Chunked
//
// 分块资源通信的并发窗口门闩（docs/plugin-implementation-tasks.md T24；
// docs/plugin-sdk-protocol.md 第 11、13 节）：
// - 按（资源，方向）独立计数：读取同一资源最多 4 块在途、写入最多
//   1 块在途（`ProtocolQuotas.maxResourceReadsInFlight` /
//   `maxResourceWritesInFlight`）；
// - 两种溢出策略：
//   `.reject`：达到上限立即抛结构化 quotaExceeded（显式拒绝模式）；
//   `.queue`：FIFO 排队等待，释放槽位时直接把槽位交给队首，避免新
//   请求插队饿死已有等待者（背压模式）；
// - 槽位凭据 `ChunkedTransferPermit` 绑定门闩标识，跨门闩释放无效；
//   `release` 幂等且绝不会让在途计数低于真实值；
// - 等待与观测全部由 continuation 主动唤醒（`waitForQueuedChunk`），
//   不使用真实 Task.sleep 或轮询；任务取消时确定性移除等待者。
//

import Foundation
import PluginSDK

// MARK: - 方向与策略

/// 分块传输方向：读取或写入。
public enum ChunkedTransferDirection: String, CaseIterable, Sendable, Hashable {
    /// 读取通道（同一资源最多 4 块在途）。
    case read
    /// 写入通道（同一资源最多 1 块在途，保证偏移不乱序）。
    case write

    /// 诊断显示名。
    public var displayName: String {
        switch self {
        case .read: return "读取"
        case .write: return "写入"
        }
    }
}

/// 并发窗口溢出策略。
public enum ChunkedTransferOverflowPolicy: String, CaseIterable, Sendable, Hashable {
    /// 显式拒绝：达到上限立即返回 quotaExceeded。
    case reject
    /// 排队背压：FIFO 等待可用槽位。
    case queue
}

// MARK: - 槽位凭据

/// 门闩槽位凭据：持有期间占用一个在途块名额，用后必须 `release`。
/// 凭据绑定签发它的门闩标识，防止跨门闩误释放。
public struct ChunkedTransferPermit: Sendable, Hashable {
    /// 签发门闩标识。
    let gateIdentifier: UUID
    /// 占用槽位的数据对象标识。
    public let resourceID: ResourceID
    /// 占用槽位的传输方向。
    public let direction: ChunkedTransferDirection
}

// MARK: - 门闩 actor

/// 分块传输并发门闩 actor：按（资源，方向）限制在途块数。
/// 线程安全（actor）；全部等待均可被任务取消确定性唤醒。
public actor ChunkedTransferGate {
    // MARK: 内部记录

    private struct TransferKey: Hashable {
        let resourceID: ResourceID
        let direction: ChunkedTransferDirection
    }

    private struct WaiterRecord {
        let id: UUID
        let key: TransferKey
        let continuation: CheckedContinuation<ChunkedTransferPermit, Error>
    }

    private struct WatcherRecord {
        let id: UUID
        let key: TransferKey
        let continuation: CheckedContinuation<Void, Error>
    }

    // MARK: 配置与状态

    /// 门闩标识（凭据绑定校验用）。
    public nonisolated let identifier: UUID
    /// 溢出策略。
    public nonisolated let overflowPolicy: ChunkedTransferOverflowPolicy
    /// 同一资源的读取在途上限。
    public nonisolated let maxReadChunksInFlight: Int
    /// 同一资源的写入在途上限。
    public nonisolated let maxWriteChunksInFlight: Int

    private var inFlightChunks: [TransferKey: Int] = [:]
    private var waiters: [WaiterRecord] = []
    private var watchers: [WatcherRecord] = []

    /// 公开构造：窗口上限必须落在 1...`ProtocolQuotas` 冻结值内，
    /// 协商只能收紧、不能放大。
    public init(
        policy: ChunkedTransferOverflowPolicy = .reject,
        maxReadChunksInFlight: Int = ProtocolQuotas.maxResourceReadsInFlight,
        maxWriteChunksInFlight: Int = ProtocolQuotas.maxResourceWritesInFlight
    ) throws {
        guard maxReadChunksInFlight >= 1,
            maxReadChunksInFlight <= ProtocolQuotas.maxResourceReadsInFlight
        else {
            throw PluginError.quotaExceeded(
                "读取在途块上限 \(maxReadChunksInFlight) 必须落在 1..."
                    + "\(ProtocolQuotas.maxResourceReadsInFlight) 内"
            )
        }
        guard maxWriteChunksInFlight >= 1,
            maxWriteChunksInFlight <= ProtocolQuotas.maxResourceWritesInFlight
        else {
            throw PluginError.quotaExceeded(
                "写入在途块上限 \(maxWriteChunksInFlight) 必须落在 1..."
                    + "\(ProtocolQuotas.maxResourceWritesInFlight) 内"
            )
        }
        self.identifier = UUID()
        self.overflowPolicy = policy
        self.maxReadChunksInFlight = maxReadChunksInFlight
        self.maxWriteChunksInFlight = maxWriteChunksInFlight
    }

    // MARK: 获取槽位

    /// 获取一个（资源，方向）槽位：
    /// - 有空闲槽位：立即占用并返回凭据；
    /// - 已满且策略为 `.reject`：立即抛 quotaExceeded；
    /// - 已满且策略为 `.queue`：FIFO 等待，取消时确定性移除等待者。
    public func acquire(
        direction: ChunkedTransferDirection, resourceID: ResourceID
    ) async throws -> ChunkedTransferPermit {
        let key = TransferKey(resourceID: resourceID, direction: direction)
        let limit = limit(for: direction)
        let current = inFlightChunks[key] ?? 0
        if current < limit {
            inFlightChunks[key] = current + 1
            return makePermit(for: key)
        }
        switch overflowPolicy {
        case .reject:
            throw ChunkedResourceError.inFlightLimitExceeded(
                direction: direction, limit: limit, resourceID: resourceID
            )
        case .queue:
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters.append(
                        WaiterRecord(id: waiterID, key: key, continuation: continuation)
                    )
                    resumeSatisfiedWatchersLocked()
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
        }
    }

    // MARK: 释放槽位

    /// 释放槽位：优先把槽位直接交给该（资源，方向）的队首等待者，
    /// 否则递减在途计数。凭据不属于本门闩时静默忽略（幂等）。
    public func release(_ permit: ChunkedTransferPermit) {
        guard permit.gateIdentifier == identifier else { return }
        let key = TransferKey(
            resourceID: permit.resourceID, direction: permit.direction
        )
        if let waiterIndex = waiters.firstIndex(where: { $0.key == key }) {
            let waiter = waiters.remove(at: waiterIndex)
            // 槽位直接转交队首：不先递减再递增，避免新请求插队。
            waiter.continuation.resume(returning: makePermit(for: key))
            return
        }
        let current = inFlightChunks[key] ?? 0
        if current <= 1 {
            inFlightChunks.removeValue(forKey: key)
        } else {
            inFlightChunks[key] = current - 1
        }
    }

    // MARK: 观测与确定性等待

    /// 指定（资源，方向）的当前在途块数。
    public func inFlightChunkCount(
        direction: ChunkedTransferDirection, resourceID: ResourceID
    ) -> Int {
        inFlightChunks[TransferKey(resourceID: resourceID, direction: direction)] ?? 0
    }

    /// 指定（资源，方向）的排队等待者数量。
    public func queuedChunkCount(
        direction: ChunkedTransferDirection, resourceID: ResourceID
    ) -> Int {
        queuedCount(for: TransferKey(resourceID: resourceID, direction: direction))
    }

    /// 确定性等待：直到指定（资源，方向）出现至少一个排队等待者。
    /// 由入队路径主动唤醒，不轮询、不依赖真实睡眠。
    public func waitForQueuedChunk(
        direction: ChunkedTransferDirection, resourceID: ResourceID
    ) async throws {
        let key = TransferKey(resourceID: resourceID, direction: direction)
        if queuedCount(for: key) > 0 { return }
        let watcherID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if queuedCount(for: key) > 0 {
                    continuation.resume(returning: ())
                    return
                }
                watchers.append(
                    WatcherRecord(id: watcherID, key: key, continuation: continuation)
                )
            }
        } onCancel: {
            Task { await self.cancelWatcher(id: watcherID) }
        }
    }

    // MARK: 内部实现

    private func limit(for direction: ChunkedTransferDirection) -> Int {
        switch direction {
        case .read: return maxReadChunksInFlight
        case .write: return maxWriteChunksInFlight
        }
    }

    private func makePermit(for key: TransferKey) -> ChunkedTransferPermit {
        ChunkedTransferPermit(
            gateIdentifier: identifier,
            resourceID: key.resourceID,
            direction: key.direction
        )
    }

    private func queuedCount(for key: TransferKey) -> Int {
        waiters.lazy.filter { $0.key == key }.count
    }

    /// 唤醒已达到排队条件的观测者（调用方持 actor 隔离）。
    private func resumeSatisfiedWatchersLocked() {
        var remaining: [WatcherRecord] = []
        var resumed: [WatcherRecord] = []
        for watcher in watchers {
            if queuedCount(for: watcher.key) > 0 {
                resumed.append(watcher)
            } else {
                remaining.append(watcher)
            }
        }
        watchers = remaining
        for watcher in resumed {
            watcher.continuation.resume(returning: ())
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func cancelWatcher(id: UUID) {
        guard let index = watchers.firstIndex(where: { $0.id == id }) else { return }
        let watcher = watchers.remove(at: index)
        watcher.continuation.resume(throwing: CancellationError())
    }
}
