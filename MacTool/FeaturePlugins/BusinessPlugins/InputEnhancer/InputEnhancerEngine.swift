//
// InputEnhancerEngine.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/InputEnhancer
//
// 输入增强规则引擎（T45，docs/plugin-implementation-tasks.md T45）：
// - 纯逻辑处理面：输入事件 → 首命中规则 → 动作输出列表；无命中与
//   未激活 / 降级态一律原样直通恰一等值输出；合成事件绝不匹配规则
//   （防反馈循环），只计过滤；输出事件全部标记合成；
// - 启停与权限降级：激活须经注入权限缝隙确认 input.observe 为
//   granted（宿主装配层映射 T27-01 状态面），非 granted 结构化拒绝
//   且不订阅事件；停用幂等（订阅归零、迟到投递事件不产出动作）；
//   权限中途撤回经变化回调缝隙自动降级直通并记录诊断类别，恢复
//   授权不自动续跑，须重新激活；
// - 事件订阅经注入投递缝隙（形态对齐 T27-03 服务面，宿主装配层
//   桥接），本波次不拉真实事件 Tap；输出经注入出口回调交付；
// - 本文件仅导入 Foundation 与 PluginSDK，不导入 PlatformServices。//

import Foundation
import PluginSDK

// MARK: - 缝隙协议

/// 权限查询与变化观察缝隙：宿主装配层映射 T27-01 权限状态面。
/// 查询只读既有状态快照，绝不触发授权弹窗；变化回调在状态变更时
/// 同步通知（模拟权限撤回 / 授予）。
public protocol InputEnhancerPermissionSeam: Sendable {
    /// 查询 `input.observe` 当前权限状态。
    func inputObserveStatus() async -> LifecyclePermissionStatus

    /// 登记权限变化回调；多次登记以最后一次为准。
    func setPermissionChangeHandler(
        _ handler: @escaping @Sendable (LifecyclePermissionStatus) -> Void
    )
}

/// 事件投递缝隙：形态对齐 T27-03 投递服务面（订阅 / 退订），
/// 由宿主装配层桥接真实 InputTapDeliveryService；本插件不直接
/// 持有、不启动真实事件 Tap。
public protocol InputEnhancerEventDelivering: Sendable {
    /// 订阅事件投递；启动失败抛结构化错误。
    func subscribe(
        handler: @escaping @Sendable (InputEnhancerEvent) -> Void
    ) throws

    /// 退订；重复退订无副作用。
    func unsubscribe()
}

/// 时钟缝隙：单调毫秒时钟（测试注入虚拟时钟适配器）。
public protocol InputEnhancerClock: Sendable {
    /// 当前单调毫秒时刻。
    func nowMilliseconds() -> Int64
}

// MARK: - 引擎

/// 输入增强规则引擎：线程安全，所有状态经内部锁保护。
///
/// 语义要点：
/// - `process(_:)` 为纯处理面（同步）：合成事件过滤计数后直通；
///   非激活态（未激活 / 已停用 / 权限降级）原样直通；激活态按规则
///   数组序首命中胜出，命中产出动作输出（全部标记合成，经时钟盖戳），
///   抑制动作产出空列表；
/// - 投递通路 `handleDelivered` 与处理面分工：仅激活态下把处理结果
///   交付输出出口；停用 / 降级后迟到到达的投递事件直接丢弃计数，
///   不经出口产出（对齐 T27-03 停止后迟到不投递口径）；
/// - 启停：`activate()` 异步先查权限再订阅；`stop()` 同步幂等。
public final class InputEnhancerEngine: @unchecked Sendable {
    /// 本引擎要求的系统能力（经宿主映射 T27-01 状态面）。
    public static let capabilityIDRaw = "input.observe"

    private let permission: any InputEnhancerPermissionSeam
    private let delivery: any InputEnhancerEventDelivering
    private let clock: any InputEnhancerClock
    private let outputHandler: @Sendable ([InputEnhancerEvent]) -> Void

    private let lock = NSLock()
    private var rules: [InputEnhancerRule]
    private var activeFlag = false
    private var subscriptionActiveFlag = false
    private var degradedFlag = false
    private var diagnosticCategory: String?
    private var hitTotal: Int64 = 0
    private var filteredSyntheticTotal: Int64 = 0
    private var suppressedTotal: Int64 = 0
    private var clampOverflowTotal: Int64 = 0
    private var droppedLateTotal: Int64 = 0

