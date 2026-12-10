//
// HotkeyRegistry.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 全局热键注册表（T27-02，docs/plugin-sdk-protocol.md 第 4 节、
// docs/plugin-implementation-tasks.md 第 4.1 节）：
// - 跨插件共享「键码 + 修饰键」组合的冲突裁决与登记生命周期；
// - 动态登记经 T27-01 的 HotkeyRegistrationBackend 缝隙触达系统后端；
//   冲突（同所有者重复登记、其他所有者占用）在触达后端前以结构化
//   PluginError 拒绝，不产生后端副作用；
// - 休眠（静态）绑定只维护休眠表、不触达后端；插件激活时由
//   activateDormant 转为动态登记，转登记冲突或后端失败时休眠表不变，
//   成功后休眠项移除，同一组合的休眠所有者唯一（静态激活可确定解析）；
// - 休眠表与动态登记表相互独立：组合可同时存在休眠项与他人的动态
//   登记，最终占用以动态登记裁决，转登记成功即消费休眠项；
// - 并发安全：全部状态由互斥锁保护；后端调用一律在锁外执行，挂起
//   调用不持有锁；登记先预留组合，失败或被回收后不残留占用；
// - 本文件仅依赖 PluginSDK 与 Foundation，不导入 AppKit、不弹授权。
//

import Foundation
import PluginSDK

// 记录类型（组合、句柄、登记与休眠记录）见 HotkeyRegistryTypes.swift。

// MARK: - 全局注册表

/// 全局热键注册表：宿主持有的单一共享实例，裁决全部插件的热键占用。
///
/// 线程安全：内部状态由互斥锁保护，可从任意并发域调用；登记期间的
/// 系统后端调用在锁外执行，组合预留使并发抢同一组合仅一路成功。后端
/// 失败或登记被并发回收时不残留占用，组合可立即重试登记。
public final class HotkeyRegistry: @unchecked Sendable {
    /// 在途登记预留：后端调用期间组合已被占用，并发重复登记拒绝。
    private struct PendingReservation {
        let id: UUID
        let owner: PluginID
        let binding: DynamicHotkeyBinding
    }

    private let backend: any HotkeyRegistrationBackend

    private let lock = NSLock()
    private var pendingByCombination: [HotkeyCombination: PendingReservation] = [:]
    private var committedByCombination: [HotkeyCombination: HotkeyRegistration] = [:]
    private var committedByHandle: [HotkeyRegistrationHandle: HotkeyRegistration] = [:]
    private var dormantByCombination: [HotkeyCombination: DormantHotkeyRecord] = [:]
    private var issuedHandleIDs: Set<String> = []

    /// 公开构造：注入系统热键后端缝隙（T27-01）。
    public init(backend: any HotkeyRegistrationBackend) {
        self.backend = backend
    }

    /// 公开构造：默认空后端（不做真实系统注册；宿主生产装配应注入真实后端）。
    public init() {
        self.backend = NoopHotkeyRegistrationBackend()
    }

    // MARK: - 动态登记

    /// 登记动态热键：组合被其他所有者占用或同所有者已登记相同组合时
    /// 抛结构化冲突错误且不触达后端；后端失败抛结构化错误且不残留占用。
    /// 成功返回不透明登记句柄，记录含所有者、绑定与后端句柄。
    public func registerHotkey(
        owner: PluginID, binding: DynamicHotkeyBinding
    ) async throws -> HotkeyRegistrationHandle {
        try await performRegistration(
            owner: owner, binding: binding, dormantCombination: nil
        )
    }

    /// 注销指定句柄的动态登记：后端精确注销一次；重复注销或未知句柄
    /// 返回 false 且无副作用。
    @discardableResult
    public func unregister(handle: HotkeyRegistrationHandle) -> Bool {
        lock.lock()
        guard let record = committedByHandle.removeValue(forKey: handle) else {
            lock.unlock()
            return false
        }
        committedByCombination.removeValue(forKey: record.combination)
        lock.unlock()
        backend.unregisterHotkey(handle: record.backendHandle)
        return true
    }

