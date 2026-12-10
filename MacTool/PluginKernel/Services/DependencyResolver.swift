//
// DependencyResolver.swift
// MacTool 插件平台 · PluginKernel 模块 · Services
//
// 依赖 DAG 解析（T14，docs/plugin-implementation-tasks.md T14；
// docs/plugin-architecture.md 第 4 节）：
// - 基于 PluginCatalog 中全部已登记清单声明的 provides（ServiceProviding）
//   与 requires（ServiceRequirement + VersionRange），解析"启用插件集合"
//   的有向无环依赖图；
// - 启动顺序：被依赖者（Provider）先启动——必需依赖边构成拓扑序，
//   同层候选按 PluginID 原始字符串排序保证确定性；
// - 停止顺序：启动序的严格逆序（消费者先于必需提供者停止）；
// - 环检测：自环（插件依赖自身提供的契约）与多跳循环依赖一律拒绝，
//   抛出结构化 PluginError（kind: invalidState，details 携带环路径）；
// - required 依赖找不到兼容版本/Provider（含 Provider 被禁用/卸载/
//   隔离——即不在启用集合内）时拒绝激活，抛出 PluginError
//   （kind: dependencyUnavailable）；optional 依赖缺失不产生边、不阻断
//   解析，只使对应 ServiceClients.client(for:definition:) 调用抛错；
// - 解析只读目录描述，绝不创建运行实例、绝不静默挑选替代 Provider：
//   单个 required 依赖存在多个兼容 Provider 时，全部候选都记录为边
//   （候选唯一性由宿主配置与 T32 安装事务保证），不自动降级或切换。
//
// 并发安全：只读目录快照计算，任意执行域可同步调用。
//

import Foundation
import PluginSDK

// MARK: - 解析结果

/// 单条已解析依赖边：消费方插件 → 提供方插件（含契约与版本匹配事实）。
public struct DependencyEdge: Sendable, Hashable, CustomStringConvertible {
    /// 声明依赖的消费方插件。
    public let consumerPluginID: PluginID
    /// 清单声明的依赖要求（契约 + 版本范围 + optional）。
    public let requirement: ServiceRequirement
    /// 满足要求的提供方插件。
    public let providerPluginID: PluginID
    /// 提供方 Provider ID。
    public let providerID: ProviderID
    /// 提供方遵循的精确契约版本（已通过 requirement.versionRange 校验）。
    public let providerContractVersion: SemanticVersion

    public init(
        consumerPluginID: PluginID,
        requirement: ServiceRequirement,
        providerPluginID: PluginID,
        providerID: ProviderID,
        providerContractVersion: SemanticVersion
    ) {
        self.consumerPluginID = consumerPluginID
        self.requirement = requirement
        self.providerPluginID = providerPluginID
        self.providerID = providerID
        self.providerContractVersion = providerContractVersion
    }

    /// 契约 ID（转发要求声明）。
    public var contractID: ServiceContractID { requirement.contract }

    /// 是否可选依赖。
    public var isOptional: Bool { requirement.optional }

    public var description: String {
        "\(consumerPluginID.rawValue) -\(isOptional ? "?" : ">") "
            + "\(contractID.rawValue)@\(providerContractVersion.description) "
            + "<- \(providerPluginID.rawValue)(\(providerID.rawValue))"
    }
}

/// 依赖解析计划：全部已解析边、必需依赖排序边与拓扑启动/停止顺序。
/// 值类型快照；目录后续注册不影响已取快照。
public struct DependencyResolutionPlan: Sendable, CustomStringConvertible {
    /// 参与解析的启用插件（按 PluginID 排序）。
    public let enabledPluginIDs: [PluginID]
    /// 全部已解析依赖边（含可选依赖的可用边；顺序确定）。
    public let edges: [DependencyEdge]
    /// 参与启动/停止排序与环检测的必需依赖边（按消费方/提供方去重）。
    public let orderingEdges: [DependencyEdge]
    /// 拓扑启动顺序：被依赖者（Provider）先启动。
    public let startupOrder: [PluginID]

    /// 逆序停止顺序：消费者先于必需提供者停止。
    public var shutdownOrder: [PluginID] { startupOrder.reversed() }

    init(
        enabledPluginIDs: [PluginID],
        edges: [DependencyEdge],
        orderingEdges: [DependencyEdge],
        startupOrder: [PluginID]
    ) {
        self.enabledPluginIDs = enabledPluginIDs
        self.edges = edges
        self.orderingEdges = orderingEdges
        self.startupOrder = startupOrder
    }

