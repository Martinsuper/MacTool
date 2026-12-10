//
// NativeServiceClients.swift
// MacTool 插件平台 · PluginKernel 模块 · Services
//
// 原生 ServiceClients / ServiceClient 执行桥接（T14，
// docs/plugin-implementation-tasks.md T14；docs/plugin-sdk-protocol.md
// 第 4、5、8、9、12 节）：
// - NativeServiceClients：实现 PluginSDK.ServiceClients——按
//   ServiceSelection（显式 providerID / configurationID / 契约版本）与
//   类型化 ServiceDefinition 解析绑定精确契约版本的服务客户端；
//   * 授权核验：调用方清单必须声明对该契约的 requires（或自供
//     provides）依赖，且 definition.contractVersion 落在声明范围内，
//     否则抛 PluginError（kind: permissionDenied）；
//   * Provider 解析：只使用 selection.providerID 显式选定的 Provider；
//     选定 Provider 不存在/不提供该契约/版本不兼容/被禁用/卸载/隔离
//     时一律抛 PluginError（kind: dependencyUnavailable），严禁自动
//     静默改用云端或任何其他远程 Provider（本地优先，无降级路径）；
//   * 账户归属：configurationID 必须位于注入策略授权的配置集合内，
//     否则抛 PluginError（kind: permissionDenied）；
//   * 能力交集：selection.requiredCapabilities 必须全部位于 Provider
//     声明的能力集合内（调用服务不放大授权）；
//   * 按需激活：通过注入的激活入口激活 Provider 归属插件并核验其
//     已提交绑定包含该契约+版本+方法；
//   * 租约登记：为本次解析登记 LeaseID 并绑定调用方作用域（T09）。
// - NativeServiceClient：发起服务方法调用——校验输入 schema、核验
//   租约仍活跃、创建受 OperationCoordinator 管理的操作（有父操作时
//   使用 startChild 继承并裁剪父预算、传递取消语义），在受管任务中
//   调用类型擦除绑定并把结果/错误提交为唯一终态，返回 OperationCall；
// - NativeOperationCall：等待唯一终态（提交前校验输出 schema 并解码
//   为类型化输出）；cancel() 请求协调器取消并取消执行任务（确认不
//   是终态；nonIdempotentWrite 中断按 outcomeUnknown 裁决）。
//
// 时间与等待：操作期限由注入时钟驱动（测试注入 T07 VirtualClock）；
// 等待一律挂起，内核绝不使用真实 Task.sleep 或轮询。
//

import Foundation
import PluginSDK

// MARK: - 原生服务依赖出口

/// 绑定单一调用方的原生 `ServiceClients` 实现。
/// 每次 `client(for:definition:)` 解析都会完成授权核验、Provider 选择、
/// 按需激活与租约登记，返回绑定精确契约版本的 `NativeServiceClient`。
public final class NativeServiceClients: ServiceClients, @unchecked Sendable {
    /// 注册表配置（宿主注入的解析与执行依赖）。
    private let configuration: ServiceRegistryConfiguration
    /// 调用方绑定上下文。
    private let caller: ServiceCallerContext

    /// 内部构造：由 `ServiceRegistry.clients(for:)` 装配。
    init(configuration: ServiceRegistryConfiguration, caller: ServiceCallerContext) {
        self.configuration = configuration
        self.caller = caller
    }

    // MARK: ServiceClients（协议入口）

    /// 解析并返回类型化服务客户端；默认不绑定父操作（根操作）。
    public func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection,
        definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O> {
        try await client(
            for: selection, definition: definition,
            parentOperationID: caller.parentOperationID
        )
    }

