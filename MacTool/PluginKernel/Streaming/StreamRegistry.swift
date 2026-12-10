//
// StreamRegistry.swift
// MacTool 插件平台 · PluginKernel 模块 · Streaming
//
// 流注册表与归属核验（T22；docs/plugin-implementation-tasks.md T22；
// docs/plugin-sdk-protocol.md 第 5、8.1、10 节）：
// - 流由宿主分配并随调用授权：allocate 把 StreamID 绑定到操作与
//   `CallOptions.bodyConsumer` 形态的消费回调（插件不能自行声明任意流）；
// - 归属核验：未分配 → invalidState；跨操作越权 → permissionDenied；
//   已结束流由通道拒绝（invalidState / 中止原因）；
// - handleStreamAppend：外部 `stream.append` 入站回调的统一入口
//   （方便接入 T20 执行器桥接）——核验归属、显式 seq 校验、单块
//   32 KiB 配额，交付有界消费者后返回 ack（StreamAppendResult）；
// - 消费回调失败经 cancellationDispatcher 级联请求/通知所属
//   ManagedOperation 取消（dispatcher 由执行器桥接提供，内部可直接
//   调用操作句柄的取消登记）；
// - close(operationID:)：操作终结时收敛该操作名下全部流（先中止再
//   移除，交付泵随之退出，不残留挂起任务）。
//

import Foundation
import PluginSDK

/// 流注册表：操作名下的流通道登记、归属核验与入站追加入口。
public final class StreamRegistry: @unchecked Sendable, CustomStringConvertible {
    /// 取消级联回调：流因消费回调失败而中止时触发（执行器桥接据此
    /// 请求/通知所属操作取消；确认不代表终态）。
    private let cancellationDispatcher: (@Sendable (OperationID, String) -> Void)?

    private let lock = NSLock()
    /// 操作 → 流通道登记表。
    private var channels: [OperationID: [StreamID: BoundedStreamChannel]] = [:]
    /// 流标识 → 归属操作集合（跨操作越权核验索引）。
    private var streamOwners: [StreamID: Set<OperationID>] = [:]

    /// 公开构造：`cancellationDispatcher` 可缺省（测试或未接线场景）。
    public init(cancellationDispatcher: (@Sendable (OperationID, String) -> Void)? = nil) {
        self.cancellationDispatcher = cancellationDispatcher
    }

    // MARK: - 分配

    /// 分配流：把 StreamID 绑定到操作与正文消费回调；同操作重复分配
    /// 同一流抛 `PluginError`（kind: invalidState）。
    @discardableResult
    public func allocate(
        streamID: StreamID,
        operationID: OperationID,
        capacity: Int = ProtocolQuotas.maxUnackedStreamChunksPerStream,
        consumer: @escaping @Sendable (StreamID, String) async throws -> Void
    ) throws -> BoundedStreamChannel {
        lock.lock()
        let duplicate = channels[operationID]?[streamID] != nil
        lock.unlock()
        guard !duplicate else {
            throw PluginError.invalidState(
                "流已分配（streamID: \(streamID.rawValue), "
                    + "operationID: \(operationID.rawValue)）"
            )
        }
        let channel = try BoundedStreamChannel(
            streamID: streamID,
            operationID: operationID,
            capacity: capacity,
            consumer: consumer,
            onAbort: { [weak self] in
                self?.cancellationDispatcher?(
                    operationID, "流式正文消费中止，请求取消所属操作"
                )
            }
        )
        lock.lock()
        if channels[operationID]?[streamID] != nil {
            lock.unlock()
            throw PluginError.invalidState(
                "流已分配（streamID: \(streamID.rawValue), "
                    + "operationID: \(operationID.rawValue)）"
            )
        }
        channels[operationID, default: [:]][streamID] = channel
        streamOwners[streamID, default: []].insert(operationID)
        lock.unlock()
        return channel
    }

    // MARK: - 追加与完成

    /// 追加正文：核验归属后交由通道校验配额与序号。
    /// `seq` 为 nil 时由通道维护序号（内核/SDK events 路径）；
    /// `awaitDelivery` 为 true 时挂起至交付完成（ack 语义）。
    public func append(
        text: String,
        seq: Int64?,
        streamID: StreamID,
        operationID: OperationID,
        awaitDelivery: Bool
    ) async throws {
        let channel = try requireChannel(streamID: streamID, operationID: operationID)
        if let seq {
            try await channel.append(text, seq: seq, awaitDelivery: awaitDelivery)
        } else {
            try await channel.append(text, awaitDelivery: awaitDelivery)
        }
    }

