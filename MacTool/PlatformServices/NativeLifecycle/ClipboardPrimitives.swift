//
// ClipboardPrimitives.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 系统剪贴板访问与变化原语（T27-06，docs/plugin-implementation-tasks.md
// 第 4.1 节、docs/plugin-sdk-protocol.md 第 4 节）：
// - 只提供系统剪贴板的多格式读取、替换写入与变化观察原语，不实现任何
//   历史存储、采集策略或去重归档（那是剪贴板领域插件 T46 的范围）；
// - 真实 NSPasteboard 接入留待后续装配：本文件只定义可注入后端缝隙
//   SystemClipboardBackend，并提供显式不可用的兜底实现，不导入 AppKit；
// - 服务门禁与 T27-01/04 同序：整体失效优先于权限错误；读须
//   clipboard.read 已获批且当前 granted，写须 clipboard.write 已获批
//   且当前 granted，经注入的 SystemPermissionStateAdapter 只读查询
//   （不弹授权），拒绝时不触达后端；
// - 写校验条目与单条字节上限（可注入，默认对齐
//   ProtocolQuotas.maxChunkBytes），超限 quotaExceeded 且不触达后端；
//   服务不保留已写入内容的副本，变化去重只保留最近变更计数标量；
// - 变化观察以变更计数去重：同计数重复回调只计数过滤、不投递；
//   任一绑定能力撤回或 invalidateAll() 后服务整体失效，读写与回调
//   全停，重新装配新实例才可继续使用。
//
// swiftlint:disable force_try
// 理由：能力常量均为已核对命名空间 ID 字面量，运行期不解析外部输入。

import Foundation
import PluginSDK

// MARK: - 能力常量

/// 剪贴板受管能力 ID。字符串均为合法命名空间 ID，故在编译期常量处
/// 使用 `try!`（与 FileNetworkCapability 的固定构造方式一致）；
/// 运行期不解析任何输入。
public enum ClipboardCapability {
    /// 读取系统剪贴板内容（含变化观察）。
    public static let read = try! CapabilityID("clipboard.read")
    /// 替换写入系统剪贴板内容。
    public static let write = try! CapabilityID("clipboard.write")

    /// 本原语涉及的能力集合。
    public static let supported: [CapabilityID] = [read, write]

    /// 是否属于本原语处理范围。
    public static func isSupported(_ capability: CapabilityID) -> Bool {
        supported.contains(capability)
    }
}

// MARK: - 内容类型与条目值类型

/// 剪贴板内容类型：常用格式以具名情形表达，任意其他统一类型标识
/// 以 custom 透传（真实后端按字符串解释）。所有情形均可通过
/// `uniformTypeIdentifier` 取统一类型标识字符串。
public enum ClipboardContentType: Sendable, Hashable {
    /// 纯文本（public.utf8-plain-text）。
    case plainText
    /// HTML（public.html）。
    case html
    /// PNG 图像（public.png）。
    case png
    /// 文件 URL（public.file-url）。
    case fileURL
    /// 自定义统一类型标识（非空、无空白与控制字符，由写入校验把关）。
    case custom(String)

    /// 统一类型标识字符串（UTI），具名情形为冻结值、custom 为原样透传。
    public var uniformTypeIdentifier: String {
        switch self {
        case .plainText:
            return "public.utf8-plain-text"
        case .html:
            return "public.html"
        case .png:
            return "public.png"
        case .fileURL:
            return "public.file-url"
        case .custom(let identifier):
            return identifier
        }
    }

    /// 校验并构造自定义类型：标识须非空且不含空白与控制字符，
    /// 否则抛 `PluginError`（kind: invalidState）。与服务写入校验共用同一规则。
    public static func customType(_ uniformTypeIdentifier: String) throws -> ClipboardContentType {
        try validateUniformTypeIdentifier(uniformTypeIdentifier)
        return .custom(uniformTypeIdentifier)
    }

