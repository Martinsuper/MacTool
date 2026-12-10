//
// TrackedDoubles.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 与 PluginScope / NativeLifecycleAccess / ResourceAccess 衔接的
// 跟踪型测试替身（自动在 ResourceCounter 记账）：
// - TrackedTestScope：令牌与任务计数，关闭后按公开契约拒绝新增；
// - TrackedTestLifecycleAccess：监听/热键令牌签发即计数并绑定作用
//   域，显式 release 回收（宿主兜底回收的测试模拟）；
// - TrackedTestResourceAccess：租约签发与释放自动计数并记录调用；
// - 命名独立于 PublicSDKDoubles.swift 的既有替身，不发生符号冲突。
//

import CoreTypes
import Foundation
import PluginSDK

// MARK: - 作用域替身

/// 跟踪型作用域替身：令牌与任务自动计入 ResourceCounter；
/// 关闭后按公开契约拒绝新增令牌与任务（关闭幂等）。
public actor TrackedTestScope: PluginScope {
    /// 关联的资源计数器。
    public let counter: ResourceCounter
    /// 已登记令牌（未释放）。
    public private(set) var tokens: [ScopeTrackedToken] = []
    /// 是否已关闭。
    public private(set) var isClosed = false
    /// close 调用次数（幂等只计首次）。
    public private(set) var closeCount = 0
    /// 累计 spawn 的任务数。
    public private(set) var spawnedTaskCount = 0

    private var spawnedSequence = 0

    /// 公开构造。
    public init(counter: ResourceCounter) {
        self.counter = counter
    }

    public func track(token: ScopeTrackedToken) async throws {
        guard !isClosed else {
            throw PluginError.invalidState("作用域已关闭，拒绝新增令牌")
        }
        tokens.append(token)
        counter.acquire(Self.category(for: token.kind), identifier: token.identifier)
    }

    public func spawn(operation: @Sendable () async throws -> Void) async throws {
        guard !isClosed else {
            throw PluginError.invalidState("作用域已关闭，拒绝新增任务")
        }
        spawnedSequence += 1
        spawnedTaskCount += 1
        let taskIdentifier = "scope-task-\(spawnedSequence)"
        counter.acquire(.task, identifier: taskIdentifier)
        defer { counter.release(.task, identifier: taskIdentifier) }
        try await operation()
    }

    public func close() async {
        if !isClosed {
            isClosed = true
            closeCount += 1
        }
    }

    /// 观测/清理辅助：释放全部已登记令牌的计数（模拟宿主兜底回收）。
    public func releaseTrackedTokens() {
        for token in tokens {
            counter.release(Self.category(for: token.kind), identifier: token.identifier)
        }
        tokens.removeAll()
    }

    /// 作用域令牌类别 → 资源计数类别。
    public static func category(for kind: ScopeTokenKind) -> TrackedResourceCategory {
        switch kind {
        case .listener: return .subscription
        case .hotkey: return .hotkey
        case .window: return .window
        case .lease: return .lease
        case .task: return .task
        }
    }
}

// MARK: - 生命周期替身

