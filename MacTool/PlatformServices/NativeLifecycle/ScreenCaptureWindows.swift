//
// ScreenCaptureWindows.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 屏幕采集与受管窗口原语（T27-04，docs/plugin-implementation-tasks.md
// 第 4.1 节、docs/plugin-sdk-protocol.md 第 4 节）：
// - 采集与建窗前只读查询绑定能力（如 screen.capture）状态，非 granted
//   一律 permissionDenied 且不触达后端，全程不弹窗；
// - 采集后端经可注入协议枚举显示器/窗口并请求单帧元数据（真实
//   ScreenCaptureKit 接入留待后续），不回传像素正文；
// - 独占交互为单持有者结构化繁忙语义：显式拒绝排队，第二持有者得
//   invalidState + afterUserAction；窗口关闭或整体失效连带释放；
// - 窗口注册表只维护内部记账（宿主组装侧再以 ScopeTrackedToken
//   (.window) 登记作用域）；状态锁保护、后端调用在锁外执行，失败
//   不残留登记或占用；本波次不导入 AppKit、不新增授权弹窗 API。
//

import Foundation
import PluginSDK

// MARK: - 共享校验与错误包装

/// 原语内部共享的校验与结构化错误语义。
private enum ScreenCaptureWindowSupport {
    /// 独占繁忙：单持有者已被占用，等待策略为用户动作后重试（不排队）。
    static func busyError() -> PluginError {
        PluginError(
            kind: .invalidState,
            message: "独占交互已被其他持有者占用",
            outcome: .none,
            retry: .afterUserAction
        )
    }

    /// 后端错误只透传 PluginError；其余错误统一包装为 dependencyUnavailable。
    static func wrapBackendError(_ error: Error, context: String) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable(context)
    }

    /// 尺寸必须为正数。
    static func validateSize(width: Int, height: Int) throws {
        guard width > 0, height > 0 else {
            throw PluginError.invalidState("尺寸必须为正数（width: \(width), height: \(height)）")
        }
    }

    /// 标识必须非空。
    static func validateNonEmpty(_ value: String, label: String) throws {
        guard !value.isEmpty else {
            throw PluginError.invalidState("\(label)不能为空")
        }
    }
}

// MARK: - 屏幕采集值类型

/// 屏幕尺寸（点/像素口径由真实后端在接入时冻结，本波次只传递数值）。
public struct ScreenCaptureSize: Sendable, Hashable {
    /// 宽度。
    public let width: Int
    /// 高度。
    public let height: Int

    /// 公开构造；正数校验由采集服务在接收后端元数据时执行。
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// 显示器句柄元数据：后端标识与尺寸，不含画面内容。
public struct ScreenDisplayInfo: Sendable, Hashable {
    /// 显示器标识（后端句柄）。
    public let displayID: String
    /// 显示器尺寸。
    public let size: ScreenCaptureSize
    /// 是否为主显示器。
    public let isMain: Bool

    /// 公开构造。
    public init(displayID: String, size: ScreenCaptureSize, isMain: Bool = false) {
        self.displayID = displayID
        self.size = size
        self.isMain = isMain
    }
}

/// 窗口句柄元数据：后端标识与尺寸，不含窗口内容或标题正文。
public struct ScreenWindowInfo: Sendable, Hashable {
    /// 窗口标识（后端句柄）。
    public let windowID: String
    /// 窗口尺寸。
    public let size: ScreenCaptureSize

    /// 公开构造。
    public init(windowID: String, size: ScreenCaptureSize) {
        self.windowID = windowID
        self.size = size
    }
}

/// 单帧采集目标：显示器或窗口。
public enum ScreenCaptureTarget: Sendable, Hashable {
    /// 指定显示器。
    case display(id: String)
    /// 指定窗口。
    case window(id: String)

    /// 目标标识。
    public var identifier: String {
        switch self {
        case .display(let id), .window(let id): return id
        }
    }
}

/// 单帧采集结果：仅后端句柄与元数据，不回传像素正文。
public struct ScreenCaptureFrame: Sendable, Hashable {
    /// 采集目标。
    public let target: ScreenCaptureTarget
    /// 显示器标识（目标为显示器时非空）。
    public let displayID: String?
    /// 窗口标识（目标为窗口时非空）。
    public let windowID: String?
    /// 画面宽度。
    public let width: Int
    /// 画面高度。
    public let height: Int
    /// 采集时间戳（后端时钟，毫秒）。
    public let capturedAtMilliseconds: Int64

