//
// PluginCatalog.swift
// MacTool 插件平台 · PluginKernel 模块 · Catalog
//
// 描述目录（T08，docs/plugin-implementation-tasks.md T08、
// docs/plugin-architecture.md 第 4 节、docs/plugin-sdk-protocol.md 第 3 节）：
// - 注册已通过 ManifestValidator 校验的 PluginManifest；重复 PluginID
//   拒绝（PluginError，kind: invalidState）；
// - 注册只登记描述与静态贡献索引，绝不创建任何 NativePlugin 运行实例
//   （实例由生命周期层按需激活时创建，本目录没有工厂入口）；
// - 注册原子性：先在索引副本上完成跨插件冲突校验（CommandID、设置
//   路由、ProviderID），全部通过后才与清单表一起发布；失败时目录与
//   索引均不留部分残留；
// - 并发安全：锁保护的 @unchecked Sendable 类，任意执行域可同步查询。
//

import Foundation
import PluginSDK

/// 插件描述目录：维护已登记清单与跨插件静态贡献索引。
public final class PluginCatalog: @unchecked Sendable {
    private let lock = NSLock()
    private var manifestsByID: [PluginID: PluginManifest] = [:]
    private var index = StaticContributionIndex()

    /// 空目录。
    public init() {}

    /// 以一组已校验清单构造目录；任一清单冲突即抛错且不产生目录实例。
    public init(manifests: [PluginManifest]) throws {
        for manifest in manifests {
            try register(manifest)
        }
    }

    /// 注册一份已通过校验的清单（只登记描述，不创建运行实例）。
    /// - Throws: PluginError（kind: invalidState）—— PluginID 重复，
    ///   或 CommandID / 设置路由 / ProviderID 跨插件（或清单内）冲突；
    ///   失败时原子回滚，不留下部分清单或部分贡献索引。
    public func register(_ manifest: PluginManifest) throws {
        lock.lock()
        defer { lock.unlock() }

        guard manifestsByID[manifest.id] == nil else {
            throw PluginError(
                kind: .invalidState,
                message: "PluginID 重复注册：\(manifest.id.rawValue)",
                details: .object(["pluginID": .string(manifest.id.rawValue)])
            )
        }

        // 索引是值类型：先在副本上校验并插入，成功才整体发布。
        var nextIndex = index
        try nextIndex.insert(manifest: manifest)

        index = nextIndex
        manifestsByID[manifest.id] = manifest
    }

    /// 移除指定插件的清单与全部静态贡献；不存在时返回 nil。
    @discardableResult
    public func remove(pluginID: PluginID) -> PluginManifest? {
        lock.lock()
        defer { lock.unlock() }

        guard let removed = manifestsByID.removeValue(forKey: pluginID) else {
            return nil
        }
        index = index.removing(pluginID: pluginID)
        return removed
    }

    /// 按 PluginID 查询已登记清单。
    public func manifest(for pluginID: PluginID) -> PluginManifest? {
        lock.lock()
        defer { lock.unlock() }
        return manifestsByID[pluginID]
    }

    /// 目录是否登记了该 PluginID。
    public func contains(pluginID: PluginID) -> Bool {
        manifest(for: pluginID) != nil
    }

    /// 全部已声明插件清单（按 PluginID 原始字符串排序，顺序确定）。
    public var allManifests: [PluginManifest] {
        lock.lock()
        defer { lock.unlock() }
        return manifestsByID.keys
            .sorted { $0.rawValue < $1.rawValue }
            .compactMap { manifestsByID[$0] }
    }

    /// 全部已登记 PluginID（排序后）。
    public var pluginIDs: [PluginID] {
        lock.lock()
        defer { lock.unlock() }
        return manifestsByID.keys.sorted { $0.rawValue < $1.rawValue }
    }

    /// 已登记插件数量。
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return manifestsByID.count
    }

    /// 目录是否为空。
    public var isEmpty: Bool {
        count == 0
    }

    /// 当前静态贡献索引快照（值类型副本，后续注册不影响已取快照）。
    public var contributionIndex: StaticContributionIndex {
        lock.lock()
        defer { lock.unlock() }
        return index
    }

    // MARK: - 索引转发查询（便捷入口，语义同 StaticContributionIndex）

    /// 按命令 ID 查询全局命令条目（含归属插件）。
    public func command(for commandID: CommandID) -> IndexedCommandContribution? {
        contributionIndex.command(for: commandID)
    }

    /// 指定插件声明的全部命令条目（清单声明顺序）。
    public func commands(for pluginID: PluginID) -> [IndexedCommandContribution] {
        contributionIndex.commands(for: pluginID)
    }

    /// 按类型化设置路由查询全局设置条目（含归属插件）。
    public func settings(for route: SettingsRoute) -> IndexedSettingsContribution? {
        contributionIndex.settings(for: route)
    }

    /// 按 ProviderID 查询全局服务提供条目（含归属插件）。
    public func serviceProviding(
        for providerID: ProviderID
    ) -> IndexedServiceProviding? {
        contributionIndex.serviceProviding(for: providerID)
    }
}
