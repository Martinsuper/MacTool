//
// KernelOperationContext.swift
// MacTool 插件平台 · PluginKernel 模块 · Execution
//
// 内核操作上下文（T12，docs/plugin-implementation-tasks.md T12；
// docs/plugin-sdk-protocol.md 第 4、8 节）：
// - KernelOperationContext：命令执行期的 OperationContext 实现——
//   · 身份：操作 ID 与当前激活代次（RuntimeIdentity 带真实代次）；
//   · remainingBudgetMs 读取协调器实时单调剩余预算
//     （ManagedOperation.remainingBudgetMilliseconds = 截止期限 − 时钟
//     当前读数；只读，不能自行延长预算）；
//   · checkCancellation()：抛出已请求取消（kind: cancelled）；长循环
//     与分块工作必须主动检查；
//   · settings：OperationSettingsSnapshotCache 对接注入的
//     PluginSettingsStore（T13）等 SettingsAccess 实现，只读/快照
//     语义——一次操作内的重复读取返回同一份快照，操作内不提供写入；
//   · events / capabilities / resources：注入或使用内核默认实现
//     （进度静默、未路由能力与资源访问拒绝并给出明确错误）。
// - 全部成员为不可变值或 Sendable 引用；上下文可跨并发域传递。
//

import Foundation
import PluginSDK

// MARK: - 默认事件出口

/// 静默事件出口：进度通知直接丢弃（宿主尚未接入进度通道时的内核
/// 默认实现）；流式正文追加一律拒绝（流由宿主分配，插件不能自行
/// 声明任意流，docs/plugin-sdk-protocol.md 第 10 节）。
public struct SilentOperationEvents: OperationEvents, Sendable {
    /// 公开构造。
    public init() {}

    /// 进度通知：无消费者时静默丢弃（进度可合并或丢弃旧值）。
    public func progress(_ event: ProgressEvent) async {}

    /// 流式正文追加：未授权流一律拒绝（结构化错误，不静默吞掉）。
    public func append(_ text: String, to stream: StreamID) async throws {
        throw PluginError.invalidState(
            "流未由宿主分配，拒绝追加正文：\(stream.rawValue)"
        )
    }
}

// MARK: - 未路由能力出口

/// 未路由能力出口（内核默认）：T12 阶段能力代理路由尚未接入
/// （T25 能力授权与代理路由交付），此处拒绝并给出明确错误，
/// 绝不静默放行未声明的能力请求。
public struct UnroutedCapabilityClient: CapabilityClient, Sendable {
    /// 公开构造。
    public init() {}

    public func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        throw PluginError.permissionDenied(
            "能力代理未路由（内核默认拒绝）：\(definition.capabilityID.rawValue)",
            operationID: operation.identity.operationID
        )
    }
}

// MARK: - 未路由资源出口

/// 未路由资源出口（内核默认）：T12 阶段资源对象与租约尚未接入
/// （T23/T24 交付），此处拒绝并给出明确错误。
public struct UnroutedResourceAccess: ResourceAccess, Sendable {
    /// 公开构造。
    public init() {}

    public func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        throw Self.unavailable(operation)
    }

    public func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        throw Self.unavailable(operation)
    }

    public func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        throw Self.unavailable(operation)
    }

    public func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        throw Self.unavailable(operation)
    }

    public func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        throw Self.unavailable(operation)
    }

    public func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        throw Self.unavailable(operation)
    }

    private static func unavailable(_ operation: any OperationContext) -> PluginError {
        PluginError.permissionDenied(
            "资源访问未路由（内核默认拒绝）",
            operationID: operation.identity.operationID
        )
    }
}

// MARK: - 操作级配置快照

/// 操作级配置快照缓存：对接注入的 PluginSettingsStore（T13）等
/// `SettingsAccess` 实现，落实"一次操作以一次快照为准"的只读语义
/// （docs/plugin-sdk-protocol.md 第 4 节）：
/// - 同一路由在操作内只读取一次底层存储，后续读取返回缓存快照
///   （配置变化从后续操作生效）；
/// - 操作上下文内不提供写入：update 一律拒绝（配置写入经由宿主
///   设置通道或下一次操作的显式请求）。
public final class OperationSettingsSnapshotCache: SettingsAccess, @unchecked Sendable {
    private let store: any SettingsAccess
    private let lock = NSLock()
    private var cache: [String: SettingsSnapshot] = [:]

    /// 公开构造：注入底层配置存储。
    public init(store: any SettingsAccess) {
        self.store = store
    }

    /// 读取一次操作快照：同路由操作内只读一次底层存储。
    public func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        if let cached = Self.cachedSnapshot(in: self, forKey: route.rawValue) {
            return cached
        }
        let fresh = try await store.snapshot(as: route)
        self.storeSnapshot(fresh, forKey: route.rawValue)
        return fresh
    }

    /// 读取缓存（同步助手：锁调用不直接出现在异步上下文）。
    private static func cachedSnapshot(
        in cache: OperationSettingsSnapshotCache, forKey key: String
    ) -> SettingsSnapshot? {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.cache[key]
    }

    /// 写入缓存（同步助手）。
    private func storeSnapshot(_ snapshot: SettingsSnapshot, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        cache[key] = snapshot
    }

    /// 操作上下文内配置只读：写入一律拒绝（结构化错误，不静默覆盖）。
    public func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        throw PluginError.invalidState(
            "操作上下文内配置为只读快照语义，拒绝写入（路由 \(route.rawValue)）"
        )
    }
}

// MARK: - 内核操作上下文

/// 内核侧操作上下文：命令执行期交给 Handler 的 OperationContext 实现。
/// remainingBudgetMs 经操作句柄读取协调器实时单调剩余预算；
/// checkCancellation() 抛出已请求取消（取消确认不是终态，最终裁决
/// 仍由协调器单一终态提交负责）。
public struct KernelOperationContext: OperationContext {
    /// 操作身份（操作 ID；根操作无父操作）。
    public let identity: OperationIdentity
    /// 运行身份（宿主会话 + 当前激活代次）。
    public let runtime: RuntimeIdentity
    /// 进度与流式正文出口。
    public let events: any OperationEvents
    /// 系统能力代理。
    public let capabilities: any CapabilityClient
    /// 资源句柄与数据租约访问。
    public let resources: any ResourceAccess
    /// 配置快照访问（只读/快照语义）。
    public let settings: any SettingsAccess

    private let operation: ManagedOperation<JSONValue>

    /// 公开构造。
    public init(
        identity: OperationIdentity,
        runtime: RuntimeIdentity,
        operation: ManagedOperation<JSONValue>,
        settings: any SettingsAccess,
        events: any OperationEvents,
        capabilities: any CapabilityClient,
        resources: any ResourceAccess
    ) {
        self.identity = identity
        self.runtime = runtime
        self.operation = operation
        self.settings = settings
        self.events = events
        self.capabilities = capabilities
        self.resources = resources
    }

    /// 剩余毫秒预算（实时读取协调器单调剩余预算；只读，不能延长）。
    public var remainingBudgetMs: Int64 {
        operation.remainingBudgetMilliseconds
    }

    /// 检查取消：已请求取消时抛 `PluginError`（kind: cancelled）。
    /// 长循环和分块工作必须主动调用；取消后释放资源但不提交成功。
    public func checkCancellation() throws {
        if operation.isCancellationRequested {
            throw PluginError.cancelled(
                "操作已被取消（协作检查点）",
                operationID: identity.operationID
            )
        }
    }
}