    /// 画面尺寸。
    public var size: ScreenCaptureSize {
        ScreenCaptureSize(width: width, height: height)
    }

    /// 公开构造；一致性校验由采集服务在交付前执行。
    public init(
        target: ScreenCaptureTarget,
        displayID: String? = nil,
        windowID: String? = nil,
        width: Int,
        height: Int,
        capturedAtMilliseconds: Int64
    ) {
        self.target = target
        self.displayID = displayID
        self.windowID = windowID
        self.width = width
        self.height = height
        self.capturedAtMilliseconds = capturedAtMilliseconds
    }
}

// MARK: - 屏幕采集后端缝隙

/// 屏幕采集后端：枚举与单帧请求均经此缝隙注入。
/// 真实 ScreenCaptureKit 实现留待后续接入；本波次仅定义契约，
/// 测试以记录调用的假后端验证权限门禁与独占语义。
public protocol ScreenCaptureBackend: Sendable {
    /// 枚举显示器句柄元数据。
    func listDisplays() async throws -> [ScreenDisplayInfo]

    /// 枚举窗口句柄元数据。
    func listWindows() async throws -> [ScreenWindowInfo]

    /// 请求单帧采集，只回传句柄元数据。
    func captureFrame(target: ScreenCaptureTarget) async throws -> ScreenCaptureFrame
}

/// 默认不可用实现：真实后端接入前显式拒绝，不伪造采集结果。
public struct UnavailableScreenCaptureBackend: ScreenCaptureBackend {
    /// 公开构造。
    public init() {}

    public func listDisplays() async throws -> [ScreenDisplayInfo] {
        throw PluginError.dependencyUnavailable("屏幕采集真实后端尚未接入")
    }

    public func listWindows() async throws -> [ScreenWindowInfo] {
        throw PluginError.dependencyUnavailable("屏幕采集真实后端尚未接入")
    }

    public func captureFrame(target: ScreenCaptureTarget) async throws -> ScreenCaptureFrame {
        throw PluginError.dependencyUnavailable("屏幕采集真实后端尚未接入")
    }
}

// MARK: - 独占交互协调

/// 独占交互令牌：单持有者占用期间唯一有效，释放后不可复用。
public struct ExclusiveCaptureToken: Sendable, Hashable {
    /// 独占令牌标识（不透明，永不复用）。
    public let id: String
    /// 持有者标识。
    public let holderID: String
    /// 关联的受管窗口令牌原始值（有关联窗口时非空）。
    public let windowTokenRaw: String?

    /// 公开构造（通常由协调器签发）。
    public init(id: String, holderID: String, windowTokenRaw: String? = nil) {
        self.id = id
        self.holderID = holderID
        self.windowTokenRaw = windowTokenRaw
    }
}

/// 独占交互协调器：全局单持有者，显式拒绝而非排队。
/// 状态由互斥锁保护；失效后不可复用，需由宿主重新装配。
public final class ExclusiveInteractionCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ExclusiveCaptureToken?
    private var issuedTokenIDs: Set<String> = []
    private var invalidated = false

    /// 公开构造。
    public init() {}

    /// 协调器是否已整体失效。
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    /// 当前持有者标识；空闲时为 nil。
    public var currentHolderID: String? {
        lock.lock()
        defer { lock.unlock() }
        return current?.holderID
    }

