//
// CapabilityAuthorizationRouter.swift
// MacTool 插件平台 · PluginKernel 模块 · Capabilities
//
// 能力授权与代理路由（docs/plugin-implementation-tasks.md T25；
// docs/plugin-sdk-protocol.md 第 4、8、8.1、9、12 节）：
// - 权威宿主身份：调用者身份（callerPluginID / generation /
//   callerOperationID）由宿主绑定并传入，绝不使用插件请求参数中
//   自报或伪造的调用者标识；线上 capability.request 的 wire context
//   仅作一致性核验（操作/代次/会话不一致即 permissionDenied）；
// - 清单声明校验：核验调用方（及经服务委托时的服务提供方）在
//   PluginCatalog 清单 capabilities 中的声明，未声明一律
//   permissionDenied；
// - 交集授权与防放大：有效允许集 = 调用者清单允许集 ∩（委托时）
//   服务声明能力集 ∩ 宿主系统授予集；服务 Provider 即使拥有更高
//   权限也不得扩大调用方原有权限；
// - 子操作代理：每次授权通过经 OperationCoordinator.startChild 创建
//   子操作（继承并裁剪父预算，总预算绝不重置；子期限 ≤ 父期限）；
//   父操作终结自动级联收敛子操作，系统撤回经 registerRevocationHandler
//   回调主动失败在途子操作并取消后端任务，返回结构化取消/权限错误；
// - 后端分发：经 CapabilityBackendRegistry 按 CapabilityID 分发；
//   未注册后端一律 dependencyUnavailable。
//
// 时间与等待：期限由注入时钟（协调器侧）驱动；等待一律挂起，内核
// 绝不使用真实 Task.sleep 或轮询。
//

import Foundation
import PluginSDK

// MARK: - 宿主权威身份与委托

/// 宿主绑定的能力调用者身份（权威身份）。
/// 由宿主在组装调用上下文时绑定，路由只信任本值。
public struct CapabilityCallerIdentity: Sendable, Hashable {
    /// 调用方插件 ID。
    public let callerPluginID: PluginID
    /// 调用方运行代次。
    public let generation: GenerationID
    /// 调用方业务操作（代理子操作的父操作）。
    public let callerOperationID: OperationID

    /// 公开构造。
    public init(
        callerPluginID: PluginID,
        generation: GenerationID,
        callerOperationID: OperationID
    ) {
        self.callerPluginID = callerPluginID
        self.generation = generation
        self.callerOperationID = callerOperationID
    }
}

/// 服务委托：调用方经由某服务 Provider 代理请求能力时，携带该
/// Provider 归属插件；路由同时核验提供方清单声明并取交集。
public struct CapabilityDelegation: Sendable, Hashable {
    /// 服务提供方归属插件。
    public let providerPluginID: PluginID

    /// 公开构造。
    public init(providerPluginID: PluginID) {
        self.providerPluginID = providerPluginID
    }
}

// MARK: - 路由

/// 能力授权与代理路由：授权裁决 + 子操作代理 + 后端分发。
/// 线程安全（互斥锁保护在途表）；可从任意并发域调用。
public final class CapabilityAuthorizationRouter: @unchecked Sendable {
    /// 在途代理子操作跟踪。
    private struct InflightChild {
        let capability: CapabilityID
        let operation: ManagedOperation<JSONValue>
        var executionTask: Task<Void, Never>?
    }

    /// 描述目录（清单声明核验来源；只读查询）。
    private let catalog: PluginCatalog
    /// 操作与终态协调器（子操作创建与级联收敛）。
    private let operations: OperationCoordinator
    /// 宿主会话标识（线上 context 会话一致性核验）。
    private let sessionID: SessionID
    /// 操作 ID 工厂：宿主生成全局唯一子操作 ID（不接受插件伪造）。
    private let operationIDFactory: @Sendable () throws -> OperationID
    /// 系统/用户授权策略。
    private let systemPolicy: any SystemPermissionPolicy
    /// 能力后端注册表。
    private let backends: CapabilityBackendRegistry

    private let lock = NSLock()
    private var inflight: [OperationID: InflightChild] = [:]

    /// 公开构造：全部依赖由宿主注入。
    public init(
        catalog: PluginCatalog,
        operations: OperationCoordinator,
        sessionID: SessionID,
        operationIDFactory: @Sendable @escaping () throws -> OperationID,
        systemPolicy: any SystemPermissionPolicy,
        backends: CapabilityBackendRegistry
    ) {
        self.catalog = catalog
        self.operations = operations
        self.sessionID = sessionID
        self.operationIDFactory = operationIDFactory
        self.systemPolicy = systemPolicy
        self.backends = backends
    }

