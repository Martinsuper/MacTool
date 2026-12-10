//
// ResourceObjectLeaseTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T23 资源对象与租约单元测试（docs/plugin-implementation-tasks.md
// T23；docs/plugin-sdk-protocol.md 第 11、12 节）：
// - 写入 → 密封（不可变拒绝二次写入）→ SHA-256 篡改校验拒绝 →
//   读取完整内容与 verifyContent；
// - 跨操作 / 跨插件未授权访问拒绝（permissionDenied）；释放后或
//   虚时钟过期句柄访问拒绝（resourceExpired）；
// - 配额超限拒绝（quotaExceeded，失败不泄露占位）及释放后配额
//   复用；大对象溢出临时目录后释放彻底删除文件；
// - 结果交接保护：生产者生成并写入资源 → 消费者 / 结果作用域在
//   生产者释放前完成交接（handoff）→ 随后生产者崩溃 / 关闭作用域
//   → 资源数据完整存活且消费者可正常读取 → 最后一个持有者释放后
//   数据销毁、配额、文件与 ResourceCounter.assertNoLeaks() 全部归零。
// 时间推进全部使用 T07 TestKit VirtualClock，严禁真实 Task.sleep。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（本地最小实现，避免跨文件耦合）

/// 静默事件替身。
actor QuietEventsDouble: OperationEvents {
    func progress(_ event: ProgressEvent) async {}
    func append(_ text: String, to stream: StreamID) async throws {}
}

/// 静默能力替身。
actor SilentCapabilityDouble: CapabilityClient {
    func request(
        definition: CapabilityDefinition, input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        .object([:])
    }
}

/// 静默配置替身。
actor QuietSettingsDouble: SettingsAccess {
    func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        try SettingsSnapshot(route: route, revision: 1, values: .object([:]))
    }

    func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        throw PluginError.invalidState("测试替身不支持配置写入")
    }
}

/// 静默资源替身（仅用于满足 OperationContext.resources 字段）。
actor UnusedResourceAccessDouble: ResourceAccess {
    func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }
}

// MARK: - 时钟与记账适配器

/// 虚拟时钟的 OperationClock 适配器（时间推进完全由 advance 驱动）。
private final class ResourceTestOperationClock: OperationClock, @unchecked Sendable {
    let clock: VirtualClock

    init(_ clock: VirtualClock) {
        self.clock = clock
    }

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds: Int64, identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        let timer = clock.scheduleTimer(
            deadlineMilliseconds: deadlineMilliseconds,
            identifier: identifier,
            callback: fire
        )
        return ResourceTestOperationDeadlineHandle(timer: timer)
    }
}

/// 虚拟定时器的期限句柄包装。
private struct ResourceTestOperationDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 租约生命周期观察者：把租约签发/释放映射到 ResourceCounter 记账。
final class LeaseCounterObserver: ResourceLeaseLifecycleObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func leaseDidIssue(_ snapshot: ResourceLeaseSnapshot) async {
        counter.acquire(.lease, identifier: snapshot.leaseID.rawValue)
    }

    func leaseDidRelease(_ snapshot: ResourceLeaseSnapshot) async {
        counter.release(.lease, identifier: snapshot.leaseID.rawValue)
    }
}

/// 作用域回收观察者：把租约令牌事件映射到 ResourceCounter 记账。
final class LeaseScopeObserver: ManagedScopeReclaimObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func scopeDidTrackToken(_ token: ScopeTrackedToken) async {
        guard token.kind == .lease else { return }
        counter.acquire(.lease, identifier: token.identifier)
    }

    func scopeDidReleaseToken(_ token: ScopeTrackedToken) async {
        guard token.kind == .lease else { return }
        counter.release(.lease, identifier: token.identifier)
    }

    func scopeDidResidualToken(_ token: ScopeTrackedToken) async {}
    func scopeDidSpawnTask(identifier: String?) async {}
    func scopeDidFinishTask(identifier: String?, timedOut: Bool) async {}
}

// MARK: - 测试主体

final class ResourceObjectLeaseTests: XCTestCase {
    // MARK: 夹具

    /// 引擎夹具：存储 + 租约追踪 + 可选作用域解析器。
    struct EngineFixture {
        let counter: ResourceCounter
        let clock: VirtualClock
        let store: ResourceObjectStore
        let engine: KernelResourceAccess
        let pluginA: PluginID
        let pluginB: PluginID

        var accessA: ScopedResourceAccess {
            ScopedResourceAccess(pluginID: pluginA, engine: engine)
        }

        var accessB: ScopedResourceAccess {
            ScopedResourceAccess(pluginID: pluginB, engine: engine)
        }

        /// 组装操作上下文（操作 ID 由调用方指定）。
        func context(_ operationRaw: String) throws -> StaticOperationContext {
            try StaticOperationContext(
                identity: OperationIdentity(
                    operationID: try OperationID(operationRaw)
                ),
                runtime: RuntimeIdentity(
                    sessionID: try SessionID("session-a"),
                    generation: try GenerationID("gen-a")
                ),
                remainingBudgetMs: ProtocolDeadlines.commandMs,
                events: QuietEventsDouble(),
                capabilities: SilentCapabilityDouble(),
                resources: UnusedResourceAccessDouble(),
                settings: QuietSettingsDouble()
            )
        }
    }

