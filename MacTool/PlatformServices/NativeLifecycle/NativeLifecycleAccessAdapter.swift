//
// NativeLifecycleAccessAdapter.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 原生监听与动态热键的受管适配（T27-01，
// docs/plugin-sdk-protocol.md 第 4 节、docs/plugin-implementation-tasks.md
// 第 4.1 节）：
// - 适配器按（作用域, 绑定能力）由工厂装配，同时持有宿主注入的
//   已声明且已获批能力集合；
// - permissionStatus() 只读缓存快照，不弹授权；notDetermined 由业务
//   走降级路径；
// - subscribe / registerHotkey 签发唯一 LifecycleToken 并登记进
//   PluginScope；作用域关闭时透传其 invalidState，不残留内部登记；
// - 绑定能力被撤回（状态离开 granted）时全部活跃令牌失效；宿主可在
//   作用域回收时调用 invalidateAll()；失效后只能重新装配适配器；
// - 真实系统热键注册经可注入 HotkeyRegistrationBackend 缝隙调用，
//   本波次使用假实现（真实注册归 T27-02）；全程不导入 AppKit。
//

import Foundation
import PluginSDK

/// 热键登记缝隙：真实系统注册在 T27-02 接入。
/// `registerHotkey` 返回后端登记句柄，供失效时精确注销。
public protocol HotkeyRegistrationBackend: Sendable {
    /// 注册动态热键；冲突或系统拒绝时抛 `PluginError`。
    func registerHotkey(_ binding: DynamicHotkeyBinding) throws -> String

    /// 注销此前登记的动态热键；重复注销无副作用。
    func unregisterHotkey(handle: String)
}

/// 默认空实现：不做真实系统注册，仅返回唯一句柄。
/// 本波次用于隔离真实系统行为；T27-02 替换为系统后端。
public struct NoopHotkeyRegistrationBackend: HotkeyRegistrationBackend {
    /// 公开构造。
    public init() {}

    public func registerHotkey(_ binding: DynamicHotkeyBinding) throws -> String {
        "hotkey-" + UUID().uuidString.lowercased()
    }

    public func unregisterHotkey(handle: String) {}
}

/// 生命周期访问工厂：把作用域、绑定能力与权限状态适配器装配为
/// 一个 `NativeLifecycleAccess` 实例。
/// 重新激活必须重新装配；旧实例的令牌不可复用。
public final class NativeLifecycleAccessFactory: Sendable {
    /// 共享的权限状态缓存适配器。
    public let statusAdapter: SystemPermissionStateAdapter
    /// 宿主注入的「已声明且已获批」能力集合（声明与批准的按位交集，
    /// 由宿主计算，适配器不再放宽）。
    public let approvedCapabilities: Set<CapabilityID>
    private let hotkeyBackend: any HotkeyRegistrationBackend

    /// 公开构造；热键后端默认空实现，真实注册由 T27-02 注入。
    public init(
        statusAdapter: SystemPermissionStateAdapter,
        approvedCapabilities: Set<CapabilityID>,
        hotkeyBackend: any HotkeyRegistrationBackend = NoopHotkeyRegistrationBackend()
    ) {
        self.statusAdapter = statusAdapter
        self.approvedCapabilities = approvedCapabilities
        self.hotkeyBackend = hotkeyBackend
    }

    /// 按（作用域, 绑定能力）装配适配器；装配时预热绑定能力状态缓存。
    public func makeAccess(
        scope: any PluginScope, boundCapability: CapabilityID
    ) -> NativeLifecycleAccessAdapter {
        _ = statusAdapter.snapshot(for: boundCapability)
        return NativeLifecycleAccessAdapter(
            scope: scope,
            boundCapability: boundCapability,
            statusAdapter: statusAdapter,
            approvedCapabilities: approvedCapabilities,
            hotkeyBackend: hotkeyBackend
        )
    }
}

/// 原生监听与动态热键的默认实现。
///
/// 线程安全：内部令牌记账由互斥锁保护；权限变化回调在供给方线程同步
/// 触发失效，因此撤回后无需额外等待即可观测到令牌失效。
public final class NativeLifecycleAccessAdapter: NativeLifecycleAccess, @unchecked Sendable {
    /// 绑定能力：`permissionStatus()` 返回其快照，冻结其撤回语义。
    public let boundCapability: CapabilityID

    private struct HotkeyKey: Hashable {
        let keyCode: Int64
        let modifiers: HotkeyModifiers
    }

    private enum RecordKind {
        case listener(capabilityID: CapabilityID)
        case hotkey(key: HotkeyKey, backendHandle: String)
    }

    private struct TokenRecord {
        let token: LifecycleToken
        let kind: RecordKind
    }

