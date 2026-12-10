//
// PluginLifecycleState.swift
// MacTool 插件平台 · PluginKernel 模块 · Lifecycle
//
// 插件生命周期状态与快照值类型（T10，docs/plugin-implementation-tasks.md
// T10；docs/plugin-architecture.md 第 5 节；docs/plugin-sdk-protocol.md
// 第 3、8 节）：
// - 七个生命周期状态：disabled / dormant / starting / active / stopping /
//   failed / removed；隔离失败态由记录上的 isQuarantined 标记表达；
// - InstanceGeneration：严格单调递增的激活代次（每次新激活尝试 +1；
//   单飞合并与幂等激活不产生新代次）；
// - PluginLifecycleRecord：按 PluginID 的状态快照（状态、代次、已提交
//   绑定、隔离标记与最近一次作用域关闭报告）；
// - PluginActivationResult：激活成功发布的结果，供命令路由（T12）与
//   服务注册表（T14）读取绑定与代次；
// - PluginCatalog 只存描述；运行实例由状态机按需创建。
//

import Foundation
import PluginSDK

// MARK: - 生命周期状态

/// 插件生命周期状态（docs/plugin-architecture.md 第 5 节）。
public enum PluginLifecycleState: String, Sendable, Hashable, Codable, CaseIterable {
    /// 未启用：启用意图关闭；激活被拒绝。
    case disabled
    /// 休眠：已启用、无运行实例；可按需激活。
    case dormant
    /// 启动中：激活事务进行中；并发激活合并为同一次启动。
    case starting
    /// 运行中：绑定已提交、实例已激活。
    case active
    /// 停止中：停用回收进行中；拒绝新增资源与绑定发布。
    case stopping
    /// 故障：激活失败或停用回收失败；清理干净时可重试激活。
    case failed
    /// 已卸载：终态；重新引入由安装层（T32/T34）负责。
    case removed
}

// MARK: - 激活代次

/// 激活代次：严格单调递增的序号与不透明代次标识。
/// 每次新的激活尝试（休眠 / 可重试故障 → starting）序号 +1；单飞合并、
/// 幂等激活与停用不产生新代次。代次标识形如 `gen-<sequence>`，
/// 满足不透明 ID 规则（可见 ASCII、非空）。
public struct InstanceGeneration: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// 单调递增序号（从 1 开始；同一管理器内全局唯一）。
    public let sequence: Int64
    /// 不透明代次标识（进入 `RuntimeIdentity.generation`）。
    public let token: GenerationID

    /// 内部构造：`sequence ≥ 1`；`gen-<sequence>` 恒为合法不透明 ID，
    /// 理论不可能失败，失败以抛错上抛（绝不静默吞掉）。
    init(sequence: Int64) throws {
        self.sequence = sequence
        self.token = try GenerationID("gen-\(sequence)")
    }

    /// 按序号比较（严格单调递增的可观测顺序）。
    public static func < (lhs: InstanceGeneration, rhs: InstanceGeneration) -> Bool {
        lhs.sequence < rhs.sequence
    }

    public var description: String { token.rawValue }
}

// MARK: - 生命周期记录

/// 单个插件的生命周期快照：状态、代次、已提交绑定、隔离标记与最近
/// 一次作用域关闭报告。值类型，可安全跨并发域传递。
public struct PluginLifecycleRecord: Sendable, CustomStringConvertible {
    /// 插件 ID。
    public let pluginID: PluginID
    /// 当前状态。
    public let state: PluginLifecycleState
    /// 最近一次激活尝试的代次（尚无激活尝试时为 nil）。
    public let generation: InstanceGeneration?
    /// 当前有效的已提交绑定（仅 active 暴露；其余状态一律为 nil，
    /// 绑定在进入 active 时发布、离开 active 时清除）。
    public let committedBindings: CommittedPluginBindings?
    /// 原生残留隔离标记：作用域回收报告 isClean == false（residuals
    /// 非空）后置位；此后 activate 一律拒绝，直到宿主重启重建管理器
    /// 或插件被卸载。
    public let isQuarantined: Bool
    /// 最近一次作用域关闭报告（停用或失败回收产生；尚无回收为 nil）。
    public let lastCloseReport: ScopeCloseReport?
    /// 最近一次失败说明（无失败为 nil）。
    public let failureMessage: String?

    /// 公开构造（快照为值类型；状态机内部负责写入）。
    public init(
        pluginID: PluginID,
        state: PluginLifecycleState,
        generation: InstanceGeneration?,
        committedBindings: CommittedPluginBindings?,
        isQuarantined: Bool,
        lastCloseReport: ScopeCloseReport?,
        failureMessage: String?
    ) {
        self.pluginID = pluginID
        self.state = state
        self.generation = generation
        self.committedBindings = committedBindings
        self.isQuarantined = isQuarantined
        self.lastCloseReport = lastCloseReport
        self.failureMessage = failureMessage
    }

    public var description: String {
        "PluginLifecycleRecord(\(pluginID.rawValue): \(state.rawValue), "
            + "generation: \(generation?.description ?? "nil"), "
            + "quarantined: \(isQuarantined))"
    }
}

// MARK: - 激活结果

/// 激活成功结果：代次、已提交绑定与运行作用域。
/// 命令路由（T12）以 `bindings` 调用处理器；服务注册表（T14）读取
/// providerIDs；作用域供任务与资源归属核查。active 状态下的重复
/// 激活幂等返回同一结果对象。
public struct PluginActivationResult: Sendable, CustomStringConvertible {
    /// 插件 ID。
    public let pluginID: PluginID
    /// 本次激活的运行代次。
    public let generation: InstanceGeneration
    /// 已原子提交的绑定快照。
    public let bindings: CommittedPluginBindings
    /// 本次代次的受管作用域（close 后拒绝新增资源）。
    public let scope: ManagedPluginScope

    /// 内部构造：仅由状态机在激活事务全部成功后发布。
    init(
        pluginID: PluginID,
        generation: InstanceGeneration,
        bindings: CommittedPluginBindings,
        scope: ManagedPluginScope
    ) {
        self.pluginID = pluginID
        self.generation = generation
        self.bindings = bindings
        self.scope = scope
    }

    /// 已发布命令 ID（排序后，转发绑定快照）。
    public var commandIDs: [CommandID] { bindings.commandIDs }

    /// 已发布 ProviderID（去重、排序后，转发绑定快照）。
    public var providerIDs: [ProviderID] { bindings.providerIDs }

    public var description: String {
        "PluginActivationResult(\(pluginID.rawValue), "
            + "\(generation.description), "
            + "commands: \(commandIDs.count), providers: \(providerIDs.count))"
    }
}