    /// 解析并返回类型化服务客户端；`parentOperationID` 非空时服务调用
    /// 创建其子操作（继承并裁剪父预算、传递取消语义）。
    public func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection,
        definition: ServiceDefinition<I, O>,
        parentOperationID: OperationID?
    ) async throws -> any ServiceClient<I, O> {
        // 1) 授权依赖声明核验：调用方清单必须声明该契约依赖（或自供）。
        let requirement = try Self.requireDeclaredDependency(
            caller: caller, definition: definition
        )

        // 2) Provider 解析：只使用显式选定的 providerID，绝不静默改选。
        guard let providing = configuration.catalog.serviceProviding(
            for: selection.providerID
        ), providing.contractID == definition.contractID else {
            throw Self.dependencyUnavailable(
                "选定的 Provider 不存在或不提供该契约（不自动改用其他 Provider）",
                selection: selection, definition: definition
            )
        }

        // 3) 契约版本校验：调用方声明范围 + 精确绑定。
        //    自供路径（requirement == nil）由 provides 精确版本声明承担。
        if let requirement {
            guard requirement.versionRange.contains(definition.contractVersion),
                requirement.versionRange.contains(providing.contribution.contractVersion)
            else {
                throw Self.dependencyUnavailable(
                    "契约版本 \(providing.contribution.contractVersion.description) "
                        + "不在声明范围 \(requirement.versionRange.description) 内",
                    selection: selection, definition: definition
                )
            }
        }
        guard providing.contribution.contractVersion == definition.contractVersion else {
            throw Self.dependencyUnavailable(
                "Provider 契约版本 \(providing.contribution.contractVersion.description) "
                    + "与请求绑定的 \(definition.contractVersion.description) 不一致"
                    + "（本地解析只绑定精确契约版本，不静默协商替代版本）",
                selection: selection, definition: definition
            )
        }

        // 4) 可用性核验：禁用/卸载/隔离的 Provider 直接不可用，绝不回退。
        guard await configuration.isProviderAvailable(selection.providerID) else {
            throw Self.dependencyUnavailable(
                "选定的 Provider 当前不可用（被禁用、卸载或隔离）；"
                    + "不会自动改用云端或其他 Provider",
                selection: selection, definition: definition
            )
        }

        // 5) 调用方策略与账户归属核验。
        guard await configuration.accountPolicy.isCallerAuthorized(
            callerPluginID: caller.pluginID, providerID: selection.providerID
        ) else {
            throw PluginError.permissionDenied(
                "调用方 \(caller.pluginID.rawValue) 无权使用 Provider "
                    + selection.providerID.rawValue
            )
        }
        let authorizedConfigurations = await configuration.accountPolicy
            .isConfigurationAuthorized(
                providerID: selection.providerID,
                configurationID: selection.configurationID
            )
        guard authorizedConfigurations else {
            throw PluginError.permissionDenied(
                "账户配置 \(selection.configurationID) 不在 Provider "
                    + selection.providerID.rawValue + " 的授权配置范围内"
            )
        }

        // 6) 能力交集：调用服务不放大授权。
        let providerCapabilities = Set(providing.contribution.capabilities)
        for capability in selection.requiredCapabilities
        where !providerCapabilities.contains(capability) {
            throw PluginError.permissionDenied(
                "所需能力 \(capability.rawValue) 未由 Provider "
                    + selection.providerID.rawValue + " 声明"
            )
        }

        // 7) Provider 归属插件按需激活（幂等；失败原样上抛）。
        let activation: PluginActivationResult
        do {
            activation = try await configuration.activateProviderPlugin(
                providing.pluginID
            )
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw Self.dependencyUnavailable(
                "Provider 激活失败：\(error)",
                selection: selection, definition: definition
            )
        }

        // 8) 绑定核验：已提交绑定必须包含契约+版本+方法。
        let runtime = ServiceProviderRuntime(
            pluginID: providing.pluginID,
            generation: activation.generation,
            bindings: activation.bindings,
            contractVersion: providing.contribution.contractVersion
        )
        guard runtime.binding(
            contractID: definition.contractID,
            contractVersion: runtime.contractVersion,
            methodID: definition.methodID
        ) != nil else {
            throw Self.dependencyUnavailable(
                "Provider 未绑定该契约版本的指定方法 "
                    + definition.methodID.rawValue,
                selection: selection, definition: definition
            )
        }

        // 9) 租约登记：绑定调用方作用域（关闭时统一回收）。
        let lease = try await configuration.leases.acquire(
            consumerPluginID: caller.pluginID,
            contractID: definition.contractID,
            providerID: selection.providerID,
            providerPluginID: providing.pluginID,
            configurationID: selection.configurationID,
            contractVersion: runtime.contractVersion,
            scope: caller.scope
        )

        return NativeServiceClient(
            configuration: configuration,
            caller: caller,
            selection: selection,
            definition: definition,
            declaredRequirement: requirement,
            runtime: runtime,
            lease: lease,
            parentOperationID: parentOperationID
        )
    }

    // MARK: 解析核验（内部）

    /// 调用方清单必须声明对该契约的授权依赖（requires）或自供
    /// （provides），且 definition.contractVersion 落在声明范围内。
    private static func requireDeclaredDependency<I, O>(
        caller: ServiceCallerContext, definition: ServiceDefinition<I, O>
    ) throws -> ServiceRequirement? {
        if let requirement = caller.manifest.requires.first(where: {
            $0.contract == definition.contractID
                && $0.versionRange.contains(definition.contractVersion)
        }) {
            return requirement
        }
        if caller.manifest.provides.contains(where: {
            $0.contract == definition.contractID
                && $0.contractVersion == definition.contractVersion
        }) {
            // 自供服务：调用方对该契约的授权由自身 provides 声明承担。
            return nil
        }
        throw PluginError.permissionDenied(
            "调用方 \(caller.pluginID.rawValue) 未声明对契约 "
                + definition.contractID.rawValue + " 的依赖，拒绝越权调用",
            details: .object([
                "callerPluginID": .string(caller.pluginID.rawValue),
                "contractID": .string(definition.contractID.rawValue),
                "contractVersion": .string(definition.contractVersion.description)
            ])
        )
    }

    /// 结构化 dependencyUnavailable 错误（携带选定 Provider 与契约）。
    private static func dependencyUnavailable<I, O>(
        _ reason: String,
        selection: ServiceSelection,
        definition: ServiceDefinition<I, O>
    ) -> PluginError {
        PluginError(
            kind: .dependencyUnavailable,
            message: "服务 \(definition.contractID.rawValue)#"
                + definition.methodID.rawValue + " 不可用：\(reason)",
            details: .object([
                "providerID": .string(selection.providerID.rawValue),
                "configurationID": .string(selection.configurationID),
                "contractID": .string(definition.contractID.rawValue),
                "contractVersion": .string(definition.contractVersion.description),
                "methodID": .string(definition.methodID.rawValue)
            ])
        )
    }
}

