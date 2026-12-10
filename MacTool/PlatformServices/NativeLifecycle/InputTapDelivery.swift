//
// InputTapDelivery.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 输入 Tap 与事件投递服务（T27-03，docs/plugin-sdk-protocol.md 第 4 节、
// docs/plugin-implementation-tasks.md 第 4.1 节）：
// - 长期输入监听属于插件生命周期，不使用无限期业务操作表示；
// - 真实系统事件 Tap 接入留待后续，本文件只定义可注入的事件源缝隙，
//   不调用任何真实事件 Tap 接口、不触发任何系统授权弹窗；
// - 订阅门禁与 T27-01 适配器同等：描述符能力必须已获批且当前权限为
//   granted，否则以 permissionDenied 结构化拒绝，且事件源不启动；
// - 首个订阅启动事件源、最后一个订阅释放时停止事件源，整体失效时
//   invalidateAll() 兜底停止；停止后迟到事件不再投递；
// - 防反馈循环：本插件自发注入的合成事件绝不投递，只计数过滤；
//   真实事件按到达顺序串行投递，订阅者回调抛错只结构化记录，不影响
//   其他订阅者、不终止事件源。
//

import Foundation
import PluginSDK

// MARK: - 输入事件值类型

/// 输入事件种类（不含任何文本输入内容）。
public enum InputTapEventKind: String, CaseIterable, Sendable, Hashable {
    /// 按键按下。
    case keyDown
    /// 按键释放。
    case keyUp
    /// 鼠标按键按下。
    case mouseDown
    /// 鼠标按键释放。
    case mouseUp
    /// 鼠标移动。
    case mouseMoved
    /// 滚动事件。
    case scrollWheel
}

/// 输入 Tap 事件：种类、可选键码与修饰键、注入时钟的时间戳与合成标记。
///
/// 事件不携带文本正文或输入内容；时间戳由事件源按单调毫秒时钟约定
/// 在捕获时刻写入（与 DiagnosticsClock 的毫秒约定一致），投递服务
/// 只透传、不改写。`isSynthetic` 为 true 表示本插件自发注入的事件，
/// 投递层将无条件过滤，绝不投递给任何订阅者。
public struct InputTapEvent: Sendable, Hashable {
    /// 事件种类。
    public let kind: InputTapEventKind
    /// 虚拟键码；非按键事件为 nil。
    public let keyCode: Int64?
    /// 修饰键集合。
    public let modifiers: HotkeyModifiers
    /// 注入时钟时间戳（单调毫秒）。
    public let timestampMilliseconds: Int64
    /// 是否为本插件自发注入的合成事件。
    public let isSynthetic: Bool

    /// 公开构造。
    public init(
        kind: InputTapEventKind,
        keyCode: Int64? = nil,
        modifiers: HotkeyModifiers = [],
        timestampMilliseconds: Int64,
        isSynthetic: Bool = false
    ) {
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.timestampMilliseconds = timestampMilliseconds
        self.isSynthetic = isSynthetic
    }
}

// MARK: - 事件源后端缝隙

/// 输入事件源后端：开始/停止监听并注册事件回调。
///
/// 真实系统事件 Tap 的接入留待后续任务；本波次由假实现承载测试。
/// `startListening` 注册的回调在事件到达时被调用；实现应保证回调
/// 串行到达（投递服务亦按到达序串行分发至订阅者）。
/// 启动失败抛错时不得进入监听状态。
public protocol InputTapEventSourceBackend: Sendable {
    /// 开始监听并注册事件回调；启动失败抛结构化错误。
    func startListening(handler: @escaping @Sendable (InputTapEvent) -> Void) throws

    /// 停止监听；重复停止无副作用。
    func stopListening()
}

