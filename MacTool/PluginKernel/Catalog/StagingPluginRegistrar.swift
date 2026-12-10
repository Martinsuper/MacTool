//
// StagingPluginRegistrar.swift
// MacTool 插件平台 · PluginKernel 模块 · Catalog
//
// 暂存注册与原子提交（T08，docs/plugin-sdk-protocol.md 第 3 节）：
// - 每次激活专属、绑定一份已登记清单，在 MainActor 上收集
//   PluginModule.register(in:) 的命令/服务绑定；
// - 只接受清单已声明的 CommandID 与服务提供（契约 ID + 精确版本与
//   ServiceProviding 一致；清单不声明方法粒度，故方法 ID 只参与
//   暂存内去重，不做清单比对）；未声明一律抛 PluginError
//   （kind: invalidState）；
// - 同一暂存内重复绑定同一命令或同一服务（契约+版本+方法）拒绝；
// - validateCompleteness/commit 校验完整性：清单声明的全部命令与
//   全部服务提供必须已绑定；缺失即抛错、不发布任何绑定，暂存保留
//   可继续补绑或回滚；commit 成功返回类型擦除的可调用绑定快照；
// - 提交或回滚后禁止再追加绑定；rollback 清空暂存（已提交的发布
//   快照不受回滚影响，提交后 rollback 为无操作）。
//

import Foundation
import PluginSDK

// MARK: - 类型擦除绑定快照

/// 已注册服务在暂存内的唯一键：契约 ID + 精确版本 + 方法 ID。
public struct RegisteredServiceKey: Hashable, Sendable {
    /// 服务契约 ID。
    public let contractID: ServiceContractID
    /// 精确契约版本。
    public let contractVersion: SemanticVersion
    /// 契约内方法 ID。
    public let methodID: MethodID

    public init(
        contractID: ServiceContractID,
        contractVersion: SemanticVersion,
        methodID: MethodID
    ) {
        self.contractID = contractID
        self.contractVersion = contractVersion
        self.methodID = methodID
    }
}

/// 类型擦除的命令绑定： T12 命令路由以 JSONValue 输入调用，
/// 类型化解码与编码在绑定内完成，处理器错误保持原样透出。
public struct RegisteredCommandBinding: Sendable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 命令 ID。
    public let commandID: CommandID
    /// 输入 schema（类型化定义携带，路由执行前校验用）。
    public let inputSchema: JSONSchema
    /// 输出 schema（类型化定义携带，路由提交前校验用）。
    public let outputSchema: JSONSchema
    /// 副作用类别。
    public let effect: EffectKind

    private let invoker: @Sendable (JSONValue, any OperationContext) async throws -> JSONValue

    init(
        pluginID: PluginID,
        commandID: CommandID,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        effect: EffectKind,
        invoker: @escaping @Sendable (JSONValue, any OperationContext) async throws -> JSONValue
    ) {
        self.pluginID = pluginID
        self.commandID = commandID
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.effect = effect
        self.invoker = invoker
    }

    /// 以类型擦除输入执行命令处理器；输入无法解码为处理器类型时
    /// 抛 PluginError（kind: invalidState），处理器自身错误原样透出。
    public func execute(
        input: JSONValue, context: any OperationContext
    ) async throws -> JSONValue {
        try await invoker(input, context)
    }
}

/// 类型擦除的服务绑定：T14 服务路由以 JSONValue 输入调用，
/// 并携带清单提供的 ProviderID。同一契约可绑定多个方法。
public struct RegisteredServiceBinding: Sendable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 服务键：契约 ID、精确版本与方法 ID。
    public let key: RegisteredServiceKey
    /// 清单为该契约声明的 ProviderID。
    public let providerID: ProviderID
    /// 输入 schema（类型化定义携带，路由执行前校验用）。
    public let inputSchema: JSONSchema
    /// 输出 schema（类型化定义携带，路由提交前校验用）。
    public let outputSchema: JSONSchema
    /// 副作用类别。
    public let effect: EffectKind

    private let invoker: @Sendable (JSONValue, any OperationContext) async throws -> JSONValue

    init(
        pluginID: PluginID,
        key: RegisteredServiceKey,
        providerID: ProviderID,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        effect: EffectKind,
        invoker: @escaping @Sendable (JSONValue, any OperationContext) async throws -> JSONValue
    ) {
        self.pluginID = pluginID
        self.key = key
        self.providerID = providerID
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.effect = effect
        self.invoker = invoker
    }

    /// 服务契约 ID（转发服务键）。
    public var contractID: ServiceContractID { key.contractID }

    /// 服务方法 ID（转发服务键）。
    public var methodID: MethodID { key.methodID }

    /// 以类型擦除输入调用 Provider；输入无法解码为 Provider 类型时
    /// 抛 PluginError（kind: invalidState），Provider 错误原样透出。
    public func execute(
        input: JSONValue, context: any OperationContext
    ) async throws -> JSONValue {
        try await invoker(input, context)
    }
}