    public var description: String {
        "DependencyResolutionPlan(\(startupOrder.map(\.rawValue).joined(separator: " → ")), "
            + "edges: \(edges.count), ordering: \(orderingEdges.count))"
    }
}

// MARK: - 解析器

/// 依赖 DAG 解析器：对目录描述与启用插件集合做拓扑排序、环检测与
/// 依赖可用性裁决。解析失败抛结构化 `PluginError`，不返回部分计划。
public final class DependencyResolver: @unchecked Sendable {
    /// 描述目录（只读查询；解析过程不注册、不移除）。
    private let catalog: PluginCatalog

    /// 公开构造：绑定一个已登记描述目录。
    public init(catalog: PluginCatalog) {
        self.catalog = catalog
    }

    /// 解析启用插件集合的依赖 DAG。
    /// - Parameter enabledPluginIDs: 当前启用的插件（Provider 不在集合内
    ///   视为被禁用/卸载/隔离，即不可用）。
    /// - Throws:
    ///   * PluginError(kind: .invalidState)——启用集合包含未登记插件，
    ///     或检测到自环 / 多跳循环依赖（details 携带环路径）；
    ///   * PluginError(kind: .dependencyUnavailable)——required 依赖没有
    ///     兼容版本 / 可用 Provider。
    public func plan(enabledPluginIDs: [PluginID]) throws -> DependencyResolutionPlan {
        // 启用集合去重并核验登记（未登记插件直接拒绝，不带病解析）。
        var enabledSet = Set<PluginID>()
        for pluginID in enabledPluginIDs where enabledSet.insert(pluginID).inserted {
            guard catalog.manifest(for: pluginID) != nil else {
                throw PluginError(
                    kind: .invalidState,
                    message: "依赖解析的启用集合包含未登记插件：\(pluginID.rawValue)",
                    details: .object(["pluginID": .string(pluginID.rawValue)])
                )
            }
        }
        let enabled = enabledSet.sorted { $0.rawValue < $1.rawValue }

        // 逐消费方解析每条清单依赖声明。
        var edges: [DependencyEdge] = []
        for consumer in enabled {
            guard let manifest = catalog.manifest(for: consumer) else { continue }
            for requirement in manifest.requires {
                let candidates = compatibleProviders(
                    requirement: requirement, enabled: enabled
                )
                if candidates.isEmpty {
                    if requirement.optional { continue }
                    throw Self.dependencyUnavailable(
                        consumer: consumer, requirement: requirement,
                        reason: "启用插件中不存在提供该契约兼容版本的 Provider"
                    )
                }
                for candidate in candidates {
                    edges.append(DependencyEdge(
                        consumerPluginID: consumer,
                        requirement: requirement,
                        providerPluginID: candidate.pluginID,
                        providerID: candidate.contribution.providerID,
                        providerContractVersion: candidate.contribution.contractVersion
                    ))
                }
            }
        }

        // 必需依赖边（按 消费方+提供方 插件对去重）构成排序图。
        var orderingSeen = Set<String>()
        var orderingEdges: [DependencyEdge] = []
        for edge in edges where !edge.isOptional {
            let key = "\(edge.consumerPluginID.rawValue)|\(edge.providerPluginID.rawValue)"
            if orderingSeen.insert(key).inserted {
                orderingEdges.append(edge)
            }
        }

        // 环检测（自环与多跳循环一律拒绝）。
        try Self.detectCycle(nodes: enabled, edges: orderingEdges)
        // 拓扑启动顺序：被依赖者先启动。
        let startupOrder = try Self.topologicalOrder(nodes: enabled, edges: orderingEdges)

        return DependencyResolutionPlan(
            enabledPluginIDs: enabled,
            edges: edges,
            orderingEdges: orderingEdges,
            startupOrder: startupOrder
        )
    }

    /// 逆序停止顺序（便捷入口）：消费者先于必需提供者停止。
    public func shutdownOrder(enabledPluginIDs: [PluginID]) throws -> [PluginID] {
        try plan(enabledPluginIDs: enabledPluginIDs).shutdownOrder
    }

    // MARK: 内部实现

