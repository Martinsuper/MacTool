//
// ProcessStagingRegistrar.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 进程侧暂存注册器（T19；docs/plugin-sdk-protocol.md 第 3 节）：
// - 每次激活专属，在 MainActor 上收集 PluginModule.register(in:)
//   的类型化命令/服务绑定，类型擦除解码/编码在绑定内完成；
// - 只接受描述声明集内的命令/服务（declaredCommandIDs 非 nil 或
//   declaredServices 非空时启用声明校验），同一暂存内重复绑定拒绝；
// - commit() 校验完整性（声明的全部命令/服务必须已绑定）后原子
//   发布 ProcessCommittedBindings；失败不发布任何绑定，暂存可由
//   调用方回滚（rollback）；提交或回滚后禁止再追加绑定。
//

import Foundation
import PluginSDK

/// 进程侧暂存注册器：每次激活专属（@MainActor，与 PluginModule 同域）。
@MainActor
public final class ProcessStagingRegistrar: PluginRegistrar {
    /// 本次暂存所依据的进程描述。
    public let descriptor: ExternalPluginDescriptor

    /// 是否已成功提交（提交后不可追加绑定、不可重复提交）。
    public private(set) var isCommitted = false
    /// 是否已回滚（回滚后不可追加绑定；重复回滚无操作）。
    public private(set) var isRolledBack = false

    private let declaredCommandIDs: Set<CommandID>?
    private var commandStorage: [CommandID: ProcessCommandBinding] = [:]
    private var serviceStorage: [ProcessServiceKey: ProcessServiceBinding] = [:]

    /// 公开构造：以静态描述的声明集为校验依据。
    public init(descriptor: ExternalPluginDescriptor) {
        self.descriptor = descriptor
        self.declaredCommandIDs = descriptor.declaredCommandIDs.map(Set.init)
    }

    /// 是否仍处于暂存收集阶段（未提交、未回滚）。
    public var isStaging: Bool {
        !isCommitted && !isRolledBack
    }

    /// 暂存中已绑定的命令 ID（排序后）。
    public var stagedCommandIDs: [CommandID] {
        commandStorage.keys.sorted { $0.rawValue < $1.rawValue }
    }

    /// 暂存中已绑定的服务键（排序后）。
    public var stagedServiceKeys: [ProcessServiceKey] {
        serviceStorage.keys.sorted {
            "\($0.contractID.rawValue)|\($0.contractVersion.description)|\($0.methodID.rawValue)"
                < "\($1.contractID.rawValue)|\($1.contractVersion.description)|\($1.methodID.rawValue)"
        }
    }

    // MARK: PluginRegistrar

    /// 绑定命令处理器；声明集非 nil 时命令必须已声明，重复绑定拒绝。
    public func command<H: CommandHandler>(
        _ definition: CommandDefinition<H.Input, H.Output>,
        handler: H
    ) throws {
        try ensureStaging("绑定命令")
        if let declaredCommandIDs, !declaredCommandIDs.contains(definition.id) {
            throw Self.invalidState(
                "命令未在进程描述声明，拒绝绑定：\(definition.id.rawValue)",
                details: [
                    "pluginID": .string(descriptor.identity.pluginID.rawValue),
                    "commandID": .string(definition.id.rawValue)
                ]
            )
        }
        guard commandStorage[definition.id] == nil else {
            throw Self.invalidState(
                "同一暂存内重复绑定命令：\(definition.id.rawValue)",
                details: [
                    "pluginID": .string(descriptor.identity.pluginID.rawValue),
                    "commandID": .string(definition.id.rawValue)
                ]
            )
        }

        let commandID = definition.id
        let invoker: @Sendable (JSONValue, any OperationContext) async throws -> JSONValue = { input, context in
            let typedInput: H.Input
            do {
                typedInput = try JSONDecoder().decode(
                    H.Input.self, from: Data(StrictJSON.encode(input))
                )
            } catch {
                throw PluginError.invalidState(
                    "命令 \(commandID.rawValue) 输入无法解码为处理器类型：\(error)",
                    operationID: context.identity.operationID
                )
            }
            let typedOutput = try await handler.execute(typedInput, context: context)
            do {
                let data = try JSONEncoder().encode(typedOutput)
                return try JSONDecoder().decode(JSONValue.self, from: data)
            } catch let pluginError as PluginError {
                throw pluginError
            } catch {
                throw PluginError.invalidState(
                    "命令 \(commandID.rawValue) 输出无法编码为 JSON：\(error)",
                    operationID: context.identity.operationID
                )
            }
        }

        commandStorage[definition.id] = ProcessCommandBinding(
            commandID: definition.id,
            inputSchema: definition.inputSchema,
            outputSchema: definition.outputSchema,
            effect: definition.effect,
            invoker: invoker
        )
    }

