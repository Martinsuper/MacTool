//
// ExternalSettingsInboundBridge.swift
// MacTool 插件平台 · PluginKernel 模块 · External
//
// 外部插件的入站配置与能力桥接（T20，docs/plugin-implementation-tasks.md
// T20；docs/plugin-sdk-protocol.md 第 4、8.1、12 节）：
// - 响应外部插件经反向 RPC 发来的 settings.snapshot / settings.update
//   请求，对接 T13 PluginSettingsStore（或等价 SettingsAccess）：
//   快照携带 revision 与完整 values（schema 默认值由存储显式应用），
//   写入为整份替换并以 expectedRevision 条件比较，revisionConflict
//   与 schema 校验语义原样透传（绝不静默覆盖）；
// - 路由归属核验：注入 routeOwner 裁决闭包（对接 PluginSettingsStore
//   的 pluginID(for:)），路由不属于本插件时以 permissionDenied 拒绝；
// - capability.request：缺省结构化拒绝（T25 能力授权与代理路由交付前
//   内核默认拒绝），可注入宿主处理器；
// - 处理器抛出的 PluginError 由会话适配器映射为结构化 RPC 错误
//   （第 12 节：kind 与保留 code 一一对应，revisionConflict → 1101）。
//

import Foundation
import PluginSDK

/// 外部插件入站配置/能力桥接：把协议方法映射到内核设置存储与能力出口。
public final class ExternalSettingsInboundBridge: @unchecked Sendable {
    /// 桥接归属插件（settings 路由归属核验基准）。
    public let pluginID: PluginID
    /// 配置存储（T13 PluginSettingsStore 或等价 SettingsAccess）。
    private let store: any SettingsAccess
    /// 路由归属裁决（nil 表示不做归属核验）。
    private let routeOwner: (@Sendable (SettingsRoute) async -> PluginID?)?
    /// 能力请求处理器（nil 使用内核默认结构化拒绝）。
    private let capabilityHandler: ExternalInboundRequestHandler?

    /// 公开构造。
    /// - Parameters:
    ///   - pluginID: 桥接归属插件。
    ///   - store: 配置存储（快照/条件写入）。
    ///   - routeOwner: 设置路由归属裁决闭包（可注入 PluginSettingsStore
    ///     的 pluginID(for:)）；nil 时不做归属核验。
    ///   - capabilityHandler: capability.request 宿主处理器；nil 使用
    ///     内核默认拒绝。
    public init(
        pluginID: PluginID,
        store: any SettingsAccess,
        routeOwner: (@Sendable (SettingsRoute) async -> PluginID?)? = nil,
        capabilityHandler: ExternalInboundRequestHandler? = nil
    ) {
        self.pluginID = pluginID
        self.store = store
        self.routeOwner = routeOwner
        self.capabilityHandler = capabilityHandler
    }

    // MARK: - 协议方法处理器

    /// settings.snapshot 处理器：解码冻结 DTO → 存储快照 → 冻结结果。
    public func handleSettingsSnapshot(_ json: JSONValue) async throws -> JSONValue {
        let params = try SettingsSnapshotParams(json: json, path: .root)
        let route = try SettingsRoute(params.route)
        try await requireRouteOwnership(route)
        let snapshot = try await store.snapshot(as: route)
        let result = try SettingsSnapshotResult(
            json: .object([
                "revision": .number(.int(snapshot.revision)),
                "values": snapshot.values
            ]),
            path: .root
        )
        return result.jsonRepresentation
    }

    /// settings.update 处理器：整份替换条件写入；revisionConflict 与
    /// schema 校验失败原样抛出（透传给外部插件，不静默覆盖）。
    public func handleSettingsUpdate(_ json: JSONValue) async throws -> JSONValue {
        let params = try SettingsUpdateParams(json: json, path: .root)
        let route = try SettingsRoute(params.route)
        try await requireRouteOwnership(route)
        let newRevision = try await store.update(
            expectedRevision: params.expectedRevision, values: params.values, for: route
        )
        let result = try SettingsUpdateResult(
            json: .object(["revision": .number(.int(newRevision))]), path: .root
        )
        return result.jsonRepresentation
    }

    /// capability.request 处理器：注入处理器或内核默认结构化拒绝。
    public func handleCapabilityRequest(_ json: JSONValue) async throws -> JSONValue {
        let params = try CapabilityRequestParams(json: json, path: .root)
        if let capabilityHandler {
            return try await capabilityHandler(json)
        }
        throw PluginError.permissionDenied(
            "能力代理未路由（内核默认拒绝）：\(params.capabilityID.rawValue)",
            operationID: params.context.operationID
        )
    }

    /// 把本桥接的全部入站处理器注册到外部会话。
    public func registerHandlers(on session: any ExternalPluginSessionProtocol) async {
        await session.setInboundRequestHandler(
            ProtocolMethod.settingsSnapshot.rawValue
        ) { [self] json in
            try await handleSettingsSnapshot(json)
        }
        await session.setInboundRequestHandler(
            ProtocolMethod.settingsUpdate.rawValue
        ) { [self] json in
            try await handleSettingsUpdate(json)
        }
        await session.setInboundRequestHandler(
            ProtocolMethod.capabilityRequest.rawValue
        ) { [self] json in
            try await handleCapabilityRequest(json)
        }
    }

    // MARK: - 内部实现

    /// 设置路由归属核验：路由不属于本插件时以 permissionDenied 拒绝。
    private func requireRouteOwnership(_ route: SettingsRoute) async throws {
        guard let routeOwner else { return }
        guard let owner = await routeOwner(route) else {
            throw PluginError.permissionDenied(
                "设置路由未注册：\(route.rawValue)"
            )
        }
        guard owner == pluginID else {
            throw PluginError.permissionDenied(
                "设置路由归属其他插件（\(owner.rawValue)），拒绝访问：\(route.rawValue)"
            )
        }
    }
}
