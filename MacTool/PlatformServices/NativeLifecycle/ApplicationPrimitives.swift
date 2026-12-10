//
// ApplicationPrimitives.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 应用发现、上下文与激活原语（T27-05，docs/plugin-implementation-tasks.md
// 第 4.1 节、docs/plugin-sdk-protocol.md 第 4 节）：
// - 查询须 application.observe 已获批且 granted，激活另须
//   application.activate 已获批且 granted；门禁经注入的权限状态
//   适配器只读查询，不弹窗、不新增授权 API；
// - 服务整体失效优先于权限错误：绑定能力离开 granted 或宿主调用
//   invalidateAll() 后整体粘性失效，后续查询/激活一律 invalidState
//   拒绝，需重新装配；
// - 真实系统后端留待后续装配，本文件只定义可注入缝隙，并提供显式
//   不可用的兜底实现；后端错误只透传 PluginError，其余错误收敛为
//   dependencyUnavailable。
//
// swiftlint:disable force_try
// 理由：能力常量均为已核对命名空间 ID 字面量，运行期不解析外部输入。

import Foundation
import PluginSDK

// MARK: - 能力常量

/// 应用原语受管能力 ID。字符串均为合法命名空间 ID，故在编译期常量处
/// 使用 `try!`（与 FileNetwork 能力常量一致）；运行期不解析插件输入。
public enum ApplicationCapability {
    /// 应用发现与上下文查询（枚举、按目标查询、前台应用）。
    public static let observe = try! CapabilityID("application.observe")
    /// 应用激活（目标启动/置前）。
    public static let activate = try! CapabilityID("application.activate")

    /// 本原语支持的能力集合。
    public static let supported: [CapabilityID] = [observe, activate]

    /// 是否属于本原语处理范围。
    public static func isSupported(_ capabilityID: CapabilityID) -> Bool {
        supported.contains(capabilityID)
    }
}

// MARK: - 共享校验与错误语义

/// 应用原语内部共享的校验、排序与结构化错误语义。
private enum ApplicationPrimitiveSupport {
    /// 后端错误只透传 PluginError；其余错误统一包装为 dependencyUnavailable。
    static func wrapBackendError(_ error: Error, context: String) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable(context)
    }

    /// bundleID 必须为去除首尾空白后非空且不含空白字符；返回规范化值。
    static func validatedBundleID(_ value: String, label: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw PluginError.invalidState("\(label)不能为空或包含空白字符")
        }
        return trimmed
    }

    /// 进程标识必须为正数。
    static func validatedProcessIdentifier(_ value: Int32, label: String) throws -> Int32 {
        guard value > 0 else {
            throw PluginError.invalidState("\(label)必须为正数（processIdentifier: \(value)）")
        }
        return value
    }

    /// 校验激活/查询目标：直接以枚举用例构造的畸形值在此拒绝，不触达后端。
    static func validateTarget(_ target: ApplicationActivationTarget) throws {
        switch target {
        case .bundleID(let bundleID):
            _ = try validatedBundleID(bundleID, label: "目标 bundleID")
        case .processIdentifier(let processIdentifier):
            _ = try validatedProcessIdentifier(processIdentifier, label: "目标进程标识")
        }
    }

    /// 校验后端返回的应用信息：bundleID/显示名非空，进程标识非空时为正数。
    static func validateInfo(_ info: ApplicationInfo) throws {
        _ = try validatedBundleID(info.bundleID, label: "应用 bundleID")
        guard !info.displayName
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginError.invalidState("后端返回的应用信息缺少显示名")
        }
        if let processIdentifier = info.processIdentifier {
            _ = try validatedProcessIdentifier(processIdentifier, label: "应用进程标识")
        }
    }

    /// 查询结果必须与请求目标一致（后端元数据一致性校验）。
    static func validateMatch(info: ApplicationInfo, target: ApplicationActivationTarget) throws {
        switch target {
        case .bundleID(let bundleID):
            guard info.bundleID == bundleID else {
                throw PluginError.invalidState(
                    "查询结果与目标不一致（bundleID=\(bundleID)）"
                )
            }
        case .processIdentifier(let processIdentifier):
            guard info.processIdentifier == processIdentifier else {
                throw PluginError.invalidState(
                    "查询结果与目标不一致（processIdentifier=\(processIdentifier)）"
                )
            }
        }
    }

    /// 未命中错误：注明目标类型与标识值。
    static func notFoundError(target: ApplicationActivationTarget) -> PluginError {
        PluginError.dependencyUnavailable(
            "未找到目标应用：\(target.kindName)=\(target.identifierValue)"
        )
    }

    /// 列表确定性排序：bundleID、显示名、进程标识依次升序。
    static func sortedDeterministically(
        _ infos: [ApplicationInfo]
    ) -> [ApplicationInfo] {
        infos.sorted { lhs, rhs in
            if lhs.bundleID != rhs.bundleID { return lhs.bundleID < rhs.bundleID }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName < rhs.displayName
            }
            return (lhs.processIdentifier ?? Int32.min)
                < (rhs.processIdentifier ?? Int32.min)
        }
    }
}

