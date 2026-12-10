//
// SystemPermissionStateAdapter.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 权限状态适配（T27-01，docs/plugin-sdk-protocol.md 第 4 节）：
// - 包装可注入的 PermissionStatusProvider，缓存每个能力的最新状态；
// - 查询单项 / 全部缓存快照，供宿主与生命周期访问实例观测；
// - 供给方推送变化（含撤回）时同步更新缓存，并通知全部订阅者；
// - 全程只读状态，不请求授权、不弹窗、不导入 AppKit。
//

import Foundation
import PluginSDK

/// 权限状态适配器：持有最新状态快照缓存与变化通知。
/// 线程安全；可从任意并发域查询与订阅。
public final class SystemPermissionStateAdapter: @unchecked Sendable {
    private struct Observer {
        let id: UUID
        let handler: @Sendable (PermissionStatusSnapshot) -> Void
    }

    private let provider: any PermissionStatusProvider
    private let lock = NSLock()
    private var cache: [CapabilityID: LifecyclePermissionStatus] = [:]
    private var observers: [Observer] = []
    private var providerObservation: PermissionStatusObservation?

    /// 公开构造：立即开始监听供给方状态变化。
    public init(provider: any PermissionStatusProvider) {
        self.provider = provider
        self.providerObservation = provider.observeStatusChanges { [weak self] snapshot in
            self?.apply(snapshot)
        }
    }

    deinit {
        providerObservation?.cancel()
    }

    // MARK: - 缓存查询

    /// 缓存中指定能力的快照；尚未缓存时返回 nil。
    public func cachedSnapshot(for capabilityID: CapabilityID) -> PermissionStatusSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let status = cache[capabilityID] else { return nil }
        return PermissionStatusSnapshot(capabilityID: capabilityID, status: status)
    }

    /// 全部已缓存快照（按能力 ID 排序，保证查询结果确定）。
    public func cachedSnapshots() -> [PermissionStatusSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return cachedSnapshotsLocked()
    }

    // MARK: - 主动刷新

    /// 从供给方刷新指定能力并写入缓存；返回刷新后的快照。
    @discardableResult
    public func refresh(_ capabilityID: CapabilityID) -> PermissionStatusSnapshot {
        let status = provider.currentStatus(for: capabilityID)
        let snapshot = PermissionStatusSnapshot(
            capabilityID: capabilityID, status: status
        )
        apply(snapshot)
        return snapshot
    }

    /// 刷新全部已缓存能力；返回刷新后的快照（按能力 ID 排序）。
    @discardableResult
    public func refreshAll() -> [PermissionStatusSnapshot] {
        lock.lock()
        let capabilityIDs = cache.keys.sorted { $0.rawValue < $1.rawValue }
        lock.unlock()
        return capabilityIDs.map { refresh($0) }
    }

    /// 返回指定能力的最新快照：命中缓存直接返回，否则查询供给方。
    /// 该路径只读，不触发任何授权请求。
    public func snapshot(for capabilityID: CapabilityID) -> PermissionStatusSnapshot {
        if let cached = cachedSnapshot(for: capabilityID) { return cached }
        return refresh(capabilityID)
    }

    // MARK: - 变化订阅

    /// 订阅缓存状态变化；返回取消凭据。
    @discardableResult
    public func addObserver(
        _ handler: @escaping @Sendable (PermissionStatusSnapshot) -> Void
    ) -> PermissionStatusObservation {
        let id = UUID()
        lock.lock()
        observers.append(Observer(id: id, handler: handler))
        lock.unlock()
        return PermissionStatusObservation { [weak self] in
            self?.removeObserver(id: id)
        }
    }

    // MARK: - 内部实现

    /// 写入缓存并同步通知全部订阅者。
    /// 回调在锁外执行，避免订阅者重入导致死锁。
    private func apply(_ snapshot: PermissionStatusSnapshot) {
        lock.lock()
        cache[snapshot.capabilityID] = snapshot.status
        let handlers = observers.map(\.handler)
        lock.unlock()
        for handler in handlers { handler(snapshot) }
    }

    private func removeObserver(id: UUID) {
        lock.lock()
        observers.removeAll { $0.id == id }
        lock.unlock()
    }

    /// 持锁调用：按能力 ID 排序展开缓存。
    private func cachedSnapshotsLocked() -> [PermissionStatusSnapshot] {
        cache.keys.sorted { $0.rawValue < $1.rawValue }.compactMap { capabilityID in
            guard let status = cache[capabilityID] else { return nil }
            return PermissionStatusSnapshot(capabilityID: capabilityID, status: status)
        }
    }
}
