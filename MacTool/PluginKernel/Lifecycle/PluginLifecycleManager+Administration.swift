//
// PluginLifecycleManager+Administration.swift
// MacTool 插件平台 · PluginKernel 模块 · Lifecycle
//
// 生命周期管理器的管理指令与查询（T10，docs/plugin-implementation-tasks.md
// T10；docs/plugin-architecture.md 第 5 节）：
// - enable / disable / remove：启用意图、停用意图与卸载的状态转换；
//   运行中的插件先停用再落 disabled；removed 为终态；
// - 查询：按 PluginID 的状态快照、当前绑定与代次（供命令路由 T12 /
//   服务注册表 T14 使用），以及全量快照（按 PluginID 排序）。
// 全部转换在 MainActor 上串行完成；内部状态存取经
// PluginLifecycleManager 的模块内辅助方法。
//

import Foundation
import PluginSDK

// MARK: - 管理指令与查询

extension PluginLifecycleManager {
    // MARK: 启用 / 停用意图 / 卸载

    /// 启用插件：disabled → dormant；dormant 重复启用幂等返回。
    /// 其余状态抛 PluginError(kind: .invalidState)。
    @discardableResult
    public func enable(pluginID: PluginID) async throws -> PluginLifecycleRecord {
        let entry = try requireEntry(pluginID)
        switch entry.state {
        case .disabled:
            mutateEntry(pluginID) { $0.state = .dormant }
            return makeRecord(pluginID)
        case .dormant:
            return makeRecord(pluginID)
        default:
            throw Self.invalidState(
                "仅未启用的插件可启用，当前状态 \(entry.state.rawValue)",
                pluginID: pluginID
            )
        }
    }

    /// 停用插件（启用意图关闭）：
    /// - dormant / failed：直接转 disabled；
    /// - starting / active / stopping：先按停用流程回收；清理干净后
    ///   落 disabled；隔离失败保持 failed（隔离标记保持置位）；
    /// - disabled：幂等；removed：拒绝。
    @discardableResult
    public func disable(pluginID: PluginID) async throws -> PluginLifecycleRecord {
        let entry = try requireEntry(pluginID)
        switch entry.state {
        case .disabled:
            return makeRecord(pluginID)
        case .removed:
            throw Self.invalidState("插件已卸载，拒绝停用", pluginID: pluginID)
        case .dormant, .failed:
            mutateEntry(pluginID) { $0.state = .disabled }
            return makeRecord(pluginID)
        case .starting, .active, .stopping:
            let stopped = try await deactivate(
                pluginID: pluginID, reason: .disabled, deadline: nil
            )
            if stopped.state == .dormant {
                mutateEntry(pluginID) { $0.state = .disabled }
            }
            return makeRecord(pluginID)
        }
    }

    /// 卸载插件：disabled / dormant / failed → removed（终态）；
    /// 运行中（starting / active / stopping）拒绝，请先停用；
    /// removed 重复卸载幂等。目录条目的移除由安装层（T34）负责。
    @discardableResult
    public func remove(pluginID: PluginID) async throws -> PluginLifecycleRecord {
        let entry = try requireEntry(pluginID)
        switch entry.state {
        case .removed:
            return makeRecord(pluginID)
        case .disabled, .dormant, .failed:
            mutateEntry(pluginID) { entry in
                entry.state = .removed
                entry.committedBindings = nil
                entry.activationResult = nil
                entry.instance = nil
                entry.registrar = nil
                entry.scope = nil
            }
            return makeRecord(pluginID)
        case .starting, .active, .stopping:
            throw Self.invalidState(
                "运行中的插件不能卸载，请先停用（当前状态 \(entry.state.rawValue)）",
                pluginID: pluginID
            )
        }
    }

    // MARK: 查询（供 T12 / T14 使用）

    /// 指定插件的生命周期快照；未在目录登记返回 nil。
    public func record(for pluginID: PluginID) -> PluginLifecycleRecord? {
        guard ensureEntry(pluginID) != nil else { return nil }
        return makeRecord(pluginID)
    }

    /// 指定插件的当前状态；未在目录登记返回 nil。
    public func state(for pluginID: PluginID) -> PluginLifecycleState? {
        record(for: pluginID)?.state
    }

    /// 当前有效的已提交绑定（仅 active 暴露；其余状态一律 nil）。
    public func bindings(for pluginID: PluginID) -> CommittedPluginBindings? {
        record(for: pluginID)?.committedBindings
    }

    /// 最近一次激活尝试的代次（尚无激活尝试为 nil）。
    public func generation(for pluginID: PluginID) -> InstanceGeneration? {
        record(for: pluginID)?.generation
    }

    /// 全部已登记插件的生命周期快照（按 PluginID 排序）。
    public var allRecords: [PluginLifecycleRecord] {
        catalog.pluginIDs.compactMap { record(for: $0) }
    }
}