// MARK: - 原生服务客户端

/// 绑定解析结果的原生 `ServiceClient`：发起服务方法调用、创建受管
/// 操作并把类型擦除绑定接入终态协调。
public final class NativeServiceClient<I: Codable & Sendable, O: Codable & Sendable>:
    ServiceClient, @unchecked Sendable {
    public typealias Input = I
    public typealias Output = O

    private let configuration: ServiceRegistryConfiguration
    private let caller: ServiceCallerContext
    private let selection: ServiceSelection
    private let definition: ServiceDefinition<I, O>
    private let runtime: ServiceProviderRuntime
    private let lease: ServiceLeaseRecord
    private let parentOperationID: OperationID?

    init(
        configuration: ServiceRegistryConfiguration,
        caller: ServiceCallerContext,
        selection: ServiceSelection,
        definition: ServiceDefinition<I, O>,
        declaredRequirement: ServiceRequirement?,
        runtime: ServiceProviderRuntime,
        lease: ServiceLeaseRecord,
        parentOperationID: OperationID?
    ) {
        self.configuration = configuration
        self.caller = caller
        self.selection = selection
        self.definition = definition
        self.runtime = runtime
        self.lease = lease
        self.parentOperationID = parentOperationID
    }

    /// 发起服务方法调用：
    /// 1) 校验输入 schema 并编码为 JSONValue；
    /// 2) 核验租约仍活跃（作用域关闭/显式释放后拒绝新调用）；
    /// 3) 复核 Provider 可用性（禁用后绝不静默改用其他 Provider）；
    /// 4) 创建受管操作（有父操作 → startChild 继承并裁剪父预算；
    ///    无父操作 → 根操作），操作归属 Provider 插件与其代次；
    /// 5) 在受管任务中调用类型擦除绑定，结果/错误提交为唯一终态；
    /// 6) 立即返回可取消调用句柄（不等待业务结果）。
    public func start(
        _ input: I, options: CallOptions
    ) async throws -> any OperationCall<O> {
        // 1) 输入校验（执行前）。
        let inputJSON = try Self.jsonValue(
            from: input, failureLabel: "服务输入"
        )
        do {
            try definition.inputSchema.validateOrThrow(inputJSON)
        } catch let failure as JSONSchemaValidationFailure {
            throw PluginError.invalidState(
                "服务输入 schema 校验失败：\(failure)"
            )
        }

        // 2) 租约核验：作用域关闭或显式释放后拒绝新调用。
        guard configuration.leases.isActive(lease.leaseID) else {
            throw PluginError.resourceExpired(
                "服务租约已释放（\(lease.leaseID.rawValue)），拒绝新调用",
                details: .object([
                    "leaseID": .string(lease.leaseID.rawValue),
                    "providerID": .string(selection.providerID.rawValue)
                ])
            )
        }

        // 3) Provider 可用性复核（绝不静默切换）。
        guard await configuration.isProviderAvailable(selection.providerID) else {
            throw PluginError(
                kind: .dependencyUnavailable,
                message: "Provider \(selection.providerID.rawValue) 已不可用；"
                    + "不会自动改用云端或其他 Provider",
                details: .object([
                    "providerID": .string(selection.providerID.rawValue),
                    "contractID": .string(definition.contractID.rawValue)
                ])
            )
        }

        // 4) 创建受管操作（宿主生成操作 ID；预算不重置）。
        let operationID = try configuration.operationIDFactory()
        let sideEffectClass = Self.sideEffectClass(for: definition.effect)
        let operation: ManagedOperation<JSONValue>
        if let parentOperationID {
            operation = try configuration.operations.startChild(
                operationID: operationID,
                of: parentOperationID,
                pluginID: runtime.pluginID,
                generation: runtime.generation.token,
                sideEffectClass: sideEffectClass,
                requestedBudgetMilliseconds: options.requestedTotalBudgetMs
            )
        } else {
            operation = try configuration.operations.start(
                operationID: operationID,
                pluginID: runtime.pluginID,
                generation: runtime.generation.token,
                sideEffectClass: sideEffectClass,
                requestedBudgetMilliseconds: options.requestedTotalBudgetMs
            )
        }

        // 5) 子操作上下文（预算为操作裁剪后的剩余值；不可延长）。
        let context = try configuration.makeOperationContext(
            OperationIdentity(
                operationID: operationID,
                parentOperationID: parentOperationID
            ),
            RuntimeIdentity(
                sessionID: configuration.sessionID,
                generation: runtime.generation.token
            ),
            operation.remainingBudgetMilliseconds
        )

        // 6) 受管任务执行：绑定调用 → 唯一终态提交（先到者胜出）。
        let outputSchema = definition.outputSchema
        let effectClass = sideEffectClass
        guard let binding = runtime.binding(
            contractID: definition.contractID,
            contractVersion: runtime.contractVersion,
            methodID: definition.methodID
        ) else {
            // 解析时已核验；防御性兜底（不留下无绑定操作）。
            operation.fail(PluginError(
                kind: .dependencyUnavailable,
                message: "Provider 运行绑定缺失，服务调用无法执行",
                operationID: operationID
            ))
            throw PluginError(
                kind: .dependencyUnavailable,
                message: "Provider 运行绑定缺失，服务调用无法执行",
                operationID: operationID
            )
        }
        let executionTask = Task<Void, Never> { [operation] in
            // 操作在任务派发前已终结（如期限已过）：不执行业务。
            if operation.isTerminal { return }
            do {
                let output = try await binding.execute(
                    input: inputJSON, context: context
                )
                do {
                    try outputSchema.validateOrThrow(output)
                } catch let failure as JSONSchemaValidationFailure {
                    operation.fail(PluginError.invalidState(
                        "服务输出 schema 校验失败：\(failure)",
                        operationID: operationID
                    ))
                    return
                }
                operation.complete(output)
            } catch is CancellationError {
                // 非幂等写入被中断且结果未知：按 unknown 裁决（禁止
                // 自动重试）；可重算类别提交可重算取消终态。
                if effectClass.isOutcomeUnknownOnInterruption {
                    operation.fail(PluginError.outcomeUnknown(
                        "服务调用被中断且副作用结果不明，禁止自动重试",
                        operationID: operationID
                    ))
                } else {
                    operation.cancel(reason: "服务调用被取消")
                }
            } catch let pluginError as PluginError {
                operation.fail(pluginError)
            } catch {
                operation.fail(PluginError.businessFailure(
                    "服务调用失败：\(error)", operationID: operationID
                ))
            }
        }

        return NativeOperationCall<O>(
            operation: operation,
            outputSchema: outputSchema,
            coordinator: configuration.operations,
            executionTask: executionTask
        )
    }

    // MARK: 映射辅助

    /// EffectKind → 执行副作用分类（终态裁决依据）：
    /// pure → readOnly；localMutation → idempotentWrite；
    /// remoteMutation → nonIdempotentWrite（中断按 unknown 裁决）。
    static func sideEffectClass(for effect: EffectKind) -> ExecutionSideEffectClass {
        switch effect {
        case .pure: return .readOnly
        case .localMutation: return .idempotentWrite
        case .remoteMutation: return .nonIdempotentWrite
        }
    }

    /// 类型化值 → JSONValue（Codable 桥接；失败抛 invalidState）。
    private static func jsonValue<T: Codable>(
        from value: T, failureLabel: String
    ) throws -> JSONValue {
        do {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw PluginError.invalidState("\(failureLabel)无法编码为 JSON：\(error)")
        }
    }
}