    /// 自定义标识是否合法（供服务在写入前校验后端的 custom 情形透传值）。
    static func validateUniformTypeIdentifier(_ identifier: String) throws {
        let containsForbidden = identifier.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }
        guard !identifier.isEmpty, !containsForbidden else {
            throw PluginError.invalidState("自定义剪贴板类型标识不能为空且不能包含空白或控制字符")
        }
    }
}

/// 剪贴板单条目：内容类型与原始字节。校验（非空字节、字节上限、
/// 自定义类型标识）在服务写入时执行，本类型只承载值。
public struct ClipboardItemData: Sendable, Hashable {
    /// 条目内容类型。
    public let contentType: ClipboardContentType
    /// 条目原始字节（多格式保真，不做编码转换）。
    public let data: Data

    /// 公开构造。
    public init(contentType: ClipboardContentType, data: Data) {
        self.contentType = contentType
        self.data = data
    }

    /// 条目字节数。
    public var byteCount: Int { data.count }
}

/// 剪贴板快照：系统变更计数与当前条目列表的原子组合。
/// 变更计数单调递增语义由真实后端保证，本类型只透传不改写。
public struct ClipboardSnapshot: Sendable, Hashable {
    /// 系统剪贴板变更计数（每次内容变化后由系统递增）。
    public let changeCount: Int64
    /// 当前条目列表（多格式原样，顺序即后端顺序）。
    public let items: [ClipboardItemData]

    /// 公开构造。
    public init(changeCount: Int64, items: [ClipboardItemData]) {
        self.changeCount = changeCount
        self.items = items
    }

    /// 快照是否无条目。
    public var isEmpty: Bool { items.isEmpty }
}

// MARK: - 后端缝隙

/// 变化注册凭据：后端据此注销已注册的变化回调；`cancel()` 幂等，
/// 析构时自动取消。可跨并发域传递。
public final class ClipboardChangeObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?

    /// 公开构造：`cancellation` 由后端实现，负责移除回调。
    public init(cancellation: @escaping @Sendable () -> Void) {
        self.cancellation = cancellation
    }

    deinit {
        cancel()
    }

    /// 取消注册；重复取消无副作用。
    public func cancel() {
        lock.lock()
        let action = cancellation
        cancellation = nil
        lock.unlock()
        action?()
    }
}

/// 系统剪贴板后端缝隙：读取当前快照、整表替换写入、注册变化回调。
/// 真实 NSPasteboard 实现留待后续装配，本波次以假实现承载测试；
/// 变化回调投递的快照须携带变化后的新变更计数与完整条目。
public protocol SystemClipboardBackend: Sendable {
    /// 读取后端当前快照（含变更计数与全部当前条目）。
    func currentSnapshot() throws -> ClipboardSnapshot

    /// 整表替换写入：后端原有条目被 `items` 完全取代，不做增量合并。
    func writeItems(_ items: [ClipboardItemData]) throws

    /// 注册变化回调；返回可取消的注册凭据，取消后不再投递。
    @discardableResult
    func registerChangeHandler(
        _ handler: @escaping @Sendable (ClipboardSnapshot) -> Void
    ) -> ClipboardChangeObservation
}

/// 显式不可用兜底实现：真实后端接入前拒绝一切真实访问，不伪造快照。
/// 读写抛 dependencyUnavailable；变化注册返回空凭据（永不投递），
/// 但订阅建立基线时仍会因读取快照失败而显式拒绝。
public struct UnavailableSystemClipboardBackend: SystemClipboardBackend {
    /// 公开构造。
    public init() {}

    public func currentSnapshot() throws -> ClipboardSnapshot {
        throw PluginError.dependencyUnavailable("系统剪贴板真实后端尚未接入")
    }

    public func writeItems(_ items: [ClipboardItemData]) throws {
        throw PluginError.dependencyUnavailable("系统剪贴板真实后端尚未接入")
    }

