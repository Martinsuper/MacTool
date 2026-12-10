//
// PermissionStatusProvider.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 权限状态供给缝隙（T27-01，docs/plugin-sdk-protocol.md 第 4 节）：
// - 只读取既有权限状态，绝无 requestAuthorization / 弹窗类 API；
// - 供给方按 CapabilityID 返回当前状态，并允许注册状态变化回调
//   （含用户撤回、系统策略变更等）；
// - 该协议是宿主系统监听的可注入边界：生产实现读取系统既有状态，
//   测试实现完全由内存驱动，不触碰真实系统授权。
//

import Foundation
import PluginSDK

/// 权限状态变化订阅凭据：取消后供给方不再回调。
/// 可跨并发域传递；`cancel()` 幂等，析构时自动取消。
public final class PermissionStatusObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?

    /// 公开构造：`cancellation` 由供给方实现，负责移除回调。
    public init(cancellation: @escaping @Sendable () -> Void) {
        self.cancellation = cancellation
    }

    deinit {
        cancel()
    }

    /// 取消订阅；重复调用无副作用。
    public func cancel() {
        lock.lock()
        let action = cancellation
        cancellation = nil
        lock.unlock()
        action?()
    }
}

/// 权限状态供给：按能力读取既有状态，并注册变化回调。
///
/// 实现约束（T27-01）：
/// - `currentStatus(for:)` 只查询，不触发系统授权弹窗；
/// - 未知能力返回 `.notDetermined`，由业务走降级路径；
/// - 状态变化（含撤回）通过 `observeStatusChanges` 回调推送。
public protocol PermissionStatusProvider: Sendable {
    /// 读取指定能力的既有权限状态（不弹授权）。
    func currentStatus(for capabilityID: CapabilityID) -> LifecyclePermissionStatus

    /// 注册状态变化回调；返回可取消的订阅凭据。
    @discardableResult
    func observeStatusChanges(
        _ handler: @escaping @Sendable (PermissionStatusSnapshot) -> Void
    ) -> PermissionStatusObservation
}
