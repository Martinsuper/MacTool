//
// ExternalCommandRouter.swift
// MacTool 插件平台 · PluginKernel 模块 · External
//
// 外部命令路由（T20，docs/plugin-implementation-tasks.md T20；
// docs/plugin-sdk-protocol.md 第 5、8、9、12 节）：
// - 实现 PluginSDK.CommandClient：类型化 start(I, O) → 立即返回
//   `any OperationCall<O>`；start 只做注册门禁、状态门禁（disabled /
//   removed 拒绝）、输入 Schema 校验与操作创建，绝不阻塞等待外部执行
//   结果；业务结果由 result() 等待；
// - 执行体经外部会话发起 command.execute（完整操作上下文由内核装配，
//   remainingBudgetMs 取协调器实时剩余预算）；结果先核对当前运行代次
//   与会话匹配（停用/重启切换代次后旧代次结果一律丢弃并提交
//   staleGeneration），再按清单 outputSchema 校验并完成终态提交；
// - cancel()：先经协调器登记取消信号（尚未派发即取消则不派发），
//   再转发外部 task.cancel；依据 CancellationAck 记录取消确认时间戳
//   （accepted 不代表终态）；最终裁决仍由真实回包、期限或断线提交；
// - 断线与崩溃分类符合副作用语义：会话断线（EOF/进程退出）时对所有
//   未终结外部操作按副作用类别裁决——readOnly/idempotentWrite →
//   failed(dependencyUnavailable, outcome: none, retry: safe)；
//   nonIdempotentWrite → outcomeUnknown（outcome: unknown, retry:
//   never），绝不自动重放；
// - 传输层请求期限到期按 expireDeadline 裁决（nonIdempotentWrite →
//   outcomeUnknown；其余 → expiredDeadline，可按策略重算）。
//

import Foundation
import PluginSDK

// MARK: - 外部调用句柄

/// 外部命令/服务调用句柄：`result()` 等待唯一终态并解码类型化输出；
/// `cancel()` 转发取消路径（确认不代表终态，绝不伪造完成）。
public final class ExternalOperationCall<Output: Codable & Sendable>:
    OperationCall, Sendable, CustomStringConvertible {
    /// 内部受管操作（JSONValue 承载输出；类型化解码由 `decode` 完成）。
    let operation: ManagedOperation<JSONValue>
    /// 取消路径句柄（由路由/服务桥接在创建时装配）。
    let cancelHandler: @Sendable () async throws -> CancellationAck
    /// 输出解码闭包：JSONValue → Output（解码失败属实现缺陷）。
    private let decode: @Sendable (JSONValue) throws -> Output

    init(
        operation: ManagedOperation<JSONValue>,
        cancelHandler: @escaping @Sendable () async throws -> CancellationAck,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) {
        self.operation = operation
        self.cancelHandler = cancelHandler
        self.decode = decode
    }

    /// 操作标识（诊断关联）。
    public var operationID: OperationID { operation.operationID }

    /// 是否已提交终态。
    public var isTerminal: Bool { operation.isTerminal }

    /// 取消确认时间戳（单调毫秒；未确认为 nil）。取消确认不是终态。
    public var cancellationAcknowledgedAtMilliseconds: Int64? {
        operation.cancellationAcknowledgedAtMilliseconds
    }

    public var description: String {
        "ExternalOperationCall(\(operation.operationID.rawValue), "
            + "\(operation.isTerminal ? "终态" : "进行中"))"
    }

    // MARK: OperationCall

    /// 等待唯一终态并解码类型化输出；失败类终态抛结构化 `PluginError`
    /// （cancelled / deadlineExceeded / outcomeUnknown / staleGeneration /
    /// dependencyUnavailable 等）。
    public func result() async throws -> Output {
        let terminal = try await operation.waitForTerminal()
        guard case .succeeded(let json) = terminal else {
            throw terminal.error ?? PluginError.invalidState(
                "终态缺少错误信息", operationID: operation.operationID
            )
        }
        return try decode(json)
    }

    /// 请求取消：转发取消路径并把确认映射为 `CancellationAck`。
    /// accepted 只代表收到取消信号，不代表终态，不伪造完成。
    public func cancel() async throws -> CancellationAck {
        try await cancelHandler()
    }
}

// MARK: - 外部命令路由

/// 外部命令路由：门禁、操作创建与外部会话执行的统一入口。
/// 门禁与操作创建在 MainActor 上串行完成；执行体挂起等待外部回包。
@MainActor
public final class ExternalCommandRouter: CommandClient {
    /// 描述目录（贡献索引查询与 schema 权威来源）。
    private let catalog: PluginCatalog
    /// 外部插件生命周期协调器（状态门禁、按需激活、代次与会话）。
    private let lifecycle: ExternalPluginLifecycleCoordinator
    /// 操作与终态协调器。
    private let coordinator: OperationCoordinator
    /// 操作 ID 生成器（宿主生成，全局唯一；不接受插件伪造）。
    private let makeOperationID: @Sendable () throws -> OperationID

