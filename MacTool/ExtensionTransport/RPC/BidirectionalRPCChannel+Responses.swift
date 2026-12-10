//
// BidirectionalRPCChannel+Responses.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 通道入站通知分发、结构化错误信封、响应写出与断线终态化
// （自 BidirectionalRPCChannel.swift 拆出）：
// - 入站通知分发：有界可丢弃，超限记入诊断；
// - 错误信封：处理器错误与入站配额拒绝的结构化错误构造；
// - 响应写出与帧编码：经写出管线发送响应/错误帧；
// - finalize：断线统一唤醒的唯一终态化入口（幂等）。
//

import Foundation
import PluginSDK

extension BidirectionalRPCChannel {
    // MARK: 入站通知分发（有界，可丢弃）

    func dispatchInboundNotification(_ notification: JSONRPCNotification) {
        guard let handler = notificationHandlers[notification.method] else {
            diagnostics.unroutedInboundNotificationCount += 1
            return
        }
        guard notificationInFlightCount < limits.maxConcurrentNotificationHandlers else {
            // 通知为可丢弃语义（第 6 节）：超限丢弃并记入诊断
            diagnostics.droppedInboundNotificationCount += 1
            return
        }
        notificationInFlightCount += 1
        let box = NotificationTaskBox()
        let task = Task.detached { [weak self] in
            await handler(notification)
            await self?.finishInboundNotification(box)
        }
        box.task = task
        notificationTasks.insert(task)
    }

    private func finishInboundNotification(_ box: NotificationTaskBox) {
        if let task = box.task {
            notificationTasks.remove(task)
        }
        notificationInFlightCount -= 1
    }

    // MARK: 错误构造

    /// 结构化错误信封（第 12 节错误模型）：code 三层区分 + message + data。
    /// 直接组装为 JSONValue，不经可抛构造（处理器抛出的 RPCRequestFailure
    /// 已在其构造时经 JSONRPCError 规则校验）。
    struct ErrorEnvelope: Sendable {
        let code: ProtocolErrorCode
        let message: String
        let data: JSONValue?

        init(code: ProtocolErrorCode, message: String, data: JSONValue? = nil) {
            self.code = code
            self.message = message
            self.data = data
        }
    }

    private func errorEnvelopeJSON(
        id: RequestID, _ envelope: ErrorEnvelope
    ) -> JSONValue {
        var errorObject: [String: JSONValue] = [
            "code": .number(.int(Int64(envelope.code.rawValue))),
            "message": .string(envelope.message)
        ]
        if let data = envelope.data {
            errorObject["data"] = data
        }
        return .object([
            "jsonrpc": .string(JSONRPCRequest.jsonRPCVersion),
            "id": .string(id.rawValue),
            "error": .object(errorObject)
        ])
    }

    /// 处理器错误 → 结构化错误信封：
    /// - RPCRequestFailure：原样透传（构造时已校验）；
    /// - CancellationError：cancelled（1004）；处理器被取消的副作用事实
    ///   在通道层不可判定，按 outcome=unknown、retry=never 如实表达；
    /// - 其他：internalError（-32603）。
    func errorEnvelope(from error: Error) -> ErrorEnvelope {
        switch error {
        case let failure as RPCRequestFailure:
            return ErrorEnvelope(
                code: failure.code, message: failure.message, data: failure.data
            )
        case is CancellationError:
            return ErrorEnvelope(
                code: .platform(.cancelled),
                message: "操作已被取消，结果未知",
                data: ErrorData(
                    kind: .cancelled, outcome: .unknown, retry: .never
                ).jsonRepresentation
            )
        case let channelError as RPCChannelError:
            return ErrorEnvelope(
                code: .standard(.internalError),
                message: "处理器抛出通道错误：\(channelError)"
            )
        default:
            return ErrorEnvelope(
                code: .standard(.internalError), message: "处理器执行失败"
            )
        }
    }

    /// 入站配额拒绝信封：quotaExceeded（1007），outcome=none、retry=safe。
    func quotaErrorEnvelope(_ violation: RPCQuotaViolation) -> ErrorEnvelope {
        ErrorEnvelope(
            code: .platform(.quotaExceeded),
            message: "入站配额已满，请求被结构化拒绝：\(violation)",
            data: ErrorData(
                kind: .quotaExceeded, outcome: .none, retry: .safe,
                details: .object(["violation": .string(String(describing: violation))])
            ).jsonRepresentation
        )
    }

    // MARK: 响应写出

    func respond(id: RequestID, result: JSONValue, lane: RPCLane) async {
        guard closeReason == nil,
            let response = try? JSONRPCResponse(id: id, result: result, error: nil)
        else { return }
        await sendEnvelope(response.jsonRepresentation, lane: lane)
    }

    func respond(id: RequestID, error: ErrorEnvelope, lane: RPCLane) async {
        guard closeReason == nil else { return }
        await sendEnvelope(errorEnvelopeJSON(id: id, error), lane: lane)
    }

    private func sendEnvelope(_ json: JSONValue, lane: RPCLane) async {
        guard closeReason == nil, let writer = outboundWriter else { return }
        do {
            let frame = try Self.frame(for: json)
            try writer.enqueue(frame, lane: lane)
        } catch {
            diagnostics.droppedOutboundFrameCount += 1
        }
    }

    // MARK: 帧编码（依托 T16 ContentLengthFrameWriter + T05 信封）

    static func frame(for json: JSONValue) throws -> Data {
        let body = try RPCJSONSerializer.serialize(json)
        return try ContentLengthFrameWriter.encode(
            body: body, maxBodyBytes: ProtocolQuotas.maxFrameBytes
        )
    }

    // MARK: 断线统一唤醒

    /// 终态化（幂等）：唤醒全部在途等待者、取消全部入站任务、关闭写管线
    /// 与传输（断线统一唤醒的唯一入口）。
    ///
    /// 顺序约束：必须先 `await transport.close()` 再取消读任务——传输
    /// 关闭会恢复读等待者（可能触达 Swift 运行时的任务状态锁），若此刻
    /// 读任务正被取消（取消回调同步执行并持有传输内部锁），会形成任务
    /// 状态锁与传输锁的锁序倒置死锁。
    func finalize(_ reason: RPCCloseReason) async {
        guard closeReason == nil else { return }
        closeReason = reason
        diagnostics.closedReason = reason
        // 唤醒全部在途 PendingRequest 等待者
        let pendings = Array(pendingRequests.values)
        pendingRequests.removeAll()
        outboundBusinessPendingCount = 0
        outboundControlPendingCount = 0
        for pending in pendings {
            pending.deadlineTask?.cancel()
            pending.continuation.resume(throwing: RPCChannelError.closed(reason))
        }
        // 取消全部入站分发与通知任务
        let dispatchTasks = Array(inboundDispatchTasks.values)
        inboundDispatchTasks.removeAll()
        for task in dispatchTasks { task.cancel() }
        let notifications = notificationTasks
        notificationTasks.removeAll()
        notificationInFlightCount = 0
        for task in notifications { task.cancel() }
        // 关闭写管线与传输（对端随之 EOF；读等待者随关闭唤醒）
        outboundWriter?.close(reason: .closed(reason))
        await transport.close()
        // 读管线收尾：EOF 已让读循环退出，取消兜底挂起中的读取
        readTask?.cancel()
    }
}