    /// 找出启用插件中提供 requirement 兼容契约版本的全部候选。
    private func compatibleProviders(
        requirement: ServiceRequirement, enabled: [PluginID]
    ) -> [IndexedServiceProviding] {
        var candidates: [IndexedServiceProviding] = []
        for providerPlugin in enabled {
            guard let manifest = catalog.manifest(for: providerPlugin) else { continue }
            for providing in manifest.provides
            where providing.contract == requirement.contract
                && requirement.versionRange.contains(providing.contractVersion) {
                candidates.append(IndexedServiceProviding(
                    pluginID: providerPlugin, contribution: providing
                ))
            }
        }
        return candidates
    }

    /// 结构化 dependencyUnavailable 错误（携带消费方、契约与版本范围）。
    private static func dependencyUnavailable(
        consumer: PluginID, requirement: ServiceRequirement, reason: String
    ) -> PluginError {
        PluginError(
            kind: .dependencyUnavailable,
            message: "插件 \(consumer.rawValue) 的必需依赖 "
                + "\(requirement.contract.rawValue)（\(requirement.versionRange.description)）"
                + "不可用：\(reason)",
            details: .object([
                "consumerPluginID": .string(consumer.rawValue),
                "contractID": .string(requirement.contract.rawValue),
                "versionRange": .string(requirement.versionRange.description)
            ])
        )
    }

    // MARK: 环检测

    /// DFS 环检测：自环（A→A）与多跳循环（A→B→A）均抛 invalidState，
    /// details 携带完整环路径（起点重复出现标记闭环）。
    static func detectCycle(nodes: [PluginID], edges: [DependencyEdge]) throws {
        var adjacency: [PluginID: [PluginID]] = [:]
        for edge in edges {
            adjacency[edge.consumerPluginID, default: []].append(edge.providerPluginID)
        }
        for key in adjacency.keys {
            adjacency[key]?.sort { $0.rawValue < $1.rawValue }
        }

        enum VisitState { case visiting, done }
        var states: [PluginID: VisitState] = [:]
        var path: [PluginID] = []

        func visit(_ node: PluginID) throws {
            switch states[node] {
            case .visiting:
                // 找到环：从 path 中第一次出现 node 处截取闭环。
                if let start = path.firstIndex(of: node) {
                    var cycle = Array(path[start...])
                    cycle.append(node)
                    throw PluginError(
                        kind: .invalidState,
                        message: "检测到循环依赖："
                            + cycle.map(\.rawValue).joined(separator: " → "),
                        details: .object([
                            "cycle": .array(cycle.map { .string($0.rawValue) })
                        ])
                    )
                }
                return
            case .done:
                return
            case nil:
                states[node] = .visiting
                path.append(node)
                for provider in adjacency[node] ?? [] {
                    try visit(provider)
                }
                path.removeLast()
                states[node] = .done
            }
        }

        for node in nodes {
            try visit(node)
        }
    }

    // MARK: 拓扑排序

    /// Kahn 拓扑排序（依赖者先出）：入边计数的方向为"消费方依赖提供方"，
    /// 就绪集合按 PluginID 排序保证输出确定性。检测遗漏的环防御性抛错。
    static func topologicalOrder(
        nodes: [PluginID], edges: [DependencyEdge]
    ) throws -> [PluginID] {
        var indegree: [PluginID: Int] = [:]
        var dependents: [PluginID: [PluginID]] = [:]
        for node in nodes {
            indegree[node] = 0
        }
        for edge in edges {
            // 消费方多一条"等待提供方"的入边。
            indegree[edge.consumerPluginID, default: 0] += 1
            dependents[edge.providerPluginID, default: []].append(edge.consumerPluginID)
        }

        var ready = nodes.filter { (indegree[$0] ?? 0) == 0 }
        var order: [PluginID] = []
        order.reserveCapacity(nodes.count)

        while !ready.isEmpty {
            ready.sort { $0.rawValue < $1.rawValue }
            let node = ready.removeFirst()
            order.append(node)
            for consumer in (dependents[node] ?? []).sorted(by: { $0.rawValue < $1.rawValue }) {
                indegree[consumer, default: 0] -= 1
                if indegree[consumer] == 0 {
                    ready.append(consumer)
                }
            }
        }

        guard order.count == nodes.count else {
            // 环检测已拦截全部循环；此处为防御性兜底。
            let remaining = nodes.filter { !order.contains($0) }
            throw PluginError(
                kind: .invalidState,
                message: "依赖图存在未消解的循环，无法产生启动顺序："
                    + remaining.map(\.rawValue).joined(separator: ", ")
            )
        }
        return order
    }
}
