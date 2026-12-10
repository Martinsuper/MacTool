//
// ExternalPluginProcessEntry+CommandDispatch.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 进程入口业务分派（自 ExternalPluginProcessEntry.swift 拆出）：
// - command.execute / service.invoke：未激活结构化拒绝，激活后先核验
//   会话/代次再按命令或服务绑定分派；
// - executeBinding：取消快检、输入 schema、操作上下文登记、类型擦除
//   调用、取消复检与输出 schema 的公共执行路径。
//

import Foundation
import PluginSDK

extension ExternalPluginProcessEntry {
    // MARK: command.execute / service.invoke

    func handleCommandExecute(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: CommandExecuteParams
        do {
            params = try CommandExecuteParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        let operationID = params.context.operationID
        guard phase == .active, let runtime = activeRuntime,
            let bindings = activeBindings else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "插件未激活，拒绝命令调用：\(params.commandID.rawValue)",
                operationID: operationID
            )
        }
        try requireMatchingRuntime(params.context, runtime: runtime, operationID: operationID)
        guard let binding = bindings.command(for: params.commandID) else {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "命令未绑定：\(params.commandID.rawValue)",
                    operationID: operationID,
                    details: .object(["commandID": .string(params.commandID.rawValue)])
                )
            )
        }
        return try await executeBinding(
            input: params.input,
            inputSchema: binding.inputSchema,
            outputSchema: binding.outputSchema,
            wireContext: params.context,
            streams: params.streams,
            invoke: { context in
                try await binding.execute(input: params.input, context: context)
            }
        )
    }

    func handleServiceInvoke(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: ServiceInvokeParams
        do {
            params = try ServiceInvokeParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        let operationID = params.context.operationID
        guard phase == .active, let runtime = activeRuntime,
            let bindings = activeBindings else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "插件未激活，拒绝服务调用：\(params.providerID.rawValue)",
                operationID: operationID
            )
        }
        try requireMatchingRuntime(params.context, runtime: runtime, operationID: operationID)
        guard let binding = bindings.service(
            contractID: params.contractID, methodID: params.methodID
        ) else {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "服务未绑定：\(params.contractID.rawValue)#\(params.methodID.rawValue)",
                    operationID: operationID
                )
            )
        }
        if let providerID = binding.providerID, providerID != params.providerID {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "服务 Provider 不符（期望 \(providerID.rawValue)，实际 \(params.providerID.rawValue)）",
                    operationID: operationID
                )
            )
        }
        guard binding.key.contractVersion == params.contractVersion else {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "服务契约版本不符（期望 \(binding.key.contractVersion.description)，"
                        + "实际 \(params.contractVersion.description)）",
                    operationID: operationID
                )
            )
        }
        return try await executeBinding(
            input: params.input,
            inputSchema: binding.inputSchema,
            outputSchema: binding.outputSchema,
            wireContext: params.context,
            streams: params.streams,
            invoke: { context in
                try await binding.execute(input: params.input, context: context)
            }
        )
    }

    private func requireMatchingRuntime(
        _ context: OperationWireContext,
        runtime: RuntimeIdentity,
        operationID: OperationID
    ) throws {
        guard context.sessionID == runtime.sessionID else {
            throw ProcessRPCErrorConversion.staleGenerationFailure(
                "操作会话与活跃会话不符", operationID: operationID
            )
        }
        guard context.generation == runtime.generation else {
            throw ProcessRPCErrorConversion.staleGenerationFailure(
                "操作代次与活跃代次不符（活跃：\(runtime.generation.rawValue)）",
                operationID: operationID
            )
        }
    }

    /// 业务执行公共路径：取消快检 → 输入 schema → 操作上下文登记 →
    /// 类型擦除调用 → 取消复检 → 输出 schema → InvocationResult。
    private func executeBinding(
        input: JSONValue,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        wireContext: OperationWireContext,
        streams: [StreamDescriptor],
        invoke: @Sendable (any OperationContext) async throws -> JSONValue
    ) async throws -> JSONValue {
        let operationID = wireContext.operationID
        if Task.isCancelled {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.cancelled("操作已被取消", operationID: operationID)
            )
        }
        do {
            try inputSchema.validateOrThrow(input)
        } catch let failure as JSONSchemaValidationFailure {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "输入不符合 schema：\(failure)",
                    operationID: operationID,
                    details: .object(["path": .string(failure.path.description)])
                )
            )
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: error, operationID: operationID
            )
        }

        let operationContext = ProcessOperationContext(
            wireContext: wireContext,
            allocatedStreams: streams,
            channel: channel
        )
        activeOperations[operationID] = operationContext

        let output: JSONValue
        do {
            output = try await invoke(operationContext)
        } catch {
            activeOperations.removeValue(forKey: operationID)
            finishedOperationIDs.insert(operationID)
            throw ProcessRPCErrorConversion.rpcFailure(
                from: error, operationID: operationID
            )
        }
        activeOperations.removeValue(forKey: operationID)
        finishedOperationIDs.insert(operationID)

        if operationContext.isCancelled || Task.isCancelled {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.cancelled("操作已被取消", operationID: operationID)
            )
        }
        do {
            try outputSchema.validateOrThrow(output)
        } catch let failure as JSONSchemaValidationFailure {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "输出不符合 schema：\(failure)",
                    operationID: operationID,
                    details: .object(["path": .string(failure.path.description)])
                )
            )
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: error, operationID: operationID
            )
        }

        let result = InvocationResult(
            operationID: operationID,
            output: output,
            streams: operationContext.deliveredStreamSummaries()
        )
        return result.jsonRepresentation
    }
}
