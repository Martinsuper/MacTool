//
// ProcessOperationContext.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 进程侧操作上下文与操作内反向访问器（T19；
// docs/plugin-sdk-protocol.md 第 4、8、10、11 节）：
// - ProcessOperationContext：身份/预算来自宿主线上上下文；取消
//   经 task.cancel（或任务取消）置位，checkCancellation 协作抛错；
//   settings/events/capabilities/resources 全部经反向 RPC 访问宿主；
// - ProcessOperationEvents：progress 发 task.progress 通知，
//   append 发 stream.append 请求并按宿主确认推进序号（每流一个
//   未确认块由单调 claim 保证，失败回滚游标）；
// - ProcessCapabilityClient：capability.request 往返并透传结构化错误；
// - ProcessResourceAccess：resource.create/read/write/seal/retain/
//   release 往返（Base64 分块与 DTO 校验在转换层完成）。
//

import Foundation
import PluginSDK

// MARK: - 线上上下文工厂

/// 由操作上下文提取线上操作上下文（进程侧实现直接携带，外部
/// OperationContext 替身按其身份/预算重建）。
enum ProcessWireContextFactory {
    static func wire(from operation: any OperationContext) -> OperationWireContext {
        if let processContext = operation as? ProcessOperationContext {
            return processContext.wireContext
        }
        return OperationWireContext(
            sessionID: operation.runtime.sessionID,
            generation: operation.runtime.generation,
            operationID: operation.identity.operationID,
            parentOperationID: operation.identity.parentOperationID,
            remainingBudgetMs: operation.remainingBudgetMs
        )
    }
}

// MARK: - 流序号管理

/// 每流已确认序号计数（锁保护；claim → 确认/回滚两段式）。
final class ProcessStreamSequencer: @unchecked Sendable {
    private let lock = NSLock()
    private var confirmed: [StreamID: Int64] = [:]
    private var claimed: [StreamID: Int64] = [:]

    /// 预占下一个序号（≥1）；同一流在途未确认时返回下一值，
    /// 调用方须串行追加（每流一个未确认块的调度由 Handler 保证）。
    func claimNext(for streamID: StreamID) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let next = max(confirmed[streamID] ?? 0, claimed[streamID] ?? 0) + 1
        claimed[streamID] = next
        return next
    }

    /// 确认已交付序号：推进已确认游标并解除预占。
    func confirm(streamID: StreamID, seq: Int64) {
        lock.lock()
        defer { lock.unlock() }
        confirmed[streamID] = max(confirmed[streamID] ?? 0, seq)
        if claimed[streamID] == seq { claimed.removeValue(forKey: streamID) }
    }

    /// 回滚预占（发送失败且宿主未确认时）。
    func rollback(streamID: StreamID, seq: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if claimed[streamID] == seq { claimed.removeValue(forKey: streamID) }
    }

    /// 已确认的最大序号（无确认时为 0）。
    func confirmedSeq(for streamID: StreamID) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return confirmed[streamID] ?? 0
    }
}

// MARK: - 操作上下文

/// 进程侧操作上下文：一次命令/服务调用的身份、预算、取消与出口。
public final class ProcessOperationContext: OperationContext, @unchecked Sendable {
    /// 操作身份。
    public let identity: OperationIdentity
    /// 运行身份。
    public let runtime: RuntimeIdentity
    /// 剩余毫秒预算（只读，来自宿主线上上下文）。
    public let remainingBudgetMs: Int64
    /// 线上操作上下文（反向请求原样携带）。
    public let wireContext: OperationWireContext
    /// 宿主为本调用分配的流（插件不得自行声明任意流）。
    public let allocatedStreams: [StreamDescriptor]

    /// 进度与流式正文出口（反向 task.progress / stream.append）。
    public let events: any OperationEvents
    /// 系统能力代理（反向 capability.request）。
    public let capabilities: any CapabilityClient
    /// 资源句柄与数据租约访问（反向 resource.*）。
    public let resources: any ResourceAccess
    /// 配置快照访问（携带本操作真实上下文）。
    public let settings: any SettingsAccess