    /// 当前独占令牌；空闲时为 nil。
    public var currentToken: ExclusiveCaptureToken? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// 独占是否被占用。
    public var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return current != nil
    }

    /// 指定令牌是否仍为当前持有。
    public func isTokenActive(_ token: ExclusiveCaptureToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current?.id == token.id
    }

    /// 获取独占：空闲时签发新令牌；同一持有者重复获取返回既有令牌
    /// （幂等，便于窗口已关联时复用）；其他持有者占用返回繁忙错误。
    public func acquire(
        holderID: String, windowToken: ManagedWindowToken? = nil
    ) throws -> ExclusiveCaptureToken {
        try ScreenCaptureWindowSupport.validateNonEmpty(holderID, label: "持有者标识")
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else {
            throw PluginError.invalidState("独占交互协调器已失效，需重新装配")
        }
        if let held = current {
            guard held.holderID == holderID else {
                throw ScreenCaptureWindowSupport.busyError()
            }
            return held
        }
        let token = mintTokenLocked(holderID: holderID, windowTokenRaw: windowToken?.rawValue)
        current = token
        return token
    }

    /// 释放独占；仅当前持有令牌可释放，重复释放无副作用。
    /// 返回本次是否确实释放了占用。
    @discardableResult
    public func release(token: ExclusiveCaptureToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard current?.id == token.id else { return false }
        current = nil
        return true
    }

    /// 关联窗口关闭时连带释放其独占（窗口未持有时无副作用）。
    @discardableResult
    public func releaseForWindow(_ windowToken: ManagedWindowToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard current?.windowTokenRaw == windowToken.rawValue else { return false }
        current = nil
        return true
    }

    /// 整体失效：释放当前占用并永久拒绝新获取；幂等。
    /// 返回失效前是否持有占用。
    @discardableResult
    public func invalidateAll() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasHeld = current != nil
        current = nil
        invalidated = true
        return wasHeld
    }

    /// 签发唯一独占令牌；已用标识永不复用（调用方持锁）。
    private func mintTokenLocked(
        holderID: String, windowTokenRaw: String?
    ) -> ExclusiveCaptureToken {
        while true {
            let raw = "exclusive-" + UUID().uuidString.lowercased()
            guard issuedTokenIDs.insert(raw).inserted else { continue }
            return ExclusiveCaptureToken(
                id: raw, holderID: holderID, windowTokenRaw: windowTokenRaw
            )
        }
    }
}

// MARK: - 受管窗口值类型与后端缝隙

/// 受管窗口令牌角色：宿主生成的运行期不透明标识。
public enum ManagedWindowTokenRole: IdentifierRole {
    public static let roleDisplayName = "managedWindowToken"
    public static let format: IdentifierFormat = .opaque
}

/// 受管窗口令牌类型：注册表内部活跃集的索引键（作用域登记由宿主以
/// `ScopeTrackedToken(.window)` 完成，不在本注册表内重复登记）。
public typealias ManagedWindowToken = TypedID<ManagedWindowTokenRole>

/// 窗口创建请求：仅尺寸，真实系统窗口样式由后端解释。
public struct ManagedWindowCreateRequest: Sendable, Hashable {
    /// 窗口宽度。
    public let width: Int
    /// 窗口高度。
    public let height: Int

    /// 公开构造；正数校验由注册表在调用后端前执行。
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// 受管窗口后端：创建/关闭窗口句柄。窗口操作为本地同步动作，
/// 故经同步协议注入；真实系统实现留待后续接入。
public protocol ManagedWindowBackend: Sendable {
    /// 创建窗口并返回后端句柄；失败抛 `PluginError`。
    func createWindow(request: ManagedWindowCreateRequest) throws -> String

    /// 关闭指定后端窗口；句柄未知时应无副作用。
    func closeWindow(handle: String) throws
}

/// 默认不可用实现：真实后端接入前显式拒绝，不伪造窗口。
public struct UnavailableManagedWindowBackend: ManagedWindowBackend {
    /// 公开构造。
    public init() {}

    public func createWindow(request: ManagedWindowCreateRequest) throws -> String {
        throw PluginError.dependencyUnavailable("受管窗口真实后端尚未接入")
    }

    public func closeWindow(handle: String) throws {
        throw PluginError.dependencyUnavailable("受管窗口真实后端尚未接入")
    }
}

// MARK: - 屏幕采集服务

/// 屏幕采集服务：权限门禁 + 独占协调 + 单帧元数据采集。
/// 绑定能力（如 screen.capture）离开 granted 时整体失效（独占释放），
/// 失效后拒绝一切新工作，需由宿主重新装配。
public final class ScreenCaptureService: @unchecked Sendable {
    /// 绑定能力：采集前只读查询其状态。
    public let boundCapability: CapabilityID
    /// 独占协调器（可与窗口注册表共享同一实例以联动释放）。
    public let exclusiveCoordinator: ExclusiveInteractionCoordinator

    private let statusAdapter: SystemPermissionStateAdapter
    private let backend: any ScreenCaptureBackend

    private let lock = NSLock()
    private var invalidated = false
    private var statusObservation: PermissionStatusObservation?