    /// 在途外部操作登记（断线裁决与诊断；终态后移除）。
    private var inFlight: [OperationID: ManagedOperation<JSONValue>] = [:]
    /// 在途操作的线上上下文（取消转发使用派发时的原始上下文，保证
    /// 会话/代次与插件侧校验一致）。
    private var inFlightContexts: [OperationID: OperationWireContext] = [:]

    /// 默认操作 ID 生成：`op-<UUID>`（可见 ASCII，不透明 ID 规则）。
    nonisolated public static func hostGeneratedOperationID() throws -> OperationID {
        try OperationID("op-\(UUID().uuidString)")
    }

    /// 公开构造；同时向生命周期协调器注册断线观察者。
    public init(
        catalog: PluginCatalog,
        lifecycle: ExternalPluginLifecycleCoordinator,
        coordinator: OperationCoordinator,
        makeOperationID: @escaping @Sendable () throws -> OperationID =
            { try ExternalCommandRouter.hostGeneratedOperationID() }
    ) {
        self.catalog = catalog
        self.lifecycle = lifecycle
        self.coordinator = coordinator
        self.makeOperationID = makeOperationID
        lifecycle.addDisconnectSink { [weak self] reason in
            await self?.handleDisconnect(reason: reason)
        }
        lifecycle.addInvalidationSink { [weak self] pluginID, reason in
            await self?.handleGenerationInvalidated(pluginID: pluginID, reason: reason)
        }
    }

    // MARK: - CommandClient（类型化入口）

    /// 类型化启动命令：门禁与输入 Schema 校验通过、操作创建成功后
    /// 立即返回句柄；不等待外部握手、激活与业务结果。
    public func start<I: Codable & Sendable, O: Codable & Sendable>(
        _ definition: CommandDefinition<I, O>,
        input: I,
        options: CallOptions
    ) async throws -> any OperationCall<O> {
        let json = try CommandInputEncoding.encode(input, commandID: definition.id)
        let routed = try dispatch(commandID: definition.id, input: json, options: options)
        let commandID = definition.id
        return ExternalOperationCall<O>(
            operation: routed.operation,
            cancelHandler: routed.cancelHandler,
            decode: { json in
                let data = Data(StrictJSON.encode(json))
                do {
                    return try JSONDecoder().decode(O.self, from: data)
                } catch {
                    throw PluginError.invalidState(
                        "命令 \(commandID.rawValue) 输出无法解码为类型化结果：\(error)"
                    )
                }
            }
        )
    }

    // MARK: - 内核路由入口（按 CommandID 与原始 JSONValue 派发）

    /// 内核路由入口：按命令 ID 与原始 JSONValue 派发（内部桥接与
    /// 测试使用）。
    /// - Throws: PluginError(kind: invalidState) —— 命令未注册、归属
    ///   插件未登记 / 未启用 / 已卸载；PluginError(kind:
    ///   businessFailure) —— 输入未通过清单 inputSchema 校验。
    @discardableResult
    public func dispatch(
        commandID: CommandID,
        input: JSONValue,
        options: CallOptions
    ) throws -> ExternalOperationCall<JSONValue> {
        // 1. 注册与声明门禁：清单贡献索引。
        guard let indexed = catalog.command(for: commandID) else {
            throw PluginError(
                kind: .invalidState,
                message: "命令未注册：\(commandID.rawValue)",
                details: .object(["commandID": .string(commandID.rawValue)])
            )
        }
        let pluginID = indexed.pluginID

        // 2. 生命周期门禁：disabled / removed / 未登记一律拒绝。
        try lifecycle.requireExecutable(pluginID: pluginID)

        // 3. 输入 Schema 校验（清单权威 schema；失败不创建操作）。
        let inputFailures = indexed.contribution.inputSchema.validate(input)
        guard inputFailures.isEmpty else {
            throw PluginError.businessFailure(
                "命令 \(commandID.rawValue) 输入未通过清单 inputSchema 校验："
                    + "\(inputFailures.first.map { "\($0)" } ?? "")",
                details: .object([
                    "commandID": .string(commandID.rawValue),
                    "failures": .array(inputFailures.map { .string("\($0)") })
                ])
            )
        }

        // 4. 预算与副作用分类：期限取清单 timeoutMs 与申请总预算的
        //    较小值（排队绝不重置总预算）。
        let requestedBudgetMs = CommandRouter.effectiveBudget(
            options: options, contribution: indexed.contribution
        )
        let sideEffectClass = CommandEffectMapping.executionSideEffectClass(
            indexed.contribution.effect ?? .pure
        )

        // 5. 创建操作并登记（操作 ID 由宿主生成且全局唯一；代次取
        //    当前激活代次，尚未激活时使用暂存代次，执行体激活成功后
        //    以真实代次装配上下文）。
        let operationID = try makeOperationID()
        let generation = try lifecycle.generation(for: pluginID)?.token
            ?? GenerationID("gen-pending-\(operationID.rawValue)")
        let operation: ManagedOperation<JSONValue> = try coordinator.start(
            operationID: operationID,
            pluginID: pluginID,
            generation: generation,
            sideEffectClass: sideEffectClass,
            requestedBudgetMilliseconds: requestedBudgetMs
        )
        let cancelHandler: @Sendable () async throws -> CancellationAck = { [weak self] in
            guard let self else { return .notFound }
            return await self.performCancel(
                operation: operation, pluginID: pluginID
            )
        }
        let call = ExternalOperationCall<JSONValue>(
            operation: operation,
            cancelHandler: cancelHandler,
            decode: { $0 }
        )

        // 6. 在途登记与调度执行：执行体自身绝不抛错，一切失败经操作
        //    句柄提交终态。
        inFlight[operationID] = operation
        Task {
            await self.runExecution(
                operation: operation,
                pluginID: pluginID,
                commandID: commandID,
                input: input,
                contribution: indexed
            )
        }
        return call
    }