/// 默认空后端：不做真实系统监听，仅登记回调并报告监听状态。
/// 在真实事件 Tap 后端接入前用于隔离真实系统行为。
public final class NoopInputTapEventSourceBackend: InputTapEventSourceBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (InputTapEvent) -> Void)?
    private var listening = false

    /// 公开构造。
    public init() {}

    /// 是否处于监听状态（诊断用）。
    public var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return listening
    }

    public func startListening(handler: @escaping @Sendable (InputTapEvent) -> Void) throws {
        lock.lock()
        self.handler = handler
        listening = true
        lock.unlock()
    }

    public func stopListening() {
        lock.lock()
        listening = false
        handler = nil
        lock.unlock()
    }
}

// MARK: - 诊断记录与统计

/// 订阅者回调错误的结构化记录：只含令牌、事件元数据与错误类别，
/// 错误摘要经脱敏截断，绝不包含输入正文。
public struct InputTapSubscriberErrorRecord: Sendable, Hashable {
    /// 出错的订阅令牌。
    public let token: LifecycleToken
    /// 事件种类。
    public let eventKind: InputTapEventKind
    /// 事件时间戳（单调毫秒，来自事件本身）。
    public let eventTimestampMilliseconds: Int64
    /// 错误类别：平台错误为 kind 原始值，应用错误为 application:code，
    /// 非结构化错误为 nonPluginError。
    public let errorKind: String
    /// 经脱敏截断的错误摘要（不含堆栈与正文）。
    public let summary: String
    /// 记录时刻（注入时钟的单调毫秒）。
    public let recordedAtMilliseconds: Int64

    /// 公开构造。
    public init(
        token: LifecycleToken,
        eventKind: InputTapEventKind,
        eventTimestampMilliseconds: Int64,
        errorKind: String,
        summary: String,
        recordedAtMilliseconds: Int64
    ) {
        self.token = token
        self.eventKind = eventKind
        self.eventTimestampMilliseconds = eventTimestampMilliseconds
        self.errorKind = errorKind
        self.summary = summary
        self.recordedAtMilliseconds = recordedAtMilliseconds
    }
}

/// 投递计数快照：投递数以事件计（一条真实事件分发一次计 1，
/// 不按订阅者人数重复计数），过滤合成数与停止后丢弃数独立计数。
public struct InputTapDeliveryStats: Sendable, Hashable {
    /// 已分发的真实事件数（按事件计）。
    public let deliveredEventCount: Int64
    /// 已过滤的合成事件数（从未投递）。
    public let filteredSyntheticCount: Int64
    /// 服务停止/失效后迟到并被丢弃的事件数。
    public let droppedAfterStopCount: Int64
    /// 订阅者回调抛错的累计次数（保留记录另见 subscriberErrorRecords）。
    public let subscriberErrorCount: Int64
    /// 当前活跃订阅数。
    public let activeSubscriptionCount: Int
    /// 事件源是否处于监听状态。
    public let isRunning: Bool
    /// 服务是否已整体失效（invalidateAll 后为 true，不可复活）。
    public let isInvalidated: Bool

    /// 公开构造。
    public init(
        deliveredEventCount: Int64,
        filteredSyntheticCount: Int64,
        droppedAfterStopCount: Int64,
        subscriberErrorCount: Int64,
        activeSubscriptionCount: Int,
        isRunning: Bool,
        isInvalidated: Bool
    ) {
        self.deliveredEventCount = deliveredEventCount
        self.filteredSyntheticCount = filteredSyntheticCount
        self.droppedAfterStopCount = droppedAfterStopCount
        self.subscriberErrorCount = subscriberErrorCount
        self.activeSubscriptionCount = activeSubscriptionCount
        self.isRunning = isRunning
        self.isInvalidated = isInvalidated
    }
}

// MARK: - 投递服务

/// 输入 Tap 事件投递服务：以订阅令牌管理监听生命周期，并把真实
/// 输入事件按到达顺序串行投递给订阅者回调。
///
/// 令牌沿革：令牌由 T27-01 适配器在 subscribe 时签发，本服务不签发
/// 令牌，只按令牌登记与回收职责记账——同一令牌只能订阅一次，释放
/// 或失效后的令牌永久退役、拒绝再次订阅，必须使用新签发的令牌。
///
/// 锁序：lifecycleLock（启动/停止事件源的过渡串行化）→ lock
/// （状态记账）→ 回调在两把锁之外、dispatchLock 之内执行。
/// 回调不得同步回推事件（真实事件源天然串行回调，不会发生回推）。
/// 线程安全：可从任意并发域调用订阅、释放与统计查询。
public final class InputTapDeliveryService: @unchecked Sendable {
    /// 宿主注入的「已声明且已获批」能力集合（只读，不修改适配器状态）。
    public let approvedCapabilities: Set<CapabilityID>