// MARK: - 应用值类型

/// 应用信息快照：仅 bundleID、显示名、进程标识与运行/前台标记，
/// 不含应用路径、窗口标题或正文等隐私信息。
public struct ApplicationInfo: Sendable, Hashable {
    /// 应用 bundle 标识（非空，由服务在交付前校验）。
    public let bundleID: String
    /// 应用显示名（非空，由服务在交付前校验）。
    public let displayName: String
    /// 进程标识；未运行（或后端无进程）时为 nil，非空时为正数。
    public let processIdentifier: Int32?
    /// 是否正在运行。
    public let isRunning: Bool
    /// 是否为当前前台应用。
    public let isForeground: Bool

    /// 公开构造；合法性由目录服务在接收后端元数据时统一校验。
    public init(
        bundleID: String,
        displayName: String,
        processIdentifier: Int32? = nil,
        isRunning: Bool = false,
        isForeground: Bool = false
    ) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.processIdentifier = processIdentifier
        self.isRunning = isRunning
        self.isForeground = isForeground
    }
}

/// 应用激活/查询目标：按 bundleID 或按进程标识二选一。
public enum ApplicationActivationTarget: Sendable, Hashable {
    /// 按 bundle 标识定位。
    case bundleID(String)
    /// 按进程标识定位。
    case processIdentifier(Int32)

    /// 校验构造（按 bundleID）：去除首尾空白后非空且不含空白字符，
    /// 否则抛 `PluginError`（kind: invalidState）。
    public init(bundleID: String) throws {
        self = .bundleID(
            try ApplicationPrimitiveSupport.validatedBundleID(
                bundleID, label: "目标 bundleID"
            )
        )
    }

    /// 校验构造（按进程标识）：必须为正数，
    /// 否则抛 `PluginError`（kind: invalidState）。
    public init(processIdentifier: Int32) throws {
        self = .processIdentifier(
            try ApplicationPrimitiveSupport.validatedProcessIdentifier(
                processIdentifier, label: "目标进程标识"
            )
        )
    }

    /// 目标类型名（bundleID / processIdentifier），用于结构化错误注明类型。
    public var kindName: String {
        switch self {
        case .bundleID: return "bundleID"
        case .processIdentifier: return "processIdentifier"
        }
    }

    /// 目标标识值（字符串形式）：bundleID 原值或进程标识十进制值。
    public var identifierValue: String {
        switch self {
        case .bundleID(let bundleID): return bundleID
        case .processIdentifier(let processIdentifier): return "\(processIdentifier)"
        }
    }

    /// bundleID 型目标的标识值；进程型目标为 nil。
    public var targetBundleID: String? {
        if case .bundleID(let bundleID) = self { return bundleID }
        return nil
    }

    /// 进程型目标的标识值；bundleID 型目标为 nil。
    public var targetProcessIdentifier: Int32? {
        if case .processIdentifier(let processIdentifier) = self {
            return processIdentifier
        }
        return nil
    }
}

// MARK: - 后端缝隙