    private let sequencer = ProcessStreamSequencer()
    private let lock = NSLock()
    private var cancelledFlag = false

    /// 公开构造：以宿主线上上下文与已分配流装配。
    public init(
        wireContext: OperationWireContext,
        allocatedStreams: [StreamDescriptor] = [],
        channel: BidirectionalRPCChannel
    ) {
        self.identity = OperationIdentity(
            operationID: wireContext.operationID,
            parentOperationID: wireContext.parentOperationID
        )
        self.runtime = RuntimeIdentity(
            sessionID: wireContext.sessionID,
            generation: wireContext.generation
        )
        self.remainingBudgetMs = wireContext.remainingBudgetMs
        self.wireContext = wireContext
        self.allocatedStreams = allocatedStreams
        self.events = ProcessOperationEvents(
            channel: channel,
            wireContext: wireContext,
            allocatedStreams: allocatedStreams,
            sequencer: sequencer
        )
        self.capabilities = ProcessCapabilityClient(channel: channel)
        self.resources = ProcessResourceAccess(channel: channel)
        self.settings = ProcessSettingsAccess(channel: channel, wireContext: wireContext)
    }

    /// 是否已收到取消信号（task.cancel 置位或当前任务已取消）。
    public var isCancelled: Bool {
        lock.lock()
        let flagged = cancelledFlag
        lock.unlock()
        return flagged || Task.isCancelled
    }

    /// 协作取消：置位取消标记（后续 checkCancellation 抛 cancelled）。
    public func cancel() {
        lock.lock()
        cancelledFlag = true
        lock.unlock()
    }

    /// 检查取消；已取消时抛 PluginError（kind: cancelled）。
    public func checkCancellation() throws {
        if isCancelled {
            throw PluginError.cancelled(
                "操作已被取消", operationID: identity.operationID
            )
        }
    }

    /// 已交付流的 lastSeq 摘要（按分配顺序；未追加的流不列出）。
    public func deliveredStreamSummaries() -> [StreamDeliverySummary] {
        allocatedStreams.compactMap { descriptor in
            let seq = sequencer.confirmedSeq(for: descriptor.streamID)
            guard seq >= 1 else { return nil }
            return StreamDeliverySummary(streamID: descriptor.streamID, lastSeq: seq)
        }
    }
}

// MARK: - 事件出口（进度与流式正文）

/// 进程侧操作事件：进度通知与流式正文确认往返。
public final class ProcessOperationEvents: OperationEvents, @unchecked Sendable {
    private let channel: BidirectionalRPCChannel
    private let wireContext: OperationWireContext
    private let allocatedStreamIDs: Set<StreamID>
    private let sequencer: ProcessStreamSequencer

    /// 公开构造（自带流序号状态）。
    public init(
        channel: BidirectionalRPCChannel,
        wireContext: OperationWireContext,
        allocatedStreams: [StreamDescriptor] = []
    ) {
        self.channel = channel
        self.wireContext = wireContext
        self.allocatedStreamIDs = Set(allocatedStreams.map(\.streamID))
        self.sequencer = ProcessStreamSequencer()
    }

    /// 内部构造（与操作上下文共享流序号状态）。
    init(
        channel: BidirectionalRPCChannel,
        wireContext: OperationWireContext,
        allocatedStreams: [StreamDescriptor] = [],
        sequencer: ProcessStreamSequencer
    ) {
        self.channel = channel
        self.wireContext = wireContext
        self.allocatedStreamIDs = Set(allocatedStreams.map(\.streamID))
        self.sequencer = sequencer
    }

    /// 报告进度（task.progress 通知，宿主可合并；失败静默丢弃）。
    public func progress(_ event: ProgressEvent) async {
        guard let params = try? TaskProgressParams(
            context: wireContext,
            fraction: event.fraction,
            message: event.message
        ) else { return }
        try? await channel.sendNotification(
            method: ProtocolMethod.taskProgress.rawValue,
            params: params.jsonRepresentation
        )
    }