/// 跟踪型生命周期替身：监听/热键令牌签发即计入 ResourceCounter，
/// 并绑定注入的 PluginScope；显式 release 回收（宿主兜底回收模拟）。
/// 支持权限快照注入与订阅能力拒绝注入。
public actor TrackedTestLifecycleAccess: NativeLifecycleAccess {
    /// 关联的资源计数器。
    public let counter: ResourceCounter
    /// 已签发令牌：令牌 rawValue → 类别（订阅种类或 "hotkey"）。
    public private(set) var issuedTokens: [String: String] = [:]

    private let scope: (any PluginScope)?
    private var permissionSnapshot: PermissionStatusSnapshot
    private var deniedCapabilities: Set<String> = []
    private var tokenSequence = 0

    /// 公开构造：scope 可缺省（缺省时令牌只计数、不绑定作用域）。
    public init(
        counter: ResourceCounter,
        scope: (any PluginScope)? = nil,
        permissionStatus: PermissionStatusSnapshot
    ) {
        self.counter = counter
        self.scope = scope
        self.permissionSnapshot = permissionStatus
    }

    // MARK: 注入

    /// 更新权限快照。
    public func setPermissionStatus(_ snapshot: PermissionStatusSnapshot) {
        permissionSnapshot = snapshot
    }

    /// 注入订阅能力拒绝。
    public func deny(capabilityID: CapabilityID) {
        deniedCapabilities.insert(capabilityID.rawValue)
    }

    /// 清空全部拒绝注入。
    public func clearDenials() {
        deniedCapabilities.removeAll()
    }

    // MARK: NativeLifecycleAccess

    public func permissionStatus() async -> PermissionStatusSnapshot {
        permissionSnapshot
    }

    public func subscribe(
        descriptor: LifecycleSubscriptionDescriptor
    ) async throws -> LifecycleToken {
        guard !deniedCapabilities.contains(descriptor.capabilityID.rawValue) else {
            throw PluginError.permissionDenied(
                "监听能力未获批：\(descriptor.capabilityID.rawValue)"
            )
        }
        tokenSequence += 1
        let token = try LifecycleToken("listen-\(tokenSequence)")
        counter.acquire(.subscription, identifier: token.rawValue)
        issuedTokens[token.rawValue] = descriptor.kind.rawValue
        if let scope {
            try await scope.track(token: try ScopeTrackedToken(listener: token))
        }
        return token
    }

    public func registerHotkey(binding: DynamicHotkeyBinding) async throws -> LifecycleToken {
        tokenSequence += 1
        let token = try LifecycleToken("hotkey-\(tokenSequence)")
        counter.acquire(.hotkey, identifier: token.rawValue)
        issuedTokens[token.rawValue] = "hotkey"
        if let scope {
            try await scope.track(token: try ScopeTrackedToken(hotkey: token))
        }
        return token
    }

    // MARK: 回收

    /// 显式回收令牌（幂等；同时核销订阅与热键计数）。
    public func release(token: LifecycleToken) async {
        guard issuedTokens.removeValue(forKey: token.rawValue) != nil else { return }
        counter.release(.subscription, identifier: token.rawValue)
        counter.release(.hotkey, identifier: token.rawValue)
    }

    /// 回收全部已签发令牌。
    public func releaseAll() async {
        let rawValues = Array(issuedTokens.keys)
        for rawValue in rawValues {
            issuedTokens.removeValue(forKey: rawValue)
            counter.release(.subscription, identifier: rawValue)
            counter.release(.hotkey, identifier: rawValue)
        }
    }
}

// MARK: - 资源替身

/// 跟踪型资源访问替身：租约签发与释放自动计入 ResourceCounter；
/// 记录各方法调用；读取返回预置块数据（默认空数据 + 空串摘要）。
public actor TrackedTestResourceAccess: ResourceAccess {
    /// 关联的资源计数器。
    public let counter: ResourceCounter
    /// 当前未释放的租约标识。
    public private(set) var openLeaseIDs: Set<String> = []
    /// create 调用记录。
    public private(set) var createRequests: [ResourceCreateRequest] = []
    /// read 调用记录。
    public private(set) var readRequests: [ResourceReadRequest] = []
    /// write 调用记录。
    public private(set) var writeRequests: [ResourceWriteRequest] = []
    /// seal 调用记录。
    public private(set) var sealRequests: [ResourceSealRequest] = []
    /// retain 调用记录。
    public private(set) var retainRequests: [ResourceRetainRequest] = []
    /// release 调用记录。
    public private(set) var releaseRequests: [ResourceReleaseRequest] = []

    private let cannedChunkData: Data
    private var createSequence = 0
    private var retainSequence = 0

    /// 公开构造：cannedChunkData 为 read 返回的预置块数据。
    public init(counter: ResourceCounter, cannedChunkData: Data = Data()) {
        self.counter = counter
        self.cannedChunkData = cannedChunkData
    }

    public func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        createRequests.append(request)
        createSequence += 1
        let lease = try ResourceLease(
            resourceID: try ResourceID("res-\(createSequence)"),
            leaseID: try LeaseID("lease-\(createSequence)"),
            access: .writable,
            byteLength: request.expectedByteLength,
            expiresInMs: 60_000
        )
        counter.acquire(.lease, identifier: lease.leaseID.rawValue)
        openLeaseIDs.insert(lease.leaseID.rawValue)
        return lease
    }

    public func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        readRequests.append(request)
        return try ResourceReadChunk(
            data: cannedChunkData,
            sha256: TestKitDigest.sha256Hex(cannedChunkData),
            isFinal: true
        )
    }

    public func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        writeRequests.append(request)
        return try ResourceWriteConfirmation(
            committedOffset: request.offset + Int64(request.data.count)
        )
    }

    public func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        sealRequests.append(request)
        return try SealedResource(
            resourceID: request.resourceID,
            byteLength: request.totalByteLength,
            sha256: request.sha256
        )
    }

    public func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        retainRequests.append(request)
        retainSequence += 1
        let newLeaseID = try LeaseID("lease-retained-\(retainSequence)")
        counter.acquire(.lease, identifier: newLeaseID.rawValue)
        openLeaseIDs.insert(newLeaseID.rawValue)
        return try ResourceRetainedLease(
            newLeaseID: newLeaseID,
            expiresInMs: request.requestedDurationMs
        )
    }

    public func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        releaseRequests.append(request)
        let released = counter.release(.lease, identifier: request.leaseID.rawValue)
        if released {
            openLeaseIDs.remove(request.leaseID.rawValue)
        }
        return released
    }
}
