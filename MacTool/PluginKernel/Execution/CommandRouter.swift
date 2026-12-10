//
// CommandRouter.swift
// MacTool 插件平台 · PluginKernel 模块 · Execution
//
// 命令路由（T12，docs/plugin-implementation-tasks.md T12；
// docs/plugin-sdk-protocol.md 第 5、8、9、12 节）：
// - 实现 PluginSDK.CommandClient：类型化 start(I, O) → 立即返回
//   `any OperationCall<O>`；start 只做注册门禁、输入 Schema 校验与
//   操作创建，绝不阻塞等待激活与业务 Handler 结果；激活、排队或
//   执行失败由 result() 返回；
// - 内核路由入口 dispatch(commandID:input:options:)：按 CommandID 与
//   原始 JSONValue 派发，供内部桥接与测试使用；
// - 注册与声明门禁：从 PluginCatalog 查询 IndexedCommandContribution
//   （未注册命令抛 PluginError kind: invalidState）；同步核对插件
//   当前状态（disabled / removed / 隔离 failed(isQuarantined) 拒绝
//   执行）；执行体内在激活事务提交前绝不执行 Handler（未提交绑定
//   不可执行）；
// - 输入 Schema 校验：以清单 CommandContribution.inputSchema 为权威
//   （T03 JSONSchema.validate）；失败直接从 start/dispatch 抛结构化
//   PluginError，不创建操作；
// - 操作创建：向 OperationCoordinator 创建 ManagedOperation（清单
//   EffectKind 映射 ExecutionSideEffectClass；期限取清单 timeoutMs 与
//   CallOptions.requestedTotalBudgetMs 的较小值，排队不重置总预算）；
// - 会话并发键：提供 sessionConcurrencyKey 时同键按序执行。
//

import Foundation
import PluginSDK

/// 命令路由：类型化与 JSON 派发统一入口。
/// 路由方法在 MainActor 上串行完成门禁与操作创建；执行体在独立
/// 任务（并发键链）内运行。
@MainActor
public final class CommandRouter: CommandClient {
    // MARK: - 依赖

    /// 描述目录（贡献索引查询）。
    private let catalog: PluginCatalog
    /// 生命周期状态机（状态门禁与按需激活）。
    private let lifecycle: PluginLifecycleManager
    /// 操作与终态协调器。
    private let coordinator: OperationCoordinator
    /// 原生执行器（执行体驱动）。
    private let executor: NativeCommandExecutor
    /// 会话并发键串行排队门闩。
    private let gate: CommandExecutionGate
    /// 操作 ID 生成器（宿主生成，全局唯一；不接受插件伪造）。
    private let makeOperationID: @Sendable () throws -> OperationID

    /// 默认操作 ID 生成：`op-<UUID>`（可见 ASCII，不透明 ID 规则）。
    nonisolated public static func hostGeneratedOperationID() throws -> OperationID {
        try OperationID("op-\(UUID().uuidString)")
    }

    // MARK: - 初始化

    /// 创建命令路由。
    /// - Parameters:
    ///   - catalog: 已登记描述目录。
    ///   - lifecycle: 生命周期状态机（与目录使用同一 PluginID 集合）。
    ///   - coordinator: 操作与终态协调器（注入单调时钟：生产使用
    ///     SystemMonotonicOperationClock，测试注入虚拟时钟适配器）。
    ///   - sessionID: 宿主会话标识（进入执行上下文 RuntimeIdentity）。
    ///   - settings: 配置存储（对接 PluginSettingsStore（T13）或等价
    ///     实现；上下文内只读/快照语义）。
    ///   - makeOperationID: 操作 ID 生成器（缺省为宿主 UUID 生成）。
    ///   - events / capabilities / resources: 执行上下文出口（缺省为
    ///     内核默认：进度静默、未路由能力与资源拒绝）。
    public init(
        catalog: PluginCatalog,
        lifecycle: PluginLifecycleManager,
        coordinator: OperationCoordinator,
        sessionID: SessionID,
        settings: any SettingsAccess,
        makeOperationID: @escaping @Sendable () throws -> OperationID =
            { try CommandRouter.hostGeneratedOperationID() },
        events: any OperationEvents = SilentOperationEvents(),
        capabilities: any CapabilityClient = UnroutedCapabilityClient(),
        resources: any ResourceAccess = UnroutedResourceAccess()
    ) {
        self.catalog = catalog
        self.lifecycle = lifecycle
        self.coordinator = coordinator
        self.executor = NativeCommandExecutor(
            lifecycle: lifecycle,
            sessionID: sessionID,
            settings: settings,
            events: events,
            capabilities: capabilities,
            resources: resources
        )
        self.gate = CommandExecutionGate()
        self.makeOperationID = makeOperationID
    }

    // MARK: - CommandClient（类型化入口）