    // MARK: - 取消路径

    /// 取消路径：协调器登记取消信号（尚未派发即取消则不派发）→ 转发
    /// 外部 task.cancel → 依据 CancellationAck 记录取消确认时间戳。
    /// 确认不代表终态：最终结果仍由真实回包、期限或断线提交。
    private func performCancel(
        operation: ManagedOperation<JSONValue>, pluginID: PluginID
    ) async -> CancellationAck {
        let kernelAck = coordinator.requestCancellation(
            operationID: operation.operationID, reason: "调用方请求取消"
        )
        if kernelAck == .alreadyFinished { return .alreadyFinished }
        guard let session = lifecycle.currentSession(for: pluginID) else {
            // 尚未建立会话（未派发）：内核已登记取消信号，派发前检查
            // 点将提交 cancelled 终态；确认时间戳同步记录。
            _ = operation.acknowledgeCancellation()
            return .accepted
        }
        do {
            // 优先使用派发时记录的线上上下文（会话/代次与插件侧校验
            // 一致）；未派发时按当前代次回退构造。
            let context: OperationWireContext
            if let recorded = inFlightContexts[operation.operationID] {
                context = recorded
            } else {
                context = try OperationWireContext(
                    sessionID: session.sessionID,
                    generation: lifecycle.generation(for: pluginID)?.token
                        ?? operation.generation,
                    operationID: operation.operationID,
                    remainingBudgetMs: operation.remainingBudgetMilliseconds
                )
            }
            let params = try TaskCancelParams(
                json: .object([
                    "context": context.jsonRepresentation,
                    "reason": .string("调用方请求取消")
                ]),
                path: .root
            )
            let result = try await session.cancelTask(params)
            switch result.ack {
            case .accepted:
                // accepted 只代表收到取消信号：记录取消确认时间戳，
                // 绝不把取消确认当成终态。
                _ = operation.acknowledgeCancellation()
                return .accepted
            case .alreadyFinished:
                return .alreadyFinished
            case .notFound:
                // 插件侧尚未登记该操作（尚未派发或已回收）：内核已
                // 接受取消，按 accepted 表达取消信号已受理。
                _ = operation.acknowledgeCancellation()
                return .accepted
            }
        } catch {
            // 会话断线/期限等导致取消转发失败：内核取消信号已登记，
            // 最终裁决交由断线/期限路径按副作用类别完成。
            _ = operation.acknowledgeCancellation()
            return .accepted
        }
    }

    // MARK: - 断线裁决

    /// 断线广播入口：对全部未终结外部操作按副作用类别提交终态
    /// （readOnly/idempotentWrite → dependencyUnavailable；
    /// nonIdempotentWrite → outcomeUnknown，绝不自动重放）。已终结
    /// 操作不受影响（disconnect 幂等，先到者胜出）。
    private func handleDisconnect(reason: String) {
        let targets = Array(inFlight.values)
        for operation in targets where !operation.isTerminal {
            operation.disconnect(reason: reason)
        }
        pruneFinished()
    }