    /// 绑定服务 Provider；声明集非空时契约+精确版本（及声明的方法）
    /// 必须已声明，ProviderID 由匹配声明决定，重复绑定拒绝。
    public func service<P: ServiceProvider>(
        _ definition: ServiceDefinition<P.Input, P.Output>,
        provider: P
    ) throws {
        try ensureStaging("绑定服务")

        var providerID: ProviderID?
        if !descriptor.declaredServices.isEmpty {
            guard let declared = descriptor.declaredServices.first(where: {
                $0.contractID == definition.contractID
                    && $0.contractVersion == definition.contractVersion
                    && ($0.methodID == nil || $0.methodID == definition.methodID)
            }) else {
                throw Self.invalidState(
                    "服务契约未在进程描述声明（或版本/方法不一致），拒绝绑定："
                        + "\(definition.contractID.rawValue) "
                        + "\(definition.contractVersion.description)#\(definition.methodID.rawValue)",
                    details: [
                        "pluginID": .string(descriptor.identity.pluginID.rawValue),
                        "contractID": .string(definition.contractID.rawValue),
                        "methodID": .string(definition.methodID.rawValue)
                    ]
                )
            }
            providerID = declared.providerID
        }

        let key = ProcessServiceKey(
            contractID: definition.contractID,
            contractVersion: definition.contractVersion,
            methodID: definition.methodID
        )
        guard serviceStorage[key] == nil else {
            throw Self.invalidState(
                "同一暂存内重复绑定服务：\(key.contractID.rawValue)#\(key.methodID.rawValue)",
                details: [
                    "pluginID": .string(descriptor.identity.pluginID.rawValue),
                    "contractID": .string(key.contractID.rawValue),
                    "methodID": .string(key.methodID.rawValue)
                ]
            )
        }

        let contractLabel = "\(definition.contractID.rawValue)#\(definition.methodID.rawValue)"
        let invoker: @Sendable (JSONValue, any OperationContext) async throws -> JSONValue = { input, context in
            let typedInput: P.Input
            do {
                typedInput = try JSONDecoder().decode(
                    P.Input.self, from: Data(StrictJSON.encode(input))
                )
            } catch {
                throw PluginError.invalidState(
                    "服务 \(contractLabel) 输入无法解码为 Provider 类型：\(error)",
                    operationID: context.identity.operationID
                )
            }
            let typedOutput = try await provider.invoke(typedInput, context: context)
            do {
                let data = try JSONEncoder().encode(typedOutput)
                return try JSONDecoder().decode(JSONValue.self, from: data)
            } catch let pluginError as PluginError {
                throw pluginError
            } catch {
                throw PluginError.invalidState(
                    "服务 \(contractLabel) 输出无法编码为 JSON：\(error)",
                    operationID: context.identity.operationID
                )
            }
        }

        serviceStorage[key] = ProcessServiceBinding(
            key: key,
            providerID: providerID,
            inputSchema: definition.inputSchema,
            outputSchema: definition.outputSchema,
            effect: definition.effect,
            invoker: invoker
        )
    }

    // MARK: - 完整性、提交与回滚

    /// 校验完整性：声明集内的全部命令与服务必须已绑定。
    /// - Throws: PluginError（kind: invalidState）；缺失时抛错且不改变
    ///   状态——不发布任何绑定，调用方仍可继续补绑或回滚。
    public func validateCompleteness() throws {
        try ensureStaging("校验完整性")

        var missingCommands: [CommandID] = []
        if let declaredCommandIDs {
            missingCommands = declaredCommandIDs
                .filter { commandStorage[$0] == nil }
                .sorted { $0.rawValue < $1.rawValue }
        }
        let missingServices = descriptor.declaredServices.filter { declared in
            !serviceStorage.values.contains {
                $0.contractID == declared.contractID
                    && $0.key.contractVersion == declared.contractVersion
                    && (declared.methodID == nil || $0.methodID == declared.methodID)
            }
        }

        guard missingCommands.isEmpty, missingServices.isEmpty else {
            var problems: [String] = []
            if !missingCommands.isEmpty {
                problems.append(
                    "缺失命令绑定：" + missingCommands.map(\.rawValue).joined(separator: ", ")
                )
            }
            if !missingServices.isEmpty {
                problems.append(
                    "缺失服务绑定："
                        + missingServices.map { "\($0.contractID.rawValue)#\($0.providerID.rawValue)" }
                        .joined(separator: ", ")
                )
            }
            throw Self.invalidState(
                "暂存绑定不完整（\(problems.joined(separator: "；"))）",
                details: [
                    "pluginID": .string(descriptor.identity.pluginID.rawValue),
                    "missingCommandIDs": .array(
                        missingCommands.map { .string($0.rawValue) }
                    )
                ]
            )
        }
    }

    /// 原子提交：完整性校验通过后发布类型擦除绑定快照。
    /// 失败不发布任何绑定且保留暂存；提交后不可再次提交或追加绑定。
    public func commit() throws -> ProcessCommittedBindings {
        try validateCompleteness()
        isCommitted = true
        return ProcessCommittedBindings(
            commands: commandStorage.values.sorted {
                $0.commandID.rawValue < $1.commandID.rawValue
            },
            services: serviceStorage.values.sorted {
                if $0.contractID.rawValue != $1.contractID.rawValue {
                    return $0.contractID.rawValue < $1.contractID.rawValue
                }
                if $0.key.contractVersion != $1.key.contractVersion {
                    return $0.key.contractVersion < $1.key.contractVersion
                }
                return $0.methodID.rawValue < $1.methodID.rawValue
            }
        )
    }

    /// 回滚：彻底清空暂存绑定并进入已回滚状态（幂等）。
    /// 已提交后调用为无操作：发布快照已脱离暂存，回滚不能收回。
    public func rollback() {
        guard !isCommitted, !isRolledBack else { return }
        commandStorage.removeAll()
        serviceStorage.removeAll()
        isRolledBack = true
    }

    // MARK: - 状态守卫

    private func ensureStaging(_ action: String) throws {
        if isCommitted {
            throw Self.invalidState(
                "暂存已提交，不能继续\(action)：\(descriptor.identity.pluginID.rawValue)",
                details: ["pluginID": .string(descriptor.identity.pluginID.rawValue)]
            )
        }
        if isRolledBack {
            throw Self.invalidState(
                "暂存已回滚，不能继续\(action)：\(descriptor.identity.pluginID.rawValue)",
                details: ["pluginID": .string(descriptor.identity.pluginID.rawValue)]
            )
        }
    }

    private static func invalidState(
        _ message: String, details: [String: JSONValue]
    ) -> PluginError {
        PluginError(kind: .invalidState, message: message, details: .object(details))
    }
}