/// 应用目录后端：枚举、按目标查询、激活与前台查询均经此缝隙注入。
/// 真实系统后端留待后续装配，本波次仅定义契约，测试以记录调用的
/// 假后端验证门禁、排序与激活后快照语义。
///
/// 实现约束：按目标查询未命中应返回 nil（不抛错，由服务注明目标
/// 类型转为结构化错误）；激活目标不存在或系统拒绝抛 `PluginError`；
/// 前台应用存在时返回其快照，不存在时返回 nil。
public protocol ApplicationDirectoryBackend: Sendable {
    /// 枚举全部已安装应用（含运行状态，由服务统一排序）。
    func listApplications() async throws -> [ApplicationInfo]

    /// 按目标查询应用；未命中返回 nil。
    func application(for target: ApplicationActivationTarget) async throws -> ApplicationInfo?

    /// 激活目标应用（启动或置前）；失败抛 `PluginError`。
    func activate(target: ApplicationActivationTarget) async throws

    /// 查询当前前台应用；无前台应用时返回 nil。
    func frontmostApplication() async throws -> ApplicationInfo?
}

/// 默认不可用实现：真实后端接入前显式拒绝，不伪造查询或激活结果。
public struct UnavailableApplicationDirectoryBackend: ApplicationDirectoryBackend {
    /// 公开构造。
    public init() {}

    public func listApplications() async throws -> [ApplicationInfo] {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }

    public func application(
        for target: ApplicationActivationTarget
    ) async throws -> ApplicationInfo? {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }

    public func activate(target: ApplicationActivationTarget) async throws {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }

    public func frontmostApplication() async throws -> ApplicationInfo? {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }
}

// MARK: - 应用目录服务

/// 应用发现与激活服务：双能力门禁 + 确定性排序 + 激活后快照复查。
/// 绑定能力（observe / activate）任一离开 granted 时整体失效
/// （粘性），失效后拒绝一切新工作，需由宿主重新装配。
public final class ApplicationDirectoryService: @unchecked Sendable {
    /// 查询绑定能力。
    public let observeCapability: CapabilityID = ApplicationCapability.observe
    /// 激活绑定能力。
    public let activateCapability: CapabilityID = ApplicationCapability.activate

    private let statusAdapter: SystemPermissionStateAdapter
    private let approvedCapabilities: Set<CapabilityID>
    private let backend: any ApplicationDirectoryBackend

    private let lock = NSLock()
    private var invalidated = false
    private var statusObservation: PermissionStatusObservation?