    /// 按所有者批量释放全部已提交动态登记：逐个精确注销后端登记，
    /// 并取消该所有者的在途预留（在途登记随后以失效错误收敛）。
    /// 返回本次释放的登记数量；重复调用返回 0 且不重复注销。
    /// 休眠表不受影响，其清理走 removeAllDormant(for:)。
    @discardableResult
    public func releaseAll(for owner: PluginID) -> Int {
        lock.lock()
        let released = committedByHandle.values.filter { $0.owner == owner }
        for record in released {
            committedByHandle.removeValue(forKey: record.handle)
            committedByCombination.removeValue(forKey: record.combination)
        }
        let pendingCombinations = pendingByCombination
            .filter { $0.value.owner == owner }
            .map(\.key)
        for combination in pendingCombinations {
            pendingByCombination.removeValue(forKey: combination)
        }
        lock.unlock()

        for record in released {
            backend.unregisterHotkey(handle: record.backendHandle)
        }
        return released.count
    }

    // MARK: - 休眠（静态）绑定

    /// 登记休眠绑定：只写入休眠表，不触达系统后端。同一组合的休眠
    /// 所有者唯一：组合已被休眠占用（含同所有者重复登记）时抛结构化
    /// 冲突错误；与现行动态登记的冲突不在此裁决，由转登记时裁决。
    public func registerDormant(owner: PluginID, binding: DynamicHotkeyBinding) throws {
        let combination = HotkeyCombination(binding: binding)
        lock.lock()
        defer { lock.unlock() }
        if let existing = dormantByCombination[combination] {
            let sameOwner = existing.owner == owner
            throw PluginError(
                kind: .invalidState,
                message: sameOwner
                    ? "该插件已登记相同休眠热键组合（keyCode \(combination.keyCode)）"
                    : "热键组合已有休眠所有者（keyCode \(combination.keyCode)）",
                outcome: .none,
                retry: .afterUserAction,
                details: conflictDetails(
                    existingOwner: existing.owner, combination: combination
                )
            )
        }
        dormantByCombination[combination] = DormantHotkeyRecord(
            owner: owner, binding: binding
        )
    }

    /// 激活转登记：将所有者的休眠绑定转为动态登记并返回句柄。组合
    /// 与现行动态登记冲突、休眠绑定不存在或后端失败时抛结构化错误
    /// 且休眠表不变；成功后休眠项移除、动态登记生效。
    public func activateDormant(
        owner: PluginID, combination: HotkeyCombination
    ) async throws -> HotkeyRegistrationHandle {
        let binding = try dormantBinding(owner: owner, combination: combination)
        return try await performRegistration(
            owner: owner, binding: binding, dormantCombination: combination
        )
    }

    /// 移除指定的休眠绑定；所有者不匹配或不存在时返回 false。
    @discardableResult
    public func removeDormant(
        owner: PluginID, combination: HotkeyCombination
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard dormantByCombination[combination]?.owner == owner else { return false }
        dormantByCombination.removeValue(forKey: combination)
        return true
    }

    /// 按所有者批量移除全部休眠绑定；返回移除数量。重复调用返回 0。
    @discardableResult
    public func removeAllDormant(for owner: PluginID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let combinations = dormantByCombination
            .filter { $0.value.owner == owner }
            .map(\.key)
        for combination in combinations {
            dormantByCombination.removeValue(forKey: combination)
        }
        return combinations.count
    }

    // MARK: - 可观测状态