    /// 外部 `stream.append` 入站回调（T20 执行器桥接接入点）：
    /// 核验归属、显式 seq 校验、单块配额；交付有界消费者后返回确认
    /// （ackSeq 为已交付的请求序号）。
    public func handleStreamAppend(_ params: StreamAppendParams) async throws -> StreamAppendResult {
        try await append(
            text: params.text,
            seq: params.seq,
            streamID: params.streamID,
            operationID: params.context.operationID,
            awaitDelivery: true
        )
        return try StreamAppendResult(
            json: .object([
                "operationID": .string(params.context.operationID.rawValue),
                "streamID": .string(params.streamID.rawValue),
                "ackSeq": .number(.int(params.seq))
            ]),
            path: .root
        )
    }

    /// 结束流：等待交付完毕后校验 `lastSeq` 与实际收到的最后一个序号
    /// 完全一致；不一致拒绝提交（报告缺失）。
    public func finish(
        streamID: StreamID, operationID: OperationID, lastSeq: Int64
    ) async throws {
        let channel = try requireChannel(streamID: streamID, operationID: operationID)
        try await channel.finish(lastSeq: lastSeq)
    }

    // MARK: - 中止与收敛

    /// 中止单个流（显式取消或诊断路径）。
    public func abort(streamID: StreamID, operationID: OperationID, reason: String) {
        lock.lock()
        let channel = channels[operationID]?[streamID]
        lock.unlock()
        channel?.abort(cause: PluginError.cancelled(
            "流已中止（\(reason)）", operationID: operationID
        ))
    }

    /// 中止某操作名下全部流（操作取消/期限/断线时的收敛入口）。
    public func abortAll(operationID: OperationID, reason: String) {
        lock.lock()
        var targets: [BoundedStreamChannel] = []
        if let dictionary = channels[operationID] {
            targets = Array(dictionary.values)
        }
        lock.unlock()
        for channel in targets {
            channel.abort(cause: PluginError.cancelled(
                "操作终结，流已中止（\(reason)）", operationID: operationID
            ))
        }
    }

    /// 关闭操作名下全部流：先中止再移除登记（幂等；交付泵随之退出）。
    public func close(operationID: OperationID, reason: String = "操作已终结") {
        abortAll(operationID: operationID, reason: reason)
        lock.lock()
        let removed = channels.removeValue(forKey: operationID) ?? [:]
        for streamID in removed.keys {
            if var owners = streamOwners[streamID] {
                owners.remove(operationID)
                if owners.isEmpty {
                    streamOwners.removeValue(forKey: streamID)
                } else {
                    streamOwners[streamID] = owners
                }
            }
        }
        lock.unlock()
    }

    // MARK: - 查询

    /// 指定流已交付的最大序号；流不存在返回 nil。
    public func lastDeliveredSeq(streamID: StreamID, operationID: OperationID) -> Int64? {
        lock.lock()
        let channel = channels[operationID]?[streamID]
        lock.unlock()
        return channel?.lastDeliveredSeq
    }

    /// 结果摘要（第 8.1 节 result.streams：{streamID, lastSeq}，按
    /// streamID 排序）。
    public func deliverySummaries(operationID: OperationID) -> [StreamDeliverySummary] {
        lock.lock()
        let entries = channels[operationID].map { dictionary in
            dictionary.sorted { $0.key.rawValue < $1.key.rawValue }
        } ?? []
        lock.unlock()
        return entries.map { StreamDeliverySummary(streamID: $0.key, lastSeq: $0.value.lastDeliveredSeq) }
    }

    /// 操作名下已登记的流标识（按 rawValue 排序）。
    public func streamIDs(operationID: OperationID) -> [StreamID] {
        lock.lock()
        let identifiers = channels[operationID].map { dictionary in
            dictionary.keys.sorted { $0.rawValue < $1.rawValue }
        } ?? []
        lock.unlock()
        return identifiers
    }

    /// 操作名下已登记的流数量。
    public func streamCount(operationID: OperationID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return channels[operationID]?.count ?? 0
    }

    public var description: String {
        lock.lock()
        defer { lock.unlock() }
        let operations = channels.keys.map { $0.rawValue }.sorted()
        return "StreamRegistry(operations: \(operations), streams: \(streamOwners.count))"
    }

    // MARK: - 内部实现

    /// 归属核验：未分配 → invalidState；跨操作越权 → permissionDenied。
    /// 状态校验（已结束/已中止）交由通道给出精确错误。
    private func requireChannel(
        streamID: StreamID, operationID: OperationID
    ) throws -> BoundedStreamChannel {
        lock.lock()
        let direct = channels[operationID]?[streamID]
        var crossOwner: OperationID?
        if direct == nil, let owners = streamOwners[streamID], !owners.isEmpty {
            crossOwner = owners.min { $0.rawValue < $1.rawValue }
        }
        lock.unlock()
        if let direct { return direct }
        if let crossOwner {
            throw StreamChannelError.crossOperationAccess(
                streamID: streamID,
                claimedOperationID: operationID,
                ownerOperationID: crossOwner
            ).pluginError
        }
        throw StreamChannelError.streamNotAllocated(
            operationID: operationID, streamID: streamID
        ).pluginError
    }
}
