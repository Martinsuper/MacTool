//
// ExternalPluginDescriptor.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 外部插件进程入口的静态描述与类型擦除绑定（T19；
// docs/plugin-sdk-protocol.md 第 3、7、8 节）：
// - ExternalPluginDescriptor：插件身份、支持协议版本、支持特性、
//   配额、服务契约自报与可选声明集（命令/服务），供握手协商与
//   暂存注册完整性校验使用；
// - ExternalPluginInstance：一次激活的运行实例（Module + 本体），
//   由注入工厂在每次激活时新建，MainActor 隔离；
// - ProcessCommandBinding / ProcessServiceBinding：类型擦除的已提交
//   绑定，以 JSONValue 输入调用类型化 Handler/Provider，解码/编码
//   错误映射为 PluginError（kind: invalidState），处理器错误原样透出。
//

import Foundation
import PluginSDK

// MARK: - 声明服务描述

/// 清单侧声明的一项服务提供：Provider、契约与精确版本；方法可缺省
/// （清单不声明方法粒度时由首个匹配绑定决定 ProviderID）。
public struct ProcessDeclaredService: Sendable, Hashable {
    /// 目标 Provider ID。
    public let providerID: ProviderID
    /// 服务契约 ID。
    public let contractID: ServiceContractID
    /// 精确契约版本。
    public let contractVersion: SemanticVersion
    /// 契约内方法 ID（可缺省）。
    public let methodID: MethodID?

    /// 公开构造。
    public init(
        providerID: ProviderID,
        contractID: ServiceContractID,
        contractVersion: SemanticVersion,
        methodID: MethodID? = nil
    ) {
        self.providerID = providerID
        self.contractID = contractID
        self.contractVersion = contractVersion
        self.methodID = methodID
    }
}

// MARK: - 进程入口描述

/// 外部插件静态描述：身份、协议/特性支持、配额与声明集。
/// 宿主仍须与已验证清单及实际启动进程交叉核对（第 7 节），
/// 本描述只是插件进程一侧的自报与装配依据。
public struct ExternalPluginDescriptor: Sendable {
    /// 插件身份（清单 ID 与版本）。
    public let identity: PluginIdentity
    /// 支持的协议主版本（至少含 1）。
    public let supportedProtocolVersions: [ProtocolVersion]
    /// 支持的特性名（如 "typedCommands"、"streamAppend"）。
    public let supportedFeatures: [String]
    /// 本进程支持的配额（协商取双方较小值）。
    public let limits: NegotiationLimits
    /// 自报的服务契约绑定对象数组；为空时由 declaredServices 派生。
    public let serviceContracts: [JSONValue]
    /// 已声明命令 ID；非 nil 时暂存注册拒绝未声明命令且提交时
    /// 要求全部声明均已绑定（完整性校验）。
    public let declaredCommandIDs: [CommandID]?
    /// 已声明服务提供；非空时暂存注册拒绝未声明契约，提交时
    /// 要求全部声明均已绑定。
    public let declaredServices: [ProcessDeclaredService]

    /// 公开构造。
    public init(
        identity: PluginIdentity,
        supportedProtocolVersions: [ProtocolVersion] = [.v1],
        supportedFeatures: [String] = [],
        limits: NegotiationLimits = .defaults,
        serviceContracts: [JSONValue] = [],
        declaredCommandIDs: [CommandID]? = nil,
        declaredServices: [ProcessDeclaredService] = []
    ) {
        self.identity = identity
        self.supportedProtocolVersions = supportedProtocolVersions
        self.supportedFeatures = supportedFeatures
        self.limits = limits
        self.serviceContracts = serviceContracts
        self.declaredCommandIDs = declaredCommandIDs
        self.declaredServices = declaredServices
    }
}

// MARK: - 运行实例

/// 一次激活的运行实例：模块（绑定贡献）与插件本体（生命周期）。
/// 由注入工厂每次激活新建；模块与本体均在 MainActor 上运行。
public struct ExternalPluginInstance {
    /// 贡献绑定模块。
    public let module: any PluginModule
    /// 插件本体。
    public let plugin: any NativePlugin

