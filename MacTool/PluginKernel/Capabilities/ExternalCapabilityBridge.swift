//
// ExternalCapabilityBridge.swift
// MacTool 插件平台 · PluginKernel 模块 · Capabilities
//
// 外部插件能力桥接（design 第 3.2、4 节）：
// - PlatformCapabilityBackendAdapter：把 PlatformServices 的
//   PlatformCapabilityHandling 适配为内核 CapabilityBackendHandler，
//   并按需注册进 CapabilityBackendRegistry（上下文同形转换，取消信号
//   经 checkCancellation 往返保持同一子操作信号）；
// - ExternalCapabilityBridge：把外部插件入站 capability.request 交给
//   CapabilityAuthorizationRouter.handleWireRequest 执行。权威身份
//   （pluginID/generation/操作）全部由宿主绑定：标准能力定义自动查
//   StandardCapabilities 目录，请求中自报的 pluginID/pluginToken 一律
//   剥离忽略，绝不采信；有显式外层命令时以线上 context 与绑定身份做
//   一致性核验（router 内部完成），无显式外层命令时经 operationBinder
//   绑定宿主短操作（UI 回调场景）后同样走 router 的权威路径。
//
// 模块边界：本文件只导入 Foundation 与 PluginSDK（PluginKernel 既有
// 类型经同模块引用），不导入 PlatformServices / AppKit / SwiftUI。
//

import Foundation
import PluginSDK

// MARK: - 平台后端适配

/// PlatformServices 能力后端适配器：`CapabilityBackendContext` →
/// `PlatformCapabilityContext` 后转发给注入的 `PlatformCapabilityHandling`。
public final class PlatformCapabilityBackendAdapter: CapabilityBackendHandler, @unchecked Sendable {
    /// 被适配的平台能力处理者（PlatformServices 套件或其子后端）。
    public let platformHandler: any PlatformCapabilityHandling

    /// 公开构造：包装任意 `PlatformCapabilityHandling`。
    public init(_ platformHandler: any PlatformCapabilityHandling) {
        self.platformHandler = platformHandler
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: CapabilityBackendContext
    ) async throws -> JSONValue {
        // 取消检查器往返：PlatformCapabilityContext 的 checker 在每次查询时
        // 调用内核 context.checkCancellation()，与子操作信号保持同一事实源。
        let platformContext = PlatformCapabilityContext(
            callerPluginID: context.callerPluginID,
            generation: context.generation,
            parentOperationID: context.parentOperationID,
            childOperationID: context.childOperationID,
            remainingBudgetMs: context.remainingBudgetMs,
            cancellationChecker: {
                (try? context.checkCancellation()) == nil
            }
        )
        return try await platformHandler.handle(
            capability: capability, input: input, context: platformContext
        )
    }

    // MARK: 注册

    /// 把本适配器注册进后端注册表，覆盖 `capabilities` 清单（缺省为 v1 标准目录全集）。
    public func register(
        into registry: CapabilityBackendRegistry,
        capabilities: [CapabilityID] = StandardCapabilityID.all
    ) {
        for capability in capabilities {
            registry.register(capability, handler: self)
        }
    }

    /// 静态便捷注册：包装处理者并注册到注册表（返回所用适配器以便复用）。
    @discardableResult
    public static func register(
        _ platformHandler: any PlatformCapabilityHandling,
        into registry: CapabilityBackendRegistry,
        capabilities: [CapabilityID] = StandardCapabilityID.all
    ) -> PlatformCapabilityBackendAdapter {
        let adapter = PlatformCapabilityBackendAdapter(platformHandler)
        adapter.register(into: registry, capabilities: capabilities)
        return adapter
    }
}

// MARK: - 短操作绑定

/// 宿主为无显式外层命令的入站能力请求绑定的短操作（UI 回调等插件级交互）。
public struct ExternalCapabilityOperationBinding: Sendable, Hashable {
    /// 宿主已登记的父操作标识（须为该插件真实活跃操作）。
    public let operationID: OperationID
    /// 绑定的运行代次。
    public let generation: GenerationID
    /// 短操作剩余预算（毫秒）；剩余预算以父操作事实裁剪为准的下界输入。
    public let remainingBudgetMs: Int64

    /// 公开构造。
    public init(operationID: OperationID, generation: GenerationID, remainingBudgetMs: Int64) {
        self.operationID = operationID
        self.generation = generation
        self.remainingBudgetMs = remainingBudgetMs
    }
}

/// 短操作绑定器：依据入站请求返回宿主权威短操作；返回 nil 表示请求自带
/// 显式外层命令上下文，桥接改走线上 context 一致性核验路径。
public typealias ExternalCapabilityOperationBinder =
    @Sendable (CapabilityRequestParams) async throws -> ExternalCapabilityOperationBinding?

// MARK: - 外部能力桥接

/// 外部插件入站 capability.request 桥接：宿主权威身份 + 标准定义目录 +
/// 能力授权路由三方汇合的唯一执行路径。
public final class ExternalCapabilityBridge: @unchecked Sendable {
    private let router: CapabilityAuthorizationRouter

