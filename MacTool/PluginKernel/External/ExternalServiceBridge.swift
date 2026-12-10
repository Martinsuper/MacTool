//
// ExternalServiceBridge.swift
// MacTool 插件平台 · PluginKernel 模块 · External
//
// 外部服务桥接（T20，docs/plugin-implementation-tasks.md T20；
// docs/plugin-sdk-protocol.md 第 4、5、8、9 节）：
// - 按声明经同一外部会话发起 service.invoke：Provider 必须由绑定插件
//   在清单声明（ProviderID / 契约 / 精确契约版本一致），契约+方法+
//   版本不匹配拒绝，绝不临时新增入口；
// - 子操作预算：服务调用创建 T11 受管子操作（startChild），总预算
//   绝不重置——childDeadline = min(parentDeadline, now + requested)，
//   父操作终结时子操作级联收敛；
// - 代次隔离与副作用裁决：结果先核对当前运行代次（切换后旧代次迟到
//   结果丢弃并提交 staleGeneration），再按定义 outputSchema 校验并
//   提交终态；断线按副作用类别裁决（readOnly/idempotentWrite →
//   dependencyUnavailable；nonIdempotentWrite → outcomeUnknown）；
// - 取消：转发取消路径（协调器登记 + 外部 task.cancel），确认不代表
//   终态，绝不伪造完成。
//

import Foundation
import PluginSDK

/// 外部服务桥接：把类型化服务调用路由到绑定外部插件的同一会话。
/// 门禁与子操作创建在 MainActor 上串行完成。
@MainActor
public final class ExternalServiceBridge {
    /// 绑定插件（该插件清单声明的 Provider 经此桥接调用）。
    private let pluginID: PluginID
    /// 描述目录（Provider 声明核验来源）。
    private let catalog: PluginCatalog
    /// 外部插件生命周期协调器（状态门禁、按需激活、代次与会话）。
    private let lifecycle: ExternalPluginLifecycleCoordinator
    /// 操作与终态协调器（子操作创建与父级联收敛）。
    private let coordinator: OperationCoordinator
    /// 操作 ID 生成器（宿主生成，全局唯一；不接受插件伪造）。
    private let makeOperationID: @Sendable () throws -> OperationID

    /// 在途外部子操作登记（断线裁决；终态后移除）。
    private var inFlight: [OperationID: ManagedOperation<JSONValue>] = [:]
    /// 在途子操作的线上上下文（取消转发使用派发时的原始上下文）。
    private var inFlightContexts: [OperationID: OperationWireContext] = [:]

    /// 公开构造；同时向生命周期协调器注册断线观察者。
    public init(
        pluginID: PluginID,
        catalog: PluginCatalog,
        lifecycle: ExternalPluginLifecycleCoordinator,
        coordinator: OperationCoordinator,
        makeOperationID: @escaping @Sendable () throws -> OperationID =
            { try ExternalCommandRouter.hostGeneratedOperationID() }
    ) {
        self.pluginID = pluginID
        self.catalog = catalog
        self.lifecycle = lifecycle
        self.coordinator = coordinator
        self.makeOperationID = makeOperationID
        lifecycle.addDisconnectSink { [weak self] reason in
            await self?.handleDisconnect(reason: reason)
        }
        lifecycle.addInvalidationSink { [weak self] invalidPluginID, reason in
            await self?.handleGenerationInvalidated(
                pluginID: invalidPluginID, reason: reason
            )
        }
    }

    // MARK: - 类型化服务调用

