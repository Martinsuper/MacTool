//
// ChunkedResourceTransportTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T24 分块资源通信单元测试（docs/plugin-implementation-tasks.md T24；
// docs/plugin-sdk-protocol.md 第 8.1、11、12、13 节）：
// - 多块分片写入 → seal 完整校验（总长度 + 整对象 SHA-256）→ 分片
//   并发读取并完整重组；内存工作集阈值以上溢出到
//   TemporaryPluginStorage，释放后溢出文件彻底删除；
// - 并发门闩：同一资源写入最多 1 块在途、读取最多 4 块在途；排队
//   模式用 TaskBarrier 以外的确定性观测（门闩 continuation 唤醒）挂起
//   第 1 块写与前 4 块读，验证第 2 路写与第 5 路读被截停；显式拒绝
//   模式立即返回 quotaExceeded；
// - 异内容重写拒绝且不覆盖；同偏移同摘要幂等重试通过；单块 > 256 KiB、
//   坏 Base64、块摘要不符、seal 长度/摘要不符全部返回结构化 PluginError；
// - 跨插件越权与 retain / release 交接核验，结尾
//   ResourceCounter.assertNoLeaks() 归零。
// 时间推进只使用 T07 TestKit VirtualClock，严禁真实 Task.sleep。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身

/// 静默事件替身。
actor T24QuietEventsDouble: OperationEvents {
    func progress(_ event: ProgressEvent) async {}
    func append(_ text: String, to stream: StreamID) async throws {}
}

/// 静默能力替身。
actor T24SilentCapabilityDouble: CapabilityClient {
    func request(
        definition: CapabilityDefinition, input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        .object([:])
    }
}

