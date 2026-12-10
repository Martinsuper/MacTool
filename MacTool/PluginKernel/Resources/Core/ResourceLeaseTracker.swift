//
// ResourceLeaseTracker.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Core
//
// 资源租约追踪（docs/plugin-implementation-tasks.md T23；
// docs/plugin-sdk-protocol.md 第 11、12、13 节）：
// - 归属记录：每个资源与 `LeaseID` 记录归属（`PluginID` /
//   `OperationID` / 可选租约有效期）；跨插件未授权与跨操作未 retain
//   移交的读写释放抛 permissionDenied；
// - 过期句柄：租约带可选绝对过期毫秒（注入 `OperationClock` 读数），
//   访问时惰性校验；已释放、已销毁或已过期的租约再访问抛
//   resourceExpired（过期租约同时被确定性回收）；
// - 引用计数：同一资源可有多个活跃租约（多持有者）；只有最后一个
//   持有租约被释放时才触发底层数据销毁回调——生产者操作失败 / 崩溃 /
//   作用域关闭触发的 `release` 绝不会误删已被消费者或结果作用域
//   retain 的活跃输出资源；
// - release 幂等：未知租约返回 false 不抛错；内核自身绝不使用真实
//   Task.sleep 或轮询（过期校验按注入时钟读数惰性执行）。
//

import Foundation
import PluginSDK