    /// 当前活跃动态登记数量（不含在途预留）。
    public var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return committedByHandle.count
    }

    /// 当前休眠绑定数量。
    public var dormantCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dormantByCombination.count
    }

    /// 指定句柄是否仍为活跃动态登记。
    public func isHandleActive(_ handle: HotkeyRegistrationHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return committedByHandle[handle] != nil
    }

    /// 按句柄查询动态登记记录；不存在时返回 nil。
    public func registration(for handle: HotkeyRegistrationHandle) -> HotkeyRegistration? {
        lock.lock()
        defer { lock.unlock() }
        return committedByHandle[handle]
    }

    /// 按组合查询现行动态登记占用者；仅休眠项或在途预留时返回 nil。
    public func occupant(for combination: HotkeyCombination) -> HotkeyRegistration? {
        lock.lock()
        defer { lock.unlock() }
        return committedByCombination[combination]
    }

    /// 指定组合是否已被占用（存在动态登记或在途预留）而不可登记。
    public func isOccupied(_ combination: HotkeyCombination) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return committedByCombination[combination] != nil
            || pendingByCombination[combination] != nil
    }

    /// 指定所有者的全部动态登记（按句柄原始值排序，保证结果确定）。
    public func registrations(for owner: PluginID) -> [HotkeyRegistration] {
        lock.lock()
        defer { lock.unlock() }
        return committedByHandle.values
            .filter { $0.owner == owner }
            .sorted { $0.handle.rawValue < $1.handle.rawValue }
    }

    /// 全部活跃动态登记（按句柄原始值排序，保证结果确定）。
    public func allRegistrations() -> [HotkeyRegistration] {
        lock.lock()
        defer { lock.unlock() }
        return committedByHandle.values
            .sorted { $0.handle.rawValue < $1.handle.rawValue }
    }

    /// 按组合查询休眠所有者；无休眠项时返回 nil。
    public func dormantOwner(for combination: HotkeyCombination) -> PluginID? {
        lock.lock()
        defer { lock.unlock() }
        return dormantByCombination[combination]?.owner
    }

    /// 按组合查询休眠记录；无休眠项时返回 nil。
    public func dormantRecord(for combination: HotkeyCombination) -> DormantHotkeyRecord? {
        lock.lock()
        defer { lock.unlock() }
        return dormantByCombination[combination]
    }

    /// 全部休眠记录（按键码、修饰键排序，保证结果确定）。
    public func dormantRecords() -> [DormantHotkeyRecord] {
        lock.lock()
        defer { lock.unlock() }
        return dormantByCombination.values.sorted { left, right in
            if left.combination.keyCode != right.combination.keyCode {
                return left.combination.keyCode < right.combination.keyCode
            }
            return left.combination.modifiers.rawValue
                < right.combination.modifiers.rawValue
        }
    }

    // MARK: - 内部实现

    /// 登记主流程：预留组合 → 锁外触达后端 → 提交记账。
    /// 后端失败撤销预留后原样抛结构化错误；预留被并发回收时注销
    /// 后端登记并拒绝记账，休眠项保持不变。
    private func performRegistration(
        owner: PluginID,
        binding: DynamicHotkeyBinding,
        dormantCombination: HotkeyCombination?
    ) async throws -> HotkeyRegistrationHandle {
        let combination = HotkeyCombination(binding: binding)
        let reservationID = try reserve(
            owner: owner, binding: binding, combination: combination
        )

        let backendHandle: String
        do {
            backendHandle = try backend.registerHotkey(binding)
        } catch {
            cancelReservation(reservationID, combination: combination)
            throw Self.wrapBackendError(error)
        }

        guard let handle = commit(
            reservationID: reservationID,
            combination: combination,
            owner: owner,
            binding: binding,
            backendHandle: backendHandle,
            dormantCombination: dormantCombination
        ) else {
            backend.unregisterHotkey(handle: backendHandle)
            throw PluginError.invalidState("热键登记已被回收")
        }
        return handle
    }

    /// 预留组合：已被动态登记或在途预留占用时抛冲突错误（不触达后端）。
    private func reserve(
        owner: PluginID, binding: DynamicHotkeyBinding, combination: HotkeyCombination
    ) throws -> UUID {
        lock.lock()
        defer { lock.unlock() }
        if let existingOwner = occupantOwnerLocked(combination) {
            throw conflictError(
                existingOwner: existingOwner, requester: owner, combination: combination
            )
        }
        let reservationID = UUID()
        pendingByCombination[combination] = PendingReservation(
            id: reservationID, owner: owner, binding: binding
        )
        return reservationID
    }

    /// 撤销未提交预留；预留已被替换时不误删新预留。
    private func cancelReservation(_ reservationID: UUID, combination: HotkeyCombination) {
        lock.lock()
        defer { lock.unlock() }
        if pendingByCombination[combination]?.id == reservationID {
            pendingByCombination.removeValue(forKey: combination)
        }
    }

    /// 提交登记：预留仍有效时签发句柄并记账（转登记时同步消费休眠项）；
    /// 预留失效返回 nil，由调用方在锁外注销后端登记。
    private func commit(
        reservationID: UUID,
        combination: HotkeyCombination,
        owner: PluginID,
        binding: DynamicHotkeyBinding,
        backendHandle: String,
        dormantCombination: HotkeyCombination?
    ) -> HotkeyRegistrationHandle? {
        lock.lock()
        defer { lock.unlock() }
        guard pendingByCombination[combination]?.id == reservationID else { return nil }
        pendingByCombination.removeValue(forKey: combination)

        let handle = mintHandleLocked()
        let record = HotkeyRegistration(
            handle: handle, owner: owner, binding: binding, backendHandle: backendHandle
        )
        committedByCombination[combination] = record
        committedByHandle[handle] = record

        if let dormantCombination,
            dormantByCombination[dormantCombination]?.owner == owner {
            dormantByCombination.removeValue(forKey: dormantCombination)
        }
        return handle
    }

    /// 读取所有者的休眠绑定；不存在或所有者不匹配时拒绝转登记。
    private func dormantBinding(
        owner: PluginID, combination: HotkeyCombination
    ) throws -> DynamicHotkeyBinding {
        lock.lock()
        defer { lock.unlock() }
        guard let record = dormantByCombination[combination],
            record.owner == owner else {
            throw PluginError.invalidState(
                "休眠绑定不存在或所有者不匹配（keyCode \(combination.keyCode)）"
            )
        }
        return record.binding
    }

    /// 持锁调用：组合现行占用者（已提交登记优先于在途预留）。
    private func occupantOwnerLocked(_ combination: HotkeyCombination) -> PluginID? {
        if let committed = committedByCombination[combination] {
            return committed.owner
        }
        return pendingByCombination[combination]?.owner
    }

    /// 冲突错误：区分同所有者重复登记与其他所有者占用，均携带
    /// 冲突所有者细节；重试须待占用释放（afterUserAction）。
    private func conflictError(
        existingOwner: PluginID, requester: PluginID, combination: HotkeyCombination
    ) -> PluginError {
        let sameOwner = existingOwner == requester
        return PluginError(
            kind: .invalidState,
            message: sameOwner
                ? "该插件已登记相同热键组合（keyCode \(combination.keyCode)）"
                : "热键组合已被其他插件占用（keyCode \(combination.keyCode)）",
            outcome: .none,
            retry: .afterUserAction,
            details: conflictDetails(
                existingOwner: existingOwner, combination: combination
            )
        )
    }

    /// 冲突细节：现行所有者与组合键值（键值以字符串承载避免整数范围问题）。
    private func conflictDetails(
        existingOwner: PluginID, combination: HotkeyCombination
    ) -> JSONValue {
        .object([
            "conflictingOwner": .string(existingOwner.rawValue),
            "keyCode": .string("\(combination.keyCode)"),
            "modifiers": .string("\(combination.modifiers.rawValue)")
        ])
    }

    /// 签发唯一登记句柄；已用原始值永不复用。调用方须持锁。
    private func mintHandleLocked() -> HotkeyRegistrationHandle {
        while true {
            let raw = "hotkey-reg-" + UUID().uuidString.lowercased()
            guard issuedHandleIDs.insert(raw).inserted else { continue }
            if let handle = try? HotkeyRegistrationHandle(rawValue: raw) {
                return handle
            }
        }
    }

    /// 后端错误只暴露结构化 `PluginError`，不透传任意错误类型。
    private static func wrapBackendError(_ error: Error) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable("热键注册后端不可用")
    }
}