/// 原子提交发布的绑定快照（命令按 ID、服务按契约+方法排序）。
public struct CommittedPluginBindings: Sendable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 本次绑定所依据的已登记清单。
    public let manifest: PluginManifest
    /// 已发布的命令绑定（按命令 ID 排序）。
    public let commands: [RegisteredCommandBinding]
    /// 已发布的服务绑定（按契约 ID、方法 ID 排序）。
    public let services: [RegisteredServiceBinding]

    init(
        pluginID: PluginID,
        manifest: PluginManifest,
        commands: [RegisteredCommandBinding],
        services: [RegisteredServiceBinding]
    ) {
        self.pluginID = pluginID
        self.manifest = manifest
        self.commands = commands
        self.services = services
    }

    /// 已发布命令 ID（排序后）。
    public var commandIDs: [CommandID] { commands.map(\.commandID) }

    /// 已发布 ProviderID（去重、排序后）。
    public var providerIDs: [ProviderID] {
        var seen = Set<ProviderID>()
        return services.map(\.providerID)
            .filter { seen.insert($0).inserted }
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// 按命令 ID 查询已发布绑定。
    public func command(for commandID: CommandID) -> RegisteredCommandBinding? {
        commands.first { $0.commandID == commandID }
    }

    /// 按契约与方法查询已发布服务绑定。
    public func service(
        contractID: ServiceContractID, methodID: MethodID
    ) -> RegisteredServiceBinding? {
        services.first {
            $0.contractID == contractID && $0.methodID == methodID
        }
    }
}

// MARK: - 暂存注册器

/// 暂存注册器：每次激活专属，绑定一份已登记清单后收集类型化绑定，
/// 完整性校验通过后原子发布为 `CommittedPluginBindings`。
@MainActor
public final class StagingPluginRegistrar: PluginRegistrar {
    /// 本次暂存所依据的已登记清单。
    public let manifest: PluginManifest

    /// 是否已成功提交（提交后不可追加绑定、不可重复提交）。
    public private(set) var isCommitted = false

    /// 是否已回滚（回滚后不可追加绑定；重复回滚无操作）。
    public private(set) var isRolledBack = false

    private let declaredCommandIDs: Set<CommandID>
    private var commandStorage: [CommandID: RegisteredCommandBinding] = [:]
    private var serviceStorage: [RegisteredServiceKey: RegisteredServiceBinding] = [:]

    /// 创建本次激活专属的暂存注册器；清单应为已登记并通过校验的清单。
    public init(manifest: PluginManifest) {
        self.manifest = manifest
        declaredCommandIDs = Set(manifest.contributions.commands.map(\.id))
    }

    /// 是否仍处于暂存收集阶段（未提交、未回滚）。
    public var isStaging: Bool {
        !isCommitted && !isRolledBack
    }

    /// 暂存中已绑定的命令 ID（排序后）。
    public var stagedCommandIDs: [CommandID] {
        commandStorage.keys.sorted { $0.rawValue < $1.rawValue }
    }

    /// 暂存中已绑定的服务键（按契约 ID、版本、方法 ID 排序）。
    public var stagedServiceKeys: [RegisteredServiceKey] {
        serviceStorage.keys.sorted {
            "\($0.contractID.rawValue)|\($0.contractVersion.description)|\($0.methodID.rawValue)"
                < "\($1.contractID.rawValue)|\($1.contractVersion.description)|\($1.methodID.rawValue)"
        }
    }

    // MARK: PluginRegistrar

    /// 绑定命令处理器；命令 ID 必须已在清单声明，同一暂存内不得重复。
    public func command<H: CommandHandler>(
        _ definition: CommandDefinition<H.Input, H.Output>,
        handler: H
    ) throws {
        try ensureStaging("绑定命令")
        guard declaredCommandIDs.contains(definition.id) else {
            throw Self.invalidState(
                "命令未在清单声明，拒绝绑定：\(definition.id.rawValue)",
                details: [
                    "pluginID": .string(manifest.id.rawValue),
                    "commandID": .string(definition.id.rawValue)
                ]
            )
        }
        guard commandStorage[definition.id] == nil else {
            throw Self.invalidState(
                "同一暂存内重复绑定命令：\(definition.id.rawValue)",
                details: [
                    "pluginID": .string(manifest.id.rawValue),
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
                    "命令 \(commandID.rawValue) 输入无法解码为处理器类型：\(error)"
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
                    "命令 \(commandID.rawValue) 输出无法编码为 JSON：\(error)"
                )
            }
        }

        commandStorage[definition.id] = RegisteredCommandBinding(
            pluginID: manifest.id,
            commandID: definition.id,
            inputSchema: definition.inputSchema,
            outputSchema: definition.outputSchema,
            effect: definition.effect,
            invoker: invoker
        )
    }