    private let scope: any PluginScope
    private let statusAdapter: SystemPermissionStateAdapter
    private let approvedCapabilities: Set<CapabilityID>
    private let hotkeyBackend: any HotkeyRegistrationBackend

    private let lock = NSLock()
    private var records: [String: TokenRecord] = [:]
    private var issuedTokenIDs: Set<String> = []
    private var occupiedHotkeys: Set<HotkeyKey> = []
    private var invalidated = false
    private var statusObservation: PermissionStatusObservation?

    /// 公开构造；通常经 `NativeLifecycleAccessFactory.makeAccess` 获得。
    public init(
        scope: any PluginScope,
        boundCapability: CapabilityID,
        statusAdapter: SystemPermissionStateAdapter,
        approvedCapabilities: Set<CapabilityID>,
        hotkeyBackend: any HotkeyRegistrationBackend
    ) {
        self.scope = scope
        self.boundCapability = boundCapability
        self.statusAdapter = statusAdapter
        self.approvedCapabilities = approvedCapabilities
        self.hotkeyBackend = hotkeyBackend
        self.statusObservation = statusAdapter.addObserver { [weak self] snapshot in
            self?.handleStatusChange(snapshot)
        }
    }

    deinit {
        statusObservation?.cancel()
    }

    // MARK: - 可观测状态