/// 静默配置替身。
actor T24QuietSettingsDouble: SettingsAccess {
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
actor T24UnusedResourceAccessDouble: ResourceAccess {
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
private final class T24OperationClock: OperationClock, @unchecked Sendable {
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
        return T24OperationDeadlineHandle(timer: timer)
    }
}

/// 虚拟定时器的期限句柄包装。
private struct T24OperationDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 租约生命周期观察者：把租约签发/释放映射到 ResourceCounter 记账。
final class T24LeaseCounterObserver: ResourceLeaseLifecycleObserver, @unchecked Sendable {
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

// MARK: - 线上上下文解析器

/// 线上操作上下文 → 静态操作上下文（测试夹具身份所有）。
struct T24WireContextResolver: ChunkedOperationContextResolving {
    func resolveOperationContext(
        _ wireContext: OperationWireContext
    ) async throws -> any OperationContext {
        try StaticOperationContext(
            identity: OperationIdentity(operationID: wireContext.operationID),
            runtime: RuntimeIdentity(
                sessionID: wireContext.sessionID,
                generation: wireContext.generation
            ),
            remainingBudgetMs: wireContext.remainingBudgetMs,
            events: T24QuietEventsDouble(),
            capabilities: T24SilentCapabilityDouble(),
            resources: T24UnusedResourceAccessDouble(),
            settings: T24QuietSettingsDouble()
        )
    }
}

// MARK: - 测试主体

final class ChunkedResourceTransportTests: XCTestCase {
    // MARK: 夹具

    struct Fixture: Sendable {
        let counter: ResourceCounter
        let clock: VirtualClock
        let store: ResourceObjectStore
        let tracker: ResourceLeaseTracker
        let engine: KernelResourceAccess
        let gate: ChunkedTransferGate
        let handler: ChunkedResourceHandler
        let pluginA: PluginID
        let pluginB: PluginID
        let chunkBytes: Int

        var accessA: ScopedResourceAccess {
            ScopedResourceAccess(pluginID: pluginA, engine: engine)
        }

        func client(maxConcurrentReads: Int = 4) throws -> ChunkedResourceClient {
            try ChunkedResourceClient(
                access: accessA,
                configuration: ChunkedResourceClientConfiguration(
                    chunkBytes: chunkBytes,
                    maxConcurrentReads: maxConcurrentReads
                )
            )
        }

        /// 组装静态操作上下文（操作 ID 由调用方指定）。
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
                events: T24QuietEventsDouble(),
                capabilities: T24SilentCapabilityDouble(),
                resources: T24UnusedResourceAccessDouble(),
                settings: T24QuietSettingsDouble()
            )
        }
    }

    /// 构造夹具；分块上限与门闩策略可注入。
    private func makeFixture(
        limits: ResourceObjectLimits = .defaults,
        spillDirectoryURL: URL? = nil,
        policy: ChunkedTransferOverflowPolicy = .reject,
        maxChunkBytes: Int = ProtocolQuotas.maxChunkBytes,
        chunkBytes: Int = ProtocolQuotas.maxChunkBytes
    ) throws -> Fixture {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let counter = ResourceCounter()
        let store = ResourceObjectStore(
            limits: limits, spillDirectoryURL: spillDirectoryURL
        )
        let tracker = ResourceLeaseTracker(
            clock: T24OperationClock(clock),
            observer: T24LeaseCounterObserver(counter: counter),
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            }
        )
        let engine = KernelResourceAccess(store: store, tracker: tracker)
        let gate = try ChunkedTransferGate(policy: policy)
        let handler = try ChunkedResourceHandler(
            engine: engine,
            contextResolver: T24WireContextResolver(),
            gate: gate,
            maxChunkBytes: maxChunkBytes
        )
        return Fixture(
            counter: counter,
            clock: clock,
            store: store,
            tracker: tracker,
            engine: engine,
            gate: gate,
            handler: handler,
            pluginA: try PluginID("com.example.plugin-a"),
            pluginB: try PluginID("com.example.plugin-b"),
            chunkBytes: chunkBytes
        )
    }

    // MARK: 线上 JSON 构造

    private func contextJSON(_ operationRaw: String) -> JSONValue {
        .object([
            "sessionID": .string("session-a"),
            "generation": .string("gen-a"),
            "operationID": .string(operationRaw),
            "remainingBudgetMs": .number(.int(ProtocolDeadlines.commandMs))
        ])
    }

    private func createParams(
        operation: String, expectedByteLength: Int64,
        purpose: String = "T24 分块测试资源"
    ) -> JSONValue {
        .object([
            "context": contextJSON(operation),
            "purpose": .string(purpose),
            "media": .object([
                "mediaType": .string("application/octet-stream")
            ]),
            "expectedByteLength": .number(.int(expectedByteLength))
        ])
    }

    private func writeParams(
        operation: String, resourceID: ResourceID, leaseID: LeaseID,
        offset: Int64, dataBase64: String, sha256: String
    ) -> JSONValue {
        .object([
            "context": contextJSON(operation),
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "offset": .number(.int(offset)),
            "dataBase64": .string(dataBase64),
            "sha256": .string(sha256)
        ])
    }

    private func writeParams(
        operation: String, resourceID: ResourceID, leaseID: LeaseID,
        offset: Int64, data: Data, sha256: String? = nil
    ) -> JSONValue {
        writeParams(
            operation: operation,
            resourceID: resourceID,
            leaseID: leaseID,
            offset: offset,
            dataBase64: data.base64EncodedString(),
            sha256: sha256 ?? ResourceObjectStore.sha256Hex(data)
        )
    }

    private func readParams(
        operation: String, resourceID: ResourceID, leaseID: LeaseID,
        offset: Int64, length: Int64
    ) -> JSONValue {
        .object([
            "context": contextJSON(operation),
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "offset": .number(.int(offset)),
            "length": .number(.int(length))
        ])
    }

    private func sealParams(
        operation: String, resourceID: ResourceID, leaseID: LeaseID,
        totalByteLength: Int64, sha256: String
    ) -> JSONValue {
        .object([
            "context": contextJSON(operation),
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "totalByteLength": .number(.int(totalByteLength)),
            "sha256": .string(sha256)
        ])
    }

    private func retainParams(
        operation: String, resourceID: ResourceID, leaseID: LeaseID,
        purpose: String = "T24 续持", requestedDurationMs: Int64 = 1_000
    ) -> JSONValue {
        .object([
            "context": contextJSON(operation),
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "purpose": .string(purpose),
            "requestedDurationMs": .number(.int(requestedDurationMs))
        ])
    }

    private func releaseParams(
        operation: String, resourceID: ResourceID, leaseID: LeaseID
    ) -> JSONValue {
        .object([
            "context": contextJSON(operation),
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue)
        ])
    }

    // MARK: 便捷步骤

    private func createViaHandler(
        _ fixture: Fixture, pluginID: PluginID, operation: String,
        expectedByteLength: Int64
    ) async throws -> ResourceLease {
        let json = try await fixture.handler.create(
            pluginID: pluginID,
            params: createParams(
                operation: operation, expectedByteLength: expectedByteLength
            )
        )
        let result = try ResourceCreateResult(json: json, path: .root)
        return try ResourceLease(
            resourceID: result.resourceID,
            leaseID: result.leaseID,
            access: result.access,
            byteLength: result.byteLength,
            expiresInMs: result.expiresInMs
        )
    }

    private func writeViaHandler(
        _ fixture: Fixture, pluginID: PluginID, operation: String,
        lease: ResourceLease, offset: Int64, data: Data
    ) async throws -> Int64 {
        let json = try await fixture.handler.write(
            pluginID: pluginID,
            params: writeParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                offset: offset,
                data: data
            )
        )
        return try ResourceWriteResult(json: json, path: .root).committedOffset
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

    // MARK: 分片写入 → seal → 并发读取重组（溢出落盘）

    func testChunkedUploadSealConcurrentReadAndSpill() async throws {
        let storageCounter = ResourceCounter()
        let storage = try TemporaryPluginStorage(
            counter: storageCounter, identifier: "t24-roundtrip"
        )
        defer { storage.cleanup() }
        let spillDirectoryURL = storage.rootDirectoryURL
            .appendingPathComponent("spill", isDirectory: true)
        let fixture = try makeFixture(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 4096,
                maxPluginBytes: 8192,
                maxGlobalBytes: 16384,
                memoryWorkingSetBytes: 4
            ),
            spillDirectoryURL: spillDirectoryURL,
            chunkBytes: 4
        )
        let operation = "op-upload"
        let content = Data("chunked-resource-payload".utf8)
        let lease = try await createViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            expectedByteLength: Int64(content.count)
        )

        // 多块顺序写入：每块 4 字节，确认偏移逐块推进。
        var offset = 0
        var chunkIndex = 0
        while offset < content.count {
            let upperBound = min(offset + fixture.chunkBytes, content.count)
            let chunk = content.subdata(in: offset..<upperBound)
            let committed = try await writeViaHandler(
                fixture, pluginID: fixture.pluginA, operation: operation,
                lease: lease, offset: Int64(offset), data: chunk
            )
            chunkIndex += 1
            XCTAssertEqual(committed, Int64(upperBound))
            offset = upperBound
        }
        XCTAssertGreaterThan(chunkIndex, 1, "测试内容应拆成多块")

        // 内存工作集阈值 4 字节：写入后对象溢出落盘，工作集归零。
        let snapshotOptional = await fixture.store.snapshot(
            resourceID: lease.resourceID
        )
        let snapshot = try XCTUnwrap(
            snapshotOptional, "资源对象快照应存在"
        )
        XCTAssertTrue(snapshot.isSpilled, "大对象应溢出落盘")
        let spillFileURL = try XCTUnwrap(
            snapshot.spillFileURL, "溢出文件 URL 应存在"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFileURL.path))
        let workingSet = await fixture.store.inMemoryWorkingSetBytes()
        XCTAssertEqual(workingSet, 0)

        // seal：总长度与整对象 SHA-256 全部匹配才密封。
        let sealedJSON = try await fixture.handler.seal(
            pluginID: fixture.pluginA,
            params: sealParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                totalByteLength: Int64(content.count),
                sha256: ResourceObjectStore.sha256Hex(content)
            )
        )
        let sealed = try ResourceSealResult(json: sealedJSON, path: .root)
        XCTAssertEqual(sealed.resourceID, lease.resourceID)
        XCTAssertEqual(sealed.byteLength, Int64(content.count))
        XCTAssertEqual(sealed.sha256, ResourceObjectStore.sha256Hex(content))

        // 分片并发读取（窗口 4 路）并按偏移完整重组。
        let reassembled = try await readAllViaHandler(
            fixture, operation: operation, lease: lease,
            byteLength: Int64(content.count), chunkBytes: 4
        )
        XCTAssertEqual(reassembled, content)

        // 释放：溢出文件彻底删除、配额归零。
        let releasedJSON = try await fixture.handler.release(
            pluginID: fixture.pluginA,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        let released = try ResourceReleaseResult(
            json: releasedJSON, path: .root
        ).released
        XCTAssertTrue(released)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillFileURL.path))
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        storage.cleanup()
        try storageCounter.assertNoLeaks()
        try fixture.counter.assertNoLeaks()
    }

    /// 通过服务端处理器并发读取并重组；窗口最多 4 块，按偏移顺序拼接。
    private func readAllViaHandler(
        _ fixture: Fixture, operation: String, lease: ResourceLease,
        byteLength: Int64, chunkBytes: Int
    ) async throws -> Data {
        let chunkSize = Int64(chunkBytes)
        let totalChunks = (byteLength + chunkSize - 1) / chunkSize
        let pluginID = fixture.pluginA
        let chunkPlans: [(index: Int, offset: Int64, length: Int64, params: JSONValue)] =
            (0..<Int(totalChunks)).map { index in
                let offset = Int64(index) * chunkSize
                let length = min(chunkSize, byteLength - offset)
                let params = readParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: offset,
                    length: length
                )
                return (index, offset, length, params)
            }
        var collected = Data()
        var pending: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextToSubmit = 0
            var nextToEmit = 0
            while nextToEmit < Int(totalChunks) {
                while nextToSubmit < chunkPlans.count,
                    nextToSubmit - nextToEmit < ProtocolQuotas.maxResourceReadsInFlight {
                    let plan = chunkPlans[nextToSubmit]
                    group.addTask {
                        let json = try await fixture.handler.read(
                            pluginID: pluginID, params: plan.params
                        )
                        let result = try ResourceReadResult(json: json, path: .root)
                        guard result.actualLength == plan.length else {
                            throw PluginError.invalidState("读取块长度不符")
                        }
                        guard let data = Data(base64Encoded: result.dataBase64),
                            ResourceObjectStore.sha256Hex(data) == result.sha256
                        else {
                            throw PluginError.invalidState("读取块摘要不符")
                        }
                        return (plan.index, data)
                    }
                    nextToSubmit += 1
                }
                guard let completed = try await group.next() else { break }
                pending[completed.0] = completed.1
                while let data = pending.removeValue(forKey: nextToEmit) {
                    collected.append(data)
                    nextToEmit += 1
                }
            }
        }
        return collected
    }

    // MARK: 客户端分片往返

    func testClientUploadDownloadRoundTrip() async throws {
        let fixture = try makeFixture(chunkBytes: 3)
        let operation = try fixture.context("op-client")
        let client = try fixture.client(maxConcurrentReads: 4)
        let content = Data("client-chunked-payload".utf8)
        let media = try ResourceMediaMetadata(
            json: .object(["mediaType": .string("application/octet-stream")]),
            path: .root
        )
        let outcome = try await client.upload(
            content, purpose: "T24 客户端上传", media: media, operation: operation
        )
        XCTAssertEqual(outcome.byteLength, Int64(content.count))
        XCTAssertEqual(outcome.sha256, ResourceObjectStore.sha256Hex(content))

        let downloaded = try await client.downloadAll(
            resourceID: outcome.resourceID,
            leaseID: outcome.leaseID,
            byteLength: outcome.byteLength,
            operation: operation
        )
        XCTAssertEqual(downloaded, content)

        let released = try await fixture.accessA.release(
            ResourceReleaseRequest(
                resourceID: outcome.resourceID, leaseID: outcome.leaseID
            ),
            operation: operation
        )
        XCTAssertTrue(released)
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 写入门闩：最多 1 块在途

    func testWriteGateAllowsOnlyOneChunkInFlight() async throws {
        let fixture = try makeFixture(policy: .queue, chunkBytes: 4)
        let operation = "op-write-gate"
        let lease = try await createViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            expectedByteLength: 8
        )
        // 手动占用唯一写槽位，模拟第 1 块写仍在途。
        let firstPermit = try await fixture.gate.acquire(
            direction: .write, resourceID: lease.resourceID
        )
        let params = writeParams(
            operation: operation,
            resourceID: lease.resourceID,
            leaseID: lease.leaseID,
            offset: 0,
            data: Data("AAAA".utf8)
        )
        let pluginID = fixture.pluginA
        let secondWrite = Task {
            let json = try await fixture.handler.write(
                pluginID: pluginID, params: params
            )
            return try ResourceWriteResult(json: json, path: .root).committedOffset
        }
        // 确定性等待第 2 路写进入队列：写入通道至多 1 块在途。
        try await fixture.gate.waitForQueuedChunk(
            direction: .write, resourceID: lease.resourceID
        )
        let inFlight = await fixture.gate.inFlightChunkCount(
            direction: .write, resourceID: lease.resourceID
        )
        XCTAssertEqual(inFlight, 1, "写入在途块数不得超过 1")
        let queued = await fixture.gate.queuedChunkCount(
            direction: .write, resourceID: lease.resourceID
        )
        XCTAssertEqual(queued, 1, "第 2 路写应排队等待")

        // 释放第 1 块写槽位：第 2 路写才继续执行。
        await fixture.gate.release(firstPermit)
        let committed = try await secondWrite.value
        XCTAssertEqual(committed, 4)
        let remainingInFlight = await fixture.gate.inFlightChunkCount(
            direction: .write, resourceID: lease.resourceID
        )
        XCTAssertEqual(remainingInFlight, 0)

        _ = try await fixture.handler.release(
            pluginID: pluginID,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 读取门闩：最多 4 块在途

    func testReadGateCapsAtFourChunksAndQueuesFifth() async throws {
        let fixture = try makeFixture(policy: .queue, chunkBytes: 4)
        let operation = "op-read-gate"
        let lease = try await createViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            expectedByteLength: 4
        )
        _ = try await writeViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            lease: lease, offset: 0, data: Data("ABCD".utf8)
        )
        // 手动占满 4 个读槽位，模拟前 4 块读同时进入。
        var permits: [ChunkedTransferPermit] = []
        for _ in 0..<4 {
            permits.append(
                try await fixture.gate.acquire(
                    direction: .read, resourceID: lease.resourceID
                )
            )
        }
        let occupied = await fixture.gate.inFlightChunkCount(
            direction: .read, resourceID: lease.resourceID
        )
        XCTAssertEqual(occupied, 4, "读取最多 4 块在途")

        let params = readParams(
            operation: operation,
            resourceID: lease.resourceID,
            leaseID: lease.leaseID,
            offset: 0,
            length: 4
        )
        let pluginID = fixture.pluginA
        let fifthRead = Task {
            let json = try await fixture.handler.read(
                pluginID: pluginID, params: params
            )
            return try ResourceReadResult(json: json, path: .root)
        }
        // 第 5 路读被门闩拦截：进入队列而非并发执行。
        try await fixture.gate.waitForQueuedChunk(
            direction: .read, resourceID: lease.resourceID
        )
        let inFlightWhileQueued = await fixture.gate.inFlightChunkCount(
            direction: .read, resourceID: lease.resourceID
        )
        XCTAssertEqual(inFlightWhileQueued, 4)
        let queuedCount = await fixture.gate.queuedChunkCount(
            direction: .read, resourceID: lease.resourceID
        )
        XCTAssertEqual(queuedCount, 1, "第 5 路读应被截停")

        // 释放一个槽位：第 5 路读继续执行。
        await fixture.gate.release(permits.removeFirst())
        let fifthResult = try await fifthRead.value
        XCTAssertEqual(fifthResult.actualLength, 4)
        let fifthData = try XCTUnwrap(
            Data(base64Encoded: fifthResult.dataBase64),
            "第 5 路读结果应为合法 Base64"
        )
        XCTAssertEqual(fifthData, Data("ABCD".utf8))
        for permit in permits {
            await fixture.gate.release(permit)
        }
        let drained = await fixture.gate.inFlightChunkCount(
            direction: .read, resourceID: lease.resourceID
        )
        XCTAssertEqual(drained, 0)

        _ = try await fixture.handler.release(
            pluginID: pluginID,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 显式拒绝模式

    func testRejectPolicyFailsFastAtConcurrencyLimits() async throws {
        let gate = try ChunkedTransferGate(policy: .reject)
        let resourceID = try ResourceID("res-t24-reject")
        var readPermits: [ChunkedTransferPermit] = []
        for _ in 0..<4 {
            readPermits.append(
                try await gate.acquire(direction: .read, resourceID: resourceID)
            )
        }
        do {
            _ = try await gate.acquire(direction: .read, resourceID: resourceID)
            XCTFail("第 5 块读应被立即拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "读并发超限应抛 quotaExceeded")
        }
        let writePermit = try await gate.acquire(
            direction: .write, resourceID: resourceID
        )
        do {
            _ = try await gate.acquire(direction: .write, resourceID: resourceID)
            XCTFail("第 2 块写应被立即拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "写并发超限应抛 quotaExceeded")
        }
        for permit in readPermits {
            await gate.release(permit)
        }
        await gate.release(writePermit)
        let reads = await gate.inFlightChunkCount(
            direction: .read, resourceID: resourceID
        )
        let writes = await gate.inFlightChunkCount(
            direction: .write, resourceID: resourceID
        )
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(writes, 0)
    }

    // MARK: 写入负例与 seal 校验

    func testWriteRejectionsIdempotentRetryAndSealVerification() async throws {
        let fixture = try makeFixture()
        let operation = "op-negative"
        let expected = Int64(ProtocolQuotas.maxChunkBytes) + 1
        let lease = try await createViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            expectedByteLength: expected
        )
        // T20 入站桥暴露全部 6 个资源方法。
        let bridge = ExternalResourceInboundBridge(
            handler: fixture.handler, pluginID: fixture.pluginA
        )
        let bridgeHandlers = bridge.inboundRequestHandlers()
        XCTAssertEqual(bridgeHandlers.count, 6)
        XCTAssertNotNil(bridgeHandlers[ProtocolMethod.resourceWrite.rawValue])

        // 单块 > 256 KiB：Preflight 直接 quotaExceeded。
        let oversized = Data(repeating: 0x41, count: ProtocolQuotas.maxChunkBytes + 1)
        do {
            _ = try await fixture.handler.write(
                pluginID: fixture.pluginA,
                params: writeParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: 0,
                    data: oversized
                )
            )
            XCTFail("超过 256 KiB 的块应被拒绝")
        } catch {
            assertKind(error, .quotaExceeded, "超块应抛 quotaExceeded")
        }

        // 坏 Base64：invalidState。
        do {
            _ = try await fixture.handler.write(
                pluginID: fixture.pluginA,
                params: writeParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: 0,
                    dataBase64: "!!!!not-base64!!!!",
                    sha256: ResourceObjectStore.sha256Hex(Data("AAAA".utf8))
                )
            )
            XCTFail("坏 Base64 应被拒绝")
        } catch {
            assertKind(error, .invalidState, "坏 Base64 应抛 invalidState")
        }

        // 块摘要不符：invalidState。
        do {
            _ = try await fixture.handler.write(
                pluginID: fixture.pluginA,
                params: writeParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: 0,
                    data: Data("AAAA".utf8),
                    sha256: String(repeating: "0", count: 64)
                )
            )
            XCTFail("块摘要不符应被拒绝")
        } catch {
            assertKind(error, .invalidState, "块摘要不符应抛 invalidState")
        }

        // 正确写入 → 同偏移同摘要幂等重试 → 同偏移异内容拒绝。
        let chunk = Data("AAAA".utf8)
        let committed = try await writeViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            lease: lease, offset: 0, data: chunk
        )
        XCTAssertEqual(committed, 4)
        let retried = try await writeViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            lease: lease, offset: 0, data: chunk
        )
        XCTAssertEqual(retried, 4, "同偏移同摘要重试只确认已写偏移")
        do {
            _ = try await writeViaHandler(
                fixture, pluginID: fixture.pluginA, operation: operation,
                lease: lease, offset: 0, data: Data("BBBB".utf8)
            )
            XCTFail("同偏移异内容重写应被拒绝")
        } catch {
            assertKind(error, .invalidState, "异内容重写应抛 invalidState")
        }
        let stillOriginal = try await fixture.engine.fullContent(
            resourceID: lease.resourceID
        )
        XCTAssertEqual(stillOriginal, chunk, "异内容重写不得覆盖已提交内容")

        _ = try await fixture.handler.release(
            pluginID: fixture.pluginA,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: seal 摘要校验与不可变密封

    func testSealRejectsTamperingAndProducesImmutableResource() async throws {
        let fixture = try makeFixture()
        let operation = "op-seal"
        let chunk = Data("data".utf8)
        let lease = try await createViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            expectedByteLength: Int64(chunk.count)
        )
        let committed = try await writeViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            lease: lease, offset: 0, data: chunk
        )
        XCTAssertEqual(committed, Int64(chunk.count))

        // seal 总长度不符 / 摘要不符：invalidState，资源保持可写。
        do {
            _ = try await fixture.handler.seal(
                pluginID: fixture.pluginA,
                params: sealParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(chunk.count) + 1,
                    sha256: ResourceObjectStore.sha256Hex(chunk)
                )
            )
            XCTFail("seal 总长度不符应被拒绝")
        } catch {
            assertKind(error, .invalidState, "seal 长度不符应抛 invalidState")
        }
        do {
            _ = try await fixture.handler.seal(
                pluginID: fixture.pluginA,
                params: sealParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(chunk.count),
                    sha256: String(repeating: "a", count: 64)
                )
            )
            XCTFail("seal 摘要不符应被拒绝")
        } catch {
            assertKind(error, .invalidState, "seal 摘要不符应抛 invalidState")
        }

        // 正确 seal → 不可变只读资源。
        let sealedJSON = try await fixture.handler.seal(
            pluginID: fixture.pluginA,
            params: sealParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                totalByteLength: Int64(chunk.count),
                sha256: ResourceObjectStore.sha256Hex(chunk)
            )
        )
        let sealed = try ResourceSealResult(json: sealedJSON, path: .root)
        XCTAssertEqual(sealed.resourceID, lease.resourceID)
        XCTAssertEqual(sealed.byteLength, Int64(chunk.count))
        XCTAssertEqual(sealed.sha256, ResourceObjectStore.sha256Hex(chunk))

        // 密封后写入拒绝（invalidState）。
        do {
            _ = try await writeViaHandler(
                fixture, pluginID: fixture.pluginA, operation: operation,
                lease: lease, offset: Int64(chunk.count),
                data: Data("CCCC".utf8)
            )
            XCTFail("密封后写入应被拒绝")
        } catch {
            assertKind(error, .invalidState, "密封后写入应抛 invalidState")
        }

        _ = try await fixture.handler.release(
            pluginID: fixture.pluginA,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 跨插件越权与 retain / release

    func testCrossPluginDeniedAndRetainReleaseAccounting() async throws {
        let fixture = try makeFixture()
        let operation = "op-producer"
        let content = Data("data".utf8)
        let lease = try await createViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            expectedByteLength: Int64(content.count)
        )
        _ = try await writeViaHandler(
            fixture, pluginID: fixture.pluginA, operation: operation,
            lease: lease, offset: 0, data: content
        )
        _ = try await fixture.handler.seal(
            pluginID: fixture.pluginA,
            params: sealParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                totalByteLength: Int64(content.count),
                sha256: ResourceObjectStore.sha256Hex(content)
            )
        )

        // 跨插件读取 / 释放 / seal：permissionDenied。
        do {
            _ = try await fixture.handler.read(
                pluginID: fixture.pluginB,
                params: readParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    offset: 0,
                    length: 4
                )
            )
            XCTFail("跨插件读取应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨插件读取应抛 permissionDenied")
        }
        do {
            _ = try await fixture.handler.release(
                pluginID: fixture.pluginB,
                params: releaseParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID
                )
            )
            XCTFail("跨插件释放应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨插件释放应抛 permissionDenied")
        }
        do {
            _ = try await fixture.handler.seal(
                pluginID: fixture.pluginB,
                params: sealParams(
                    operation: operation,
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(content.count),
                    sha256: ResourceObjectStore.sha256Hex(content)
                )
            )
            XCTFail("跨插件 seal 应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "跨插件 seal 应抛 permissionDenied")
        }

        // retain：同插件同操作签发延长租约，可继续读取。
        let retainedJSON = try await fixture.handler.retain(
            pluginID: fixture.pluginA,
            params: retainParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        let retained = try ResourceRetainResult(json: retainedJSON, path: .root)
        XCTAssertNotEqual(retained.newLeaseID, lease.leaseID)
        let readJSON = try await fixture.handler.read(
            pluginID: fixture.pluginA,
            params: readParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: retained.newLeaseID,
                offset: 0,
                length: Int64(content.count)
            )
        )
        let readResult = try ResourceReadResult(json: readJSON, path: .root)
        let readData = try XCTUnwrap(
            Data(base64Encoded: readResult.dataBase64),
            "读取结果应为合法 Base64"
        )
        XCTAssertEqual(readData, content)

        // 释放原租约与续持租约：最后一个引用释放后数据销毁。
        let firstRelease = try await fixture.handler.release(
            pluginID: fixture.pluginA,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: lease.leaseID
            )
        )
        let firstReleased = try ResourceReleaseResult(
            json: firstRelease, path: .root
        ).released
        XCTAssertTrue(firstReleased)
        let secondRelease = try await fixture.handler.release(
            pluginID: fixture.pluginA,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: retained.newLeaseID
            )
        )
        let secondReleased = try ResourceReleaseResult(
            json: secondRelease, path: .root
        ).released
        XCTAssertTrue(secondReleased)
        // 幂等重复释放返回 false。
        let repeatRelease = try await fixture.handler.release(
            pluginID: fixture.pluginA,
            params: releaseParams(
                operation: operation,
                resourceID: lease.resourceID,
                leaseID: retained.newLeaseID
            )
        )
        let repeatReleased = try ResourceReleaseResult(
            json: repeatRelease, path: .root
        ).released
        XCTAssertFalse(repeatReleased)
        let usage = await fixture.store.globalUsageBytes()
        XCTAssertEqual(usage, 0)
        let snapshot = await fixture.store.snapshot(resourceID: lease.resourceID)
        XCTAssertNil(snapshot, "最后一个租约释放后对象应销毁")
        try fixture.counter.assertNoLeaks()
    }
}