    /// 代次失效广播入口：停用/重启切换代次后，归属该插件的全部未终结
    /// 操作（含暂存代次）提交 staleGeneration 失败终态，旧代次结果一律
    /// 不再交付（先到者胜出；已终结操作不受影响）。
    private func handleGenerationInvalidated(
        pluginID: PluginID, reason: String
    ) {
        for (operationID, operation) in inFlight
        where operation.pluginID == pluginID && !operation.isTerminal {
            operation.fail(PluginError.staleGeneration(
                "外部插件已停用或切换运行代次，旧代次结果不再交付（\(reason)）",
                operationID: operationID
            ))
        }
        pruneFinished()
    }

    // MARK: - 执行体

    /// 执行一次外部命令调用；自身绝不抛错（一切失败经操作句柄提交
    /// 终态）。MainActor 上串行推进，挂起等待外部回包。
    private func runExecution(
        operation: ManagedOperation<JSONValue>,
        pluginID: PluginID,
        commandID: CommandID,
        input: JSONValue,
        contribution: IndexedCommandContribution
    ) async {
        defer {
            inFlight.removeValue(forKey: operation.operationID)
            inFlightContexts.removeValue(forKey: operation.operationID)
        }
        do {
            // 1. 按需激活（握手 → plugin.activate → 绑定匹配；幂等且
            //    单飞合并）。disabled / removed / 激活失败在此抛出。
            let activation = try await lifecycle.activateIfNeeded(pluginID: pluginID)

            // 2. 尚未派发即取消：不向外部发起调用（第 9 节）。
            if operation.isCancellationRequested {
                operation.cancel(reason: "已取消，未派发外部命令")
                return
            }

            // 3. 装配完整操作上下文（真实激活代次、实时剩余预算）。
            let wireContext = try OperationWireContext(
                sessionID: activation.sessionID,
                generation: activation.generation.token,
                operationID: operation.operationID,
                remainingBudgetMs: operation.remainingBudgetMilliseconds
            )
            inFlightContexts[operation.operationID] = wireContext
            let params = try ExternalInvocationParams.makeCommandParams(
                context: wireContext, commandID: commandID, input: input
            )

            // 4. 发起外部执行（挂起等待；结果唯一终态由本执行体提交）。
            let result = try await activation.session.executeCommand(
                params, tracking: ExternalRequestTracking()
            )

            // 5. 代次与会话匹配：停用/重启切换代次后，旧代次结果一律
            //    丢弃并提交 staleGeneration（已提交终态则迟到结果忽略）。
            guard !operation.isTerminal else { return }
            if let current = lifecycle.generation(for: pluginID),
                current.token != activation.generation.token {
                operation.fail(PluginError.staleGeneration(
                    "外部插件已停用或切换运行代次，旧代次结果不再交付",
                    operationID: operation.operationID
                ))
                return
            }

            // 6. 输出 schema 校验：输出无效提交结构化失败终态。
            let outputFailures = contribution.contribution.outputSchema.validate(
                result.output
            )
            guard outputFailures.isEmpty else {
                operation.fail(PluginError.businessFailure(
                    "命令 \(commandID.rawValue) 输出未通过 outputSchema 校验："
                        + "\(outputFailures.first.map { "\($0)" } ?? "")",
                    details: .object([
                        "commandID": .string(commandID.rawValue),
                        "failures": .array(outputFailures.map { .string("\($0)") })
                    ])
                ))
                return
            }

            operation.complete(result.output)
        } catch is CancellationError {
            if !operation.isTerminal {
                operation.cancel(reason: "外部命令执行任务被取消")
            }
        } catch let error as ExternalSessionError {
            guard !operation.isTerminal else { return }
            switch error {
            case .disconnected(let reason):
                // 断线按副作用类别裁决（先到者胜出；与本路由断线广播
                // 汇合，二者幂等）。
                operation.disconnect(reason: reason)
            case .requestTimeout(let detail):
                // 传输层请求期限到期：按副作用类别裁决（nonIdempotent
                // → outcomeUnknown；其余 → expiredDeadline）。
                _ = detail
                operation.expireDeadline()
            case .malformedResponse(let detail):
                operation.fail(PluginError.businessFailure(
                    "外部命令应答形态非法：\(detail)",
                    operationID: operation.operationID
                ))
            }
        } catch let error as PluginError {
            guard !operation.isTerminal else { return }
            if error.kind == .cancelled {
                operation.cancel(reason: error.message)
            } else {
                operation.fail(error)
            }
        } catch {
            if !operation.isTerminal {
                operation.fail(PluginError.businessFailure(
                    "外部命令执行失败：\(String(describing: type(of: error)))",
                    operationID: operation.operationID
                ))
            }
        }
    }

    /// 移除已终结操作的登记（诊断簿记）。
    private func pruneFinished() {
        inFlight = inFlight.filter { !$0.value.isTerminal }
    }
}
