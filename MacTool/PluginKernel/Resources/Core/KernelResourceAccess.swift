//
// KernelResourceAccess.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Core
//
// 内核资源访问引擎与插件绑定入口（docs/plugin-implementation-tasks.md
// T23；docs/plugin-sdk-protocol.md 第 4、8.1、11 节）：
// - KernelResourceAccess：资源对象存储 + 租约追踪的统一引擎，实现
//   create/read/write/seal/retain/release 全链路；调用者身份由宿主
//   注入（不接受插件自报身份）；可选作用域解析器把租约令牌
//   （ScopeTrackedToken(lease:)）与释放器登记到 `ManagedPluginScope`；
// - ScopedResourceAccess：绑定单一插件命名空间的 `ResourceAccess`
//   契约实现（宿主路由层按插件构造，T24 分块资源通信复用）；
// - handoffToResultScope：结果作用域交接（Hand-off Before Producer
//   Release）——宿主在生产者操作内为接收者签发新租约并登记到其
//   结果作用域；生产者随后失败 / 崩溃 / 关闭作用域只会释放其自身
//   租约，绝不会误删仍被消费者持有的活跃输出资源；
// - verifyContent / fullContent：为 T24 提供内容校验与字节切片读写
//   的内核侧辅助。
//

import Foundation
import PluginSDK

// MARK: - 输出交接请求

/// 输出交接请求：宿主在生产者操作内为接收者签发结果作用域租约。
/// 交接必须先于生产者释放（不能先结束操作再导出已失效句柄）。
public struct ResourceHandoffRequest: Sendable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 生产者当前有效租约（用于校验资源与读访问）。
    public let sourceLeaseID: LeaseID
    /// 接收者插件命名空间 ID（由宿主裁决，插件不能自行改写）。
    public let targetPluginID: PluginID
    /// 接收者操作标识。
    public let targetOperationID: OperationID
    /// 交接用途（非空，≤ 128 码点）。
    public let purpose: String
    /// 接收者租约时长毫秒（nil 表示不设期限）。
    public let requestedDurationMilliseconds: Int64?
    /// 接收者的结果作用域（租约令牌与释放器登记于此；可缺省）。
    public let targetScope: ManagedPluginScope?

    /// 公开构造：purpose 非空且 ≤ 128 码点、时长（出现时）≥ 1 毫秒。
    public init(
        resourceID: ResourceID,
        sourceLeaseID: LeaseID,
        targetPluginID: PluginID,
        targetOperationID: OperationID,
        purpose: String,
        requestedDurationMilliseconds: Int64? = nil,
        targetScope: ManagedPluginScope? = nil
    ) throws {
        guard !purpose.isEmpty else {
            throw PluginError.invalidState("交接用途不能为空")
        }
        guard purpose.unicodeScalars.count <= 128 else {
            throw PluginError.invalidState("交接用途超过 128 码点")
        }
        if let requestedDurationMilliseconds, requestedDurationMilliseconds < 1 {
            throw PluginError.invalidState("交接租约时长必须 ≥ 1 毫秒")
        }
        self.resourceID = resourceID
        self.sourceLeaseID = sourceLeaseID
        self.targetPluginID = targetPluginID
        self.targetOperationID = targetOperationID
        self.purpose = purpose
        self.requestedDurationMilliseconds = requestedDurationMilliseconds
        self.targetScope = targetScope
    }
}

// MARK: - 内核资源访问引擎

/// 资源对象存储 + 租约追踪的统一引擎：全部状态在两个 actor 内，
/// 本类自身无可变状态（Sendable）。线程安全。
public final class KernelResourceAccess: Sendable, CustomStringConvertible {
    /// 作用域解析器：按（插件，操作）返回宿主登记的运行作用域；
    /// 返回 nil 表示该操作未绑定作用域（不登记租约令牌）。
    public typealias ScopeResolver =
        @Sendable (_ pluginID: PluginID, _ operationID: OperationID)
            async -> ManagedPluginScope?