/// 资源租约追踪 actor：租约登记、归属与过期校验、引用计数与最后
/// 持有者释放回调。线程安全（actor）。
public actor ResourceLeaseTracker {
    private let clock: any OperationClock
    private weak var observer: (any ResourceLeaseLifecycleObserver)?
    /// 最后一个持有租约释放时触发的销毁回调（销毁资源对象、返还
    /// 配额并删除溢出文件）。
    private let onLastReferenceRelease: @Sendable (ResourceID) async -> Void

    private var leases: [LeaseID: ResourceLeaseSnapshot] = [:]
    private var referenceCounts: [ResourceID: Int] = [:]

    /// 公开构造：注入单调时钟（生产 `SystemMonotonicOperationClock`、
    /// 测试注入 `VirtualClock` 适配器）、可选生命周期观察者与最后
    /// 持有者释放回调。
    public init(
        clock: any OperationClock,
        observer: (any ResourceLeaseLifecycleObserver)? = nil,
        onLastReferenceRelease: @escaping @Sendable (ResourceID) async -> Void
    ) {
        self.clock = clock
        self.observer = observer
        self.onLastReferenceRelease = onLastReferenceRelease
    }

    // MARK: 签发

    /// 签发新租约：登记归属、可选有效期并增加资源引用计数。
    /// `durationMilliseconds` 为 nil 表示不设期限。
    @discardableResult
    public func issue(
        leaseID: LeaseID,
        resourceID: ResourceID,
        ownerPluginID: PluginID,
        operationID: OperationID,
        access: ResourceAccessMode,
        durationMilliseconds: Int64?
    ) async throws -> ResourceLeaseSnapshot {
        guard leases[leaseID] == nil else {
            throw ResourceObjectError.invalidState("租约标识已存在，拒绝重复签发")
        }
        let expiresAt = durationMilliseconds.map {
            clock.nowMilliseconds + max(0, $0)
        }
        let snapshot = ResourceLeaseSnapshot(
            leaseID: leaseID,
            resourceID: resourceID,
            ownerPluginID: ownerPluginID,
            operationID: operationID,
            access: access,
            expiresAtMilliseconds: expiresAt
        )
        leases[leaseID] = snapshot
        referenceCounts[resourceID, default: 0] += 1
        await observer?.leaseDidIssue(snapshot)
        return snapshot
    }

    // MARK: 归属与过期校验

    /// 归属与有效期校验：租约不存在或已释放 → resourceExpired；
    /// 资源不匹配 / 跨插件未授权 / 跨操作未 retain 移交 →
    /// permissionDenied；已过期 → 确定性回收该租约后抛 resourceExpired。
    public func authorize(
        pluginID: PluginID,
        operationID: OperationID,
        resourceID: ResourceID,
        leaseID: LeaseID
    ) async throws -> ResourceLeaseSnapshot {
        guard let lease = leases[leaseID] else {
            throw ResourceObjectError.resourceExpired(
                "租约不存在或已释放：\(leaseID.rawValue)"
            )
        }
        guard lease.resourceID == resourceID else {
            throw ResourceObjectError.permissionDenied(
                "租约 \(leaseID.rawValue) 不属于资源 \(resourceID.rawValue)"
            )
        }
        guard lease.ownerPluginID == pluginID else {
            throw ResourceObjectError.permissionDenied(
                "跨插件访问未授权：租约归属 \(lease.ownerPluginID.rawValue)"
            )
        }
        guard lease.operationID == operationID else {
            throw ResourceObjectError.permissionDenied(
                "跨操作租约未 retain 移交：租约签发于 "
                    + "\(lease.operationID.rawValue)"
            )
        }
        if let expiresAt = lease.expiresAtMilliseconds,
            clock.nowMilliseconds >= expiresAt {
            await releaseInternal(lease)
            throw ResourceObjectError.resourceExpired(
                "租约已过期：\(leaseID.rawValue)"
            )
        }
        return lease
    }

    // MARK: retain

    /// 在同一持有者（同插件、同操作）范围内签发延长租约：retain 不能
    /// 自行改写 owner；新租约复制源租约访问模式并按申请时长设置期限。
    @discardableResult
    public func retain(
        resourceID: ResourceID,
        leaseID: LeaseID,
        pluginID: PluginID,
        operationID: OperationID,
        durationMilliseconds: Int64
    ) async throws -> ResourceLeaseSnapshot {
        let source = try await authorize(
            pluginID: pluginID,
            operationID: operationID,
            resourceID: resourceID,
            leaseID: leaseID
        )
        let newLeaseID = try LeaseID("lease-\(UUID().uuidString)")
        return try await issue(
            leaseID: newLeaseID,
            resourceID: resourceID,
            ownerPluginID: pluginID,
            operationID: operationID,
            access: source.access,
            durationMilliseconds: durationMilliseconds
        )
    }

    // MARK: 释放（幂等）

    /// 释放租约；未知租约或资源不匹配返回 false（幂等释放确认）。
    /// 引用计数归零时触发底层数据销毁回调。
    @discardableResult
    public func release(resourceID: ResourceID, leaseID: LeaseID) async -> Bool {
        guard let lease = leases[leaseID], lease.resourceID == resourceID else {
            return false
        }
        await releaseInternal(lease)
        return true
    }

    // MARK: 密封联动

    /// 资源密封后把该资源的全部租约翻转为只读。
    public func markReadOnly(resourceID: ResourceID) {
        for leaseID in leases.keys where leases[leaseID]?.resourceID == resourceID {
            leases[leaseID]?.access = .readOnly
        }
    }

    // MARK: 诊断

    /// 租约快照；不存在返回 nil。
    public func leaseSnapshot(
        resourceID: ResourceID, leaseID: LeaseID
    ) -> ResourceLeaseSnapshot? {
        guard let lease = leases[leaseID], lease.resourceID == resourceID else {
            return nil
        }
        return lease
    }

    /// 资源的活跃持有租约数。
    public func activeLeaseCount(resourceID: ResourceID) -> Int {
        referenceCounts[resourceID] ?? 0
    }

    /// 租约剩余毫秒（未设期限或租约不存在返回 nil）。
    public func expiresInMilliseconds(leaseID: LeaseID) -> Int64? {
        guard let lease = leases[leaseID], let expiresAt = lease.expiresAtMilliseconds
        else { return nil }
        return max(0, expiresAt - clock.nowMilliseconds)
    }

    // MARK: 内部实现

    /// 移除租约、递减引用计数；计数归零触发销毁回调（观察者通知在
    /// 销毁之后送达，保证"先销毁、后核销记账"顺序无碍泄漏断言——
    /// 观察者按快照核销自身登记）。
    private func releaseInternal(_ lease: ResourceLeaseSnapshot) async {
        guard leases.removeValue(forKey: lease.leaseID) != nil else { return }
        if let count = referenceCounts[lease.resourceID] {
            if count <= 1 {
                referenceCounts.removeValue(forKey: lease.resourceID)
                // 最后一个持有者释放：销毁底层数据（交接语义保证活跃
                // 输出不被生产者释放误删——只要还有其他租约，就不触发）。
                await onLastReferenceRelease(lease.resourceID)
            } else {
                referenceCounts[lease.resourceID] = count - 1
            }
        }
        await observer?.leaseDidRelease(lease)
    }
}