    /// 公开构造：注入规则集、权限缝隙、投递缝隙、时钟与输出出口。
    /// 构造时向权限缝隙登记变化回调（弱引用引擎，不成环）。
    public init(
        rules: [InputEnhancerRule],
        permission: any InputEnhancerPermissionSeam,
        delivery: any InputEnhancerEventDelivering,
        clock: any InputEnhancerClock,
        outputHandler: @escaping @Sendable ([InputEnhancerEvent]) -> Void
    ) {
        self.rules = rules
        self.permission = permission
        self.delivery = delivery
        self.clock = clock
        self.outputHandler = outputHandler
        permission.setPermissionChangeHandler { [weak self] status in
            self?.handlePermissionChange(status)
        }
    }

    // MARK: - 可观测状态

    /// 是否处于激活态（订阅中且规则生效）。
    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeFlag
    }

    /// 当前订阅数（0 或 1）。
    public var activeSubscriptionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscriptionActiveFlag ? 1 : 0
    }

    /// 当前规则数。
    public var ruleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rules.count
    }

    /// 健康快照（计数与降级状态的只读投影）。
    public func healthSnapshot() -> InputEnhancerHealthSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let status: InputEnhancerEngineStatus = activeFlag
            ? .active
            : (degradedFlag ? .degraded : .inactive)
        return InputEnhancerHealthSnapshot(
            ruleCount: rules.count,
            hitCount: hitTotal,
            filteredSyntheticCount: filteredSyntheticTotal,
            suppressedEventCount: suppressedTotal,
            clampOverflowCount: clampOverflowTotal,
            droppedLateEventCount: droppedLateTotal,
            subscriptionCount: subscriptionActiveFlag ? 1 : 0,
            status: status,
            diagnosticCategory: diagnosticCategory
        )
    }

    /// 健康重置：清空全部计数与故障标记（诊断类别与降级标记），
    /// 不改变规则本身；引擎激活态不变（降级态重置后回落未激活，
    /// 不自动续跑订阅）。
    public func resetHealth() {
        lock.lock()
        hitTotal = 0
        filteredSyntheticTotal = 0
        suppressedTotal = 0
        clampOverflowTotal = 0
        droppedLateTotal = 0
        diagnosticCategory = nil
        if !activeFlag {
            degradedFlag = false
        }
        lock.unlock()
    }

    /// 替换规则集（设置快照生效通路；激活态下从下一事件起按新规则）。
    public func replaceRules(_ newRules: [InputEnhancerRule]) {
        lock.lock()
        rules = newRules
        lock.unlock()
    }

    // MARK: - 启停与权限降级

    /// 激活：先经权限缝隙查询 `input.observe`，非 granted 时结构化
    /// 拒绝（permissionDenied）且不订阅事件；已激活时重复激活在
    /// 权限仍 granted 前提下幂等返回；权限通过后订阅投递缝隙。
    public func activate() async throws {
        let status = await permission.inputObserveStatus()

        if status != .granted {
            let shouldUnsubscribe = lock.withLock { () -> Bool in
                if activeFlag {
                    // 激活中复查发现撤回：降级直通并记录诊断。
                    activeFlag = false
                    degradedFlag = true
                    diagnosticCategory = "permissionRevoked"
                    let wasSubscribed = subscriptionActiveFlag
                    subscriptionActiveFlag = false
                    return wasSubscribed
                }
                diagnosticCategory = "permissionDenied"
                return false
            }
            if shouldUnsubscribe {
                delivery.unsubscribe()
            }
            throw PluginError.permissionDenied(
                "能力 input.observe 当前权限状态为 \(status.rawValue)，拒绝激活输入增强引擎",
                details: .object([
                    "capability": .string(Self.capabilityIDRaw),
                    "status": .string(status.rawValue)
                ])
            )
        }

        let alreadyActive = lock.withLock { activeFlag }
        if alreadyActive {
            return
        }

        do {
            try delivery.subscribe { [weak self] event in
                self?.handleDelivered(event)
            }
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.dependencyUnavailable("输入事件投递订阅失败")
        }

        lock.withLock {
            activeFlag = true
            degradedFlag = false
            diagnosticCategory = nil
            subscriptionActiveFlag = true
        }
    }

    /// 停用：幂等。停止后引擎直通、订阅归零；重复停止不重复退订，
    /// 诊断与降级标记清空（显式停用不是故障降级）。
    public func stop() {
        lock.lock()
        let shouldUnsubscribe = subscriptionActiveFlag
        activeFlag = false
        subscriptionActiveFlag = false
        degradedFlag = false
        diagnosticCategory = nil
        lock.unlock()
        if shouldUnsubscribe {
            delivery.unsubscribe()
        }
    }

    /// 权限变化回调处理：激活中离开 granted 即自动降级——退订投递、
    /// 引擎直通并记录 permissionRevoked 诊断类别；恢复 granted 不
    /// 自动续跑（须重新调用 activate() 复查权限后订阅）。
    func handlePermissionChange(_ status: LifecyclePermissionStatus) {
        guard status != .granted else { return }
        lock.lock()
        guard activeFlag else {
            lock.unlock()
            return
        }
        activeFlag = false
        degradedFlag = true
        diagnosticCategory = "permissionRevoked"
        let shouldUnsubscribe = subscriptionActiveFlag
        subscriptionActiveFlag = false
        lock.unlock()
        if shouldUnsubscribe {
            delivery.unsubscribe()
        }
    }

    // MARK: - 事件处理面

    /// 处理单个输入事件：返回输出事件列表。
    ///
    /// - 合成事件（`isSynthetic == true`）：绝不匹配规则（防反馈
    ///   循环），过滤计数 +1 后原样直通（恰一等值输出），不论激活态；
    /// - 非激活态（未激活 / 已停用 / 权限降级）：原样直通；
    /// - 激活态无命中：原样直通（恰一等值输出）；
    /// - 激活态命中首条规则：命中计数 +1，输出动作结果事件（全部
    ///   标记合成、以注入时钟盖戳）；抑制动作输出空列表。
    public func process(_ event: InputEnhancerEvent) -> [InputEnhancerEvent] {
        lock.lock()
        defer { lock.unlock() }

        if event.isSynthetic {
            filteredSyntheticTotal += 1
            return [event]
        }
        guard activeFlag else {
            return [event]
        }
        guard let rule = rules.first(where: { $0.matches(event) }) else {
            return [event]
        }
        hitTotal += 1

        switch rule.action.kind {
        case .suppress:
            suppressedTotal += 1
            return []

        case .remapKey(let keyCode, let modifiers),
             .shortcut(let keyCode, let modifiers):
            let output = InputEnhancerEvent(
                validatedPayload: .key(keyCode: keyCode, modifiers: modifiers),
                timestampMilliseconds: clock.nowMilliseconds(),
                isSynthetic: true
            )
            return [output]

        case .scrollScale(let multiplier, let clampMin, let clampMax):
            guard case .scroll(let deltaX, let deltaY, let modifiers) = event.payload else {
                // 组合校验保证该分支不可达；防御性直通。
                return [event]
            }
            let scaledX = deltaX * multiplier
            let scaledY = deltaY * multiplier
            if scaledX > clampMax || scaledX < clampMin {
                clampOverflowTotal += 1
            }
            if scaledY > clampMax || scaledY < clampMin {
                clampOverflowTotal += 1
            }
            let clampedX = Swift.min(Swift.max(scaledX, clampMin), clampMax)
            let clampedY = Swift.min(Swift.max(scaledY, clampMin), clampMax)
            let output = InputEnhancerEvent(
                validatedPayload: .scroll(
                    deltaX: clampedX, deltaY: clampedY, modifiers: modifiers
                ),
                timestampMilliseconds: clock.nowMilliseconds(),
                isSynthetic: true
            )
            return [output]
        }
    }

    /// 投递通路入口（订阅回调）：仅激活态把处理结果交付输出出口；
    /// 停用 / 降级后迟到事件直接丢弃计数、不产出动作。
    func handleDelivered(_ event: InputEnhancerEvent) {
        lock.lock()
        let isCurrentlyActive = activeFlag
        if !isCurrentlyActive {
            droppedLateTotal += 1
        }
        lock.unlock()
        guard isCurrentlyActive else { return }

        let outputs = process(event)
        outputHandler(outputs)
    }
}
