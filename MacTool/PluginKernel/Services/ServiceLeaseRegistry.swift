//
// ServiceLeaseRegistry.swift
// MacTool 插件平台 · PluginKernel 模块 · Services
//
// 服务租约登记（T14，docs/plugin-implementation-tasks.md T14；
// docs/plugin-sdk-protocol.md 第 8.1 节）：
// - 每次服务解析（ServiceClients.client(for:definition:)）为调用方登记
//   一条 LeaseID 租约记录（ServiceLeaseRecord）；
// - 调用方提供 ManagedPluginScope 时，同步把
//   ScopeTrackedToken(lease:) 与释放器登记到该作用域（T09）：随作用域
//   关闭（含插件停用展开）统一回收，释放器把租约从注册表核销；
// - 无作用域的租约（宿主内部调用）由宿主按停止顺序经
//   releaseLeases(forConsumer:) 显式回收；
// - LeaseID 由宿主单调生成（lease-<序号>），满足不透明 ID 规则；
// - 时间读数由注入方提供（生产：真实单调时钟；测试：T07 VirtualClock），
//   内核自身绝不使用真实睡眠或轮询。
//
// 并发安全：互斥锁保护；释放幂等（重复核销返回 nil）。
//

import Foundation
import PluginSDK

// MARK: - 租约记录

/// 一条服务租约：调用方、契约、选定 Provider 与账户配置的绑定事实。
/// 值类型快照；登记后不可变。
public struct ServiceLeaseRecord: Sendable, Hashable, CustomStringConvertible {
    /// 宿主生成的租约标识。
    public let leaseID: LeaseID
    /// 调用方（消费方）插件。
    public let consumerPluginID: PluginID
    /// 被消费的服务契约。
    public let contractID: ServiceContractID
    /// 选定的 Provider。
    public let providerID: ProviderID
    /// 提供方归属插件。
    public let providerPluginID: PluginID
    /// 该 Provider 的账户配置 ID（宿主策略裁决范围内的归属）。
    public let configurationID: String
    /// 解析绑定时的精确契约版本。
    public let contractVersion: SemanticVersion
    /// 登记时间（注入时钟读数，毫秒）。
    public let createdAtMilliseconds: Int64

    public var description: String {
        "ServiceLease(\(leaseID.rawValue): \(consumerPluginID.rawValue) → "
            + "\(contractID.rawValue)@\(contractVersion.description) "
            + "via \(providerID.rawValue)[\(configurationID)])"
    }
}

// MARK: - 租约注册表

/// 服务租约注册表：登记、查询与统一回收。
/// 任意执行域可同步查询；登记（含作用域令牌登记）为异步入口。
public final class ServiceLeaseRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [LeaseID: ServiceLeaseRecord] = [:]
    private var sequence = 0
    /// 当前单调毫秒读数（测试注入虚拟时钟）。
    private let nowMilliseconds: @Sendable () -> Int64

    /// 公开构造：注入时间读数（生产使用真实单调时钟；测试注入
    /// T07 VirtualClock，严禁真实睡眠）。
    public init(nowMilliseconds: @escaping @Sendable () -> Int64) {
        self.nowMilliseconds = nowMilliseconds
    }

    // MARK: 查询

    /// 当前活跃租约数量。
    public var activeLeaseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return leases.count
    }

    /// 指定调用方的全部活跃租约（按租约 ID 排序）。
    public func leases(forConsumer pluginID: PluginID) -> [ServiceLeaseRecord] {
        lock.lock()
        defer { lock.unlock() }
        return leases.values
            .filter { $0.consumerPluginID == pluginID }
            .sorted { $0.leaseID.rawValue < $1.leaseID.rawValue }
    }

    /// 按 LeaseID 查询租约。
    public func lease(for leaseID: LeaseID) -> ServiceLeaseRecord? {
        lock.lock()
        defer { lock.unlock() }
        return leases[leaseID]
    }

    /// 租约是否仍然活跃（未释放）。
    public func isActive(_ leaseID: LeaseID) -> Bool {
        lease(for: leaseID) != nil
    }

    // MARK: 登记与释放

    /// 登记一条租约；`scope` 非空时同步把租约令牌与释放器登记到该
    /// 作用域——作用域关闭时自动核销本租约（统一回收语义）。
    /// 作用域正在关闭/已关闭时拒绝（kind: invalidState），不登记租约。
    /// 锁操作全部在同步私有辅助内完成（不在异步上下文持锁）。
    public func acquire(
        consumerPluginID: PluginID,
        contractID: ServiceContractID,
        providerID: ProviderID,
        providerPluginID: PluginID,
        configurationID: String,
        contractVersion: SemanticVersion,
        scope: ManagedPluginScope?
    ) async throws -> ServiceLeaseRecord {
        // 序号单调分配（锁内只做无抛出操作；构造校验在锁外完成）。
        let record = try reservedRecord(
            consumerPluginID: consumerPluginID,
            contractID: contractID,
            providerID: providerID,
            providerPluginID: providerPluginID,
            configurationID: configurationID,
            contractVersion: contractVersion
        )
        guard let scope else { return record }
        do {
            // 关闭时按登记逆序执行释放器：把租约从注册表核销。
            try await scope.track(token: try ScopeTrackedToken(lease: record.leaseID)) { [weak self] in
                _ = self?.release(record.leaseID)
            }
        } catch {
            // 作用域拒绝登记：租约不落地（无残留）。
            release(record.leaseID)
            throw error
        }
        return record
    }

    /// 同步登记路径：分配 LeaseID、构造记录并写入注册表。
    /// （`lease-<n>` 恒满足不透明 ID 规则；构造失败属于不可达分支。）
    private func reservedRecord(
        consumerPluginID: PluginID,
        contractID: ServiceContractID,
        providerID: ProviderID,
        providerPluginID: PluginID,
        configurationID: String,
        contractVersion: SemanticVersion
    ) throws -> ServiceLeaseRecord {
        lock.lock()
        sequence += 1
        let sequenceNumber = sequence
        lock.unlock()
        let leaseID = try LeaseID("lease-\(sequenceNumber)")
        let record = ServiceLeaseRecord(
            leaseID: leaseID,
            consumerPluginID: consumerPluginID,
            contractID: contractID,
            providerID: providerID,
            providerPluginID: providerPluginID,
            configurationID: configurationID,
            contractVersion: contractVersion,
            createdAtMilliseconds: nowMilliseconds()
        )
        lock.lock()
        leases[leaseID] = record
        lock.unlock()
        return record
    }

    /// 核销租约（幂等）；已核销或未知租约返回 nil。
    @discardableResult
    public func release(_ leaseID: LeaseID) -> ServiceLeaseRecord? {
        lock.lock()
        defer { lock.unlock() }
        return leases.removeValue(forKey: leaseID)
    }

    /// 核销指定调用方的全部租约（宿主按停止顺序回收入口）。
    /// 返回被核销的租约记录（已为空集则幂等无副作用）。
    @discardableResult
    public func releaseAll(forConsumer pluginID: PluginID) -> [ServiceLeaseRecord] {
        lock.lock()
        defer { lock.unlock() }
        var released: [ServiceLeaseRecord] = []
        for (leaseID, record) in leases where record.consumerPluginID == pluginID {
            leases.removeValue(forKey: leaseID)
            released.append(record)
        }
        return released.sorted { $0.leaseID.rawValue < $1.leaseID.rawValue }
    }
}