// MARK: - 原生调用句柄

/// 原生 `OperationCall`：等待唯一终态并解码类型化输出；请求取消。
public final class NativeOperationCall<O: Codable & Sendable>:
    OperationCall, @unchecked Sendable {
    public typealias Output = O

    /// 受管操作句柄（终态唯一提交与等待）。
    private let operation: ManagedOperation<JSONValue>
    /// 输出 schema（提交前校验）。
    private let outputSchema: JSONSchema
    /// 操作协调器（取消请求入口）。
    private let coordinator: OperationCoordinator
    /// 执行任务（取消时协作停止）。
    private let executionTask: Task<Void, Never>

    init(
        operation: ManagedOperation<JSONValue>,
        outputSchema: JSONSchema,
        coordinator: OperationCoordinator,
        executionTask: Task<Void, Never>
    ) {
        self.operation = operation
        self.outputSchema = outputSchema
        self.coordinator = coordinator
        self.executionTask = executionTask
    }

    /// 操作标识（诊断关联）。
    public var operationID: OperationID { operation.operationID }

    /// 等待唯一终态；成功输出先经 outputSchema 校验再解码为类型化
    /// `Output`。失败类终态抛出其结构化 `PluginError`。
    public func result() async throws -> O {
        let outcome = try await operation.waitForTerminal()
        guard case .succeeded(let json) = outcome else {
            throw outcome.error ?? PluginError.invalidState(
                "终态缺少错误信息", operationID: operation.operationID
            )
        }
        do {
            try outputSchema.validateOrThrow(json)
        } catch let failure as JSONSchemaValidationFailure {
            throw PluginError.invalidState(
                "服务输出 schema 校验失败：\(failure)",
                operationID: operation.operationID
            )
        }
        do {
            return try JSONDecoder().decode(
                O.self, from: Data(StrictJSON.encode(json))
            )
        } catch {
            throw PluginError.invalidState(
                "服务输出无法解码为契约类型：\(error)",
                operationID: operation.operationID
            )
        }
    }

    /// 请求取消：向协调器登记取消请求（accepted 只代表收到信号，
    /// 不代表终态），并取消执行任务（协作停止）。随后仍由真实结果、
    /// 期限或中断裁决唯一终态。
    public func cancel() async throws -> CancellationAck {
        let ack = coordinator.requestCancellation(
            operationID: operation.operationID
        )
        executionTask.cancel()
        switch ack {
        case .accepted: return .accepted
        case .alreadyFinished: return .alreadyFinished
        case .notFound: return .notFound
        }
    }
}