    /// 资源对象存储（配额、摘要、溢出落盘）。
    public let store: ResourceObjectStore
    /// 租约追踪（归属、过期、引用计数）。
    public let tracker: ResourceLeaseTracker

    private let scopeResolver: ScopeResolver?
    private let defaultLeaseDurationMilliseconds: Int64?

    /// 公开构造：`defaultLeaseDurationMilliseconds` 为 create 签发
    /// 租约的缺省时长（nil 表示不设期限）。
    public init(
        store: ResourceObjectStore,
        tracker: ResourceLeaseTracker,
        scopeResolver: ScopeResolver? = nil,
        defaultLeaseDurationMilliseconds: Int64? = nil
    ) {
        self.store = store
        self.tracker = tracker
        self.scopeResolver = scopeResolver
        self.defaultLeaseDurationMilliseconds = defaultLeaseDurationMilliseconds
    }

    public var description: String {
        "KernelResourceAccess(store: \(store), tracker: \(tracker))"
    }

    // MARK: 租约签发与作用域登记

    /// 登记租约令牌与释放器到持有者的 `ManagedPluginScope`；作用域
    /// 正在关闭或已关闭时立即回收刚签发的租约（配额与数据不外泄）。
    private func registerInScope(
        scope: ManagedPluginScope, snapshot: ResourceLeaseSnapshot
    ) async throws {
        do {
            try await scope.track(
                token: try ScopeTrackedToken(lease: snapshot.leaseID),
                releaser: { [tracker] in
                    _ = await tracker.release(
                        resourceID: snapshot.resourceID, leaseID: snapshot.leaseID
                    )
                }
            )
        } catch {
            await tracker.release(
                resourceID: snapshot.resourceID, leaseID: snapshot.leaseID
            )
            throw error
        }
    }

    /// 解析作用域并登记（解析结果为 nil 时跳过）。
    private func resolveAndRegister(
        pluginID: PluginID, operationID: OperationID, snapshot: ResourceLeaseSnapshot
    ) async throws {
        if let scope = await scopeResolver?(pluginID, operationID) {
            try await registerInScope(scope: scope, snapshot: snapshot)
        }
    }

    // MARK: create