    /// 类型化启动服务调用：Provider 声明核验、输入 Schema 校验与子
    /// 操作创建成功后立即返回句柄；父预算绝不重置；不等待外部结果。
    /// - Parameters:
    ///   - definition: 类型化服务定义（契约 + 精确版本 + 方法 + schema）。
    ///   - selection: 服务选择（Provider + 账户配置；账户归属由宿主
    ///     策略裁决，本桥接核验 Provider 声明归属）。
    ///   - input: 类型化业务输入。
    ///   - parentOperationID: 可选父操作（服务调用创建其子操作并继承
    ///     裁剪父预算；nil 时创建根操作）。
    public func start<I: Codable & Sendable, O: Codable & Sendable>(
        definition: ServiceDefinition<I, O>,
        selection: ServiceSelection,
        input: I,
        parentOperationID: OperationID?,
        options: CallOptions
    ) async throws -> any OperationCall<O> {
        // 1. 门禁：绑定插件可执行；Provider 必须由绑定插件声明。
        try lifecycle.requireExecutable(pluginID: pluginID)
        guard let indexed = catalog.serviceProviding(for: selection.providerID) else {
            throw PluginError(
                kind: .invalidState,
                message: "Provider 未在目录声明：\(selection.providerID.rawValue)",
                details: .object([
                    "providerID": .string(selection.providerID.rawValue)
                ])
            )
        }
        guard indexed.pluginID == pluginID else {
            throw PluginError(
                kind: .invalidState,
                message: "Provider 归属其他插件（\(indexed.pluginID.rawValue)），"
                    + "拒绝经本桥接调用：\(selection.providerID.rawValue)",
                details: .object([
                    "providerID": .string(selection.providerID.rawValue),
                    "ownerPluginID": .string(indexed.pluginID.rawValue)
                ])
            )
        }
        guard indexed.contribution.contract == definition.contractID,
            indexed.contribution.contractVersion == definition.contractVersion else {
            throw PluginError(
                kind: .invalidState,
                message: "服务契约或版本与声明不符（声明 "
                    + "\(indexed.contribution.contract.rawValue) "
                    + "\(indexed.contribution.contractVersion.description)，"
                    + "调用 \(definition.contractID.rawValue) "
                    + "\(definition.contractVersion.description)）",
                details: .object([
                    "providerID": .string(selection.providerID.rawValue),
                    "contractID": .string(definition.contractID.rawValue)
                ])
            )
        }

        // 2. 输入编码与 Schema 校验（定义权威 schema；失败不创建操作）。
        let inputJSON: JSONValue
        do {
            let data = try JSONEncoder().encode(input)
            inputJSON = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw PluginError.invalidState(
                "服务 \(definition.contractID.rawValue)#\(definition.methodID.rawValue) "
                    + "输入无法编码为 JSON：\(error)"
            )
        }
        let inputFailures = definition.inputSchema.validate(inputJSON)
        guard inputFailures.isEmpty else {
            throw PluginError.businessFailure(
                "服务 \(definition.contractID.rawValue)#\(definition.methodID.rawValue) "
                    + "输入未通过 inputSchema 校验："
                    + "\(inputFailures.first.map { "\($0)" } ?? "")",
                details: .object([
                    "contractID": .string(definition.contractID.rawValue),
                    "failures": .array(inputFailures.map { .string("\($0)") })
                ])
            )
        }

        // 3. 子操作创建：总预算绝不重置（startChild 按父期限裁剪）；
        //    父操作终结时子操作级联收敛。
        let operationID = try makeOperationID()
        let sideEffectClass = CommandEffectMapping.executionSideEffectClass(
            definition.effect
        )
        let operation: ManagedOperation<JSONValue>
        if let parentOperationID {
            operation = try coordinator.startChild(
                operationID: operationID,
                of: parentOperationID,
                sideEffectClass: sideEffectClass,
                requestedBudgetMilliseconds: options.requestedTotalBudgetMs
            )
        } else {
            operation = try coordinator.start(
                operationID: operationID,
                pluginID: pluginID,
                generation: lifecycle.generation(for: pluginID)?.token
                    ?? GenerationID("gen-pending-\(operationID.rawValue)"),
                sideEffectClass: sideEffectClass,
                requestedBudgetMilliseconds: options.requestedTotalBudgetMs
            )
        }

        // 4. 调度执行：经同一外部会话发起 service.invoke。
        inFlight[operationID] = operation
        Task {
            await self.runExecution(
                operation: operation,
                definition: definition,
                selection: selection,
                input: inputJSON
            )
        }

        let contractLabel = "\(definition.contractID.rawValue)#\(definition.methodID.rawValue)"
        return ExternalOperationCall<O>(
            operation: operation,
            cancelHandler: { [weak self] in
                guard let self else { return .notFound }
                return await self.performCancel(operation: operation)
            },
            decode: { json in
                let data = Data(StrictJSON.encode(json))
                do {
                    return try JSONDecoder().decode(O.self, from: data)
                } catch {
                    throw PluginError.invalidState(
                        "服务 \(contractLabel) 输出无法解码为类型化结果：\(error)"
                    )
                }
            }
        )
    }

    // MARK: - 取消路径