    /// 适配器是否已失效（绑定能力撤回或宿主调用 `invalidateAll()`）。
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    /// 当前活跃令牌数量。
    public var activeTokenCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }

    /// 指定令牌是否仍然有效。
    public func isTokenActive(_ token: LifecycleToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records[token.rawValue] != nil
    }

    /// 全部活跃令牌（按令牌原始值排序，保证结果确定）。
    public func activeTokens() -> [LifecycleToken] {
        lock.lock()
        defer { lock.unlock() }
        return records.values.map(\.token).sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: - NativeLifecycleAccess

    /// 读取绑定能力的既有权限状态；只读缓存，不弹授权。
    public func permissionStatus() async -> PermissionStatusSnapshot {
        statusAdapter.snapshot(for: boundCapability)
    }

    /// 创建受管监听：描述符能力已获批且当前为 granted 才签发令牌。
    public func subscribe(
        descriptor: LifecycleSubscriptionDescriptor
    ) async throws -> LifecycleToken {
        try ensureOperational()
        guard approvedCapabilities.contains(descriptor.capabilityID) else {
            throw PluginError.permissionDenied(
                "能力未声明或未获批：\(descriptor.capabilityID.rawValue)"
            )
        }
        try ensureGranted(descriptor.capabilityID)

        let token = mintToken()
        let tracked: ScopeTrackedToken
        do {
            tracked = try ScopeTrackedToken(listener: token)
        } catch {
            throw PluginError.invalidState("监听令牌无法登记到作用域")
        }
        try await trackInScope(tracked)
        try commitListener(token, capabilityID: descriptor.capabilityID)
        return token
    }

    /// 注册动态热键：能力已获批且 granted、组合未被占用才签发令牌。
    public func registerHotkey(
        binding: DynamicHotkeyBinding
    ) async throws -> LifecycleToken {
        try ensureOperational()
        try ensureGranted(boundCapability)

        let key = HotkeyKey(keyCode: binding.keyCode, modifiers: binding.modifiers)
        try reserveHotkey(key, keyCode: binding.keyCode)

        let handle: String
        do {
            handle = try hotkeyBackend.registerHotkey(binding)
        } catch {
            releaseHotkeyReservation(key)
            throw Self.wrapBackendError(error)
        }

        let token = mintToken()
        let tracked: ScopeTrackedToken
        do {
            tracked = try ScopeTrackedToken(hotkey: token)
        } catch {
            hotkeyBackend.unregisterHotkey(handle: handle)
            releaseHotkeyReservation(key)
            throw PluginError.invalidState("热键令牌无法登记到作用域")
        }

        do {
            try await trackInScope(tracked)
        } catch {
            hotkeyBackend.unregisterHotkey(handle: handle)
            releaseHotkeyReservation(key)
            throw error
        }

        try commitHotkey(token, key: key, backendHandle: handle)
        return token
    }

    // MARK: - 失效

    /// 宿主在作用域回收时调用：清空活跃令牌并注销已登记热键。
    /// 失效后 `subscribe` / `registerHotkey` 一律拒绝，需重新装配。
    /// 返回本次失效的活跃令牌数量。
    @discardableResult
    public func invalidateAll() -> Int {
        lock.lock()
        let invalidatedRecords = Array(records.values)
        records.removeAll()
        occupiedHotkeys.removeAll()
        invalidated = true
        lock.unlock()

        for record in invalidatedRecords {
            if case .hotkey(_, let handle) = record.kind {
                hotkeyBackend.unregisterHotkey(handle: handle)
            }
        }
        return invalidatedRecords.count
    }

    // MARK: - 内部实现

    /// 提交监听令牌；作用域登记完成后若已失效则拒绝记账。
    private func commitListener(
        _ token: LifecycleToken, capabilityID: CapabilityID
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else {
            throw PluginError.invalidState("生命周期访问已失效，需重新装配适配器")
        }
        records[token.rawValue] = TokenRecord(
            token: token, kind: .listener(capabilityID: capabilityID)
        )
    }

    /// 占用热键组合；已失效或组合冲突时拒绝。
    private func reserveHotkey(_ key: HotkeyKey, keyCode: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else {
            throw PluginError.invalidState("生命周期访问已失效，需重新装配适配器")
        }
        guard !occupiedHotkeys.contains(key) else {
            throw PluginError(
                kind: .invalidState,
                message: "热键组合已被占用（keyCode \(keyCode)）",
                outcome: .none,
                retry: .afterUserAction
            )
        }
        occupiedHotkeys.insert(key)
    }

    /// 释放未提交的热键组合占用。
    private func releaseHotkeyReservation(_ key: HotkeyKey) {
        lock.lock()
        occupiedHotkeys.remove(key)
        lock.unlock()
    }

    /// 提交热键令牌；若登记期间适配器失效，则注销后端登记并拒绝记账。
    private func commitHotkey(
        _ token: LifecycleToken, key: HotkeyKey, backendHandle: String
    ) throws {
        lock.lock()
        guard !invalidated else {
            lock.unlock()
            hotkeyBackend.unregisterHotkey(handle: backendHandle)
            lock.lock()
            occupiedHotkeys.remove(key)
            lock.unlock()
            throw PluginError.invalidState("生命周期访问已失效，需重新装配适配器")
        }
        records[token.rawValue] = TokenRecord(
            token: token, kind: .hotkey(key: key, backendHandle: backendHandle)
        )
        lock.unlock()
    }

    /// 绑定能力撤回或离开 granted 时，全部活跃令牌失效；
    /// 其他已获批能力撤回时，只失效其对应监听令牌。
    private func handleStatusChange(_ snapshot: PermissionStatusSnapshot) {
        guard snapshot.status != .granted else { return }
        if snapshot.capabilityID == boundCapability {
            invalidateAll()
            return
        }
        invalidateListeners(for: snapshot.capabilityID)
    }

    /// 只失效指定能力的监听令牌，适配器对绑定能力仍可继续工作。
    private func invalidateListeners(for capabilityID: CapabilityID) {
        lock.lock()
        let expired = records.values.filter { record in
            if case .listener(let recordCapability) = record.kind {
                return recordCapability == capabilityID
            }
            return false
        }
        for record in expired {
            records.removeValue(forKey: record.token.rawValue)
        }
        lock.unlock()
    }

    /// 适配器已失效时拒绝一切新增工作。
    private func ensureOperational() throws {
        lock.lock()
        let dead = invalidated
        lock.unlock()
        if dead {
            throw PluginError.invalidState("生命周期访问已失效，需重新装配适配器")
        }
    }

    /// 能力必须同时满足「已声明且已获批」与「当前 granted」。
    private func ensureGranted(_ capabilityID: CapabilityID) throws {
        guard approvedCapabilities.contains(capabilityID) else {
            throw PluginError.permissionDenied(
                "能力未声明或未获批：\(capabilityID.rawValue)"
            )
        }
        let snapshot = statusAdapter.snapshot(for: capabilityID)
        guard snapshot.status == .granted else {
            throw PluginError.permissionDenied(
                "能力当前权限状态为 \(snapshot.status.rawValue)：\(capabilityID.rawValue)"
            )
        }
    }

    /// 作用域登记：透传其 `PluginError`（关闭时为 invalidState）。
    private func trackInScope(_ token: ScopeTrackedToken) async throws {
        do {
            try await scope.track(token: token)
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.invalidState("作用域登记失败")
        }
    }

    /// 签发唯一生命周期令牌；已用原始值永不复用。
    private func mintToken() -> LifecycleToken {
        lock.lock()
        defer { lock.unlock() }
        while true {
            let raw = "life-" + UUID().uuidString.lowercased()
            guard issuedTokenIDs.insert(raw).inserted else { continue }
            if let token = try? LifecycleToken(raw) { return token }
        }
    }

    /// 后端错误只暴露结构化 `PluginError`，不透传任意错误类型。
    private static func wrapBackendError(_ error: Error) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable("热键注册后端不可用")
    }
}