    /// 公开构造；装配时预热绑定能力状态缓存。
    public init(
        capabilityID: CapabilityID,
        statusAdapter: SystemPermissionStateAdapter,
        backend: any ScreenCaptureBackend,
        exclusiveCoordinator: ExclusiveInteractionCoordinator = ExclusiveInteractionCoordinator()
    ) {
        self.boundCapability = capabilityID
        self.statusAdapter = statusAdapter
        self.backend = backend
        self.exclusiveCoordinator = exclusiveCoordinator
        _ = statusAdapter.snapshot(for: capabilityID)
        self.statusObservation = statusAdapter.addObserver { [weak self] snapshot in
            self?.handleStatusChange(snapshot)
        }
    }

    deinit {
        statusObservation?.cancel()
    }

    // MARK: 可观测状态

    /// 服务是否已失效（绑定能力撤回或宿主调用 `invalidateAll()`）。
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    /// 绑定能力的既有权限状态；只读缓存，不弹授权。
    public func permissionStatus() async -> PermissionStatusSnapshot {
        statusAdapter.snapshot(for: boundCapability)
    }

    // MARK: 枚举

    /// 枚举显示器句柄元数据；未授权时拒绝且不触达后端。
    public func listDisplays() async throws -> [ScreenDisplayInfo] {
        try ensureGranted()
        let displays: [ScreenDisplayInfo]
        do {
            displays = try await backend.listDisplays()
        } catch {
            throw ScreenCaptureWindowSupport.wrapBackendError(
                error, context: "屏幕采集后端不可用"
            )
        }
        for display in displays {
            try ScreenCaptureWindowSupport.validateNonEmpty(
                display.displayID, label: "显示器标识"
            )
            try ScreenCaptureWindowSupport.validateSize(
                width: display.size.width, height: display.size.height
            )
        }
        return displays
    }

    /// 枚举窗口句柄元数据；未授权时拒绝且不触达后端。
    public func listWindows() async throws -> [ScreenWindowInfo] {
        try ensureGranted()
        let windows: [ScreenWindowInfo]
        do {
            windows = try await backend.listWindows()
        } catch {
            throw ScreenCaptureWindowSupport.wrapBackendError(
                error, context: "屏幕采集后端不可用"
            )
        }
        for window in windows {
            try ScreenCaptureWindowSupport.validateNonEmpty(
                window.windowID, label: "窗口标识"
            )
            try ScreenCaptureWindowSupport.validateSize(
                width: window.size.width, height: window.size.height
            )
        }
        return windows
    }

    // MARK: 独占

    /// 获取独占交互：权限门禁通过且空闲（或同持有者幂等复用）才签发。
    public func acquireExclusive(
        holderID: String, windowToken: ManagedWindowToken? = nil
    ) throws -> ExclusiveCaptureToken {
        try ensureGranted()
        return try exclusiveCoordinator.acquire(
            holderID: holderID, windowToken: windowToken
        )
    }

    /// 释放独占；重复释放无副作用，返回是否确实释放了占用。
    @discardableResult
    public func releaseExclusive(token: ExclusiveCaptureToken) -> Bool {
        exclusiveCoordinator.release(token: token)
    }

    // MARK: 单帧采集

    /// 请求单帧采集：门禁通过后执行。
    /// 空闲时临时获取独占并在成功/失败后释放（失败不残留占用）；
    /// 已由同持有者显式持有时复用该会话且不释放；其他持有者占用
    /// 返回繁忙且不触达后端。结果只含句柄元数据，无像素正文。
    public func captureFrame(
        target: ScreenCaptureTarget, holderID: String
    ) async throws -> ScreenCaptureFrame {
        try ensureGranted()
        try ScreenCaptureWindowSupport.validateNonEmpty(holderID, label: "持有者标识")
        try ScreenCaptureWindowSupport.validateNonEmpty(
            target.identifier, label: "采集目标标识"
        )

        var temporaryToken: ExclusiveCaptureToken?
        if let holder = exclusiveCoordinator.currentHolderID {
            guard holder == holderID else {
                throw ScreenCaptureWindowSupport.busyError()
            }
        } else {
            temporaryToken = try exclusiveCoordinator.acquire(holderID: holderID)
        }
        func releaseTemporary() {
            if let temporaryToken {
                _ = exclusiveCoordinator.release(token: temporaryToken)
            }
        }

        let frame: ScreenCaptureFrame
        do {
            frame = try await backend.captureFrame(target: target)
        } catch {
            releaseTemporary()
            throw ScreenCaptureWindowSupport.wrapBackendError(
                error, context: "屏幕采集后端不可用"
            )
        }
        do {
            try validate(frame: frame, target: target)
        } catch {
            releaseTemporary()
            throw error
        }
        releaseTemporary()
        return frame
    }