    /// 公开构造：注入能力授权路由（目录/策略/操作/后端注册表已在路由内装配）。
    public init(router: CapabilityAuthorizationRouter) {
        self.router = router
    }

    /// 按「归属插件 + 宿主会话」签发入站处理器。
    /// - Parameters:
    ///   - pluginID: 宿主按 pluginToken 解析的权威归属插件（绝不信任请求自报 ID）。
    ///   - sessionID: 宿主会话标识（与线上 context 做一致性核验）。
    ///   - generationProvider: 读取该插件当前权威代次；返回 nil 表示无活跃代次，
    ///     无显式上下文可核验时代次取线上值（父操作存在性仍由协调器核验）。
    ///   - operationBinder: 无显式外层命令时的短操作绑定（UI 回调）；nil 时不做绑定。
    /// - Returns: 可注册到外部会话 `capability.request` 的入站处理器。
    public func makeHandler(
        for pluginID: PluginID,
        sessionID: SessionID,
        generationProvider: @escaping @Sendable () -> GenerationID?,
        operationBinder: ExternalCapabilityOperationBinder? = nil
    ) -> ExternalInboundRequestHandler {
        let router = self.router
        return { json in
            let params = try Self.decodeParams(json)
            guard let definition = StandardCapabilities.definition(
                for: params.capabilityID
            ) else {
                throw PluginError.permissionDenied(
                    "标准能力目录中不存在能力 \(params.capabilityID.rawValue)",
                    operationID: params.context.operationID,
                    details: .object([
                        "capability": .string(params.capabilityID.rawValue)
                    ])
                )
            }

            // 短操作绑定路径：绑定器给出权威 (operation, generation, budget)。
            if let operationBinder,
                let binding = try await operationBinder(params) {
                if let expectedGeneration = generationProvider(),
                    expectedGeneration != binding.generation {
                    throw PluginError.staleGeneration(
                        "绑定的短操作代次与插件当前代次不一致",
                        operationID: binding.operationID
                    )
                }
                let effectiveContext = OperationWireContext(
                    sessionID: sessionID,
                    generation: binding.generation,
                    operationID: binding.operationID,
                    parentOperationID: params.context.parentOperationID,
                    remainingBudgetMs: binding.remainingBudgetMs
                )
                let effectiveParams = try CapabilityRequestParams(
                    json: .object([
                        "context": effectiveContext.jsonRepresentation,
                        "capabilityID": .string(params.capabilityID.rawValue),
                        "input": params.input
                    ]),
                    path: .root
                )
                let caller = CapabilityCallerIdentity(
                    callerPluginID: pluginID,
                    generation: binding.generation,
                    callerOperationID: binding.operationID
                )
                let result = try await router.handleWireRequest(
                    effectiveParams, definition: definition, caller: caller
                )
                return result.jsonRepresentation
            }

            // 显式上下文路径：caller 身份以宿主绑定为准，线上 context 仅核验。
            let generation = generationProvider() ?? params.context.generation
            let caller = CapabilityCallerIdentity(
                callerPluginID: pluginID,
                generation: generation,
                callerOperationID: params.context.operationID
            )
            let result = try await router.handleWireRequest(
                params, definition: definition, caller: caller
            )
            return result.jsonRepresentation
        }
    }

    /// 无代次提供者的便捷签发（绑定路径/协调器父操作存在性仍提供保护）。
    public func makeHandler(
        for pluginID: PluginID,
        sessionID: SessionID,
        operationBinder: ExternalCapabilityOperationBinder? = nil
    ) -> ExternalInboundRequestHandler {
        makeHandler(
            for: pluginID,
            sessionID: sessionID,
            generationProvider: { nil },
            operationBinder: operationBinder
        )
    }

    // MARK: - 入站解码

    /// 解码入站能力请求，兼容两种线缆形态：
    /// 1) 裸 params（既有 capability.request 入口：context/capabilityID/input）；
    /// 2) extHost 入站信封 { pluginToken, request: params }（design 第 3.2 节）。
    /// 两种形态下自报 pluginID/pluginToken 字段一律剥离，绝不参与身份裁决。
    static func decodeParams(_ json: JSONValue) throws -> CapabilityRequestParams {
        let paramsJSON = unwrappedParamsJSON(json)
        return try CapabilityRequestParams(json: strippedSelfReportedID(paramsJSON), path: .root)
    }

    /// 剥离信封：含 request 字段时取其值（其余字段含 pluginToken 全部忽略）。
    static func unwrappedParamsJSON(_ json: JSONValue) -> JSONValue {
        guard case .object(let object) = json, let request = object["request"] else {
            return json
        }
        return request
    }

    /// 剥离请求对象中自报身份字段（pluginID/pluginToken），其余原样保留；
    /// 非对象与无自报字段的对象原样返回，交由 DTO 解码统一拒绝形态错误。
    static func strippedSelfReportedID(_ json: JSONValue) -> JSONValue {
        guard case .object(var object) = json,
            object["pluginID"] != nil || object["pluginToken"] != nil else {
            return json
        }
        object.removeValue(forKey: "pluginID")
        object.removeValue(forKey: "pluginToken")
        return .object(object)
    }
}