    @discardableResult
    public func registerChangeHandler(
        _ handler: @escaping @Sendable (ClipboardSnapshot) -> Void
    ) -> ClipboardChangeObservation {
        ClipboardChangeObservation(cancellation: {})
    }
}

// MARK: - 统计快照

/// 剪贴板访问计数快照：投递与去重计数均单调累积，不设上限，
/// 供订阅者与宿主观测变化分发行为。
public struct ClipboardAccessStats: Sendable, Hashable {
    /// 已投递到订阅者的变化次数（同计数重复回调不计）。
    public let deliveredChangeCount: Int64
    /// 因变更计数与最近投递/订阅基线相同而被过滤的回调次数。
    public let filteredDuplicateCallbackCount: Int64
    /// 服务失效后迟到、或无任何订阅者时被丢弃的回调次数。
    public let droppedCallbackCount: Int64
    /// 当前活跃订阅数。
    public let activeSubscriptionCount: Int
    /// 后端变化回调是否已注册（首订阅注册、末订阅注销）。
    public let isObservingBackend: Bool
    /// 服务是否已整体失效（`invalidateAll()` 或绑定能力撤回后）。
    public let isInvalidated: Bool

    /// 公开构造。
    public init(
        deliveredChangeCount: Int64,
        filteredDuplicateCallbackCount: Int64,
        droppedCallbackCount: Int64,
        activeSubscriptionCount: Int,
        isObservingBackend: Bool,
        isInvalidated: Bool
    ) {
        self.deliveredChangeCount = deliveredChangeCount
        self.filteredDuplicateCallbackCount = filteredDuplicateCallbackCount
        self.droppedCallbackCount = droppedCallbackCount
        self.activeSubscriptionCount = activeSubscriptionCount
        self.isObservingBackend = isObservingBackend
        self.isInvalidated = isInvalidated
    }
}

// MARK: - 剪贴板访问服务

/// 系统剪贴板访问服务：双能力门禁 + 多格式读写 + 变化观察。
///
/// 失效语义：`clipboard.read` 或 `clipboard.write` 任一离开 granted
/// 时整体失效（订阅清空、后端回调注销、后续读写订阅一律以
/// invalidState 拒绝），须由宿主重新装配；`invalidateAll()` 幂等兜底。
///
/// 锁序：lifecycleLock（订阅启停串行化）→ lock（状态记账）→
/// dispatchLock（回调串行投递，在状态锁之外执行订阅者回调）。
/// 订阅者回调不得同步回推后端变化（真实后端变化回调天然异步到达）。
/// 线程安全：可从任意并发域调用读写、订阅与统计查询。
public final class SystemClipboardAccessService: @unchecked Sendable {
    /// 宿主注入的「已声明且已获批」能力集合（含 clipboard.read/write 子集）。
    public let approvedCapabilities: Set<CapabilityID>
    /// 单条目字节上限（注入值下限为 1；默认对齐 ProtocolQuotas.maxChunkBytes）。
    public let maximumItemBytes: Int

    private struct Subscriber {
        let id: UUID
        let handler: @Sendable (ClipboardSnapshot) -> Void
    }

    private let backend: any SystemClipboardBackend
    private let statusAdapter: SystemPermissionStateAdapter

    private let lock = NSLock()
    private let lifecycleLock = NSLock()
    private let dispatchLock = NSLock()
    private var subscribers: [Subscriber] = []
    private var backendObservation: ClipboardChangeObservation?
    /// 去重标量：最近投递（或订阅建立）的变更计数；不保留任何条目内容。
    private var lastChangeCount: Int64?
    private var invalidated = false
    private var deliveredChanges: Int64 = 0
    private var filteredDuplicates: Int64 = 0
    private var droppedCallbacks: Int64 = 0
    private var statusObservation: PermissionStatusObservation?