    /// 构造引擎夹具；`scopeRegistry` 的键为 "pluginID|operationID"。
    private func makeFixture(
        limits: ResourceObjectLimits = .defaults,
        spillDirectoryURL: URL? = nil,
        scopeRegistry: [String: ManagedPluginScope] = [:]
    ) throws -> EngineFixture {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let counter = ResourceCounter()
        let store = ResourceObjectStore(
            limits: limits, spillDirectoryURL: spillDirectoryURL
        )
        let tracker = ResourceLeaseTracker(
            clock: ResourceTestOperationClock(clock),
            observer: LeaseCounterObserver(counter: counter),
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            }
        )
        let engine = KernelResourceAccess(
            store: store,
            tracker: tracker,
            scopeResolver: scopeRegistry.isEmpty
                ? nil
                : { @Sendable pluginID, operationID in
                    scopeRegistry["\(pluginID.rawValue)|\(operationID.rawValue)"]
                }
        )
        return EngineFixture(
            counter: counter,
            clock: clock,
            store: store,
            engine: engine,
            pluginA: try PluginID("com.example.plugin-a"),
            pluginB: try PluginID("com.example.plugin-b")
        )
    }

    /// 创建资源并写入全部块（块摘要自动计算），返回生产者租约与完整内容。
    /// `expectedByteLength` 缺省按全部块字节数预留；可显式多预留
    /// （如校验类写入需要在配额内触达摘要校验）。
    private func createAndWrite(
        _ access: ScopedResourceAccess,
        operation: StaticOperationContext,
        chunks: [Data],
        expectedByteLength: Int64? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (lease: ResourceLease, content: Data) {
        let expected = try XCTUnwrap(
            expectedByteLength ?? Int64(chunks.reduce(0) { $0 + $1.count }),
            "预计长度必须为非负数"
        )
        let lease = try await access.create(
            ResourceCreateRequest(
                purpose: "T23 测试资源",
                media: ResourceMediaMetadata(
                    json: .object(["mediaType": .string("application/octet-stream")]),
                    path: .root
                ),
                expectedByteLength: expected
            ),
            operation: operation
        )
        var offset = Int64(0)
        for chunk in chunks {
            let confirmation = try await access.write(
                ResourceWriteRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: offset,
                    data: chunk,
                    sha256: ResourceObjectStore.sha256Hex(chunk)
                ),
                operation: operation
            )
            offset = confirmation.committedOffset
        }
        return (lease, Data(chunks.reduce(Data()) { $0 + $1 }))
    }

    /// 密封资源并断言返回值与内容一致。
    private func seal(
        _ access: ScopedResourceAccess,
        lease: ResourceLease,
        content: Data,
        operation: StaticOperationContext,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> SealedResource {
        try await access.seal(
            ResourceSealRequest(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                totalByteLength: Int64(content.count),
                sha256: ResourceObjectStore.sha256Hex(content)
            ),
            operation: operation
        )
    }

    /// 断言错误为 PluginError 的指定平台类别。
    private func assertKind(
        _ error: Error, _ kind: PlatformErrorKind, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(
            pluginError.kind, kind, "\(message)：\(pluginError)",
            file: file, line: line
        )
    }

    // MARK: 写入 → 密封 → 篡改校验 → 读取

    func testWriteSealImmutabilityTamperRejectedAndRead() async throws {
        let fixture = try makeFixture()
        let operation = try fixture.context("op-producer")
        let chunks: [Data] = [Data("hello ".utf8), Data("world".utf8)]
        // 预留 21 = 11 内容 + 10 冗余：使错摘要写入（offset 11 + 5 字节）
        // 在配额内触达摘要校验，准确断言 invalidState 而非 quotaExceeded。
        let (lease, content) = try await createAndWrite(
            fixture.accessA, operation: operation, chunks: chunks,
            expectedByteLength: Int64(chunks.reduce(0) { $0 + $1.count }) + 10
        )

        // 同偏移同摘要重试：只确认已写内容（已提交偏移不变）。
        let lastChunk = chunks[1]
        let retry = try await fixture.accessA.write(
            ResourceWriteRequest(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                offset: Int64(chunks[0].count),
                data: lastChunk,
                sha256: ResourceObjectStore.sha256Hex(lastChunk)
            ),
            operation: operation
        )
        XCTAssertEqual(retry.committedOffset, Int64(content.count))

        // 同偏移异内容重写：拒绝且不覆盖。
        do {
            let tampered = Data("HELLO!".utf8)
            _ = try await fixture.accessA.write(
                ResourceWriteRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: 0,
                    data: tampered,
                    sha256: ResourceObjectStore.sha256Hex(tampered)
                ),
                operation: operation
            )
            XCTFail("同偏移异内容重写应被拒绝")
        } catch {
            assertKind(error, .invalidState, "异内容重写应抛 invalidState")
        }

        // 块摘要不匹配：拒绝写入。
        do {
            _ = try await fixture.accessA.write(
                ResourceWriteRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: Int64(content.count),
                    data: lastChunk,
                    sha256: String(repeating: "0", count: 64)
                ),
                operation: operation
            )
            XCTFail("块摘要不匹配应被拒绝")
        } catch {
            assertKind(error, .invalidState, "块摘要不匹配应抛 invalidState")
        }

        // seal 总长度不符：拒绝。
        do {
            _ = try await fixture.accessA.seal(
                ResourceSealRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(content.count) + 1,
                    sha256: ResourceObjectStore.sha256Hex(content)
                ),
                operation: operation
            )
            XCTFail("seal 总长度不符应被拒绝")
        } catch {
            assertKind(error, .invalidState, "seal 长度不符应抛 invalidState")
        }

        // seal 摘要被篡改：拒绝。
        do {
            _ = try await fixture.accessA.seal(
                ResourceSealRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(content.count),
                    sha256: String(repeating: "a", count: 64)
                ),
                operation: operation
            )
            XCTFail("seal 摘要篡改应被拒绝")
        } catch {
            assertKind(error, .invalidState, "seal 篡改应抛 invalidState")
        }

        // 正确 seal：产出不可变只读资源。
        let sealed = try await seal(fixture.accessA, lease: lease, content: content, operation: operation)
        XCTAssertEqual(sealed.resourceID, lease.resourceID)
        XCTAssertEqual(sealed.byteLength, Int64(content.count))
        XCTAssertEqual(sealed.sha256, ResourceObjectStore.sha256Hex(content))

        // 已密封资源拒绝再次写入（invalidState）与再次 seal。
        do {
            _ = try await fixture.accessA.write(
                ResourceWriteRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: Int64(content.count),
                    data: Data("x".utf8),
                    sha256: ResourceObjectStore.sha256Hex(Data("x".utf8))
                ),
                operation: operation
            )
            XCTFail("密封后写入应被拒绝")
        } catch {
            assertKind(error, .invalidState, "密封后写入应抛 invalidState")
        }
        do {
            _ = try await fixture.accessA.seal(
                ResourceSealRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(content.count),
                    sha256: ResourceObjectStore.sha256Hex(content)
                ),
                operation: operation
            )
            XCTFail("密封后再次 seal 应被拒绝")
        } catch {
            assertKind(error, .invalidState, "重复 seal 应抛 invalidState")
        }

        // 读取完整内容与 verifyContent。
        let chunk = try await fixture.accessA.read(
            ResourceReadRequest(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                offset: 0,
                length: Int64(ProtocolQuotas.maxChunkBytes)
            ),
            operation: operation
        )
        XCTAssertEqual(chunk.data, content)
        XCTAssertTrue(chunk.isFinal)
        XCTAssertEqual(chunk.sha256, ResourceObjectStore.sha256Hex(content))
        try await fixture.engine.verifyContent(
            resourceID: lease.resourceID,
            expectedByteLength: Int64(content.count),
            expectedSHA256: ResourceObjectStore.sha256Hex(content)
        )
        do {
            try await fixture.engine.verifyContent(
                resourceID: lease.resourceID,
                expectedByteLength: Int64(content.count),
                expectedSHA256: String(repeating: "f", count: 64)
            )
            XCTFail("verifyContent 摘要不符应被拒绝")
        } catch {
            assertKind(error, .invalidState, "verifyContent 篡改应抛 invalidState")
        }

        // 释放后数据销毁、配额归零。
        let released = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: operation
        )
        XCTAssertTrue(released)
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        do {
            _ = try await fixture.accessA.read(
                ResourceReadRequest(
                    resourceID: lease.resourceID, leaseID: lease.leaseID,
                    offset: 0, length: 1
                ),
                operation: operation
            )
            XCTFail("释放后访问应被拒绝")
        } catch {
            assertKind(error, .resourceExpired, "释放后访问应抛 resourceExpired")
        }
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 跨操作 / 跨插件越权

    func testCrossOperationAndCrossPluginAccessDenied() async throws {
        let fixture = try makeFixture()
        let producerContext = try fixture.context("op-producer")
        let otherOperation = try fixture.context("op-consumer")
        let (lease, content) = try await createAndWrite(
            fixture.accessA,
            operation: producerContext,
            chunks: [Data("payload".utf8)]
        )
        _ = try await seal(fixture.accessA, lease: lease, content: content, operation: producerContext)

        // 跨操作（同插件）：未 retain 移交的读写释放全部拒绝。
        do {
            _ = try await fixture.accessA.read(
                ResourceReadRequest(
                    resourceID: lease.resourceID, leaseID: lease.leaseID,
                    offset: 0, length: 8
                ),
                operation: otherOperation
            )
            XCTFail("跨操作读取应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨操作读取应抛 permissionDenied")
        }
        do {
            _ = try await fixture.accessA.retain(
                ResourceRetainRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    purpose: "跨操作续持",
                    requestedDurationMs: 1_000
                ),
                operation: otherOperation
            )
            XCTFail("跨操作 retain 应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨操作 retain 应抛 permissionDenied")
        }
        do {
            _ = try await fixture.accessA.release(
                ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
                operation: otherOperation
            )
            XCTFail("跨操作 release 应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨操作 release 应抛 permissionDenied")
        }

        // 跨插件（未授权）：B 插件持 A 的租约访问被拒绝。
        do {
            _ = try await fixture.accessB.read(
                ResourceReadRequest(
                    resourceID: lease.resourceID, leaseID: lease.leaseID,
                    offset: 0, length: 8
                ),
                operation: producerContext
            )
            XCTFail("跨插件读取应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨插件读取应抛 permissionDenied")
        }

        // 宿主交接后：消费者以自身操作持有新租约，读取成功。
        let consumerLease = try await fixture.accessA.handoffToResultScope(
            ResourceHandoffRequest(
                resourceID: lease.resourceID,
                sourceLeaseID: lease.leaseID,
                targetPluginID: fixture.pluginB,
                targetOperationID: try OperationID("op-consumer"),
                purpose: "结果消费"
            ),
            operation: producerContext
        )
        let consumerChunk = try await fixture.accessB.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: consumerLease.leaseID,
                offset: 0, length: Int64(ProtocolQuotas.maxChunkBytes)
            ),
            operation: otherOperation
        )
        XCTAssertEqual(consumerChunk.data, content)

        // 消费者释放 → 生产者释放 → 数据销毁、配额归零。
        let releasedResult1 = try await fixture.accessB.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: consumerLease.leaseID),
            operation: otherOperation
        )
        XCTAssertTrue(releasedResult1)
        let releasedResult2 = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: producerContext
        )
        XCTAssertTrue(releasedResult2)
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        // 重复释放（幂等）：返回 false 不抛错。
        let repeatRelease = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: producerContext
        )
        XCTAssertFalse(repeatRelease)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 虚时钟过期句柄

    func testExpiredLeaseRejectedWithVirtualClock() async throws {
        let fixture = try makeFixture()
        let operation = try fixture.context("op-producer")
        let (lease, content) = try await createAndWrite(
            fixture.accessA,
            operation: operation,
            chunks: [Data("expiry".utf8)]
        )
        _ = try await seal(fixture.accessA, lease: lease, content: content, operation: operation)

        // retain 100ms：新租约在期限内可用。
        let retained = try await fixture.accessA.retain(
            ResourceRetainRequest(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                purpose: "续持校验",
                requestedDurationMs: 100
            ),
            operation: operation
        )
        let inWindow = try await fixture.accessA.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: retained.newLeaseID,
                offset: 0, length: 8
            ),
            operation: operation
        )
        XCTAssertEqual(inWindow.data, content)

        // 推进虚拟时钟越过期：过期句柄访问拒绝（resourceExpired）。
        fixture.clock.advance(byMilliseconds: 150)
        do {
            _ = try await fixture.accessA.read(
                ResourceReadRequest(
                    resourceID: lease.resourceID, leaseID: retained.newLeaseID,
                    offset: 0, length: 8
                ),
                operation: operation
            )
            XCTFail("过期租约读取应被拒绝")
        } catch {
            assertKind(error, .resourceExpired, "过期租约应抛 resourceExpired")
        }
        do {
            _ = try await fixture.accessA.retain(
                ResourceRetainRequest(
                    resourceID: lease.resourceID,
                    leaseID: retained.newLeaseID,
                    purpose: "过期续持",
                    requestedDurationMs: 100
                ),
                operation: operation
            )
            XCTFail("过期租约 retain 应被拒绝")
        } catch {
            assertKind(error, .resourceExpired, "过期租约 retain 应抛 resourceExpired")
        }

        // 原租约未设期限：仍可用；释放后数据销毁。
        let stillValid = try await fixture.accessA.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                offset: 0, length: 8
            ),
            operation: operation
        )
        XCTAssertEqual(stillValid.data, content)
        let releasedResult3 = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: operation
        )
        XCTAssertTrue(releasedResult3)
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 配额与复用

    func testQuotaExceededAndReuseAfterRelease() async throws {
        let fixture = try makeFixture(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 140,
                maxPluginBytes: 150,
                maxGlobalBytes: 200,
                memoryWorkingSetBytes: 1024 * 1024
            )
        )
        let producerContext = try fixture.context("op-producer")
        let contextB = try fixture.context("op-producer-b")

        // 插件 A 预留 80 字节成功。
        let leaseA = try await fixture.accessA.create(
            ResourceCreateRequest(
                purpose: "配额主对象",
                media: ResourceMediaMetadata(
                    json: .object(["mediaType": .string("application/octet-stream")]),
                    path: .root
                ),
                expectedByteLength: 80
            ),
            operation: producerContext
        )
        let globalAfterA = await fixture.store.globalUsageBytes()
        XCTAssertEqual(globalAfterA, 80)

        // 每插件配额超限（80 + 71 > 150）。
        do {
            _ = try await fixture.accessA.create(
                ResourceCreateRequest(
                    purpose: "每插件超限",
                    media: ResourceMediaMetadata(
                        json: .object(["mediaType": .string("application/octet-stream")]),
                        path: .root
                    ),
                    expectedByteLength: 71
                ),
                operation: producerContext
            )
            XCTFail("每插件配额超限应被拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "每插件超限应抛 quotaExceeded")
        }

        // 全局配额超限（80 + 130 > 200）。
        do {
            _ = try await fixture.accessB.create(
                ResourceCreateRequest(
                    purpose: "全局超限",
                    media: ResourceMediaMetadata(
                        json: .object(["mediaType": .string("application/octet-stream")]),
                        path: .root
                    ),
                    expectedByteLength: 130
                ),
                operation: contextB
            )
            XCTFail("全局配额超限应被拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "全局超限应抛 quotaExceeded")
        }

        // 单对象配额超限（141 > 140；130 ≤ 140 使全局超限用例成立）。
        do {
            _ = try await fixture.accessB.create(
                ResourceCreateRequest(
                    purpose: "单对象超限",
                    media: ResourceMediaMetadata(
                        json: .object(["mediaType": .string("application/octet-stream")]),
                        path: .root
                    ),
                    expectedByteLength: 141
                ),
                operation: contextB
            )
            XCTFail("单对象配额超限应被拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "单对象超限应抛 quotaExceeded")
        }

        // 失败不泄露占位：全局预留仍为 80。
        let globalAfterFailures = await fixture.store.globalUsageBytes()
        XCTAssertEqual(globalAfterFailures, 80)

        // 写入超出创建预留：拒绝。
        let oversized = Data(repeating: 0x41, count: 90)
        do {
            _ = try await fixture.accessA.write(
                ResourceWriteRequest(
                    resourceID: leaseA.resourceID,
                    leaseID: leaseA.leaseID,
                    offset: 0,
                    data: oversized,
                    sha256: ResourceObjectStore.sha256Hex(oversized)
                ),
                operation: producerContext
            )
            XCTFail("写入超出预留应被拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "写入超预留应抛 quotaExceeded")
        }

        // 释放后配额可复用：B 创建 130 成功。
        let releasedResult4 = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: leaseA.resourceID, leaseID: leaseA.leaseID),
            operation: producerContext
        )
        XCTAssertTrue(releasedResult4)
        let leaseB = try await fixture.accessB.create(
            ResourceCreateRequest(
                purpose: "复用配额",
                media: ResourceMediaMetadata(
                    json: .object(["mediaType": .string("application/octet-stream")]),
                    path: .root
                ),
                expectedByteLength: 130
            ),
            operation: contextB
        )
        let globalAfterReuse = await fixture.store.globalUsageBytes()
        XCTAssertEqual(globalAfterReuse, 130)
        let releasedResult5 = try await fixture.accessB.release(
            ResourceReleaseRequest(resourceID: leaseB.resourceID, leaseID: leaseB.leaseID),
            operation: contextB
        )
        XCTAssertTrue(releasedResult5)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 大对象溢出落盘与彻底删除

    func testLargeObjectSpillsToTemporaryDirectoryAndRemovedOnRelease() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter, identifier: "t23-spill")
        defer { storage.cleanup() }
        let spillDirectoryURL = storage.rootDirectoryURL
            .appendingPathComponent("spill", isDirectory: true)
        let fixture = try makeFixture(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 1024,
                maxPluginBytes: 2048,
                maxGlobalBytes: 4096,
                memoryWorkingSetBytes: 8
            ),
            spillDirectoryURL: spillDirectoryURL
        )
        let operation = try fixture.context("op-producer")
        let chunks: [Data] = [
            Data(repeating: 0x11, count: 8),
            Data(repeating: 0x22, count: 8)
        ]
        let (lease, content) = try await createAndWrite(
            fixture.accessA, operation: operation, chunks: chunks
        )

        // 第二块写入后触发溢出落盘：对象不再占用内存工作集。
        let snapshot = await fixture.store.snapshot(resourceID: lease.resourceID)
        let unwrappedSnapshot = try XCTUnwrap(snapshot, "资源对象快照应存在")
        XCTAssertEqual(unwrappedSnapshot.isSpilled, true)
        let workingSet = await fixture.store.inMemoryWorkingSetBytes()
        XCTAssertEqual(workingSet, 0)
        let spillFileURL = try XCTUnwrap(unwrappedSnapshot.spillFileURL, "溢出文件 URL 应存在")
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFileURL.path))

        // 从文件读取完整内容并密封。
        let chunk = try await fixture.accessA.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                offset: 0, length: Int64(content.count)
            ),
            operation: operation
        )
        XCTAssertEqual(chunk.data, content)
        let sealed = try await seal(fixture.accessA, lease: lease, content: content, operation: operation)
        XCTAssertEqual(sealed.byteLength, Int64(content.count))

        // 全部租约释放后：溢出文件彻底删除、配额归零。
        let releasedResult6 = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: operation
        )
        XCTAssertTrue(releasedResult6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillFileURL.path))
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        // 先核销临时存储计数，再断言无泄漏。
        storage.cleanup()
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 无溢出目录时工作集超限拒绝

    func testWorkingSetExceededWithoutSpillDirectoryRejected() async throws {
        let fixture = try makeFixture(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 1024,
                maxPluginBytes: 2048,
                maxGlobalBytes: 4096,
                memoryWorkingSetBytes: 4
            )
        )
        let operation = try fixture.context("op-producer")
        let lease = try await fixture.accessA.create(
            ResourceCreateRequest(
                purpose: "工作集校验",
                media: ResourceMediaMetadata(
                    json: .object(["mediaType": .string("application/octet-stream")]),
                    path: .root
                ),
                expectedByteLength: 16
            ),
            operation: operation
        )
        let oversized = Data(repeating: 0x51, count: 5)
        do {
            _ = try await fixture.accessA.write(
                ResourceWriteRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: 0,
                    data: oversized,
                    sha256: ResourceObjectStore.sha256Hex(oversized)
                ),
                operation: operation
            )
            XCTFail("无溢出目录且超工作集应被拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "工作集超限应抛 quotaExceeded")
        }
        // 对象仍存在且未写入任何字节（不泄露占位）。
        let snapshot = await fixture.store.snapshot(resourceID: lease.resourceID)
        XCTAssertEqual(snapshot?.byteLength, 0)
        let releasedResult7 = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: operation
        )
        XCTAssertTrue(releasedResult7)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 结果交接保护 · 生产者直接释放（崩溃模拟）

    func testHandoffBeforeProducerReleaseSurvivesCrash() async throws {
        let counter = ResourceCounter()
        let producerScope = ManagedPluginScope(observer: LeaseScopeObserver(counter: counter))
        let consumerScope = ManagedPluginScope(observer: LeaseScopeObserver(counter: counter))
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let store = ResourceObjectStore()
        let tracker = ResourceLeaseTracker(
            clock: ResourceTestOperationClock(clock),
            observer: LeaseCounterObserver(counter: counter),
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            }
        )
        let pluginA = try PluginID("com.example.plugin-a")
        let pluginB = try PluginID("com.example.plugin-b")
        let producerOperationID = try OperationID("op-producer")
        let consumerOperationID = try OperationID("op-consumer")
        let engine = KernelResourceAccess(
            store: store,
            tracker: tracker,
            scopeResolver: { pluginID, operationID in
                if pluginID == pluginA, operationID == producerOperationID {
                    return producerScope
                }
                if pluginID == pluginB, operationID == consumerOperationID {
                    return consumerScope
                }
                return nil
            }
        )
        let accessA = ScopedResourceAccess(pluginID: pluginA, engine: engine)
        let accessB = ScopedResourceAccess(pluginID: pluginB, engine: engine)

        let operation = try StaticOperationContext(
            identity: OperationIdentity(operationID: producerOperationID),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-a"),
                generation: try GenerationID("gen-a")
            ),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: QuietEventsDouble(),
            capabilities: SilentCapabilityDouble(),
            resources: UnusedResourceAccessDouble(),
            settings: QuietSettingsDouble()
        )
        let consumerOperation = try StaticOperationContext(
            identity: OperationIdentity(operationID: consumerOperationID),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-a"),
                generation: try GenerationID("gen-a")
            ),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: QuietEventsDouble(),
            capabilities: SilentCapabilityDouble(),
            resources: UnusedResourceAccessDouble(),
            settings: QuietSettingsDouble()
        )
        let chunks: [Data] = [Data("output-payload".utf8)]
        let (lease, content) = try await createAndWrite(
            accessA, operation: operation, chunks: chunks
        )
        _ = try await seal(accessA, lease: lease, content: content, operation: operation)

        // 交接先于生产者释放：为消费者签发结果作用域租约。
        let consumerLease = try await accessA.handoffToResultScope(
            ResourceHandoffRequest(
                resourceID: lease.resourceID,
                sourceLeaseID: lease.leaseID,
                targetPluginID: pluginB,
                targetOperationID: consumerOperationID,
                purpose: "结果消费",
                targetScope: consumerScope
            ),
            operation: operation
        )
        let consumerTracked = await consumerScope.trackedTokenCount
        XCTAssertEqual(consumerTracked, 1, "消费者结果作用域应登记租约令牌")
        let producerTracked = await producerScope.trackedTokenCount
        XCTAssertEqual(producerTracked, 1, "生产者作用域应登记生产者租约令牌")

        // 生产者崩溃：其租约被宿主回收（直接 release 模拟）。
        let released = try await accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: operation
        )
        XCTAssertTrue(released)

        // 资源数据完整存活：消费者仍可正常读取。
        let survived = try await accessB.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: consumerLease.leaseID,
                offset: 0, length: Int64(ProtocolQuotas.maxChunkBytes)
            ),
            operation: consumerOperation
        )
        XCTAssertEqual(survived.data, content)
        let usageAfterCrash = await store.globalUsageBytes()
        XCTAssertEqual(usageAfterCrash, Int64(content.count))

        // 最后消费者释放：数据销毁、配额归零、记账全部核销。
        let report = await consumerScope.closeWithReport()
        XCTAssertTrue(report.isClean)
        // 收尾：关闭生产者作用域（其租约已显式释放，releaser 幂等返回）。
        await producerScope.close()
        let usageFinal = await store.globalUsageBytes()
        XCTAssertEqual(usageFinal, 0)
        try counter.assertNoLeaks()
    }

    // MARK: 结果交接保护 · 生产者作用域关闭

    func testHandoffBeforeProducerScopeCloseSurvivesAndLastReleaseDestroys() async throws {
        let counter = ResourceCounter()
        let producerScope = ManagedPluginScope(observer: LeaseScopeObserver(counter: counter))
        let consumerScope = ManagedPluginScope(observer: LeaseScopeObserver(counter: counter))
        let storage = try TemporaryPluginStorage(counter: counter, identifier: "t23-handoff")
        defer { storage.cleanup() }
        let clock = VirtualClock(startingAtMilliseconds: 2_000)
        let store = ResourceObjectStore(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 1024,
                maxPluginBytes: 2048,
                maxGlobalBytes: 4096,
                memoryWorkingSetBytes: 8
            ),
            spillDirectoryURL: storage.rootDirectoryURL
                .appendingPathComponent("spill", isDirectory: true)
        )
        let tracker = ResourceLeaseTracker(
            clock: ResourceTestOperationClock(clock),
            observer: LeaseCounterObserver(counter: counter),
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            }
        )
        let pluginA = try PluginID("com.example.plugin-a")
        let pluginB = try PluginID("com.example.plugin-b")
        let producerOperationID = try OperationID("op-producer")
        let consumerOperationID = try OperationID("op-consumer")
        let engine = KernelResourceAccess(
            store: store,
            tracker: tracker,
            scopeResolver: { pluginID, operationID in
                if pluginID == pluginA, operationID == producerOperationID {
                    return producerScope
                }
                if pluginID == pluginB, operationID == consumerOperationID {
                    return consumerScope
                }
                return nil
            }
        )
        let accessA = ScopedResourceAccess(pluginID: pluginA, engine: engine)
        let accessB = ScopedResourceAccess(pluginID: pluginB, engine: engine)

        let operation = try StaticOperationContext(
            identity: OperationIdentity(operationID: producerOperationID),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-a"),
                generation: try GenerationID("gen-a")
            ),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: QuietEventsDouble(),
            capabilities: SilentCapabilityDouble(),
            resources: UnusedResourceAccessDouble(),
            settings: QuietSettingsDouble()
        )
        let consumerOperation = try StaticOperationContext(
            identity: OperationIdentity(operationID: consumerOperationID),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-a"),
                generation: try GenerationID("gen-a")
            ),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: QuietEventsDouble(),
            capabilities: SilentCapabilityDouble(),
            resources: UnusedResourceAccessDouble(),
            settings: QuietSettingsDouble()
        )
        let chunks: [Data] = [
            Data(repeating: 0x33, count: 8),
            Data(repeating: 0x44, count: 8)
        ]
        let (lease, content) = try await createAndWrite(
            accessA, operation: operation, chunks: chunks
        )
        _ = try await seal(accessA, lease: lease, content: content, operation: operation)

        // 交接：消费者在生产者释放前完成租约登记。
        let consumerLease = try await accessA.handoffToResultScope(
            ResourceHandoffRequest(
                resourceID: lease.resourceID,
                sourceLeaseID: lease.leaseID,
                targetPluginID: pluginB,
                targetOperationID: consumerOperationID,
                purpose: "结果消费",
                targetScope: consumerScope
            ),
            operation: operation
        )
        let spillSnapshotOptional = await store.snapshot(resourceID: lease.resourceID)
        let spillSnapshot = try XCTUnwrap(spillSnapshotOptional, "资源对象快照应存在")
        let spillFileURL = try XCTUnwrap(spillSnapshot.spillFileURL, "大对象应已落盘")

        // 生产者关闭作用域：其租约经释放器回收，但不误删已交接数据。
        let closeReport = await producerScope.closeWithReport()
        XCTAssertTrue(closeReport.isClean)
        let expected = Int64(content.count)
        let survivedChunk = try await accessB.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: consumerLease.leaseID,
                offset: 0, length: expected
            ),
            operation: consumerOperation
        )
        XCTAssertEqual(survivedChunk.data, content)
        let usageAfterClose = await store.globalUsageBytes()
        XCTAssertEqual(usageAfterClose, expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFileURL.path))

        // 最后消费者关闭作用域：数据销毁、配额与文件全部归零。
        let consumerReport = await consumerScope.closeWithReport()
        XCTAssertTrue(consumerReport.isClean)
        let usageFinal = await store.globalUsageBytes()
        XCTAssertEqual(usageFinal, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillFileURL.path))
        let workingSet = await store.inMemoryWorkingSetBytes()
        XCTAssertEqual(workingSet, 0)
        // 先核销临时存储计数，再断言无泄漏。
        storage.cleanup()
        try counter.assertNoLeaks()
    }

    // MARK: 多持有者引用计数

    func testMultiHolderReferenceCountDestroysOnLastRelease() async throws {
        let fixture = try makeFixture()
        let producerContext = try fixture.context("op-producer")
        let consumerOne = try fixture.context("op-consumer-1")
        let consumerTwo = try fixture.context("op-consumer-2")
        let (lease, content) = try await createAndWrite(
            fixture.accessA,
            operation: producerContext,
            chunks: [Data("shared".utf8)]
        )
        _ = try await seal(fixture.accessA, lease: lease, content: content, operation: producerContext)

        // 两个消费者各持一个交接租约。
        let lease1 = try await fixture.accessA.handoffToResultScope(
            ResourceHandoffRequest(
                resourceID: lease.resourceID,
                sourceLeaseID: lease.leaseID,
                targetPluginID: fixture.pluginB,
                targetOperationID: try OperationID("op-consumer-1"),
                purpose: "消费者一"
            ),
            operation: producerContext
        )
        let lease2 = try await fixture.accessA.handoffToResultScope(
            ResourceHandoffRequest(
                resourceID: lease.resourceID,
                sourceLeaseID: lease.leaseID,
                targetPluginID: fixture.pluginB,
                targetOperationID: try OperationID("op-consumer-2"),
                purpose: "消费者二"
            ),
            operation: producerContext
        )
        let holders = await fixture.engine.tracker.activeLeaseCount(resourceID: lease.resourceID)
        XCTAssertEqual(holders, 3)

        // 消费者一释放：数据仍存活（消费者二与生产者在持）。
        let releasedResult8 = try await fixture.accessB.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease1.leaseID),
            operation: consumerOne
        )
        XCTAssertTrue(releasedResult8)
        var chunk = try await fixture.accessB.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: lease2.leaseID,
                offset: 0, length: 8
            ),
            operation: consumerTwo
        )
        XCTAssertEqual(chunk.data, content)

        // 生产者释放：数据仍存活（消费者二在持）。
        let releasedResult9 = try await fixture.accessA.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: producerContext
        )
        XCTAssertTrue(releasedResult9)
        chunk = try await fixture.accessB.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: lease2.leaseID,
                offset: 0, length: 8
            ),
            operation: consumerTwo
        )
        XCTAssertEqual(chunk.data, content)

        // 最后一个持有者释放：数据销毁、配额归零。
        let releasedResult10 = try await fixture.accessB.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease2.leaseID),
            operation: consumerTwo
        )
        XCTAssertTrue(releasedResult10)
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        do {
            _ = try await fixture.accessB.read(
                ResourceReadRequest(
                    resourceID: lease.resourceID, leaseID: lease2.leaseID,
                    offset: 0, length: 8
                ),
                operation: consumerTwo
            )
            XCTFail("销毁后访问应被拒绝")
        } catch {
            assertKind(error, .resourceExpired, "销毁后访问应抛 resourceExpired")
        }
        try fixture.counter.assertNoLeaks()
    }

    // MARK: retain 登记作用域租约令牌

    func testRetainRegistersLeaseTokenInScopeAndCleansUpOnClose() async throws {
        let counter = ResourceCounter()
        let producerScope = ManagedPluginScope(observer: LeaseScopeObserver(counter: counter))
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let store = ResourceObjectStore()
        let tracker = ResourceLeaseTracker(
            clock: ResourceTestOperationClock(clock),
            observer: LeaseCounterObserver(counter: counter),
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            }
        )
        let pluginA = try PluginID("com.example.plugin-a")
        let producerOperationID = try OperationID("op-producer")
        let engine = KernelResourceAccess(
            store: store,
            tracker: tracker,
            scopeResolver: { pluginID, operationID in
                if pluginID == pluginA, operationID == producerOperationID {
                    return producerScope
                }
                return nil
            }
        )
        let accessA = ScopedResourceAccess(pluginID: pluginA, engine: engine)
        let operation = try StaticOperationContext(
            identity: OperationIdentity(operationID: producerOperationID),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-a"),
                generation: try GenerationID("gen-a")
            ),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: QuietEventsDouble(),
            capabilities: SilentCapabilityDouble(),
            resources: UnusedResourceAccessDouble(),
            settings: QuietSettingsDouble()
        )
        let (lease, content) = try await createAndWrite(
            accessA, operation: operation, chunks: [Data("retain".utf8)]
        )
        _ = try await seal(accessA, lease: lease, content: content, operation: operation)

        // retain：新租约绑定同一持有者并登记到作用域。
        let retained = try await accessA.retain(
            ResourceRetainRequest(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                purpose: "作用域续持",
                requestedDurationMs: 10_000
            ),
            operation: operation
        )
        XCTAssertNotEqual(retained.newLeaseID, lease.leaseID)
        let tracked = await producerScope.trackedTokenCount
        XCTAssertEqual(tracked, 2, "生产者租约与 retain 新租约都应登记")

        // 关闭作用域：两个租约都经释放器回收，数据销毁、记账归零。
        let report = await producerScope.closeWithReport()
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(report.releasedCount, 2)
        let usage = await store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        try counter.assertNoLeaks()
    }
}