    // MARK: 失效

    /// 整体失效：标记服务失效并释放当前独占；幂等。
    /// 返回本次是否释放了独占占用（1/0）。
    @discardableResult
    public func invalidateAll() -> Int {
        lock.lock()
        if invalidated {
            lock.unlock()
            return 0
        }
        invalidated = true
        lock.unlock()
        return exclusiveCoordinator.invalidateAll() ? 1 : 0
    }

    // MARK: 内部实现

    /// 校验后端单帧元数据与目标一致、尺寸为正、时间戳非负。
    private func validate(frame: ScreenCaptureFrame, target: ScreenCaptureTarget) throws {
        try ScreenCaptureWindowSupport.validateSize(width: frame.width, height: frame.height)
        guard frame.capturedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("采集帧时间戳不能为负数")
        }
        switch target {
        case .display(let id):
            guard frame.displayID == id else {
                throw PluginError.invalidState("采集帧显示器标识与目标不一致")
            }
        case .window(let id):
            guard frame.windowID == id else {
                throw PluginError.invalidState("采集帧窗口标识与目标不一致")
            }
        }
    }

    /// 绑定能力撤回（离开 granted）时整体失效并释放独占。
    private func handleStatusChange(_ snapshot: PermissionStatusSnapshot) {
        guard snapshot.capabilityID == boundCapability,
            snapshot.status != .granted else { return }
        _ = invalidateAll()
    }

    /// 服务已失效时拒绝一切新增工作。
    private func ensureOperational() throws {
        lock.lock()
        let dead = invalidated
        lock.unlock()
        if dead {
            throw PluginError.invalidState("屏幕采集服务已失效，需重新装配")
        }
    }

    /// 能力当前必须为 granted；只读查询，不触发授权弹窗。
    private func ensureGranted() throws {
        try ensureOperational()
        let snapshot = statusAdapter.snapshot(for: boundCapability)
        guard snapshot.status == .granted else {
            throw PluginError.permissionDenied(
                "能力当前权限状态为 \(snapshot.status.rawValue)：\(boundCapability.rawValue)"
            )
        }
    }
}

// MARK: - 受管窗口注册表

/// 受管窗口注册表：门禁、令牌签发与内部活跃记账。
/// 关闭幂等且后端只关一次；关闭窗口时若其持有独占一并释放；
/// 绑定能力撤回或 `invalidateAll()` 后全部窗口关闭并拒绝新创建。
public final class ManagedWindowRegistry: @unchecked Sendable {
    /// 绑定能力：建窗前只读查询其状态。
    public let boundCapability: CapabilityID
    /// 独占协调器（可与采集服务共享同一实例以联动释放）。
    public let exclusiveCoordinator: ExclusiveInteractionCoordinator

    private struct WindowRecord {
        let token: ManagedWindowToken
        let handle: String
        let width: Int
        let height: Int
    }

    private let statusAdapter: SystemPermissionStateAdapter
    private let backend: any ManagedWindowBackend

    private let lock = NSLock()
    private var records: [String: WindowRecord] = [:]
    private var issuedTokenIDs: Set<String> = []
    private var invalidated = false
    private var statusObservation: PermissionStatusObservation?

    /// 公开构造；装配时预热绑定能力状态缓存。
    public init(
        capabilityID: CapabilityID,
        statusAdapter: SystemPermissionStateAdapter,
        backend: any ManagedWindowBackend,
        exclusiveCoordinator: ExclusiveInteractionCoordinator = ExclusiveInteractionCoordinator()
    ) {
        self.boundCapability = capabilityID
        self.statusAdapter = statusAdapter
        self.backend = backend
        self.exclusiveCoordinator = exclusiveCoordinator
        _ = statusAdapter.snapshot(for: capabilityID)
        self.statusObservation = statusAdapter.addObserver { [weak self] snapshot in
            self?.handleStatusChange(snapshot)
        }
    }

    deinit {
        statusObservation?.cancel()
    }

    // MARK: 可观测状态

