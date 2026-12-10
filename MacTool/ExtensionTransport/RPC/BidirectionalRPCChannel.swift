//
// BidirectionalRPCChannel.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 双向对等 RPC 通道（docs/plugin-sdk-protocol.md 第 6、8、9、13 节）：
// - 双向对等：宿主侧与插件侧是同一通道类型的两个实例，经同一条全双工
//   字节流（RPCFrameTransport）互联，双方均可 sendRequest / sendNotification，
//   并各自注册入站请求与通知处理器；
// - 请求 ID：单调自增生成 `req-<n>`，绝不复用已发送过的请求 ID；
// - 乱序响应精确匹配：待响应表 [RequestID: PendingRequest] 把乱序返回的
//   响应准确匹配给对应等待者；未知/重复 RequestID 响应安全丢弃并记入
//   诊断，不崩溃也不污染其他等待者；
// - 控制优先调度：入站请求分发区分传输内置控制（rpc.cancel / health.ping，
//   由通道自身立即应答）、显式控制方法（独立控制槽位）与普通业务
//   （有界并发槽位）；业务槽位被慢处理器占满时，控制请求仍立即受理；
//   业务超限按结构化配额错误拒绝（不无界堆积）；
// - 出站帧写入：控制帧优先于业务帧排水（RPCOutboundWriter），两条车道
//   各自有界，写端被门闸阻塞时控制帧仍然先出；
// - 断线统一唤醒：传输 EOF / 读故障 / 写端故障 / 帧层污染 / close() 都
//   以结构化 closed 错误一次性唤醒全部在途等待者，并取消全部入站分发
//   任务、关闭读写管线（绝不挂死、绝不泄漏续体）；
// - rpc.cancel：以对端视角的请求 ID 取消对端正在执行的入站分发任务
//   （如等待能力回调的慢操作），原请求随后以 cancelled 终态响应；
// - 期限：可选 timeoutMilliseconds 由注入的 RPCClock 驱动（测试注入
//   虚拟时钟，无真实睡眠），到期以 deadlineExceeded 结构化唤醒等待者。
//

import Foundation
import PluginSDK

// MARK: - 处理器与时钟

/// 入站请求处理器：返回成功结果或抛出结构化失败（RPCRequestFailure /
/// CancellationError / 其他错误映射为 internalError）。
public typealias RPCRequestHandler =
    @Sendable (JSONRPCRequest) async throws -> JSONValue

/// 入站通知处理器：无响应、可丢弃语义。
public typealias RPCNotificationHandler =
    @Sendable (JSONRPCNotification) async -> Void

/// RPC 时钟抽象：读数 + 可被任务取消确定性打断的睡眠。
/// 生产使用 SystemRPCClock；测试注入虚拟时钟适配器（无真实 Task.sleep）。
public protocol RPCClock: Sendable {
    /// 当前毫秒读数。
    func nowMilliseconds() -> Int64
    /// 睡到指定截止期；任务被取消时立即返回。
    func sleepUntil(deadlineMilliseconds: Int64) async
}

/// 系统时钟实现。
public struct SystemRPCClock: RPCClock {
    public init() {}

    public func nowMilliseconds() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    public func sleepUntil(deadlineMilliseconds: Int64) async {
        let now = nowMilliseconds()
        guard deadlineMilliseconds > now else { return }
        try? await Task.sleep(nanoseconds: UInt64((deadlineMilliseconds - now) * 1_000_000))
    }
}

// MARK: - 诊断