    /// 追加流式正文块（stream.append 请求并等待确认）。
    /// 单块 ≤ 32 KiB UTF-8；未由宿主分配的流拒绝；序号由本出口
    /// 维护，宿主确认后才推进，失败回滚游标以便同一序号重试。
    public func append(_ text: String, to stream: StreamID) async throws {
        guard allocatedStreamIDs.contains(stream) else {
            throw PluginError.invalidState(
                "流未由宿主分配，拒绝追加：\(stream.rawValue)",
                operationID: wireContext.operationID
            )
        }
        guard text.utf8.count <= ProtocolQuotas.maxStreamChunkBytes else {
            throw PluginError.quotaExceeded(
                "流块 \(text.utf8.count) 字节超过单块上限 "
                    + "\(ProtocolQuotas.maxStreamChunkBytes)",
                operationID: wireContext.operationID
            )
        }
        let seq = sequencer.claimNext(for: stream)
        let params: JSONValue = .object([
            "context": wireContext.jsonRepresentation,
            "streamID": .string(stream.rawValue),
            "seq": .number(.int(seq)),
            "text": .string(text)
        ])
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.streamAppend.rawValue, params: params
            )
        } catch {
            sequencer.rollback(streamID: stream, seq: seq)
            throw ProcessRPCErrorConversion.pluginError(from: error)
        }
        do {
            let parsed = try StreamAppendResult(json: result, path: .root)
            guard parsed.streamID == stream, parsed.ackSeq == seq,
                parsed.operationID == wireContext.operationID else {
                throw PluginError.invalidState(
                    "stream.append 确认与请求不匹配（stream/seq/operation）",
                    operationID: wireContext.operationID
                )
            }
            sequencer.confirm(streamID: stream, seq: seq)
        } catch let pluginError as PluginError {
            sequencer.rollback(streamID: stream, seq: seq)
            throw pluginError
        } catch {
            sequencer.rollback(streamID: stream, seq: seq)
            throw PluginError.invalidState("stream.append 结果不合法：\(error)")
        }
    }
}

// MARK: - 能力客户端（反向 RPC）

/// 进程侧系统能力代理：经 capability.request 申请已声明能力。
public final class ProcessCapabilityClient: CapabilityClient, @unchecked Sendable {
    private let channel: BidirectionalRPCChannel

    /// 公开构造。
    public init(channel: BidirectionalRPCChannel) {
        self.channel = channel
    }

    /// 发起能力请求；授权取交集由宿主裁决，结构化错误透传。
    public func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "capabilityID": .string(definition.capabilityID.rawValue),
            "input": input
        ])
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.capabilityRequest.rawValue, params: params
            )
        } catch {
            throw ProcessRPCErrorConversion.pluginError(from: error)
        }
        do {
            let parsed = try CapabilityRequestResult(json: result, path: .root)
            return parsed.output
        } catch {
            throw PluginError.invalidState("capability.request 结果不合法：\(error)")
        }
    }
}

// MARK: - 资源访问（反向 RPC）

/// 进程侧资源访问：经 resource.* 往返宿主资源代理。
public final class ProcessResourceAccess: ResourceAccess, @unchecked Sendable {
    private let channel: BidirectionalRPCChannel

    /// 公开构造。
    public init(channel: BidirectionalRPCChannel) {
        self.channel = channel
    }

    private func call(
        method: String, params: JSONValue
    ) async throws -> JSONValue {
        do {
            return try await channel.call(method: method, params: params)
        } catch {
            throw ProcessRPCErrorConversion.pluginError(from: error)
        }
    }