    /// 注册表是否已失效（绑定能力撤回或宿主调用 `invalidateAll()`）。
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    /// 当前活跃窗口数量。
    public var activeWindowCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }

    /// 指定窗口令牌是否仍然活跃。
    public func isWindowActive(_ token: ManagedWindowToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records[token.rawValue] != nil
    }

    /// 全部活跃窗口令牌（按原始值排序，保证结果确定）。
    public func activeWindowTokens() -> [ManagedWindowToken] {
        lock.lock()
        defer { lock.unlock() }
        return records.values.map(\.token).sorted { $0.rawValue < $1.rawValue }
    }

    /// 转为作用域跟踪令牌（宿主组装侧登记到 PluginScope 用）。
    public func trackedToken(for token: ManagedWindowToken) throws -> ScopeTrackedToken {
        try ScopeTrackedToken(kind: .window, identifier: token.rawValue)
    }

    // MARK: 创建与关闭

    /// 创建受管窗口：门禁与尺寸校验通过后调用后端，成功才登记。
    /// 后端失败不残留登记；登记期间若注册表失效则关闭后端窗口并拒绝。
    public func createWindow(width: Int, height: Int) throws -> ManagedWindowToken {
        try ensureGranted()
        try ScreenCaptureWindowSupport.validateSize(width: width, height: height)

        let handle: String
        do {
            handle = try backend.createWindow(
                request: ManagedWindowCreateRequest(width: width, height: height)
            )
        } catch {
            throw ScreenCaptureWindowSupport.wrapBackendError(
                error, context: "受管窗口后端不可用"
            )
        }
        guard !handle.isEmpty else {
            throw PluginError.dependencyUnavailable("受管窗口后端返回空句柄")
        }

        let token = mintToken()
        lock.lock()
        guard !invalidated else {
            lock.unlock()
            try? backend.closeWindow(handle: handle)
            throw PluginError.invalidState("窗口注册表已失效，需重新装配")
        }
        records[token.rawValue] = WindowRecord(
            token: token, handle: handle, width: width, height: height
        )
        lock.unlock()
        return token
    }

    /// 关闭受管窗口（幂等）：仅首次关闭调用后端并连带释放关联独占；
    /// 已关闭/未知令牌直接返回 false，后端不重复关闭。
    /// 后端关闭失败时登记仍已移除（不重试关闭），错误结构化透传。
    @discardableResult
    public func closeWindow(token: ManagedWindowToken) throws -> Bool {
        lock.lock()
        let record = records.removeValue(forKey: token.rawValue)
        lock.unlock()
        guard let record else { return false }

        _ = exclusiveCoordinator.releaseForWindow(token)
        do {
            try backend.closeWindow(handle: record.handle)
        } catch {
            throw ScreenCaptureWindowSupport.wrapBackendError(
                error, context: "受管窗口后端不可用"
            )
        }
        return true
    }

    // MARK: 失效

    /// 整体失效：清空活跃登记、释放独占并关闭全部后端窗口；幂等。
    /// 单窗口关闭失败不阻断其余窗口回收。返回本次关闭的窗口数量。
    @discardableResult
    public func invalidateAll() -> Int {
        lock.lock()
        if invalidated {
            lock.unlock()
            return 0
        }
        invalidated = true
        let closed = Array(records.values)
        records.removeAll()
        lock.unlock()

        _ = exclusiveCoordinator.invalidateAll()
        for record in closed {
            try? backend.closeWindow(handle: record.handle)
        }
        return closed.count
    }

    // MARK: 内部实现

    /// 绑定能力撤回（离开 granted）时整体失效并关闭全部窗口。
    private func handleStatusChange(_ snapshot: PermissionStatusSnapshot) {
        guard snapshot.capabilityID == boundCapability,
            snapshot.status != .granted else { return }
        _ = invalidateAll()
    }

    /// 注册表已失效时拒绝一切新增工作。
    private func ensureOperational() throws {
        lock.lock()
        let dead = invalidated
        lock.unlock()
        if dead {
            throw PluginError.invalidState("窗口注册表已失效，需重新装配")
        }
    }

    /// 能力当前必须为 granted；只读查询，不触发授权弹窗。
    private func ensureGranted() throws {
        try ensureOperational()
        let snapshot = statusAdapter.snapshot(for: boundCapability)
        guard snapshot.status == .granted else {
            throw PluginError.permissionDenied(
                "能力当前权限状态为 \(snapshot.status.rawValue)：\(boundCapability.rawValue)"
            )
        }
    }

    /// 签发唯一窗口令牌；已用原始值永不复用。
    private func mintToken() -> ManagedWindowToken {
        lock.lock()
        defer { lock.unlock() }
        while true {
            let raw = "window-" + UUID().uuidString.lowercased()
            guard issuedTokenIDs.insert(raw).inserted else { continue }
            if let token = try? ManagedWindowToken(raw) { return token }
        }
    }
}