    /// 公开构造。
    public init(module: any PluginModule, plugin: any NativePlugin) {
        self.module = module
        self.plugin = plugin
    }
}

/// 进程实例工厂：每次激活在 MainActor 上新建实例，可抛错
/// （创建失败按激活失败回滚处理）。
public typealias ExternalPluginInstanceFactory =
    @MainActor @Sendable () throws -> ExternalPluginInstance

// MARK: - 类型擦除绑定

/// 已注册服务在暂存内的唯一键：契约 ID + 精确版本 + 方法 ID。
public struct ProcessServiceKey: Hashable, Sendable {
    /// 服务契约 ID。
    public let contractID: ServiceContractID
    /// 精确契约版本。
    public let contractVersion: SemanticVersion
    /// 契约内方法 ID。
    public let methodID: MethodID

    /// 公开构造。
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

/// 类型擦除的命令绑定：以 JSONValue 输入调用类型化处理器。
public struct ProcessCommandBinding: Sendable {
    /// 命令 ID。
    public let commandID: CommandID
    /// 输入 schema（执行前校验用）。
    public let inputSchema: JSONSchema
    /// 输出 schema（提交前校验用）。
    public let outputSchema: JSONSchema
    /// 副作用类别。
    public let effect: EffectKind

    private let invoker: @Sendable (JSONValue, any OperationContext) async throws -> JSONValue

    init(
        commandID: CommandID,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        effect: EffectKind,
        invoker: @escaping @Sendable (JSONValue, any OperationContext) async throws -> JSONValue
    ) {
        self.commandID = commandID
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.effect = effect
        self.invoker = invoker
    }

    /// 以类型擦除输入执行命令处理器；输入无法解码为处理器类型时
    /// 抛 PluginError（kind: invalidState），处理器错误原样透出。
    public func execute(
        input: JSONValue, context: any OperationContext
    ) async throws -> JSONValue {
        try await invoker(input, context)
    }
}

/// 类型擦除的服务绑定：以 JSONValue 输入调用类型化 Provider。
public struct ProcessServiceBinding: Sendable {
    /// 服务键：契约 ID、精确版本与方法 ID。
    public let key: ProcessServiceKey
    /// 声明的 Provider ID（无声明集时为 nil）。
    public let providerID: ProviderID?
    /// 输入 schema（执行前校验用）。
    public let inputSchema: JSONSchema
    /// 输出 schema（提交前校验用）。
    public let outputSchema: JSONSchema
    /// 副作用类别。
    public let effect: EffectKind

    private let invoker: @Sendable (JSONValue, any OperationContext) async throws -> JSONValue

    init(
        key: ProcessServiceKey,
        providerID: ProviderID?,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        effect: EffectKind,
        invoker: @escaping @Sendable (JSONValue, any OperationContext) async throws -> JSONValue
    ) {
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

/// 原子提交发布的进程侧绑定快照（命令与服务按 ID 排序）。
public struct ProcessCommittedBindings: Sendable {
    /// 已发布的命令绑定（按命令 ID 排序）。
    public let commands: [ProcessCommandBinding]
    /// 已发布的服务绑定（按契约 ID、方法 ID 排序）。
    public let services: [ProcessServiceBinding]

    init(commands: [ProcessCommandBinding], services: [ProcessServiceBinding]) {
        self.commands = commands
        self.services = services
    }

    /// 已发布命令 ID（排序后）。
    public var commandIDs: [CommandID] { commands.map(\.commandID) }

    /// 已发布 Provider ID（去重、排序；无声明时为空）。
    public var providerIDs: [ProviderID] {
        var seen = Set<ProviderID>()
        return services.compactMap(\.providerID)
            .filter { seen.insert($0).inserted }
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// 按命令 ID 查询已发布绑定。
    public func command(for commandID: CommandID) -> ProcessCommandBinding? {
        commands.first { $0.commandID == commandID }
    }

    /// 按契约与方法查询已发布服务绑定。
    public func service(
        contractID: ServiceContractID, methodID: MethodID
    ) -> ProcessServiceBinding? {
        services.first {
            $0.contractID == contractID && $0.methodID == methodID
        }
    }
}