    /// 绑定服务 Provider；契约 ID 与精确版本必须与清单某条
    /// ServiceProviding 一致（方法 ID 不在清单声明范围内，只参与
    /// 暂存去重），同一暂存内不得重复绑定同一契约+方法。
    public func service<P: ServiceProvider>(
        _ definition: ServiceDefinition<P.Input, P.Output>,
        provider: P
    ) throws {
        try ensureStaging("绑定服务")

        guard let providing = manifest.provides.first(where: {
            $0.contract == definition.contractID
                && $0.contractVersion == definition.contractVersion
        }) else {
            throw Self.invalidState(
                "服务契约未在清单声明（或版本不一致），拒绝绑定："
                    + "\(definition.contractID.rawValue) "
                    + "\(definition.contractVersion.description)",
                details: [
                    "pluginID": .string(manifest.id.rawValue),
                    "contractID": .string(definition.contractID.rawValue),
                    "contractVersion": .string(definition.contractVersion.description),
                    "methodID": .string(definition.methodID.rawValue)
                ]
            )
        }

        let key = RegisteredServiceKey(
            contractID: definition.contractID,
            contractVersion: definition.contractVersion,
            methodID: definition.methodID
        )
        guard serviceStorage[key] == nil else {
            throw Self.invalidState(
                "同一暂存内重复绑定服务：\(key.contractID.rawValue)#"
                    + "\(key.methodID.rawValue)",
                details: [
                    "pluginID": .string(manifest.id.rawValue),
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
                    "服务 \(contractLabel) 输入无法解码为 Provider 类型：\(error)"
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
                    "服务 \(contractLabel) 输出无法编码为 JSON：\(error)"
                )
            }
        }

        serviceStorage[key] = RegisteredServiceBinding(
            pluginID: manifest.id,
            key: key,
            providerID: providing.providerID,
            inputSchema: definition.inputSchema,
            outputSchema: definition.outputSchema,
            effect: definition.effect,
            invoker: invoker
        )
    }

    // MARK: - 完整性、提交与回滚

    /// 校验完整性：清单声明的全部命令与全部服务提供都已绑定。
    /// - Throws: PluginError（kind: invalidState）；缺失时抛错且不改变
    ///   状态——不发布任何绑定，调用方仍可继续补绑或回滚。
    public func validateCompleteness() throws {
        try ensureStaging("校验完整性")

        let missingCommands = declaredCommandIDs
            .filter { commandStorage[$0] == nil }
            .sorted { $0.rawValue < $1.rawValue }
        let missingProviders = manifest.provides.filter { providing in
            !serviceStorage.values.contains {
                $0.providerID == providing.providerID
                    && $0.contractID == providing.contract
                    && $0.key.contractVersion == providing.contractVersion
            }
        }

        guard missingCommands.isEmpty, missingProviders.isEmpty else {
            var problems: [String] = []
            if !missingCommands.isEmpty {
                problems.append(
                    "缺失命令绑定："
                        + missingCommands.map(\.rawValue).joined(separator: ", ")
                )
            }
            if !missingProviders.isEmpty {
                problems.append(
                    "缺失服务提供绑定："
                        + missingProviders.map(\.providerID.rawValue)
                            .joined(separator: ", ")
                )
            }
            throw Self.invalidState(
                "暂存绑定不完整（\(problems.joined(separator: "；"))）",
                details: [
                    "pluginID": .string(manifest.id.rawValue),
                    "missingCommandIDs": .array(
                        missingCommands.map { .string($0.rawValue) }
                    ),
                    "missingProviderIDs": .array(
                        missingProviders.map { .string($0.providerID.rawValue) }
                    )
                ]
            )
        }
    }

    /// 原子提交：完整性校验通过后发布类型擦除绑定快照。
    /// 失败不发布任何绑定且保留暂存；提交后不可再次提交或追加绑定。
    public func commit() throws -> CommittedPluginBindings {
        try validateCompleteness()

        isCommitted = true
        return CommittedPluginBindings(
            pluginID: manifest.id,
            manifest: manifest,
            commands: commandStorage.values.sorted {
                $0.commandID.rawValue < $1.commandID.rawValue
            },
            services: serviceStorage.values.sorted {
                if $0.contractID.rawValue != $1.contractID.rawValue {
                    return $0.contractID.rawValue < $1.contractID.rawValue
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
                "暂存已提交，不能继续\(action)：\(manifest.id.rawValue)",
                details: ["pluginID": .string(manifest.id.rawValue)]
            )
        }
        if isRolledBack {
            throw Self.invalidState(
                "暂存已回滚，不能继续\(action)：\(manifest.id.rawValue)",
                details: ["pluginID": .string(manifest.id.rawValue)]
            )
        }
    }

    private static func invalidState(
        _ message: String, details: [String: JSONValue]
    ) -> PluginError {
        PluginError(kind: .invalidState, message: message, details: .object(details))
    }
}