    /// 创建可写资源；需额度与能力批准（宿主执行）。
    public func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "purpose": .string(request.purpose),
            "media": request.media.jsonRepresentation,
            "expectedByteLength": .number(.int(request.expectedByteLength))
        ])
        let result = try await call(
            method: ProtocolMethod.resourceCreate.rawValue, params: params
        )
        do {
            let parsed = try ResourceCreateResult(json: result, path: .root)
            return try ResourceLease(
                resourceID: parsed.resourceID,
                leaseID: parsed.leaseID,
                access: parsed.access,
                byteLength: parsed.byteLength,
                expiresInMs: parsed.expiresInMs
            )
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw PluginError.invalidState("resource.create 结果不合法：\(error)")
        }
    }

    /// 按偏移有界读取；返回带摘要的块与结束标志。
    public func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(request.resourceID.rawValue),
            "leaseID": .string(request.leaseID.rawValue),
            "offset": .number(.int(request.offset)),
            "length": .number(.int(request.length))
        ])
        let result = try await call(
            method: ProtocolMethod.resourceRead.rawValue, params: params
        )
        do {
            let parsed = try ResourceReadResult(json: result, path: .root)
            guard let data = Data(base64Encoded: parsed.dataBase64) else {
                throw PluginError.invalidState("resource.read 数据不是合法 Base64")
            }
            return try ResourceReadChunk(
                data: data, sha256: parsed.sha256, isFinal: parsed.isFinal
            )
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw PluginError.invalidState("resource.read 结果不合法：\(error)")
        }
    }

    /// 按偏移顺序写入并逐块确认。
    public func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(request.resourceID.rawValue),
            "leaseID": .string(request.leaseID.rawValue),
            "offset": .number(.int(request.offset)),
            "dataBase64": .string(request.data.base64EncodedString()),
            "sha256": .string(request.sha256)
        ])
        let result = try await call(
            method: ProtocolMethod.resourceWrite.rawValue, params: params
        )
        do {
            let parsed = try ResourceWriteResult(json: result, path: .root)
            return try ResourceWriteConfirmation(committedOffset: parsed.committedOffset)
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw PluginError.invalidState("resource.write 结果不合法：\(error)")
        }
    }

    /// 校验总长度与摘要，产出不可变只读资源。
    public func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(request.resourceID.rawValue),
            "leaseID": .string(request.leaseID.rawValue),
            "totalByteLength": .number(.int(request.totalByteLength)),
            "sha256": .string(request.sha256)
        ])
        let result = try await call(
            method: ProtocolMethod.resourceSeal.rawValue, params: params
        )
        do {
            let parsed = try ResourceSealResult(json: result, path: .root)
            return try SealedResource(
                resourceID: parsed.resourceID,
                byteLength: parsed.byteLength,
                sha256: parsed.sha256
            )
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw PluginError.invalidState("resource.seal 结果不合法：\(error)")
        }
    }

    /// 申请延长自身持有范围；经宿主批准返回新租约。
    public func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(request.resourceID.rawValue),
            "leaseID": .string(request.leaseID.rawValue),
            "purpose": .string(request.purpose),
            "requestedDurationMs": .number(.int(request.requestedDurationMs))
        ])
        let result = try await call(
            method: ProtocolMethod.resourceRetain.rawValue, params: params
        )
        do {
            let parsed = try ResourceRetainResult(json: result, path: .root)
            return try ResourceRetainedLease(
                newLeaseID: parsed.newLeaseID, expiresInMs: parsed.expiresInMs
            )
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw PluginError.invalidState("resource.retain 结果不合法：\(error)")
        }
    }

    /// 释放租约；幂等，返回释放是否生效。
    public func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        let context = ProcessWireContextFactory.wire(from: operation)
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(request.resourceID.rawValue),
            "leaseID": .string(request.leaseID.rawValue)
        ])
        let result = try await call(
            method: ProtocolMethod.resourceRelease.rawValue, params: params
        )
        do {
            let parsed = try ResourceReleaseResult(json: result, path: .root)
            return parsed.released
        } catch {
            throw PluginError.invalidState("resource.release 结果不合法：\(error)")
        }
    }
}