    /// 保留的订阅者错误记录上限（超出丢弃最旧记录，计数不受影响）。
    public static let maximumRetainedErrorRecords = 64

    private struct Subscriber {
        let token: LifecycleToken
        let capabilityID: CapabilityID
        let handler: @Sendable (InputTapEvent) throws -> Void
    }

    private let backend: any InputTapEventSourceBackend
    private let statusAdapter: SystemPermissionStateAdapter
    private let clock: any DiagnosticsClock

    private let lock = NSLock()
    private let lifecycleLock = NSLock()
    private let dispatchLock = NSLock()
    private var subscribers: [Subscriber] = []
    private var retiredTokenIDs: Set<String> = []
    private var invalidated = false
    private var isBackendRunning = false
    private var deliveredEvents: Int64 = 0
    private var filteredSyntheticEvents: Int64 = 0
    private var droppedEvents: Int64 = 0
    private var subscriberErrorTotal: Int64 = 0
    private var errorRecords: [InputTapSubscriberErrorRecord] = []
    private var statusObservation: PermissionStatusObservation?

    /// 公开构造：装配事件源后端、只读权限状态适配器与获批能力集合；
    /// 时钟默认系统单调时钟，测试注入虚拟时钟适配器。
    /// 构造后订阅权限状态变化：某能力离开 granted 时，其订阅被逐个
    /// 失效并退役对应令牌；全部订阅消失时停止事件源（服务本身不因
    /// 单能力撤回而整体失效）。
    public init(
        backend: any InputTapEventSourceBackend,
        statusAdapter: SystemPermissionStateAdapter,
        approvedCapabilities: Set<CapabilityID>,
        clock: any DiagnosticsClock = SystemDiagnosticsClock()
    ) {
        self.backend = backend
        self.statusAdapter = statusAdapter
        self.approvedCapabilities = approvedCapabilities
        self.clock = clock
        self.statusObservation = statusAdapter.addObserver { [weak self] snapshot in
            self?.handleStatusChange(snapshot)
        }
    }

    deinit {
        statusObservation?.cancel()
        lock.lock()
        let wasRunning = isBackendRunning
        isBackendRunning = false
        lock.unlock()
        if wasRunning {
            backend.stopListening()
        }
    }

    // MARK: - 可观测状态