    /// 创建可写资源：存储层预留配额 → 租约签发（登记作用域）→ 返回
    /// 租约；任一步失败即回滚（销毁对象 / 释放租约），不泄露占位。
    public func create(
        _ request: ResourceCreateRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> ResourceLease {
        let operationID = operation.identity.operationID
        let resourceID = try ResourceID("res-\(UUID().uuidString)")
        let leaseID = try LeaseID("lease-\(UUID().uuidString)")
        try await store.create(
            resourceID: resourceID,
            ownerPluginID: ownerPluginID,
            purpose: request.purpose,
            media: request.media,
            expectedByteLength: request.expectedByteLength
        )
        do {
            let snapshot = try await tracker.issue(
                leaseID: leaseID,
                resourceID: resourceID,
                ownerPluginID: ownerPluginID,
                operationID: operationID,
                access: .writable,
                durationMilliseconds: defaultLeaseDurationMilliseconds
            )
            try await resolveAndRegister(
                pluginID: ownerPluginID, operationID: operationID, snapshot: snapshot
            )
        } catch {
            await tracker.release(resourceID: resourceID, leaseID: leaseID)
            await store.destroy(resourceID: resourceID)
            throw error
        }
        let expiresIn = await tracker.expiresInMilliseconds(leaseID: leaseID)
        return try ResourceLease(
            resourceID: resourceID,
            leaseID: leaseID,
            access: .writable,
            byteLength: 0,
            expiresInMs: expiresIn
        )
    }

    // MARK: read

    /// 有界读取：校验归属与有效期后按偏移读取切片（密封与创建中的
    /// 资源均可读；返回带 SHA-256 摘要与结束标志的块）。
    public func read(
        _ request: ResourceReadRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        _ = try await tracker.authorize(
            pluginID: ownerPluginID,
            operationID: operation.identity.operationID,
            resourceID: request.resourceID,
            leaseID: request.leaseID
        )
        let slice = try await store.read(
            resourceID: request.resourceID,
            offset: request.offset,
            maxLength: request.length
        )
        return try ResourceReadChunk(
            data: slice.data,
            sha256: ResourceObjectStore.sha256Hex(slice.data),
            isFinal: slice.isFinal
        )
    }

    // MARK: write

    /// 顺序追加写入并逐块校验摘要；已密封资源拒绝再次写入
    /// （invalidState）。
    public func write(
        _ request: ResourceWriteRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        let lease = try await tracker.authorize(
            pluginID: ownerPluginID,
            operationID: operation.identity.operationID,
            resourceID: request.resourceID,
            leaseID: request.leaseID
        )
        guard lease.access == .writable else {
            throw ResourceObjectError.invalidState("已密封资源拒绝再次写入")
        }
        let committed = try await store.append(
            resourceID: request.resourceID,
            offset: request.offset,
            data: request.data,
            chunkSHA256: request.sha256
        )
        return try ResourceWriteConfirmation(committedOffset: committed)
    }

    // MARK: seal

    /// 校验总长度与完整摘要，产出不可变只读资源；资源全部租约翻转为
    /// 只读，之后一切写入（含原 writable 租约）都被拒绝。
    public func seal(
        _ request: ResourceSealRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> SealedResource {
        let lease = try await tracker.authorize(
            pluginID: ownerPluginID,
            operationID: operation.identity.operationID,
            resourceID: request.resourceID,
            leaseID: request.leaseID
        )
        guard lease.access == .writable else {
            throw ResourceObjectError.invalidState("资源已密封，拒绝再次 seal")
        }
        let sealed = try await store.seal(
            resourceID: request.resourceID,
            totalByteLength: request.totalByteLength,
            sha256: request.sha256
        )
        await tracker.markReadOnly(resourceID: request.resourceID)
        return try SealedResource(
            resourceID: request.resourceID,
            byteLength: sealed.byteLength,
            sha256: sealed.sha256
        )
    }

    // MARK: retain

    /// 在自身获准持有范围内签发延长租约（不能改写 owner）；新租约
    /// 同样向持有者作用域登记租约令牌与释放器。
    public func retain(
        _ request: ResourceRetainRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        let operationID = operation.identity.operationID
        let snapshot = try await tracker.retain(
            resourceID: request.resourceID,
            leaseID: request.leaseID,
            pluginID: ownerPluginID,
            operationID: operationID,
            durationMilliseconds: request.requestedDurationMs
        )
        try await resolveAndRegister(
            pluginID: ownerPluginID, operationID: operationID, snapshot: snapshot
        )
        let expiresIn = await tracker.expiresInMilliseconds(leaseID: snapshot.leaseID)
        return try ResourceRetainedLease(newLeaseID: snapshot.leaseID, expiresInMs: expiresIn)
    }

    // MARK: release

    /// 释放租约（幂等）：未知租约返回 false；归属越权（跨插件 /
    /// 跨操作）抛 permissionDenied。引用计数归零才销毁底层数据。
    public func release(
        _ request: ResourceReleaseRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> Bool {
        guard let snapshot = await tracker.leaseSnapshot(
            resourceID: request.resourceID, leaseID: request.leaseID
        ) else {
            return false
        }
        guard snapshot.ownerPluginID == ownerPluginID else {
            throw ResourceObjectError.permissionDenied(
                "跨插件释放未授权：租约归属 \(snapshot.ownerPluginID.rawValue)"
            )
        }
        guard snapshot.operationID == operation.identity.operationID else {
            throw ResourceObjectError.permissionDenied(
                "跨操作释放未授权：租约签发于 \(snapshot.operationID.rawValue)"
            )
        }
        return await tracker.release(
            resourceID: request.resourceID, leaseID: request.leaseID
        )
    }

    // MARK: 结果作用域交接（Hand-off Before Producer Release）

    /// 宿主在生产者操作内为接收者签发结果作用域租约：生产者源租约
    /// 必须仍然有效；新租约绑定接收者（插件 / 操作）并向其结果作用域
    /// 登记租约令牌与释放器。生产者随后的失败 / 崩溃 / 作用域关闭只
    /// 释放其自身租约，不误删已交接的输出资源。
    public func handoffToResultScope(
        _ request: ResourceHandoffRequest,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async throws -> ResourceLease {
        let source = try await tracker.authorize(
            pluginID: ownerPluginID,
            operationID: operation.identity.operationID,
            resourceID: request.resourceID,
            leaseID: request.sourceLeaseID
        )
        let leaseID = try LeaseID("lease-\(UUID().uuidString)")
        let snapshot = try await tracker.issue(
            leaseID: leaseID,
            resourceID: request.resourceID,
            ownerPluginID: request.targetPluginID,
            operationID: request.targetOperationID,
            access: source.access,
            durationMilliseconds: request.requestedDurationMilliseconds
                ?? defaultLeaseDurationMilliseconds
        )
        if let targetScope = request.targetScope {
            do {
                try await registerInScope(scope: targetScope, snapshot: snapshot)
            } catch {
                throw error
            }
        }
        let expiresIn = await tracker.expiresInMilliseconds(leaseID: leaseID)
        let byteLength = await store.snapshot(resourceID: request.resourceID)?.byteLength
        return try ResourceLease(
            resourceID: request.resourceID,
            leaseID: leaseID,
            access: snapshot.access,
            byteLength: byteLength,
            expiresInMs: expiresIn
        )
    }

    // MARK: T24 辅助（内容校验与字节读取）

    /// 校验对象总长度与完整 SHA-256（T24 seal 前置校验复用）；对象
    /// 不存在抛 resourceExpired，长度或摘要不匹配抛 invalidState。
    public func verifyContent(
        resourceID: ResourceID, expectedByteLength: Int64, expectedSHA256: String
    ) async throws {
        guard let snapshot = await store.snapshot(resourceID: resourceID) else {
            throw ResourceObjectError.resourceExpired("资源对象不存在或已销毁")
        }
        guard snapshot.byteLength == expectedByteLength else {
            throw ResourceObjectError.invalidState(
                "内容长度校验失败：预期 \(expectedByteLength)，"
                    + "实际 \(snapshot.byteLength)"
            )
        }
        let digest = ResourceObjectStore.sha256Hex(
            try await store.readFullContent(resourceID: resourceID)
        )
        guard digest == expectedSHA256 else {
            throw ResourceObjectError.invalidState(
                "SHA-256 摘要校验失败：内容被篡改或摘要错误"
            )
        }
    }

    /// 读取完整内容（小对象辅助；T24 与测试复用，大对象走有界分块）。
    public func fullContent(resourceID: ResourceID) async throws -> Data {
        try await store.readFullContent(resourceID: resourceID)
    }
}

// MARK: - 插件绑定入口

/// 绑定单一插件命名空间的资源访问实现：实现 `PluginSDK.ResourceAccess`
/// 契约；调用者插件身份由宿主在构造时注入，插件不能自报身份。
public struct ScopedResourceAccess: ResourceAccess, Sendable {
    /// 绑定的插件命名空间 ID。
    public let pluginID: PluginID
    private let engine: KernelResourceAccess

    /// 公开构造。
    public init(pluginID: PluginID, engine: KernelResourceAccess) {
        self.pluginID = pluginID
        self.engine = engine
    }

    public func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        try await engine.create(request, ownerPluginID: pluginID, operation: operation)
    }

    public func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        try await engine.read(request, ownerPluginID: pluginID, operation: operation)
    }

    public func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        try await engine.write(request, ownerPluginID: pluginID, operation: operation)
    }

    public func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        try await engine.seal(request, ownerPluginID: pluginID, operation: operation)
    }

    public func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        try await engine.retain(request, ownerPluginID: pluginID, operation: operation)
    }

    public func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        try await engine.release(request, ownerPluginID: pluginID, operation: operation)
    }

    /// 结果作用域交接便捷入口（调用者为生产者插件）。
    public func handoffToResultScope(
        _ request: ResourceHandoffRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        try await engine.handoffToResultScope(
            request, ownerPluginID: pluginID, operation: operation
        )
    }
}
