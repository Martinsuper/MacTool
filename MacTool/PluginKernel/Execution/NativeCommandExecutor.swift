//
// NativeCommandExecutor.swift
// MacTool 插件平台 · PluginKernel 模块 · Execution
//
// 原生命令执行器（T12，docs/plugin-implementation-tasks.md T12；
// docs/plugin-sdk-protocol.md 第 3、4、5、8、9 节）：
// - 执行体在独立任务内运行（start 创建操作后立即返回句柄，绝不
//   阻塞等待业务 Handler 结果）；
// - 按需激活：dormant / 可重试 failed → activateIfNeeded（幂等且
//   单飞合并）；激活事务提交前绝不执行 Handler（未提交绑定不可执行）；
//   disabled / removed / 隔离失败态由状态机拒绝并提交失败终态；
// - 输入已在路由层按清单 inputSchema 校验；类型化解码与 Handler
//   调用在已提交绑定（RegisteredCommandBinding）内完成；
// - 上下文装配：KernelOperationContext（真实激活代次、实时剩余
//   预算、只读快照配置、事件/能力/资源出口、checkCancellation）；
// - 输出校验：Handler 返回 JSONValue 后按绑定 outputSchema 校验；
//   输出无效提交结构化失败终态，绝不把非法输出交给调用方；
// - 旧代次结果丢弃：Handler 返回后核对插件当前代次与已提交绑定；
//   停用/重启导致代次变更（或协调器 invalidateGeneration 提交
//   staleGeneration 终态）时，旧代次迟到结果绝不交付；
// - 取消：尚未派发即取消 → 不执行 Handler，提交 cancelled 终态；
//   Handler 协作取消（CancellationError）→ 提交 cancelled 终态；
//   PluginError(kind: .cancelled) 同样落 cancelled 终态；
//   全部失败经 ManagedOperation 单一终态提交（先到者胜出，迟到
//   结果进入诊断，绝不覆盖已提交终态）。
//

import Foundation
import PluginSDK

/// 原生命令执行器：把已创建的操作驱动到唯一终态。
/// 全部依赖不可变注入；类型 Sendable，可在任意并发域调用。
public final class NativeCommandExecutor: Sendable {
    /// 生命周期状态机（按需激活与代次核对）。
    private let lifecycle: PluginLifecycleManager
    /// 宿主会话标识（进入每次执行的 RuntimeIdentity）。
    private let sessionID: SessionID
    /// 配置存储（上下文内只读/快照语义）。
    private let settings: any SettingsAccess
    /// 进度与流式正文出口。
    private let events: any OperationEvents
    /// 系统能力代理。
    private let capabilities: any CapabilityClient
    /// 资源句柄访问。
    private let resources: any ResourceAccess

    /// 公开构造。
    public init(
        lifecycle: PluginLifecycleManager,
        sessionID: SessionID,
        settings: any SettingsAccess,
        events: any OperationEvents = SilentOperationEvents(),
        capabilities: any CapabilityClient = UnroutedCapabilityClient(),
        resources: any ResourceAccess = UnroutedResourceAccess()
    ) {
        self.lifecycle = lifecycle
        self.sessionID = sessionID
        self.settings = settings
        self.events = events
        self.capabilities = capabilities
        self.resources = resources
    }

    /// 执行一次已创建的操作；自身绝不抛错（一切失败经操作句柄提交
    /// 终态）。由路由层在独立任务（并发键链）内调用。
    public func execute(
        operation: ManagedOperation<JSONValue>,
        pluginID: PluginID,
        commandID: CommandID,
        input: JSONValue
    ) async {
        do {
            // 1. 按需激活（幂等/单飞合并）；未提交绑定前绝不执行 Handler。
            //    disabled / removed / 隔离失败态 / 激活失败 / 激活中停用
            //    取消均在此抛出结构化错误。
            let activation = try await lifecycle.activateIfNeeded(pluginID: pluginID)
            guard let binding = activation.bindings.command(for: commandID) else {
                operation.fail(PluginError.invalidState(
                    "激活结果缺少命令绑定：\(commandID.rawValue)",
                    operationID: operation.operationID
                ))
                return
            }

            // 2. 尚未派发即取消：不执行 Handler（第 9 节）。
            if operation.isCancellationRequested {
                operation.cancel(reason: "已取消，未派发命令处理器")
                return
            }

            // 3. 装配上下文：真实激活代次、实时剩余预算、快照配置。
            let context = KernelOperationContext(
                identity: OperationIdentity(operationID: operation.operationID),
                runtime: RuntimeIdentity(
                    sessionID: sessionID, generation: activation.generation.token
                ),
                operation: operation,
                settings: OperationSettingsSnapshotCache(store: settings),
                events: events,
                capabilities: capabilities,
                resources: resources
            )

            // 4. 执行 Handler（类型擦除绑定负责类型化解码与编码）。
            let output = try await binding.execute(input: input, context: context)

            // 5. 旧代次结果丢弃：停用/重启导致代次变更或绑定不再提交时，
            //    迟到结果绝不交付（提交 staleGeneration 或维持已提交终态）。
            let record = await lifecycle.record(for: pluginID)
            if let record, Self.isStaleDelivery(
                record: record, generation: activation.generation.token
            ) {
                if !operation.isTerminal {
                    operation.fail(PluginError.staleGeneration(
                        "插件已停用或切换运行代次，旧代次结果不再交付",
                        operationID: operation.operationID
                    ))
                }
                return
            }
            guard !operation.isTerminal else {
                // 已提交终态（期限/取消/级联/旧代次失效）：迟到结果进入
                // 诊断，由协调器观察者记录，绝不覆盖已提交终态。
                return
            }

            // 6. 输出 schema 校验：输出无效提交结构化失败终态。
            let outputFailures = binding.outputSchema.validate(output)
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

            operation.complete(output)
        } catch is CancellationError {
            // Handler 协作取消（含执行任务被取消）：纯计算已停止，
            // 提交 cancelled 终态（第 9 节：尚未确认副作用 → cancelled）。
            if !operation.isTerminal {
                operation.cancel(reason: "命令处理器协作取消")
            }
        } catch let error as PluginError {
            if !operation.isTerminal {
                if error.kind == .cancelled {
                    operation.cancel(reason: error.message)
                } else {
                    operation.fail(error)
                }
            }
        } catch {
            // 非结构化错误：包装为业务失败（不含堆栈与路径细节）。
            if !operation.isTerminal {
                operation.fail(PluginError.businessFailure(
                    "命令 \(commandID.rawValue) 处理器抛出非结构化错误："
                        + "\(String(describing: type(of: error)))"
                ))
            }
        }
    }

    /// 旧代次交付判据：当前已提交绑定缺失（已停用/已切换）或代次
    /// 序号变化（已重启），旧代次结果不再交付。
    static func isStaleDelivery(
        record: PluginLifecycleRecord, generation: GenerationID
    ) -> Bool {
        record.committedBindings == nil || record.generation?.token != generation
    }
}