    /// 公开构造：装配后端、只读权限状态适配器与获批能力集合；
    /// 装配时预热双能力状态缓存，后端默认显式不可用兜底，
    /// 单条上限默认 ProtocolQuotas.maxChunkBytes（可注入更小值收紧）。
    public init(
        backend: any SystemClipboardBackend = UnavailableSystemClipboardBackend(),
        statusAdapter: SystemPermissionStateAdapter,
        approvedCapabilities: Set<CapabilityID>,
        maximumItemBytes: Int = ProtocolQuotas.maxChunkBytes
    ) {
        self.backend = backend
        self.statusAdapter = statusAdapter
        self.approvedCapabilities = approvedCapabilities
        self.maximumItemBytes = Swift.max(1, maximumItemBytes)
        _ = statusAdapter.snapshot(for: ClipboardCapability.read)
        _ = statusAdapter.snapshot(for: ClipboardCapability.write)
        self.statusObservation = statusAdapter.addObserver { [weak self] snapshot in
            self?.handleStatusChange(snapshot)
        }
    }

    deinit {
        statusObservation?.cancel()
        backendObservation?.cancel()
    }

    // MARK: - 可观测状态

    /// 服务是否已整体失效（绑定能力撤回或 `invalidateAll()` 后）。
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

    /// 计数快照。
    public func stats() -> ClipboardAccessStats {
        lock.lock()
        defer { lock.unlock() }
        return ClipboardAccessStats(
            deliveredChangeCount: deliveredChanges,
            filteredDuplicateCallbackCount: filteredDuplicates,
            droppedCallbackCount: droppedCallbacks,
            activeSubscriptionCount: subscribers.count,
            isObservingBackend: backendObservation != nil,
            isInvalidated: invalidated
        )
    }

    // MARK: - 读取与写入

    /// 读取后端当前快照：门禁通过后原样返回后端条目与变更计数，
    /// 不做格式过滤、不改写计数；服务不保留读到的内容副本。
    public func readSnapshot() throws -> ClipboardSnapshot {
        try ensureAccess(for: ClipboardCapability.read)
        do {
            return try backend.currentSnapshot()
        } catch {
            throw Self.wrapBackendError(error, context: "系统剪贴板读取后端不可用")
        }
    }

    /// 整表替换写入：门禁与条目校验通过后交后端整表替换。
    /// 条目数组为空、任一条目字节为空或 custom 类型标识非法时以
    /// invalidState 拒绝；任一条目超过单条上限以 quotaExceeded 拒绝；
    /// 任一拒绝均不触达后端。写入成功后服务不保留任何条目副本。
    public func writeItems(_ items: [ClipboardItemData]) throws {
        try ensureAccess(for: ClipboardCapability.write)
        guard !items.isEmpty else {
            throw PluginError.invalidState("写入条目不能为空")
        }
        for item in items {
            if case .custom(let identifier) = item.contentType {
                try ClipboardContentType.validateUniformTypeIdentifier(identifier)
            }
            guard !item.data.isEmpty else {
                throw PluginError.invalidState("写入条目字节不能为空")
            }
            guard item.byteCount <= maximumItemBytes else {
                throw PluginError.quotaExceeded(
                    "写入条目超过单条字节上限 \(maximumItemBytes)"
                )
            }
        }
        do {
            try backend.writeItems(items)
        } catch {
            throw Self.wrapBackendError(error, context: "系统剪贴板写入后端不可用")
        }
    }

    // MARK: - 变化订阅