    /// 公开构造；装配时预热两个绑定能力状态缓存。
    public init(
        statusAdapter: SystemPermissionStateAdapter,
        approvedCapabilities: Set<CapabilityID>,
        backend: any ApplicationDirectoryBackend
    ) {
        self.statusAdapter = statusAdapter
        self.approvedCapabilities = approvedCapabilities
        self.backend = backend
        _ = statusAdapter.snapshot(for: ApplicationCapability.observe)
        _ = statusAdapter.snapshot(for: ApplicationCapability.activate)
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

    /// 指定能力的既有权限状态；只读缓存，不弹授权。
    public func permissionStatus(
        for capabilityID: CapabilityID
    ) async -> PermissionStatusSnapshot {
        statusAdapter.snapshot(for: capabilityID)
    }

    // MARK: 枚举与查询

    /// 枚举已安装应用（确定性排序）；未授权时拒绝且不触达后端。
    public func listApplications() async throws -> [ApplicationInfo] {
        try ensureGranted(observeCapability)
        let applications = try await validatedApplicationsFromBackend()
        return ApplicationPrimitiveSupport.sortedDeterministically(applications)
    }

    /// 枚举运行中应用（确定性排序）；未授权时拒绝且不触达后端。
    public func listRunningApplications() async throws -> [ApplicationInfo] {
        try ensureGranted(observeCapability)
        let applications = try await validatedApplicationsFromBackend()
        return ApplicationPrimitiveSupport.sortedDeterministically(
            applications.filter(\.isRunning)
        )
    }

    /// 按目标查询应用快照；未命中以 dependencyUnavailable 注明目标类型。
    public func application(
        for target: ApplicationActivationTarget
    ) async throws -> ApplicationInfo {
        try ensureGranted(observeCapability)
        try ApplicationPrimitiveSupport.validateTarget(target)
        let info = try await queryBackend(target: target)
        guard let info else {
            throw ApplicationPrimitiveSupport.notFoundError(target: target)
        }
        try ApplicationPrimitiveSupport.validateInfo(info)
        try ApplicationPrimitiveSupport.validateMatch(info: info, target: target)
        return info
    }

    /// 前台应用快照；无前台应用时合法返回 nil。
    public func frontmostApplication() async throws -> ApplicationInfo? {
        try ensureGranted(observeCapability)
        let info: ApplicationInfo?
        do {
            info = try await backend.frontmostApplication()
        } catch {
            throw ApplicationPrimitiveSupport.wrapBackendError(
                error, context: "应用目录后端不可用"
            )
        }
        if let info {
            try ApplicationPrimitiveSupport.validateInfo(info)
        }
        return info
    }

    // MARK: 激活

    /// 激活目标并返回激活后重新查询的目标快照。
    /// 激活另须 activate 能力已获批且 granted。激活后查询不到目标
    /// 以 dependencyUnavailable 注明目标类型；服务不持有逐次激活
    /// 状态，失败不残留状态、不使服务失效。
    public func activate(
        target: ApplicationActivationTarget
    ) async throws -> ApplicationInfo {
        try ensureGranted(observeCapability)
        try ensureGranted(activateCapability)
        try ApplicationPrimitiveSupport.validateTarget(target)

        do {
            try await backend.activate(target: target)
        } catch {
            throw ApplicationPrimitiveSupport.wrapBackendError(
                error, context: "应用目录后端不可用"
            )
        }

        let snapshot = try await queryBackend(target: target)
        guard let snapshot else {
            throw PluginError.dependencyUnavailable(
                "激活后目标应用已失效：\(target.kindName)=\(target.identifierValue)"
            )
        }
        try ApplicationPrimitiveSupport.validateInfo(snapshot)
        try ApplicationPrimitiveSupport.validateMatch(info: snapshot, target: target)
        return snapshot
    }

    // MARK: 失效

    /// 整体失效（粘性，幂等）：后续查询/激活一律拒绝，需重新装配。
    public func invalidateAll() {
        lock.lock()
        invalidated = true
        lock.unlock()
        statusObservation?.cancel()
    }

    // MARK: 内部实现

    /// 枚举后端并逐项校验元数据（错误结构化透传）。
    private func validatedApplicationsFromBackend() async throws -> [ApplicationInfo] {
        let applications: [ApplicationInfo]
        do {
            applications = try await backend.listApplications()
        } catch {
            throw ApplicationPrimitiveSupport.wrapBackendError(
                error, context: "应用目录后端不可用"
            )
        }
        for application in applications {
            try ApplicationPrimitiveSupport.validateInfo(application)
        }
        return applications
    }

    /// 按目标查询后端（错误结构化透传，调用方处理 nil 未命中语义）。
    private func queryBackend(
        target: ApplicationActivationTarget
    ) async throws -> ApplicationInfo? {
        do {
            return try await backend.application(for: target)
        } catch {
            throw ApplicationPrimitiveSupport.wrapBackendError(
                error, context: "应用目录后端不可用"
            )
        }
    }

    /// 绑定能力离开 granted 时整体粘性失效；重新授予不复活服务。
    private func handleStatusChange(_ snapshot: PermissionStatusSnapshot) {
        guard ApplicationCapability.isSupported(snapshot.capabilityID),
            snapshot.status != .granted else { return }
        invalidateAll()
    }

    /// 服务已失效时拒绝一切新增工作（优先于权限错误）。
    private func ensureOperational() throws {
        lock.lock()
        let dead = invalidated
        lock.unlock()
        if dead {
            throw PluginError.invalidState("应用目录服务已失效，需重新装配")
        }
    }

    /// 能力必须同时满足「已声明且已获批」与「当前 granted」；
    /// 只读查询，不触发授权弹窗。失效检查优先于权限错误。
    private func ensureGranted(_ capabilityID: CapabilityID) throws {
        try ensureOperational()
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
}

// swiftlint:enable force_try