    // MARK: 观测

    /// 在途代理子操作数量（诊断用）。
    public var inflightCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return inflight.count
    }

    // MARK: 在途表（同步助手：锁调用不直接出现在异步上下文）

    private func trackChild(_ id: OperationID, capability: CapabilityID, operation: ManagedOperation<JSONValue>) {
        lock.lock()
        defer { lock.unlock() }
        inflight[id] = InflightChild(capability: capability, operation: operation, executionTask: nil)
    }

    private func untrackChild(_ id: OperationID) {
        lock.lock()
        defer { lock.unlock() }
        inflight.removeValue(forKey: id)
    }

    private func setExecutionTask(_ id: OperationID, task: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        inflight[id]?.executionTask = task
    }

    private func inflightTargets(for capability: CapabilityID) -> [InflightChild] {
        lock.lock()
        defer { lock.unlock() }
        return inflight.values.filter { $0.capability == capability }
    }

    // MARK: 撤回订阅

    /// 订阅系统权限撤回回调；在途命中能力的子操作将被主动失败
    /// （permissionDenied）并取消后端任务。
    public func observeRevocations() async {
        await systemPolicy.registerRevocationHandler { [weak self] capability in
            self?.handleRevocation(capability)
        }
    }

    /// 处理指定能力的系统撤回：失败全部在途命中子操作并取消其
    /// 后端任务（幂等；已终结子操作不受影响）。
    public func handleRevocation(_ capability: CapabilityID) {
        let targets = inflightTargets(for: capability)
        for target in targets {
            _ = target.operation.fail(PluginError.permissionDenied(
                "能力 \(capability.rawValue) 的系统授权已被撤回，代理子操作终止",
                operationID: target.operation.operationID,
                details: .object(["capability": .string(capability.rawValue)])
            ))
            target.executionTask?.cancel()
        }
    }

    // MARK: 授权请求（SDK 路径）

    /// 授权并代理能力请求；返回能力输出。
    /// - Parameters:
    ///   - definition: 能力定义（含 effect，用于终态裁决）。
    ///   - input: 能力输入（按 inputSchema 校验）。
    ///   - caller: 宿主绑定的权威调用者身份。
    ///   - delegation: 经服务委托时携带提供方归属插件；直接调用传 nil。
    ///   - requestedBudgetMs: 申请的子操作预算毫秒；nil 时使用父剩余。
    ///   - parentRemainingBudgetMs: 父操作剩余预算（KernelOperationContext
    ///     传入 operation.remainingBudgetMs；申请预算绝不超出父剩余）。
    public func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        caller: CapabilityCallerIdentity,
        delegation: CapabilityDelegation? = nil,
        requestedBudgetMs: Int64? = nil,
        parentRemainingBudgetMs: Int64? = nil
    ) async throws -> JSONValue {
        let (_, output) = try await requestWithOperation(
            definition: definition,
            input: input,
            caller: caller,
            delegation: delegation,
            requestedBudgetMs: requestedBudgetMs,
            parentRemainingBudgetMs: parentRemainingBudgetMs
        )
        return output
    }

    /// 授权并代理能力请求；同时返回代理子操作标识（供线上结果封装）。
    public func requestWithOperation(
        definition: CapabilityDefinition,
        input: JSONValue,
        caller: CapabilityCallerIdentity,
        delegation: CapabilityDelegation? = nil,
        requestedBudgetMs: Int64? = nil,
        parentRemainingBudgetMs: Int64? = nil
    ) async throws -> (OperationID, JSONValue) {
        // 1)–6) 前置校验（清单声明、系统授权、目的地、输入 schema 与后端存在性）。
        let backend = try await validatedBackend(
            definition: definition, input: input, caller: caller, delegation: delegation
        )
        // 7) 预算：申请绝不超出父剩余；总预算由 startChild 裁剪保证不重置。
        let fallback = parentRemainingBudgetMs ?? ProtocolDeadlines.commandMs
        var budget = requestedBudgetMs ?? fallback
        if let parentRemaining = parentRemainingBudgetMs {
            budget = min(budget, parentRemaining)
        }
        guard budget >= 1 else {
            throw PluginError.deadlineExceeded(
                "父操作剩余预算不足，拒绝创建能力代理子操作"
            )
        }
        guard budget <= ProtocolDeadlines.maxTotalBudgetMs else {
            throw PluginError.quotaExceeded(
                "能力代理申请预算 \(budget)ms 超过宿主总预算上限"
            )
        }
        // 8) 创建代理子操作（父不存在/已终结时抛 invalidState，不创建孤儿）。
        let childID = try operationIDFactory()
        let sideEffect = Self.sideEffectClass(for: definition.effect)
        let child: ManagedOperation<JSONValue>
        do {
            child = try operations.startChild(
                operationID: childID,
                of: caller.callerOperationID,
                pluginID: caller.callerPluginID,
                generation: caller.generation,
                sideEffectClass: sideEffect,
                requestedBudgetMilliseconds: budget
            )
        } catch let pluginError as PluginError {
            throw pluginError
        }
        // 9) 在途登记。
        trackChild(childID, capability: definition.capabilityID, operation: child)
        defer { untrackChild(childID) }
        // 10) 后端上下文（取消检查直连子操作信号）。
        let backendContext = CapabilityBackendContext(
            callerPluginID: caller.callerPluginID,
            generation: caller.generation,
            parentOperationID: caller.callerOperationID,
            childOperationID: childID,
            remainingBudgetMs: child.remainingBudgetMilliseconds,
            cancellationChecker: { [weak child] in
                child?.isCancellationRequested ?? true
            }
        )
        // 11) 受管执行任务：后端 → 唯一终态提交（先到者胜出）。
        let outputSchema = definition.outputSchema
        let capabilityID = definition.capabilityID
        let executionTask = Task<Void, Never> { [weak child] in
            guard let child else { return }
            do {
                let output = try await backend.handle(
                    capability: capabilityID, input: input, context: backendContext
                )
                if let outputSchema {
                    do {
                        try outputSchema.validateOrThrow(output)
                    } catch {
                        _ = child.fail(PluginError.invalidState(
                            "能力输出 schema 校验失败：\(error)",
                            operationID: childID
                        ))
                        return
                    }
                }
                _ = child.complete(output)
            } catch is CancellationError {
                if !child.isTerminal {
                    if sideEffect.isOutcomeUnknownOnInterruption {
                        _ = child.fail(PluginError.outcomeUnknown(
                            "能力后端被中断且副作用结果不明，禁止自动重试",
                            operationID: childID
                        ))
                    } else {
                        _ = child.cancel(reason: "能力后端执行被取消")
                    }
                }
            } catch let pluginError as PluginError {
                _ = child.fail(pluginError)
            } catch {
                _ = child.fail(PluginError.businessFailure(
                    "能力后端失败：\(error)", operationID: childID
                ))
            }
        }
        setExecutionTask(childID, task: executionTask)
        defer { executionTask.cancel() }
        // 12) 等待唯一终态（父级联取消/撤回经终态唤醒；等待者自身取消
        //     时取消后端并提交取消终态，避免泄漏）。
        do {
            let outcome = try await child.waitForTerminal()
            switch outcome {
            case .succeeded(let output):
                return (childID, output)
            case .failed(let error),
                .cancelled(let error),
                .expiredDeadline(let error),
                .outcomeUnknown(let error):
                throw error
            }
        } catch is CancellationError {
            executionTask.cancel()
            if !child.isTerminal {
                _ = child.cancel(reason: "能力请求等待被取消")
            }
            throw PluginError.cancelled(
                "能力请求等待被取消", operationID: childID
            )
        }
    }

    /// 请求前置校验（步骤 1–6）：调用方/服务提供方清单声明、系统授权、
    /// 目的地限制、输入 schema 与后端存在性；全部通过返回能力后端，
    /// 任一失败结构化拒绝且不创建子操作。
    private func validatedBackend(
        definition: CapabilityDefinition,
        input: JSONValue,
        caller: CapabilityCallerIdentity,
        delegation: CapabilityDelegation?
    ) async throws -> any CapabilityBackendHandler {
        // 1) 调用方清单声明校验。
        guard let callerManifest = catalog.manifest(for: caller.callerPluginID) else {
            throw CapabilityAuthorizationFailure.notDeclared(
                definition.capabilityID, owner: caller.callerPluginID, role: "调用方"
            )
        }
        guard let callerDeclaration = callerManifest.capabilities.first(
            where: { $0.id == definition.capabilityID }
        ) else {
            throw CapabilityAuthorizationFailure.notDeclared(
                definition.capabilityID, owner: caller.callerPluginID, role: "调用方"
            )
        }
        // 2) 服务委托提供方声明校验（交集授权，防放大）。
        if let delegation {
            guard let providerManifest = catalog.manifest(for: delegation.providerPluginID) else {
                throw CapabilityAuthorizationFailure.notDeclared(
                    definition.capabilityID,
                    owner: delegation.providerPluginID,
                    role: "服务提供方"
                )
            }
            guard providerManifest.capabilities.contains(
                where: { $0.id == definition.capabilityID }
            ) else {
                throw CapabilityAuthorizationFailure.notDeclared(
                    definition.capabilityID,
                    owner: delegation.providerPluginID,
                    role: "服务提供方"
                )
            }
        }
        // 3) 系统/用户授权。
        let approved = await systemPolicy.isApproved(
            definition.capabilityID, for: caller.callerPluginID
        )
        guard approved else {
            throw CapabilityAuthorizationFailure.notApproved(
                definition.capabilityID, caller: caller.callerPluginID
            )
        }
        // 4) 作用域（目的地）限制：清单声明的目的地必须位于系统允许集内。
        if let allowedDestinations = await systemPolicy.approvedDestinations(
            for: definition.capabilityID, caller: caller.callerPluginID
        ) {
            for destination in callerDeclaration.destinations
            where !allowedDestinations.contains(destination) {
                throw CapabilityAuthorizationFailure.destinationDenied(
                    definition.capabilityID,
                    caller: caller.callerPluginID,
                    destination: destination
                )
            }
        }
        // 5) 输入 schema 校验（执行前；失败不创建子操作）。
        if let inputSchema = definition.inputSchema {
            do {
                try inputSchema.validateOrThrow(input)
            } catch {
                throw PluginError.invalidState(
                    "能力输入 schema 校验失败：\(error)"
                )
            }
        }
        // 6) 后端存在性（前置，避免创建孤儿子操作）。
        guard let backend = backends.handler(for: definition.capabilityID) else {
            throw PluginError(
                kind: .dependencyUnavailable,
                message: "能力 \(definition.capabilityID.rawValue) 暂无平台后端（待 T26/T27/T39 注入）",
                details: .object([
                    "capability": .string(definition.capabilityID.rawValue)
                ])
            )
        }
        return backend
    }

    // MARK: 统一线上入口（供 T20 capability.request）

    /// 处理线上 capability.request：只信任宿主绑定的 caller，
    /// wire context 仅作一致性核验（操作/代次/会话不一致即拒绝，
    /// 防伪造；剩余预算绝不据此延长父期限）。
    public func handleWireRequest(
        _ params: CapabilityRequestParams,
        definition: CapabilityDefinition,
        caller: CapabilityCallerIdentity,
        delegation: CapabilityDelegation? = nil,
        requestedBudgetMs: Int64? = nil
    ) async throws -> CapabilityRequestResult {
        guard definition.capabilityID == params.capabilityID else {
            throw PluginError.invalidState("能力定义与线上请求能力 ID 不一致")
        }
        guard params.context.operationID == caller.callerOperationID else {
            throw CapabilityAuthorizationFailure.forgedIdentity(
                operationID: caller.callerOperationID
            )
        }
        guard params.context.generation == caller.generation else {
            throw PluginError.staleGeneration(
                "线上代次与宿主绑定代次不一致，拒绝伪造身份调用",
                operationID: caller.callerOperationID
            )
        }
        guard params.context.sessionID == sessionID else {
            throw CapabilityAuthorizationFailure.forgedIdentity(
                operationID: caller.callerOperationID
            )
        }
        let (childID, output) = try await requestWithOperation(
            definition: definition,
            input: params.input,
            caller: caller,
            delegation: delegation,
            requestedBudgetMs: requestedBudgetMs,
            parentRemainingBudgetMs: params.context.remainingBudgetMs
        )
        return try CapabilityRequestResult(
            json: .object([
                "operationID": .string(childID.rawValue),
                "output": output
            ]),
            path: .root
        )
    }

    // MARK: 映射

    /// CapabilityDefinition.effect → 执行副作用分类（终态裁决依据）。
    static func sideEffectClass(for effect: EffectKind) -> ExecutionSideEffectClass {
        switch effect {
        case .pure: return .readOnly
        case .localMutation: return .idempotentWrite
        case .remoteMutation: return .nonIdempotentWrite
        }
    }
}