/// 通道诊断快照（请求 ID 序、丢弃/拒绝/期限计数、断线原因）。
public struct RPCChannelDiagnostics: Sendable, Equatable {
    /// 已出站的请求 ID 序列（单调追加，绝不复用）。
    public var sentRequestIDs: [String] = []
    /// 收到的未知/重复 RequestID 响应数（安全丢弃）。
    public var droppedInboundResponseCount = 0
    /// 入站业务配额拒绝数。
    public var rejectedInboundBusinessCount = 0
    /// 期限到期数。
    public var deadlineExpiryCount = 0
    /// 未注册处理器的入站通知数。
    public var unroutedInboundNotificationCount = 0
    /// 超出通知处理器槽位被丢弃的入站通知数。
    public var droppedInboundNotificationCount = 0
    /// 已完成的入站请求数。
    public var completedInboundRequestCount = 0
    /// 出站帧被拒（配额/关闭）导致的丢弃数。
    public var droppedOutboundFrameCount = 0
    /// 断线原因（未断线为 nil）。
    public var closedReason: RPCCloseReason?

    public init() {}
}

// MARK: - 通道

/// 通知任务句柄盒：分发任务在完成时以自身句柄自摘除。
final class NotificationTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}

/// 双向对等 RPC 通道（actor）。
public actor BidirectionalRPCChannel {
    /// 通道标识（诊断用，如 "host" / "plugin"）。
    public let identifier: String

    let transport: any RPCFrameTransport
    private let controlPolicy: RPCControlPolicy
    let limits: RPCLimits
    private let clock: any RPCClock

    // 处理器注册表
    private var requestHandlers: [String: RPCRequestHandler] = [:]
    var notificationHandlers: [String: RPCNotificationHandler] = [:]

    // 待响应表：乱序响应按 RequestID 精确匹配
    struct PendingRequest {
        let method: String
        let lane: RPCLane
        let continuation: CheckedContinuation<JSONRPCResponse, Error>
        var deadlineTask: Task<Void, Never>?
    }

    var pendingRequests: [RequestID: PendingRequest] = [:]
    var outboundBusinessPendingCount = 0
    var outboundControlPendingCount = 0
    private var nextRequestSequence = 0

    // 入站分发
    var inboundDispatchTasks: [RequestID: Task<Void, Never>] = [:]
    private var inboundBusinessInFlightCount = 0
    private var inboundControlInFlightCount = 0
    var notificationInFlightCount = 0
    var notificationTasks: Set<Task<Void, Never>> = []

    // 生命周期
    var outboundWriter: RPCOutboundWriter?
    var readTask: Task<Void, Never>?
    var closeReason: RPCCloseReason?

    var diagnostics = RPCChannelDiagnostics()

    /// 公开构造（start() 之前可注册处理器）。
    public init(
        identifier: String,
        transport: any RPCFrameTransport,
        limits: RPCLimits = .standard,
        controlPolicy: RPCControlPolicy = .standard,
        clock: (any RPCClock)? = nil
    ) {
        self.identifier = identifier
        self.transport = transport
        self.limits = limits
        self.controlPolicy = controlPolicy
        self.clock = clock ?? SystemRPCClock()
    }

    // MARK: 处理器注册

    /// 注册/移除（nil）入站请求处理器（按方法名精确匹配）。
    public func setRequestHandler(_ method: String, _ handler: RPCRequestHandler?) {
        if let handler {
            requestHandlers[method] = handler
        } else {
            requestHandlers.removeValue(forKey: method)
        }
    }

    /// 注册/移除（nil）入站通知处理器。
    public func setNotificationHandler(_ method: String, _ handler: RPCNotificationHandler?) {
        if let handler {
            notificationHandlers[method] = handler
        } else {
            notificationHandlers.removeValue(forKey: method)
        }
    }

    // MARK: 生命周期

    /// 启动读写管线（幂等；close 后不可再启动）。
    public func start() async {
        guard readTask == nil, closeReason == nil else { return }
        let transport = self.transport
        let writer = try? RPCOutboundWriter(
            businessQueueLimit: limits.maxQueuedOutboundBusinessFrames,
            controlQueueLimit: limits.maxQueuedOutboundControlFrames,
            sink: { data in
                try await transport.write(data)
            },
            onWriteFailure: { [weak self] in
                Task { await self?.finalize(.writeFailure) }
            }
        )
        guard let writer else {
            // 额度构造失败（非法 limits）：直接以本地关闭终态化
            await finalize(.closedLocally)
            return
        }
        outboundWriter = writer
        readTask = Task { await self.readLoop() }
    }

    /// 主动关闭：断线统一唤醒（幂等）。
    public func close() async {
        await finalize(.closedLocally)
    }

    /// 是否已断线/关闭。
    public var isClosed: Bool { closeReason != nil }

    /// 在途出站请求数（诊断/测试）。
    public var pendingRequestCount: Int { pendingRequests.count }

    /// 诊断快照。
    public var snapshotDiagnostics: RPCChannelDiagnostics { diagnostics }

    // MARK: 出站 API

    /// 发起请求（双向对等：任何一方均可调用）。
    /// - method：协议目录方法或协商扩展；传输内置控制方法（rpc.cancel /
    ///   health.ping）走控制车道并由对端通道自身应答；其他 "rpc." 前缀
    ///   属 1.0 保留区，拒绝发送；
    /// - lane：显式指定车道；缺省按控制策略分类；
    /// - timeoutMilliseconds：可选期限（注入时钟驱动，到期抛
    ///   deadlineExceeded）。
    /// 返回完整 JSONRPCResponse；等待者以结构化错误唤醒（断线/配额/期限）。
    @discardableResult
    public func sendRequest(
        method: String,
        params: JSONValue,
        lane: RPCLane? = nil,
        timeoutMilliseconds: Int64? = nil
    ) async throws -> JSONRPCResponse {
        try await withCheckedThrowingContinuation { continuation in
            registerOutboundRequest(
                method: method,
                params: params,
                explicitLane: lane,
                timeoutMilliseconds: timeoutMilliseconds,
                continuation: continuation
            )
        }
    }

    /// 发起请求并解包 result；对端 error 响应转为 `RPCResponseError`。
    public func call(
        method: String,
        params: JSONValue,
        lane: RPCLane? = nil,
        timeoutMilliseconds: Int64? = nil
    ) async throws -> JSONValue {
        let response = try await sendRequest(
            method: method, params: params,
            lane: lane, timeoutMilliseconds: timeoutMilliseconds
        )
        if let error = response.error {
            throw RPCResponseError(
                code: error.code.rawValue, message: error.message,
                data: error.data, response: response
            )
        }
        return response.result ?? .null
    }

    /// 发送通知（无响应；控制方法走控制车道，控制优先排水）。
    public func sendNotification(
        method: String,
        params: JSONValue,
        lane: RPCLane? = nil
    ) async throws {
        guard closeReason == nil, let writer = outboundWriter else {
            throw RPCChannelError.closed(closeReason ?? .closedLocally)
        }
        guard !method.hasPrefix("rpc.") else {
            throw RPCChannelError.reservedMethodForbidden(method)
        }
        guard case .object = params else {
            throw RPCChannelError.invalidArgument("params 必须为对象")
        }
        let resolvedLane = lane ?? (controlPolicy.isControl(method) ? .control : .business)
        let notification = try JSONRPCNotification(method: method, params: params)
        let frame = try Self.frame(for: notification.jsonRepresentation)
        do {
            try writer.enqueue(frame, lane: resolvedLane)
        } catch {
            diagnostics.droppedOutboundFrameCount += 1
            throw error
        }
    }

    /// 取消对端正在执行的入站请求（rpc.cancel；目标是对端视角的请求 ID）。
    @discardableResult
    public func cancelRequest(
        _ id: RequestID, reason: String = ""
    ) async throws -> RPCCancelOutcome {
        guard reason.unicodeScalars.count <= 128 else {
            throw RPCChannelError.invalidArgument("reason 超过 128 码点")
        }
        let result = try await call(
            method: "rpc.cancel",
            params: .object(["id": .string(id.rawValue), "reason": .string(reason)])
        )
        guard case .object(let object) = result,
            case .string(let state)? = object["state"],
            let outcome = RPCCancelOutcome(rawValue: state) else {
            throw RPCChannelError.invalidArgument("rpc.cancel 结果缺少合法 state")
        }
        return outcome
    }

    /// rpc.cancel 应答状态。
    public enum RPCCancelOutcome: String, Sendable, Hashable {
        /// 已取消对端在途分发任务。
        case cancelled
        /// 目标请求未知（未在执行或已完成）。
        case notFound
    }

    // MARK: 出站注册（同步段：登记 → 出帧，杜绝响应先于登记的竞态）

    private func registerOutboundRequest(
        method: String,
        params: JSONValue,
        explicitLane: RPCLane?,
        timeoutMilliseconds: Int64?,
        continuation: CheckedContinuation<JSONRPCResponse, Error>
    ) {
        guard closeReason == nil, let writer = outboundWriter else {
            continuation.resume(throwing: RPCChannelError.closed(closeReason ?? .closedLocally))
            return
        }
        // 车道解析与保留前缀校验
        let resolvedLane: RPCLane
        if method.hasPrefix("rpc.") {
            guard controlPolicy.isKnownTransportBuiltIn(method) else {
                continuation.resume(throwing: RPCChannelError.reservedMethodForbidden(method))
                return
            }
            if let explicitLane, explicitLane != .control {
                continuation.resume(throwing: RPCChannelError.invalidArgument(
                    "传输内置控制方法必须走控制车道"
                ))
                return
            }
            resolvedLane = .control
        } else {
            resolvedLane = explicitLane
                ?? (controlPolicy.isControl(method) ? .control : .business)
        }
        // 出站在途配额（第 13 节：每方向 32，其中至少 4 槽保留给控制）
        if resolvedLane == .business {
            let businessLimit = limits.outboundBusinessRequestLimit
            guard outboundBusinessPendingCount < businessLimit else {
                continuation.resume(throwing: RPCChannelError.quotaExceeded(
                    .outboundBusinessSlotsExhausted(limit: businessLimit)
                ))
                return
            }
        } else {
            guard outboundBusinessPendingCount + outboundControlPendingCount
                < limits.maxRequestsInFlight else {
                continuation.resume(throwing: RPCChannelError.quotaExceeded(
                    .outboundControlSlotsExhausted(limit: limits.maxRequestsInFlight)
                ))
                return
            }
        }
        // 期限参数
        var deadlineMilliseconds: Int64?
        if let timeoutMilliseconds {
            guard timeoutMilliseconds > 0 else {
                continuation.resume(throwing: RPCChannelError.invalidArgument(
                    "timeoutMilliseconds 必须为正数"
                ))
                return
            }
            deadlineMilliseconds = clock.nowMilliseconds() + timeoutMilliseconds
        }
        // 请求 ID：单调自增，绝不复用
        let requestID: RequestID
        let requestJSON: JSONValue
        do {
            nextRequestSequence += 1
            requestID = try RequestID("req-\(nextRequestSequence)")
            requestJSON = try Self.outboundRequestJSON(
                id: requestID, method: method, params: params
            )
        } catch {
            nextRequestSequence -= 1
            continuation.resume(throwing: RPCChannelError.invalidArgument("\(error)"))
            return
        }
        // 登记 → 出帧（同段完成，响应不可能先于登记到达）
        let pending = PendingRequest(
            method: method, lane: resolvedLane, continuation: continuation
        )
        pendingRequests[requestID] = pending
        adjustOutboundPending(resolvedLane, delta: 1)
        diagnostics.sentRequestIDs.append(requestID.rawValue)
        if let deadlineMilliseconds {
            pendingRequests[requestID]?.deadlineTask = spawnDeadlineTask(
                requestID: requestID, deadlineMilliseconds: deadlineMilliseconds
            )
        }
        do {
            let frame = try Self.frame(for: requestJSON)
            try writer.enqueue(frame, lane: resolvedLane)
        } catch {
            diagnostics.droppedOutboundFrameCount += 1
            failPending(requestID, error: error)
        }
    }

    /// 请求信封：业务/控制方法经 T05 JSONRPCRequest 校验；传输内置
    /// rpc.* 方法由通道手工封装（保留区不进入业务信封校验）。
    private static func outboundRequestJSON(
        id: RequestID, method: String, params: JSONValue
    ) throws -> JSONValue {
        if method.hasPrefix("rpc.") {
            guard case .object = params else {
                throw ProtocolEnvelopeError.paramsNotObject
            }
            return .object([
                "jsonrpc": .string(JSONRPCRequest.jsonRPCVersion),
                "id": .string(id.rawValue),
                "method": .string(method),
                "params": params
            ])
        }
        let request = try JSONRPCRequest(id: id, method: method, params: params)
        return request.jsonRepresentation
    }

    private func spawnDeadlineTask(
        requestID: RequestID, deadlineMilliseconds: Int64
    ) -> Task<Void, Never> {
        Task.detached { [weak self] in
            await self?.clock.sleepUntil(deadlineMilliseconds: deadlineMilliseconds)
            await self?.fireDeadline(requestID: requestID)
        }
    }

    private func fireDeadline(requestID: RequestID) {
        guard let pending = pendingRequests.removeValue(forKey: requestID) else { return }
        adjustOutboundPending(pending.lane, delta: -1)
        diagnostics.deadlineExpiryCount += 1
        pending.deadlineTask?.cancel()
        pending.continuation.resume(
            throwing: RPCChannelError.deadlineExceeded(method: pending.method)
        )
    }

    private func failPending(_ id: RequestID, error: Error) {
        guard let pending = pendingRequests.removeValue(forKey: id) else { return }
        adjustOutboundPending(pending.lane, delta: -1)
        pending.deadlineTask?.cancel()
        pending.continuation.resume(throwing: error)
    }

    private func adjustOutboundPending(_ lane: RPCLane, delta: Int) {
        switch lane {
        case .control:
            outboundControlPendingCount = max(0, outboundControlPendingCount + delta)
        case .business:
            outboundBusinessPendingCount = max(0, outboundBusinessPendingCount + delta)
        }
    }

    // MARK: 读循环

    private func readLoop() async {
        var reader = ContentLengthFrameReader()
        while closeReason == nil {
            let chunk: Data?
            do {
                chunk = try await transport.read()
            } catch {
                // 任务取消或读端故障：终态化已由 finalize 负责（或在此触发）
                if closeReason == nil {
                    await finalize(.readFailure(description: String(describing: error)))
                }
                return
            }
            guard let chunk else { break }
            do {
                try reader.append(chunk)
                while let frame = try reader.nextFrame() {
                    guard closeReason == nil else { return }
                    await handleFrame(frame)
                }
            } catch let error as FramingError {
                await finalize(.framingFailure(description: String(describing: error)))
                return
            } catch {
                await finalize(.readFailure(description: String(describing: error)))
                return
            }
        }
        // EOF 收尾：半帧残留属于帧层失败；干净 EOF 属传输断开
        guard closeReason == nil else { return }
        do {
            try reader.finishAtEOF()
            await finalize(.transportEOF)
        } catch let error as FramingError {
            await finalize(.framingFailure(description: String(describing: error)))
        } catch {
            await finalize(.readFailure(description: String(describing: error)))
        }
    }

    // MARK: 帧分发

    private func handleFrame(_ frame: Data) async {
        let json: JSONValue
        do {
            json = try StrictJSON.parse(frame)
        } catch {
            // 无法信任的消息：返回解析错误后断开（第 6 节边界错误）
            await finalize(.framingFailure(description: "消息解析失败：\(error)"))
            return
        }
        guard case .object(let object) = json else {
            await finalize(.framingFailure(description: "消息必须是 JSON 对象（禁止批量请求）"))
            return
        }
        guard closeReason == nil else { return }
        // 传输内置控制请求（rpc.* 保留区）走保留区校验，不适用业务信封规则
        if case .string(let method)? = object["method"],
            method.hasPrefix("rpc."),
            object["result"] == nil, object["error"] == nil {
            await handleReservedPrefixFrame(method: method, object: object)
            return
        }
        let message: JSONRPCMessage
        do {
            message = try JSONRPCMessage(json: json, path: .root)
        } catch {
            await finalize(.framingFailure(description: "消息解析失败：\(error)"))
            return
        }
        switch message {
        case .response(let response):
            matchResponse(response)
        case .request(let request):
            await dispatchInboundRequest(request)
        case .notification(let notification):
            dispatchInboundNotification(notification)
        }
    }

    /// 保留前缀帧处理：已知内置（rpc.cancel / health.ping）按传输控制
    /// 处理（手工校验信封基本形态）；其余 rpc.* 为协议违规（1.0 禁止
    /// 业务使用保留前缀），可定位 id 时回 invalidRequest，无法定位则断开。
    private func handleReservedPrefixFrame(
        method: String, object: [String: JSONValue]
    ) async {
        let requestID: RequestID?
        if case .string(let rawID)? = object["id"], !rawID.isEmpty {
            requestID = try? RequestID(rawID)
        } else {
            requestID = nil
        }
        guard let id = requestID else {
            await finalize(.framingFailure(description: "保留前缀消息缺少合法请求 id"))
            return
        }
        var params = JSONValue.object([:])
        if let rawParams = object["params"] {
            guard case .object = rawParams else {
                await respond(
                    id: id,
                    error: ErrorEnvelope(
                        code: .standard(.invalidParams), message: "params 必须为对象"
                    ),
                    lane: .control
                )
                return
            }
            params = rawParams
        }
        guard controlPolicy.isKnownTransportBuiltIn(method),
            case .string(JSONRPCRequest.jsonRPCVersion)? = object["jsonrpc"] else {
            await respond(
                id: id,
                error: ErrorEnvelope(
                    code: .standard(.invalidRequest),
                    message: "保留前缀 rpc. 仅允许传输内置控制方法"
                ),
                lane: .control
            )
            return
        }
        switch method {
        case "health.ping":
            // 健康探测：仅验证消息循环与状态，不发起任何业务
            await respond(
                id: id,
                result: .object(["pong": .bool(true)]),
                lane: .control
            )
        case "rpc.cancel":
            await handleRPCCancel(id: id, params: params)
        default:
            await respond(
                id: id,
                error: ErrorEnvelope(
                    code: .standard(.invalidRequest),
                    message: "保留前缀 rpc. 仅允许传输内置控制方法"
                ),
                lane: .control
            )
        }
    }

    /// rpc.cancel：取消对端视角请求 ID 对应的本端入站分发任务
    /// （慢业务/等待能力回调仍可立即取消），响应 {state: cancelled|notFound}。
    private func handleRPCCancel(id: RequestID, params: JSONValue) async {
        guard case .object(let cancelParams) = params,
            case .string(let rawID)? = cancelParams["id"],
            let targetID = try? RequestID(rawID) else {
            await respond(
                id: id,
                error: ErrorEnvelope(
                    code: .standard(.invalidParams),
                    message: "rpc.cancel 参数必须是 {\"id\": \"<requestID>\"}"
                ),
                lane: .control
            )
            return
        }
        if let task = inboundDispatchTasks[targetID] {
            task.cancel()
            await respond(
                id: id,
                result: .object(["state": .string(RPCCancelOutcome.cancelled.rawValue)]),
                lane: .control
            )
        } else {
            await respond(
                id: id,
                result: .object(["state": .string(RPCCancelOutcome.notFound.rawValue)]),
                lane: .control
            )
        }
    }

    private func matchResponse(_ response: JSONRPCResponse) {
        guard let pending = pendingRequests.removeValue(forKey: response.id) else {
            // 未知或重复 RequestID 响应：安全丢弃 + 诊断，不污染其他等待者
            diagnostics.droppedInboundResponseCount += 1
            return
        }
        adjustOutboundPending(pending.lane, delta: -1)
        pending.deadlineTask?.cancel()
        pending.continuation.resume(returning: response)
    }

    // MARK: 入站请求分发（控制优先调度）

    private func dispatchInboundRequest(_ request: JSONRPCRequest) async {
        let classification = controlPolicy.classification(forMethod: request.method)
        if classification == .transportControl {
            // health.ping（无保留前缀）经信封解析到达此处，由通道自身应答；
            // rpc.* 保留区请求已在帧分发层拦截，其余到达此处属协议违规。
            if request.method == "health.ping" {
                await respond(
                    id: request.id,
                    result: .object(["pong": .bool(true)]),
                    lane: .control
                )
            } else {
                await respond(
                    id: request.id,
                    error: ErrorEnvelope(
                        code: .standard(.invalidRequest),
                        message: "保留前缀 rpc. 仅允许传输内置控制方法"
                    ),
                    lane: .control
                )
            }
            return
        }
        guard let handler = requestHandlers[request.method] else {
            await respond(
                id: request.id,
                error: ErrorEnvelope(
                    code: .standard(.methodNotFound),
                    message: "方法未注册处理器：\(request.method)"
                ),
                lane: .control
            )
            return
        }
        let lane: RPCLane
        switch classification {
        case .transportControl:
            return // 不可达（上方已处理）
        case .control:
            guard inboundControlInFlightCount < limits.maxConcurrentControlHandlers else {
                diagnostics.rejectedInboundBusinessCount += 1
                await respond(
                    id: request.id,
                    error: quotaErrorEnvelope(.inboundControlHandlersExhausted(
                        limit: limits.maxConcurrentControlHandlers
                    )),
                    lane: .control
                )
                return
            }
            inboundControlInFlightCount += 1
            lane = .control
        case .business:
            guard inboundBusinessInFlightCount < limits.maxConcurrentBusinessHandlers else {
                // 有界上限已满：结构化配额拒绝（不排队、不无界堆积）
                diagnostics.rejectedInboundBusinessCount += 1
                await respond(
                    id: request.id,
                    error: quotaErrorEnvelope(.inboundBusinessHandlersExhausted(
                        limit: limits.maxConcurrentBusinessHandlers
                    )),
                    lane: .control
                )
                return
            }
            inboundBusinessInFlightCount += 1
            lane = .business
        }
        // 处理器在独立任务执行：读循环与控制通道绝不等待业务完成
        inboundDispatchTasks[request.id] = Task.detached { [weak self] in
            do {
                let result = try await handler(request)
                await self?.finishInboundRequest(
                    id: request.id, lane: lane, result: result
                )
            } catch {
                await self?.finishInboundRequest(
                    id: request.id, lane: lane, error: error
                )
            }
        }
    }

    private func finishInboundRequest(
        id: RequestID, lane: RPCLane, result: JSONValue? = nil, error: Error? = nil
    ) async {
        inboundDispatchTasks.removeValue(forKey: id)
        switch lane {
        case .control: inboundControlInFlightCount -= 1
        case .business: inboundBusinessInFlightCount -= 1
        }
        diagnostics.completedInboundRequestCount += 1
        guard closeReason == nil else { return }
        if let error {
            await respond(id: id, error: errorEnvelope(from: error), lane: lane)
        } else {
            await respond(id: id, result: result ?? .null, lane: lane)
        }
    }
}