    /// 服务是否已整体失效（`invalidateAll()` 后为 true）。
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    /// 当前活跃订阅数。
    public var activeSubscriptionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribers.count
    }

    /// 指定令牌是否仍在订阅。
    public func isTokenActive(_ token: LifecycleToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return subscribers.contains { $0.token == token }
    }

    /// 计数快照。
    public func stats() -> InputTapDeliveryStats {
        lock.lock()
        defer { lock.unlock() }
        return InputTapDeliveryStats(
            deliveredEventCount: deliveredEvents,
            filteredSyntheticCount: filteredSyntheticEvents,
            droppedAfterStopCount: droppedEvents,
            subscriberErrorCount: subscriberErrorTotal,
            activeSubscriptionCount: subscribers.count,
            isRunning: isBackendRunning,
            isInvalidated: invalidated
        )
    }

    /// 订阅者回调错误记录（最旧在前，上限见 maximumRetainedErrorRecords）。
    public func subscriberErrorRecords() -> [InputTapSubscriberErrorRecord] {
        lock.lock()
        defer { lock.unlock() }
        return errorRecords
    }

    // MARK: - 订阅管理

    /// 登记输入 Tap 订阅：描述符种类必须为 inputTap、能力已获批且
    /// 当前 granted（与 T27-01 同等门禁），令牌未被订阅或退役过，
    /// 且服务未整体失效，否则结构化拒绝。
    /// 首个活跃订阅启动事件源（仅启动一次）；启动失败不登记订阅，
    /// 令牌不退役，可修正后端后以同令牌重试。
    ///
    /// - Parameters:
    ///   - descriptor: 订阅描述符（含对应能力与用途）。
    ///   - token: T27-01 适配器已签发的生命周期令牌。
    ///   - handler: 事件回调；须快速返回，长工作由调用方自行纳入
    ///     其运行作用域，抛错只记录不影响其他订阅者。
    public func subscribe(
        descriptor: LifecycleSubscriptionDescriptor,
        token: LifecycleToken,
        handler: @escaping @Sendable (InputTapEvent) throws -> Void
    ) throws {
        // 与 T27-01 适配器同序：已整体失效时一律先以 invalidState 拒绝。
        lock.lock()
        let alreadyInvalidated = invalidated
        lock.unlock()
        if alreadyInvalidated {
            throw PluginError.invalidState("输入 Tap 投递服务已失效，需重新装配")
        }
        guard descriptor.kind == .inputTap else {
            throw PluginError.invalidState("输入 Tap 订阅描述符种类必须为 inputTap")
        }
        guard approvedCapabilities.contains(descriptor.capabilityID) else {
            throw PluginError.permissionDenied(
                "能力未声明或未获批：\(descriptor.capabilityID.rawValue)"
            )
        }
        let snapshot = statusAdapter.snapshot(for: descriptor.capabilityID)
        guard snapshot.status == .granted else {
            throw PluginError.permissionDenied(
                "能力当前权限状态为 \(snapshot.status.rawValue)：\(descriptor.capabilityID.rawValue)"
            )
        }

        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lock.lock()
        if invalidated {
            lock.unlock()
            throw PluginError.invalidState("输入 Tap 投递服务已失效，需重新装配")
        }
        if subscribers.contains(where: { $0.token == token }) {
            lock.unlock()
            throw PluginError.invalidState("该令牌已订阅输入 Tap，不可重复订阅")
        }
        if retiredTokenIDs.contains(token.rawValue) {
            lock.unlock()
            throw PluginError.invalidState("该令牌已释放或失效，不可复用")
        }
        let needsStart = subscribers.isEmpty && !isBackendRunning
        lock.unlock()

        var started = false
        if needsStart {
            do {
                try backend.startListening { [weak self] event in
                    self?.handle(event)
                }
                started = true
            } catch {
                throw Self.wrapBackendError(error)
            }
            lock.lock()
            isBackendRunning = true
            lock.unlock()
        }

        lock.lock()
        let registrationInvalid = invalidated
            || subscribers.contains(where: { $0.token == token })
            || retiredTokenIDs.contains(token.rawValue)
        if registrationInvalid {
            // 本次启动而登记失败时须配平停止，事件源不留孤儿监听。
            let shouldStop = started && subscribers.isEmpty
            if shouldStop {
                isBackendRunning = false
            }
            lock.unlock()
            if shouldStop {
                backend.stopListening()
            }
            throw PluginError.invalidState("输入 Tap 订阅登记失败，令牌状态已变更")
        }
        subscribers.append(
            Subscriber(token: token, capabilityID: descriptor.capabilityID, handler: handler)
        )
        lock.unlock()
    }

    /// 释放指定令牌的订阅：令牌退役不可复用；最后一个订阅释放时
    /// 停止事件源。令牌不在订阅中时返回 false、无副作用。
    @discardableResult
    public func unsubscribe(token: LifecycleToken) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lock.lock()
        guard let index = subscribers.firstIndex(where: { $0.token == token }) else {
            lock.unlock()
            return false
        }
        subscribers.remove(at: index)
        retiredTokenIDs.insert(token.rawValue)
        let shouldStop = subscribers.isEmpty && isBackendRunning
        if shouldStop {
            isBackendRunning = false
        }
        lock.unlock()

        if shouldStop {
            backend.stopListening()
        }
        return true
    }

    /// 整体失效兜底：清空全部订阅（令牌退役）、停止事件源并拒绝
    /// 后续一切订阅；幂等，重复调用返回 0 且不重复停止事件源。
    /// 返回本次失效的订阅数。
    @discardableResult
    public func invalidateAll() -> Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lock.lock()
        if invalidated {
            lock.unlock()
            return 0
        }
        invalidated = true
        let removed = subscribers
        subscribers.removeAll()
        for record in removed {
            retiredTokenIDs.insert(record.token.rawValue)
        }
        let shouldStop = isBackendRunning
        isBackendRunning = false
        lock.unlock()

        if shouldStop {
            backend.stopListening()
        }
        return removed.count
    }

    // MARK: - 事件分发

    /// 事件到达入口（事件源回调）：停止/失效后迟到事件直接丢弃计数；
    /// 合成事件只计过滤、绝不投递；真实事件按订阅序串行投递，
    /// 单个订阅者抛错只结构化记录并继续分发其余订阅者。
    private func handle(_ event: InputTapEvent) {
        dispatchLock.lock()
        defer { dispatchLock.unlock() }

        lock.lock()
        if invalidated || !isBackendRunning {
            droppedEvents += 1
            lock.unlock()
            return
        }
        if event.isSynthetic {
            filteredSyntheticEvents += 1
            lock.unlock()
            return
        }
        let targets = subscribers
        if targets.isEmpty {
            // 事件源已启动但首个订阅尚未登记的瞬时窗口：按迟到丢弃。
            droppedEvents += 1
            lock.unlock()
            return
        }
        deliveredEvents += 1
        lock.unlock()

        for target in targets {
            do {
                try target.handler(event)
            } catch {
                recordError(token: target.token, event: event, error: error)
            }
        }
    }

    /// 记录订阅者回调错误：摘要脱敏截断，记录数有界，计数不设上限。
    private func recordError(
        token: LifecycleToken, event: InputTapEvent, error: Error
    ) {
        let errorKind: String
        let summary: String
        if let pluginError = error as? PluginError {
            errorKind = pluginError.kind?.rawValue ?? "application:\(pluginError.code)"
            summary = DiagnosticsRedactor.redactSummary(
                pluginError.message, maximumLength: 128
            )
        } else {
            errorKind = "nonPluginError"
            summary = DiagnosticsRedactor.redactSummary(
                String(describing: error), maximumLength: 128
            )
        }
        let record = InputTapSubscriberErrorRecord(
            token: token,
            eventKind: event.kind,
            eventTimestampMilliseconds: event.timestampMilliseconds,
            errorKind: errorKind,
            summary: summary,
            recordedAtMilliseconds: clock.nowMilliseconds()
        )

        lock.lock()
        subscriberErrorTotal += 1
        errorRecords.append(record)
        let excess = errorRecords.count - Self.maximumRetainedErrorRecords
        if excess > 0 {
            errorRecords.removeFirst(excess)
        }
        lock.unlock()
    }

    // MARK: - 内部实现

    /// 权限状态变化：能力离开 granted 时退役其全部订阅，订阅归零
    /// 时停止事件源；其他能力的订阅不受影响。
    private func handleStatusChange(_ snapshot: PermissionStatusSnapshot) {
        guard snapshot.status != .granted else { return }

        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lock.lock()
        let removed = subscribers.filter { $0.capabilityID == snapshot.capabilityID }
        guard !removed.isEmpty else {
            lock.unlock()
            return
        }
        subscribers.removeAll { $0.capabilityID == snapshot.capabilityID }
        for record in removed {
            retiredTokenIDs.insert(record.token.rawValue)
        }
        let shouldStop = subscribers.isEmpty && isBackendRunning
        if shouldStop {
            isBackendRunning = false
        }
        lock.unlock()

        if shouldStop {
            backend.stopListening()
        }
    }

    /// 后端错误只暴露结构化 PluginError，不透传任意错误类型。
    private static func wrapBackendError(_ error: Error) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable("输入事件源启动失败")
    }
}