    /// 取消路径（与命令路由同语义）：协调器登记 + 外部 task.cancel；
    /// accepted 记录取消确认时间戳，绝不把确认当成终态。
    private func performCancel(
        operation: ManagedOperation<JSONValue>
    ) async -> CancellationAck {
        let kernelAck = coordinator.requestCancellation(
            operationID: operation.operationID, reason: "调用方请求取消服务"
        )
        if kernelAck == .alreadyFinished { return .alreadyFinished }
        guard let session = lifecycle.currentSession(for: pluginID) else {
            _ = operation.acknowledgeCancellation()
            return .accepted
        }
        do {
            // 优先使用派发时记录的线上上下文；未派发时按当前代次回退。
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
                    "reason": .string("调用方请求取消服务")
                ]),
                path: .root
            )
            let result = try await session.cancelTask(params)
            switch result.ack {
            case .accepted:
                _ = operation.acknowledgeCancellation()
                return .accepted
            case .alreadyFinished:
                return .alreadyFinished
            case .notFound:
                _ = operation.acknowledgeCancellation()
                return .accepted
            }
        } catch {
            _ = operation.acknowledgeCancellation()
            return .accepted
        }
    }

    // MARK: - 断线裁决

    /// 断线广播入口：全部未终结外部子操作按副作用类别提交终态。
    private func handleDisconnect(reason: String) {
        for operation in inFlight.values where !operation.isTerminal {
            operation.disconnect(reason: reason)
        }
        inFlight = inFlight.filter { !$0.value.isTerminal }
    }

    /// 代次失效广播入口：归属插件的全部未终结子操作提交 staleGeneration
    /// 失败终态（旧代次服务结果一律不再交付）。
    private func handleGenerationInvalidated(
        pluginID: PluginID, reason: String
    ) {
        guard pluginID == self.pluginID else { return }
        for (operationID, operation) in inFlight where !operation.isTerminal {
            operation.fail(PluginError.staleGeneration(
                "外部插件已停用或切换运行代次，旧代次服务结果不再交付（\(reason)）",
                operationID: operationID
            ))
        }
        inFlight = inFlight.filter { !$0.value.isTerminal }
    }

    // MARK: - 执行体

    /// 执行一次外部服务调用；自身绝不抛错（一切失败经操作句柄提交
    /// 终态）。
    private func runExecution<I: Codable & Sendable, O: Codable & Sendable>(
        operation: ManagedOperation<JSONValue>,
        definition: ServiceDefinition<I, O>,
        selection: ServiceSelection,
        input: JSONValue
    ) async {
        defer {
            inFlight.removeValue(forKey: operation.operationID)
            inFlightContexts.removeValue(forKey: operation.operationID)
        }
        do {
            // 1. 尚未派发即取消：不向外部发起调用。
            if operation.isCancellationRequested {
                operation.cancel(reason: "已取消，未派发外部服务调用")
                return
            }
            // 2. 按需激活（幂等且单飞合并）。
            let activation = try await lifecycle.activateIfNeeded(pluginID: pluginID)

            // 3. 装配子操作线上上下文（真实激活代次、裁剪后的剩余预算）。
            let wireContext = try OperationWireContext(
                sessionID: activation.sessionID,
                generation: activation.generation.token,
                operationID: operation.operationID,
                parentOperationID: operation.parentOperationID,
                remainingBudgetMs: operation.remainingBudgetMilliseconds
            )
            inFlightContexts[operation.operationID] = wireContext
            let params = try ExternalInvocationParams.makeServiceParams(
                context: wireContext,
                providerID: selection.providerID,
                configurationID: selection.configurationID,
                contractID: definition.contractID,
                contractVersion: definition.contractVersion,
                methodID: definition.methodID,
                input: input
            )

            // 4. 发起外部服务调用（同一外部会话）。
            let result = try await activation.session.invokeService(
                params, tracking: ExternalRequestTracking()
            )

            // 5. 代次隔离：切换代次后旧代次迟到结果一律丢弃。
            guard !operation.isTerminal else { return }
            if let current = lifecycle.generation(for: pluginID),
                current.token != activation.generation.token {
                operation.fail(PluginError.staleGeneration(
                    "外部插件已停用或切换运行代次，旧代次服务结果不再交付",
                    operationID: operation.operationID
                ))
                return
            }

            // 6. 输出 schema 校验并提交终态。
            let outputFailures = definition.outputSchema.validate(result.output)
            guard outputFailures.isEmpty else {
                operation.fail(PluginError.businessFailure(
                    "服务 \(definition.contractID.rawValue)#\(definition.methodID.rawValue) "
                        + "输出未通过 outputSchema 校验："
                        + "\(outputFailures.first.map { "\($0)" } ?? "")",
                    details: .object([
                        "contractID": .string(definition.contractID.rawValue),
                        "failures": .array(outputFailures.map { .string("\($0)") })
                    ])
                ))
                return
            }
            operation.complete(result.output)
        } catch is CancellationError {
            if !operation.isTerminal {
                operation.cancel(reason: "外部服务执行任务被取消")
            }
        } catch let error as ExternalSessionError {
            guard !operation.isTerminal else { return }
            switch error {
            case .disconnected(let reason):
                operation.disconnect(reason: reason)
            case .requestTimeout:
                operation.expireDeadline()
            case .malformedResponse(let detail):
                operation.fail(PluginError.businessFailure(
                    "外部服务应答形态非法：\(detail)",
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
                    "外部服务执行失败：\(String(describing: type(of: error)))",
                    operationID: operation.operationID
                ))
            }
        }
    }
}