    /// 订阅剪贴板变化：须 clipboard.read 已获批且 granted（整体失效
    /// 优先拒绝）。首个订阅注册后端变化回调并以当前计数建立去重基线；
    /// 后续同计数重复回调只计数过滤、不投递。返回订阅标识，
    /// 供 `unsubscribe(subscriptionID:)` 退订；退订后令牌退役，
    /// 再次订阅须重新调用本方法获取新标识。基线读取失败（后端不可用）
    /// 时不登记订阅、注销刚注册的回调并结构化拒绝。
    @discardableResult
    public func subscribeToChanges(
        handler: @escaping @Sendable (ClipboardSnapshot) -> Void
    ) throws -> UUID {
        try ensureAccess(for: ClipboardCapability.read)

        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lock.lock()
        if invalidated {
            lock.unlock()
            throw PluginError.invalidState("剪贴板访问服务已失效，需重新装配")
        }
        let needsRegistration = subscribers.isEmpty && backendObservation == nil
        lock.unlock()

        if needsRegistration {
            let observation = backend.registerChangeHandler { [weak self] snapshot in
                self?.handleBackendChange(snapshot)
            }
            let baseline: ClipboardSnapshot
            do {
                baseline = try backend.currentSnapshot()
            } catch {
                observation.cancel()
                throw Self.wrapBackendError(error, context: "系统剪贴板读取后端不可用")
            }
            lock.lock()
            backendObservation = observation
            if lastChangeCount == nil {
                lastChangeCount = baseline.changeCount
            }
            lock.unlock()
        }

        let subscription = Subscriber(id: UUID(), handler: handler)
        lock.lock()
        subscribers.append(subscription)
        lock.unlock()
        return subscription.id
    }

    /// 退订：标识不在订阅中时返回 false、无副作用；最后一个订阅退订时
    /// 注销后端变化回调并清零去重基线（再订阅时重新建立基线）。
    @discardableResult
    public func unsubscribe(subscriptionID: UUID) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lock.lock()
        guard let index = subscribers.firstIndex(where: { $0.id == subscriptionID }) else {
            lock.unlock()
            return false
        }
        subscribers.remove(at: index)
        var observation: ClipboardChangeObservation?
        if subscribers.isEmpty {
            observation = backendObservation
            backendObservation = nil
            lastChangeCount = nil
        }
        lock.unlock()

        observation?.cancel()
        return true
    }

    /// 整体失效兜底：清空全部订阅、注销后端回调并拒绝后续一切读写
    /// 订阅；幂等，重复调用返回 0 且不重复注销回调。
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
        let removedCount = subscribers.count
        subscribers.removeAll()
        let observation = backendObservation
        backendObservation = nil
        lastChangeCount = nil
        lock.unlock()

        observation?.cancel()
        return removedCount
    }

    // MARK: - 变化分发

    /// 后端变化回调入口：失效后或无订阅者时迟到回调只计丢弃；
    /// 变更计数与去重标量相同只计过滤；计数实际变化时更新标量并
    /// 按订阅序串行投递新快照（状态锁外执行回调）。
    private func handleBackendChange(_ snapshot: ClipboardSnapshot) {
        dispatchLock.lock()
        defer { dispatchLock.unlock() }

        lock.lock()
        if invalidated || subscribers.isEmpty {
            droppedCallbacks += 1
            lock.unlock()
            return
        }
        if snapshot.changeCount == lastChangeCount {
            filteredDuplicates += 1
            lock.unlock()
            return
        }
        lastChangeCount = snapshot.changeCount
        deliveredChanges += 1
        let targets = subscribers.map(\.handler)
        lock.unlock()

        for handler in targets {
            handler(snapshot)
        }
    }

    // MARK: - 内部实现

    /// 双能力任一撤回（离开 granted）时整体失效，须重新装配。
    private func handleStatusChange(_ snapshot: PermissionStatusSnapshot) {
        guard ClipboardCapability.isSupported(snapshot.capabilityID),
            snapshot.status != .granted else { return }
        _ = invalidateAll()
    }

    /// 门禁（与 T27-01/04 同序）：整体失效优先于权限错误；
    /// 能力须已获批且当前 granted，只读查询、不弹授权。
    private func ensureAccess(for capabilityID: CapabilityID) throws {
        lock.lock()
        let dead = invalidated
        lock.unlock()
        if dead {
            throw PluginError.invalidState("剪贴板访问服务已失效，需重新装配")
        }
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

    /// 后端错误只透传 PluginError；其余错误统一包装为 dependencyUnavailable。
    private static func wrapBackendError(_ error: Error, context: String) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable(context)
    }
}

// swiftlint:enable force_try