    /// 类型化启动命令：注册门禁与输入 Schema 校验通过、操作创建
    /// 成功后立即返回句柄；不等待激活与业务 Handler 结果。
    /// 参数与授权错误直接抛出；业务结果由 `result()` 等待。
    public func start<I: Codable & Sendable, O: Codable & Sendable>(
        _ definition: CommandDefinition<I, O>,
        input: I,
        options: CallOptions
    ) async throws -> any OperationCall<O> {
        let json = try CommandInputEncoding.encode(input, commandID: definition.id)
        let routed = try dispatch(commandID: definition.id, input: json, options: options)
        let commandID = definition.id
        return RoutedOperationCall<O>(
            operation: routed.operation,
            coordinator: routed.coordinator,
            executionTask: routed.executionTask,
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
    /// 测试使用）。返回 JSON 输出句柄。
    /// - Throws: PluginError(kind: invalidState) —— 命令未注册、归属
    ///   插件未登记、未启用/已卸载/隔离失败态；
    ///   PluginError(kind: businessFailure) —— 输入未通过清单
    ///   inputSchema 校验（携带全部失败路径细节）。
    @discardableResult
    public func dispatch(
        commandID: CommandID,
        input: JSONValue,
        options: CallOptions
    ) throws -> RoutedOperationCall<JSONValue> {
        // 1. 注册与声明门禁：清单贡献索引。
        guard let indexed = catalog.command(for: commandID) else {
            throw PluginError(
                kind: .invalidState,
                message: "命令未注册：\(commandID.rawValue)",
                details: .object(["commandID": .string(commandID.rawValue)])
            )
        }
        let pluginID = indexed.pluginID

        // 2. 生命周期门禁（同步快照；执行体内激活时再次核验）。
        guard let record = lifecycle.record(for: pluginID) else {
            throw PluginError(
                kind: .invalidState,
                message: "命令归属插件未在目录登记：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "commandID": .string(commandID.rawValue)
                ])
            )
        }
        if record.isQuarantined {
            throw PluginError(
                kind: .invalidState,
                message: "插件处于原生残留隔离失败态，拒绝执行命令：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "commandID": .string(commandID.rawValue)
                ])
            )
        }
        switch record.state {
        case .disabled:
            throw PluginError(
                kind: .invalidState,
                message: "插件未启用，拒绝执行命令：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "commandID": .string(commandID.rawValue)
                ])
            )
        case .removed:
            throw PluginError(
                kind: .invalidState,
                message: "插件已卸载，拒绝执行命令：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "commandID": .string(commandID.rawValue)
                ])
            )
        case .dormant, .starting, .active, .stopping, .failed:
            // dormant / 可重试 failed → 执行体内按需激活（不在此阻塞）；
            // starting → 与在途激活单飞合并；active → 直接使用已提交
            // 绑定；stopping → 激活等待在途回收后按最新状态裁决。
            break
        }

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
        let requestedBudgetMs = Self.effectiveBudget(
            options: options, contribution: indexed.contribution
        )
        let sideEffectClass = CommandEffectMapping.executionSideEffectClass(
            indexed.contribution.effect ?? .pure
        )

        // 5. 创建操作并登记（操作 ID 由宿主生成且全局唯一）。
        let operationID = try makeOperationID()
        // 代次：已激活插件使用当前代次；尚未激活（dormant/failed）使用
        // 暂存代次（执行体激活成功后以真实代次装配上下文）。
        let generation = try Self.provisionalGeneration(
            record: record, operationID: operationID
        )
        let operation: ManagedOperation<JSONValue> = try coordinator.start(
            operationID: operationID,
            pluginID: pluginID,
            generation: generation,
            sideEffectClass: sideEffectClass,
            requestedBudgetMilliseconds: requestedBudgetMs
        )

        // 6. 调度执行：独立任务 + 会话并发键串行排队（同键按序执行，
        //    排队计入同一总预算）；执行体自身绝不抛错，一切失败经
        //    操作句柄提交终态。
        let executionTask = gate.enqueue(key: options.sessionConcurrencyKey) { [executor, operation, pluginID, commandID, input] previous in
            do {
                if let previous {
                    // 等待同键前序执行完成；自身被取消时确定性中断
                    // （前序任务独立收敛，不受影响）。
                    do { try await previous.value } catch {}
                    if Task.isCancelled { throw CancellationError() }
                }
                await executor.execute(
                    operation: operation,
                    pluginID: pluginID,
                    commandID: commandID,
                    input: input
                )
            } catch is CancellationError {
                // 尚未派发即取消：不执行 Handler，提交 cancelled 终态。
                if !operation.isTerminal {
                    operation.cancel(reason: "尚未派发即被取消，未执行命令处理器")
                }
            } catch {
                if !operation.isTerminal {
                    operation.fail(PluginError.businessFailure(
                        "命令执行调度失败：\(error)"
                    ))
                }
            }
        }

        return RoutedOperationCall<JSONValue>(
            operation: operation,
            coordinator: coordinator,
            executionTask: executionTask,
            decode: { $0 }
        )
    }

    // MARK: - 内部实现

    /// 期限取值：CallOptions 申请总预算与清单 timeoutMs 的较小值
    /// （清单缺省期限时不缩水；排队、协商与重试不得重置总预算）。
    static func effectiveBudget(
        options: CallOptions, contribution: CommandContribution
    ) -> Int64 {
        var budget = options.requestedTotalBudgetMs
        if let timeoutMs = contribution.timeoutMs, timeoutMs >= 1 {
            budget = min(budget, Int64(timeoutMs))
        }
        return budget
    }

    /// 暂存代次：已激活插件使用当前代次；尚无激活尝试时生成唯一
    /// 暂存代次（执行体激活成功后以真实代次装配上下文）。
    static func provisionalGeneration(
        record: PluginLifecycleRecord, operationID: OperationID
    ) throws -> GenerationID {
        if let token = record.generation?.token { return token }
        return try GenerationID("gen-pending-\(operationID.rawValue)")
    }
}
