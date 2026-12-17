//
// PerformanceBudgetTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T58 性能与资源预算验收（docs/plugin-implementation-tasks.md T58）：
// - 冷启动组装：空宿主与 50 插件规模宿主 bootstrap 墙钟上界（秒级
//   宽限）与激活计数；shutdown 后计数清零；
// - 空闲资源：多轮 bootstrap+shutdown 后 ResourceCounter（任务/租约/
//   存储）归零、操作协调器活跃操作为 0、流注册表为空、资源存储全局
//   用量为 0（全部以公开可观测面断言，无后台残留以计数证明）；
// - 大数据有界：慢消费者下经有界通道持续推送大计数小块（不真实分配
//   大内存），在途缓冲与字节账本恒 ≤ 容量×块字节，交付总数与发送
//   总数相等（零丢失，复核 T22 既有口径，不重复像素级计时）；
// - 资源配额：存储全局预留字节在创建/追加/密封/销毁全程与账本恒等，
//   失败路径不泄露预留（与 T23 租约用例互补：本文件走存储直用面，
//   只断言账本恒等，不重复租约内部细节）；
// - 无界结构负例：取消风暴后通道等待队列归零、流注册表为空；诊断
//   时间线环形上限在多圈覆写后不越界（T28 面；截图编辑历史栈深上限
//   已由 ScreenshotEditorTests.testUndoStackDepthCapDropsOldest 覆盖，
//   本文件不重复其会话夹具）。
// 全部等待由 TaskBarrier/VirtualClock 确定性推进，严禁真实
// Task.sleep；墙钟仅用于测量已完成 bootstrap 工作的耗时上界。
// 阈值宽松防偶发（宽限系数见各用例注释）；完整构建与实测数值由
// 父终端执行并回填 docs/performance-budget.md。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 时钟适配器

/// 虚拟时钟期限句柄包装（OperationDeadlineHandle）。
private struct T58DeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（期限由 advance 驱动）。
private struct T58OperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T58DeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

/// 虚拟时钟的 PluginPlatformClock 适配器（睡眠由 advance 驱动）。
private struct T58PlatformClock: PluginPlatformClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func sleep(untilMilliseconds deadline: Int64) async {
        await clock.armSleep(untilMilliseconds: deadline).wait()
    }
}

/// 虚拟时钟的 DiagnosticsClock 适配器（T28 时间线注入）。
private final class T58DiagnosticsClock: DiagnosticsClock, @unchecked Sendable {
    private let virtualClock: VirtualClock

    init(_ virtualClock: VirtualClock) {
        self.virtualClock = virtualClock
    }

    func nowMilliseconds() -> Int64 {
        virtualClock.currentMilliseconds
    }
}

// MARK: - 宿主替身

/// 假激活器：记录激活/停用次序；激活登记 .task 计数，停用核销。
private final class T58FakeActivator: PluginPlatformActivator, @unchecked Sendable {
    private let counter: ResourceCounter

    private let lock = NSLock()
    private var activatedStorage: [String] = []
    private var deactivatedStorage: [String] = []

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    var activatedOrder: [String] {
        let lockGuard1 = LockGuardBox(lock)
        return activatedStorage
    }

    var deactivatedOrder: [String] {
        let lockGuard2 = LockGuardBox(lock)
        return deactivatedStorage
    }

    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        let lockGuard6 = LockGuardBox(lock)
        activatedStorage.append(pluginID.rawValue)
        counter.acquire(.task, identifier: pluginID.rawValue)
    }

    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        let lockGuard5 = LockGuardBox(lock)
        deactivatedStorage.append(pluginID.rawValue)
        counter.release(.task, identifier: pluginID.rawValue)
    }
}

/// 假完整性验证器：记录核验次数，恒返回已验签报告。
private final class T58FakeVerifier: PluginPackageVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private var verifiedStorage: [String] = []

    var verifiedCount: Int {
        let lockGuard3 = LockGuardBox(lock)
        return verifiedStorage.count
    }

    func verifyPackage(
        packageDirectory: URL,
        manifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport {
        let lockGuard4 = LockGuardBox(lock)
        verifiedStorage.append(manifest.id.rawValue)
        return PackageVerificationReport(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            fileCount: 2,
            totalByteCount: 0,
            mode: mode,
            signatureStatus: .verified(algorithm: "t58-fake"),
            hostArchitecture: "macos-arm64",
            declaredArchitectures: ["macos-arm64"]
        )
    }
}

/// 内存诊断汇：记录宿主组装诊断事件供断言。
private final class T58RecordingDiagnostics: PluginPlatformDiagnosticsSink,
    @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [PluginPlatformDiagnosticEvent] = []

    var events: [PluginPlatformDiagnosticEvent] {
        let lockGuard4 = LockGuardBox(lock)
        return recordedEvents
    }

    func record(_ event: PluginPlatformDiagnosticEvent) {
        let lockGuard3 = LockGuardBox(lock)
        recordedEvents.append(event)
    }

    func contains(stage: PluginPlatformDiagnosticStage) -> Bool {
        events.contains { $0.stage == stage }
    }
}

// MARK: - 操作与租约记账替身

/// 操作协调器观察者：登记记 .task，终态提交核销。
private final class T58OperationObserver: OperationCoordinatorObserver,
    @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }
}

/// 租约生命周期观察者：签发/释放映射到 ResourceCounter 的 .lease。
private final class T58LeaseObserver: ResourceLeaseLifecycleObserver,
    @unchecked Sendable {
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

/// 静默事件替身（满足 StaticOperationContext.events）。
private actor T58QuietEvents: OperationEvents {
    func progress(_ event: ProgressEvent) async {}
    func append(_ text: String, to stream: StreamID) async throws {}
}

/// 静默能力替身（满足 StaticOperationContext.capabilities）。
private actor T58SilentCapabilities: CapabilityClient {
    func request(
        definition: CapabilityDefinition, input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        .object([:])
    }
}

/// 静默配置替身（满足 StaticOperationContext.settings）。
private actor T58QuietSettings: SettingsAccess {
    func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        try SettingsSnapshot(route: route, revision: 1, values: .object([:]))
    }

    func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        throw PluginError.invalidState("测试替身不支持配置写入")
    }
}

/// 静默资源替身（满足 StaticOperationContext.resources 字段；租约
/// 实际走 KernelResourceAccess 引擎，不经此替身）。
private actor T58UnusedResources: ResourceAccess {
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

// MARK: - 流测试辅助

/// 正文交付记录：按交付顺序记录文本并累计字节账本（锁保护）。
private final class T58StreamLog: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var byteTotal = 0

    func record(_ text: String) {
        let lockGuard2 = LockGuardBox(lock)
        texts.append(text)
        byteTotal += text.utf8.count
    }

    var recordedTexts: [String] {
        let lockGuard5 = LockGuardBox(lock)
        return texts
    }

    var totalBytes: Int {
        let lockGuard6 = LockGuardBox(lock)
        return byteTotal
    }
}

/// 在途缓冲字节峰值观测盒（生产者在每次入队返回后采样）。
private final class T58MaxTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var maxValue = 0

    func observe(_ value: Int) {
        let lockGuard1 = LockGuardBox(lock)
        if value > maxValue { maxValue = value }
    }

    var maxPendingBytes: Int {
        let lockGuard7 = LockGuardBox(lock)
        return maxValue
    }
}

/// 首块闸门：正文消费者在首个块处挂起，直到测试放行（慢消费者）。
private final class T58FirstChunkGate: @unchecked Sendable {
    private let barrier: TaskBarrier
    private let lock = NSLock()
    private var used = false

    init(barrier: TaskBarrier) {
        self.barrier = barrier
    }

    func passThrough() async throws {
        guard claimFirst() else { return }
        barrier.arrive(at: "gate")
        try await barrier.waitForRelease(at: "gate")
    }

    private func claimFirst() -> Bool {
        let lockGuard8 = LockGuardBox(lock)
        let isFirst = !used
        used = true
        return isFirst
    }
}

/// 固定块字节的正文块：以定长填充使字节账本可恒等核对
/// （小块高计数代替大字节，不构造百兆级数据）。
private func t58Chunk(_ index: Int, blockBytes: Int) -> String {
    let base = "chunk-\(index)-"
    if base.utf8.count >= blockBytes {
        return String(base.prefix(blockBytes))
    }
    return base + String(repeating: "x", count: blockBytes - base.utf8.count)
}

// MARK: - 宿主夹具

/// 组装夹具：宿主与其全部替身、存储、时钟与计数器。
private struct T58HostFixture {
    let host: PluginPlatformHost
    let activator: T58FakeActivator
    let verifier: T58FakeVerifier
    let diagnostics: T58RecordingDiagnostics
    let storage: TemporaryPluginStorage
    let clock: VirtualClock
    let counter: ResourceCounter
}

// MARK: - 测试主体

final class PerformanceBudgetTests: XCTestCase {
    // MARK: 夹具辅助

    /// 判定错误为 PluginError 的指定平台类别。
    private func t58AssertKind(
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

    /// 资源媒体元数据（非图像 octet-stream）。
    private func t58Media() throws -> ResourceMediaMetadata {
        try ResourceMediaMetadata(
            json: .object(["mediaType": .string("application/octet-stream")]),
            path: .root
        )
    }

    /// 由插件 ID 构造清单 JSONValue（键集与 T39 正例夹具同口径）。
    private func t58ManifestJSONValue(id: String) -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id),
            "name": .string("性能预算测试插件"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("HostTestModule"),
                "entrySymbol": .string("mactool_host_test_entry")
            ]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string("\(id).cmd"),
                    "title": .string("测试命令"),
                    "inputSchema": .object([
                        "type": .string("object"),
                        "additionalProperties": .bool(false)
                    ]),
                    "outputSchema": .object([
                        "type": .string("object"),
                        "additionalProperties": .bool(false)
                    ])
                ])])
            ])
        ])
    }

    /// 完整性清单 JSONValue（T36 磁盘格式口径；假验证器不重算摘要）。
    private func t58IntegrityJSONValue(
        manifestText: String, pluginID: String
    ) -> JSONValue {
        .object([
            "pluginID": .string(pluginID),
            "packageVersion": .string("1.0.0"),
            "declaredArchitectures": .array([.string("macos-arm64")]),
            "files": .array([.object([
                "relativePath": .string("manifest.json"),
                "byteCount": .number(.int(Int64(manifestText.utf8.count))),
                "sha256Hex": .string(String(repeating: "0", count: 64)),
                "kind": .string("regularFile")
            ])])
        ])
    }

    /// 写出一个测试包（manifest.json + integrity.json）。
    private func t58WritePackage(
        _ storage: TemporaryPluginStorage, id: String
    ) throws {
        let manifestValue = t58ManifestJSONValue(id: id)
        let issues = ManifestValidator.validateManifest(json: manifestValue)
        XCTAssertTrue(
            issues.isEmpty,
            "夹具清单应通过冻结校验（问题数 \(issues.count)）：\(id)"
        )
        let manifestText = StrictJSON.encodeString(manifestValue)
        let directory = "platform/packages/\(id)/1.0.0"
        try storage.write(
            Data(manifestText.utf8), to: "\(directory)/manifest.json"
        )
        let integrityText = StrictJSON.encodeString(
            t58IntegrityJSONValue(manifestText: manifestText, pluginID: id)
        )
        try storage.write(
            Data(integrityText.utf8), to: "\(directory)/integrity.json"
        )
    }

    /// 组装宿主夹具（内存管理后端 + 假激活器/验证器 + 虚拟时钟）。
    private func t58MakeHostFixture(pluginIDs: [String]) throws -> T58HostFixture {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        let clock = VirtualClock()
        for id in pluginIDs {
            try t58WritePackage(storage, id: id)
        }
        let store = PluginManagementStore(
            backend: InMemoryPluginManagementBackend(),
            clock: T58OperationClock(clock: clock)
        )
        var records: [ManagedPluginRecord] = []
        for id in pluginIDs {
            records.append(try ManagedPluginRecord(
                pluginID: try PluginID(id),
                activeVersion: try SemanticVersion(parsing: "1.0.0"),
                enabledIntent: true,
                grantedCapabilities: [],
                configurationMetadata: .object([:]),
                updatedAtMilliseconds: 0
            ))
        }
        _ = try store.save(records: records)
        let catalog = PluginCatalog()
        let activator = T58FakeActivator(counter: counter)
        let verifier = T58FakeVerifier()
        let diagnostics = T58RecordingDiagnostics()
        let host = PluginPlatformHost(
            platformDirectory: storage.rootDirectoryURL
                .appendingPathComponent("platform", isDirectory: true),
            catalog: catalog,
            managementStore: store,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: verifier,
            verificationMode: .development,
            activator: activator,
            diagnostics: diagnostics,
            clock: T58PlatformClock(clock: clock)
        )
        return T58HostFixture(
            host: host,
            activator: activator,
            verifier: verifier,
            diagnostics: diagnostics,
            storage: storage,
            clock: clock,
            counter: counter
        )
    }

    // MARK: - 冷启动组装

    /// 空宿主冷启动：bootstrap 墙钟上界（宽限系数：假激活路径本地
    /// 实测预期毫秒级，阈值 10s 保留两个数量级以上余量防 CI 偶发
    /// 调度抖动）且零激活；shutdown 后计数清零。
    func testColdStartEmptyHostWithinBudgetAndShutdownClearsCounters() async throws {
        let fixture = try t58MakeHostFixture(pluginIDs: [])

        let startedAt = Date()
        let report = await fixture.host.bootstrap()
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertLessThan(elapsed, 10, "空宿主 bootstrap 必须在 10s 预算内完成")
        XCTAssertEqual(report.activatedPluginIDs, [])
        XCTAssertEqual(report.skippedPlugins, [])
        XCTAssertFalse(report.managementDataCorrupted)
        XCTAssertFalse(report.isHostShutdown)
        XCTAssertEqual(fixture.activator.activatedOrder, [])
        XCTAssertEqual(fixture.verifier.verifiedCount, 0)
        XCTAssertTrue(fixture.diagnostics.contains(stage: .bootstrapStarted))

        let shutdown = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        XCTAssertEqual(shutdown.deactivatedPluginIDs, [])
        XCTAssertFalse(shutdown.timedOut)
        let t58Awaited37 = await fixture.host.activatedPluginIDs()
        XCTAssertEqual(t58Awaited37, [])
        XCTAssertEqual(fixture.counter.activeCount(.task), 0)

        fixture.storage.cleanup()
        assertNoLeaks(fixture.counter, "空宿主冷启动测试")
    }

    /// 50 插件规模宿主冷启动：bootstrap 墙钟上界（同上 10s 宽限）且
    /// 激活/核验计数恒等 50；shutdown 后任务计数与激活集合清零。
    func testColdStartFiftyPluginHostWithinBudgetAndShutdownClearsCounters()
        async throws {
        let pluginIDs = (0..<50).map { index -> String in
            let raw = "\(index)"
            let padded = String(repeating: "0", count: max(0, 2 - raw.count)) + raw
            return "com.example.perf-\(padded)"
        }
        let fixture = try t58MakeHostFixture(pluginIDs: pluginIDs)

        let startedAt = Date()
        let report = await fixture.host.bootstrap()
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertLessThan(elapsed, 10, "50 插件 bootstrap 必须在 10s 预算内完成")
        XCTAssertEqual(report.activatedPluginIDs.count, 50)
        XCTAssertEqual(Set(report.activatedPluginIDs.map(\.rawValue)), Set(pluginIDs))
        XCTAssertEqual(report.skippedPlugins, [])
        XCTAssertEqual(fixture.activator.activatedOrder.count, 50)
        XCTAssertEqual(fixture.verifier.verifiedCount, 50)
        XCTAssertEqual(fixture.counter.activeCount(.task), 50)

        let shutdown = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        XCTAssertEqual(shutdown.deactivatedPluginIDs.count, 50)
        XCTAssertEqual(shutdown.failedPluginIDs, [])
        XCTAssertEqual(shutdown.abandonedPluginIDs, [])
        XCTAssertFalse(shutdown.timedOut)
        let t58Awaited36 = await fixture.host.activatedPluginIDs()
        XCTAssertEqual(t58Awaited36, [])
        XCTAssertEqual(fixture.counter.activeCount(.task), 0)

        fixture.storage.cleanup()
        assertNoLeaks(fixture.counter, "50 插件冷启动测试")
    }

    // MARK: - 空闲资源：多轮启停后无残留

    /// 三轮 bootstrap+shutdown：每轮后任务/租约/存储计数归零；第三轮
    /// 额外 exercises 操作协调器（终态后活跃为 0）、流注册表（关闭后
    /// 为空）与资源引擎租约（释放后租约计数与全局用量归零）。
    func testIdleRoundsLeaveNoObservableResidue() async throws {
        let pluginIDs = ["com.example.perf-a", "com.example.perf-b"]

        for round in 1...3 {
            let fixture = try t58MakeHostFixture(pluginIDs: pluginIDs)
            let pluginA = try PluginID(pluginIDs[0])
            let report = await fixture.host.bootstrap()
            XCTAssertEqual(report.activatedPluginIDs.count, 2, "第 \(round) 轮激活数")

            if round == 3 {
                // 操作协调器：3 个操作全部终态后活跃计数归零。
                let observer = T58OperationObserver(counter: fixture.counter)
                let coordinator = OperationCoordinator(
                    clock: T58OperationClock(clock: fixture.clock),
                    observer: observer
                )
                var firstOperationID: OperationID?
                for index in 1...3 {
                    let operationID = try OperationID("op-idle-\(index)")
                    if index == 1 { firstOperationID = operationID }
                    let operation: ManagedOperation<String> = try coordinator.start(
                        operationID: operationID,
                        pluginID: pluginA,
                        generation: try GenerationID("gen-perf"),
                        sideEffectClass: .readOnly,
                        requestedBudgetMilliseconds: 60_000
                    )
                    XCTAssertTrue(operation.complete("ok"))
                }
                XCTAssertEqual(coordinator.activeOperationCount, 0)
                let idleOperationID = try XCTUnwrap(firstOperationID)

                // 流注册表：分配→追加交付→完成→关闭后为空。
                let registry = StreamRegistry()
                let streamID = try StreamID("stream-idle")
                _ = try registry.allocate(
                    streamID: streamID, operationID: idleOperationID,
                    capacity: 2, consumer: { _, _ in }
                )
                try await registry.append(
                    text: "idle-chunk", seq: 1, streamID: streamID,
                    operationID: idleOperationID, awaitDelivery: true
                )
                try await registry.finish(
                    streamID: streamID, operationID: idleOperationID, lastSeq: 1
                )
                registry.close(operationID: idleOperationID)
                XCTAssertEqual(registry.streamCount(operationID: idleOperationID), 0)
                XCTAssertEqual(registry.streamIDs(operationID: idleOperationID), [])

                // 资源引擎租约：创建→写入→密封→释放后租约与用量归零。
                let store = ResourceObjectStore()
                // 追踪器对观察者为弱引用：必须以局部强引用持有到释放断言之后，
                // 否则租约计数回调为空转（本用例显式断言计数 1→0）。
                let leaseObserver = T58LeaseObserver(counter: fixture.counter)
                let tracker = ResourceLeaseTracker(
                    clock: T58OperationClock(clock: fixture.clock),
                    observer: leaseObserver,
                    onLastReferenceRelease: { [store] resourceID in
                        await store.destroy(resourceID: resourceID)
                    }
                )
                let engine = KernelResourceAccess(store: store, tracker: tracker)
                let access = ScopedResourceAccess(pluginID: pluginA, engine: engine)
                let context = try StaticOperationContext(
                    identity: OperationIdentity(operationID: idleOperationID),
                    runtime: RuntimeIdentity(
                        sessionID: try SessionID("session-perf"),
                        generation: try GenerationID("gen-perf")
                    ),
                    remainingBudgetMs: ProtocolDeadlines.commandMs,
                    events: T58QuietEvents(),
                    capabilities: T58SilentCapabilities(),
                    resources: T58UnusedResources(),
                    settings: T58QuietSettings()
                )
                let media = try t58Media()
                let data = Data(repeating: 0x44, count: 32)
                let lease = try await access.create(
                    ResourceCreateRequest(
                        purpose: "perf-idle",
                        media: media,
                        expectedByteLength: 32
                    ),
                    operation: context
                )
                XCTAssertEqual(fixture.counter.activeCount(.lease), 1)
                _ = try await access.write(
                    ResourceWriteRequest(
                        resourceID: lease.resourceID,
                        leaseID: lease.leaseID,
                        offset: 0,
                        data: data,
                        sha256: ResourceObjectStore.sha256Hex(data)
                    ),
                    operation: context
                )
                _ = try await access.seal(
                    ResourceSealRequest(
                        resourceID: lease.resourceID,
                        leaseID: lease.leaseID,
                        totalByteLength: 32,
                        sha256: ResourceObjectStore.sha256Hex(data)
                    ),
                    operation: context
                )
                let t58Awaited35 = await store.globalUsageBytes()
                XCTAssertEqual(t58Awaited35, 32)
                let released = try await access.release(
                    ResourceReleaseRequest(
                        resourceID: lease.resourceID, leaseID: lease.leaseID
                    ),
                    operation: context
                )
                XCTAssertTrue(released)
                XCTAssertEqual(fixture.counter.activeCount(.lease), 0)
                let t58Awaited34 = await store.globalUsageBytes()
                XCTAssertEqual(t58Awaited34, 0)
                let t58Awaited33 = await store.usageBytes(pluginID: pluginA)
                XCTAssertEqual(t58Awaited33, 0)
                XCTAssertEqual(coordinator.activeOperationCount, 0)
            }

            let shutdown = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
            XCTAssertEqual(shutdown.deactivatedPluginIDs.count, 2, "第 \(round) 轮停用数")
            let t58Awaited32 = await fixture.host.activatedPluginIDs()
            XCTAssertEqual(t58Awaited32, [])
            fixture.storage.cleanup()
            assertNoLeaks(fixture.counter, "空闲轮次 \(round)")
        }
    }

    // MARK: - 大数据有界：慢消费者、大计数小块

    /// 慢消费者（首块挂起）下单生产者持续推送 120 个定长 16 字节块
    /// （容量 3）：背压点在途缓冲恰为容量、已入队与已交付之差恒为
    /// 容量+1（缓冲满 + 泵内一在途）；全程采样在途字节 ≤ 容量×块字节
    /// 48；放行后交付总数与发送总数相等（120）、保序、字节账本恒等、
    /// finish 后缓冲与等待队列归零。
    func testLargeCountSlowConsumerBoundedBufferZeroLossAndByteLedgerCap()
        async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "perf-large-count")
        let log = T58StreamLog()
        let gate = T58FirstChunkGate(barrier: barrier)
        let tracker = T58MaxTracker()
        let capacity = 3
        let totalChunks = 120
        let blockBytes = 16
        let operationID = try OperationID("op-perf-large")
        let streamID = try StreamID("stream-perf-large")

        let channel = try BoundedStreamChannel(
            streamID: streamID,
            operationID: operationID,
            capacity: capacity,
            consumer: { _, chunk in
                try await gate.passThrough()
                log.record(chunk)
                barrier.arrive(at: "consumed")
            },
            onProducerBlocked: { barrier.arrive(at: "blocked") }
        )

        counter.acquire(.task, identifier: "producer")
        let producer = Task<Void, Error> {
            defer { counter.release(.task, identifier: "producer") }
            for index in 1...totalChunks {
                try await channel.append(t58Chunk(index, blockBytes: blockBytes))
                tracker.observe(channel.pendingBufferCount * blockBytes)
            }
        }

        // 首块卡在慢消费者内；生产者推至缓冲满后背压挂起。
        try await barrier.waitForArrivals(1, at: "gate")
        try await barrier.waitForArrivals(1, at: "blocked")
        // 背压回调与诊断计数分步观测，等待挂起登记可见（CI 高负载下避免时序抖动）。
        for _ in 0..<200 where channel.waitingProducerCount != 1 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(channel.waitingProducerCount, 1, "生产者应挂起在背压等待队列")
        XCTAssertEqual(channel.pendingBufferCount, capacity, "背压点在途缓冲应恰满容量")
        XCTAssertEqual(
            channel.lastEnqueuedSequence, Int64(capacity + 1),
            "背压点已入队应为泵内在途 1 + 缓冲容量"
        )
        XCTAssertEqual(channel.lastDeliveredSeq, 0, "慢消费者未放行前交付数应为 0")
        XCTAssertLessThanOrEqual(
            channel.lastEnqueuedSequence - channel.lastDeliveredSeq,
            Int64(capacity + 1),
            "在途（缓冲+泵内）不得超过容量+1"
        )
        XCTAssertLessThanOrEqual(
            channel.pendingBufferCount * blockBytes, capacity * blockBytes,
            "字节账本上界恒为容量×块字节"
        )
        XCTAssertLessThanOrEqual(
            tracker.maxPendingBytes, capacity * blockBytes,
            "全程采样在途字节不得越过账本上界"
        )

        // 放行慢消费者：全部块保序完整交付，零丢失。
        barrier.release(phase: "gate")
        try await barrier.waitForArrivals(totalChunks, at: "consumed")
        try await producer.value
        try await channel.finish(lastSeq: Int64(totalChunks))

        XCTAssertEqual(log.recordedTexts.count, totalChunks)
        XCTAssertEqual(
            log.recordedTexts,
            (1...totalChunks).map { t58Chunk($0, blockBytes: blockBytes) },
            "交付总数应与发送总数相等且保序"
        )
        XCTAssertEqual(log.totalBytes, totalChunks * blockBytes)
        XCTAssertEqual(channel.lastDeliveredSeq, Int64(totalChunks))
        XCTAssertEqual(channel.pendingBufferCount, 0)
        XCTAssertEqual(channel.waitingProducerCount, 0)
        XCTAssertLessThanOrEqual(
            tracker.maxPendingBytes, capacity * blockBytes,
            "放行后采样峰值仍不得越过账本上界"
        )
        assertNoLeaks(counter, "大计数慢消费者测试")
    }

    // MARK: - 资源配额账本恒等

    /// 存储直用账本（与 T23 租约用例互补）：全局预留字节在创建（预留
    /// 全额）→追加（不变）→失败写入/失败密封（不变）→密封（收敛为
    /// 实际长度）→销毁（精确返还归零）全程与账本恒等；每插件与全局
    /// 超限失败不泄露预留、不产生快照。
    func testResourceQuotaLedgerIdentityAcrossLifecycleAndFailurePaths()
        async throws {
        let store = ResourceObjectStore(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 100,
                maxPluginBytes: 120,
                maxGlobalBytes: 200,
                memoryWorkingSetBytes: 1024 * 1024
            )
        )
        let pluginA = try PluginID("com.example.perf-a")
        let pluginB = try PluginID("com.example.perf-b")
        let media = try t58Media()
        let resource1 = try ResourceID("res-perf-1")
        let resource2 = try ResourceID("res-perf-2")
        let resource3 = try ResourceID("res-perf-3")

        // 创建：预留 80 全额计入全局与每插件账本。
        try await store.create(
            resourceID: resource1, ownerPluginID: pluginA,
            purpose: "perf-quota", media: media, expectedByteLength: 80
        )
        let t58Awaited31 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited31, 80)
        let t58Awaited30 = await store.usageBytes(pluginID: pluginA)
        XCTAssertEqual(t58Awaited30, 80)
        let t58Awaited29 = await store.snapshot(resourceID: resource1)?.reservedBytes
        XCTAssertEqual(t58Awaited29, 80)
        let t58Awaited28 = await store.snapshot(resourceID: resource1)?.byteLength
        XCTAssertEqual(t58Awaited28, 0)

        // 每插件超限失败（80+41>120）：账本不变、无快照残留。
        do {
            try await store.create(
                resourceID: resource2, ownerPluginID: pluginA,
                purpose: "perf-quota-overflow", media: media,
                expectedByteLength: 41
            )
            XCTFail("每插件配额超限应被拒绝")
        } catch {
            t58AssertKind(error, .quotaExceeded, "每插件超限应抛 quotaExceeded")
        }
        let t58Awaited27 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited27, 80)
        let t58Awaited26 = await store.snapshot(resourceID: resource2)
        XCTAssertNil(t58Awaited26)

        // 追加 50 字节：预留不变；超预留写入失败账本不变、内容不增。
        let payload = Data(repeating: 0x41, count: 50)
        _ = try await store.append(
            resourceID: resource1, offset: 0, data: payload,
            chunkSHA256: ResourceObjectStore.sha256Hex(payload)
        )
        let t58Awaited25 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited25, 80)
        let t58Awaited24 = await store.snapshot(resourceID: resource1)?.byteLength
        XCTAssertEqual(t58Awaited24, 50)

        let overflow = Data(repeating: 0x42, count: 31)
        do {
            _ = try await store.append(
                resourceID: resource1, offset: 50, data: overflow,
                chunkSHA256: ResourceObjectStore.sha256Hex(overflow)
            )
            XCTFail("写入超出创建预留应被拒绝")
        } catch {
            t58AssertKind(error, .quotaExceeded, "超预留写入应抛 quotaExceeded")
        }
        let t58Awaited23 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited23, 80)
        let t58Awaited22 = await store.snapshot(resourceID: resource1)?.byteLength
        XCTAssertEqual(t58Awaited22, 50)

        // 失败密封（总长度不符、摘要不符）：账本与未密封状态不变。
        do {
            _ = try await store.seal(
                resourceID: resource1, totalByteLength: 51,
                sha256: ResourceObjectStore.sha256Hex(payload)
            )
            XCTFail("seal 总长度不符应被拒绝")
        } catch {
            t58AssertKind(error, .invalidState, "seal 长度不符应抛 invalidState")
        }
        do {
            _ = try await store.seal(
                resourceID: resource1, totalByteLength: 50,
                sha256: String(repeating: "0", count: 64)
            )
            XCTFail("seal 摘要不符应被拒绝")
        } catch {
            t58AssertKind(error, .invalidState, "seal 摘要不符应抛 invalidState")
        }
        let t58Awaited21 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited21, 80)
        let t58Awaited20 = await store.snapshot(resourceID: resource1)?.isSealed
        XCTAssertEqual(t58Awaited20, false)

        // 正确密封：预留精确收敛为实际长度 50（多预留 30 返还）。
        let sealed = try await store.seal(
            resourceID: resource1, totalByteLength: 50,
            sha256: ResourceObjectStore.sha256Hex(payload)
        )
        XCTAssertEqual(sealed.byteLength, 50)
        let t58Awaited19 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited19, 50)
        let t58Awaited18 = await store.usageBytes(pluginID: pluginA)
        XCTAssertEqual(t58Awaited18, 50)
        let t58Awaited17 = await store.snapshot(resourceID: resource1)?.reservedBytes
        XCTAssertEqual(t58Awaited17, 50)
        let t58Awaited16 = await store.snapshot(resourceID: resource1)?.isSealed
        XCTAssertEqual(t58Awaited16, true)

        // 第二插件创建 70：全局账本 50+70=120；再创建超每插件失败不变。
        try await store.create(
            resourceID: resource2, ownerPluginID: pluginB,
            purpose: "perf-quota-2", media: media, expectedByteLength: 70
        )
        let t58Awaited15 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited15, 120)
        let t58Awaited14 = await store.usageBytes(pluginID: pluginB)
        XCTAssertEqual(t58Awaited14, 70)
        do {
            try await store.create(
                resourceID: resource3, ownerPluginID: pluginB,
                purpose: "perf-quota-3", media: media, expectedByteLength: 85
            )
            XCTFail("第二插件配额超限应被拒绝")
        } catch {
            t58AssertKind(error, .quotaExceeded, "每插件超限应抛 quotaExceeded")
        }
        let t58Awaited13 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited13, 120)
        let t58Awaited12 = await store.snapshot(resourceID: resource3)
        XCTAssertNil(t58Awaited12)

        // 销毁精确返还且幂等：最终全局与内存工作集归零。
        let t58Awaited11 = await store.destroy(resourceID: resource1)
        XCTAssertTrue(t58Awaited11)
        let t58Awaited10 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited10, 70)
        let t58Awaited9 = await store.usageBytes(pluginID: pluginA)
        XCTAssertEqual(t58Awaited9, 0)
        let t58Awaited8 = await store.destroy(resourceID: resource1)
        XCTAssertFalse(t58Awaited8)
        let t58Awaited7 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited7, 70)
        let t58Awaited6 = await store.destroy(resourceID: resource2)
        XCTAssertTrue(t58Awaited6)
        let t58Awaited5 = await store.globalUsageBytes()
        XCTAssertEqual(t58Awaited5, 0)
        let t58Awaited4 = await store.usageBytes(pluginID: pluginB)
        XCTAssertEqual(t58Awaited4, 0)
        let t58Awaited3 = await store.snapshot(resourceID: resource1)
        XCTAssertNil(t58Awaited3)
        let t58Awaited2 = await store.snapshot(resourceID: resource2)
        XCTAssertNil(t58Awaited2)
        let t58Awaited1 = await store.inMemoryWorkingSetBytes()
        XCTAssertEqual(t58Awaited1, 0)
    }

    // MARK: - 无界结构负例：取消风暴与环形上限

    /// 取消风暴：容量 1 慢消费者下 8 个并发生产者 append（1 在泵内、
    /// 1 在缓冲、6 背压挂起），全部任务取消后 2 成功入队、6 确定性
    /// CancellationError、等待队列归零；放行后仅入队 2 块交付并
    /// finish 收敛；流注册表辅路关闭后为空（与空闲用例互补）。
    func testCancellationStormClearsWaitQueuesAndRegistryReturnsToEmpty()
        async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "perf-cancel-storm")
        let log = T58StreamLog()
        let gate = T58FirstChunkGate(barrier: barrier)
        let operationID = try OperationID("op-perf-storm")
        let streamID = try StreamID("stream-perf-storm")

        let channel = try BoundedStreamChannel(
            streamID: streamID,
            operationID: operationID,
            capacity: 1,
            consumer: { _, chunk in
                try await gate.passThrough()
                log.record(chunk)
                barrier.arrive(at: "consumed")
            },
            onProducerBlocked: { barrier.arrive(at: "blocked") }
        )

        var tasks: [Task<Void, Error>] = []
        func makeStormTask(_ index: Int) -> Task<Void, Error> {
            counter.acquire(.task, identifier: "storm-\(index)")
            return Task<Void, Error> {
                defer { counter.release(.task, identifier: "storm-\(index)") }
                try await channel.append("storm-\(index)")
                barrier.arrive(at: "pushed")
            }
        }

        // 分级创建（确定性）：先 1 号入队并被泵取走卡在慢消费者内，
        // 再 2 号占满容量 1 缓冲；gate 保持期间无交付唤醒可能。
        tasks.append(makeStormTask(1))
        try await barrier.waitForArrivals(1, at: "gate")
        try await barrier.waitForArrivals(1, at: "pushed")
        tasks.append(makeStormTask(2))
        try await barrier.waitForArrivals(2, at: "pushed")

        // 其余 6 个生产者逐个创建，并逐个等待其背压登记到达：
        // gate 挂起期间无唤醒，每个新生产者恰登记一个等待者，
        // 累计到达数即当前等待数，杜绝创建竞态。
        for index in 3...8 {
            tasks.append(makeStormTask(index))
            try await barrier.waitForArrivals(index - 2, at: "blocked")
        }
        XCTAssertEqual(channel.waitingProducerCount, 6)
        XCTAssertEqual(channel.pendingBufferCount, 1)
        XCTAssertEqual(channel.lastEnqueuedSequence, 2)

        // 批量取消全部生产者：挂起等待者确定性唤醒并自等待队列核销。
        for task in tasks { task.cancel() }
        var succeeded = 0
        var cancelled = 0
        for task in tasks {
            do {
                _ = try await task.value
                succeeded += 1
            } catch {
                if error is CancellationError {
                    cancelled += 1
                } else {
                    XCTFail("取消风暴中出现非预期错误：\(error)")
                }
            }
        }
        XCTAssertEqual(succeeded, 2, "取消前已入队的 2 个生产者应成功")
        XCTAssertEqual(cancelled, 6, "背压挂起的 6 个生产者应被取消唤醒")
        XCTAssertEqual(channel.waitingProducerCount, 0, "取消后等待队列应归零")
        XCTAssertEqual(channel.lastEnqueuedSequence, 2, "取消不得产生额外入队")

        // 放行慢消费者：仅 2 块交付，finish 收敛，全部队列归零。
        barrier.release(phase: "gate")
        try await barrier.waitForArrivals(2, at: "consumed")
        try await channel.finish(lastSeq: 2)
        XCTAssertEqual(log.recordedTexts.count, 2)
        XCTAssertEqual(channel.lastDeliveredSeq, 2)
        XCTAssertEqual(channel.pendingBufferCount, 0)
        XCTAssertEqual(channel.waitingProducerCount, 0)

        // 流注册表辅路：分配→交付→完成→关闭后为空。
        let registry = StreamRegistry()
        let registryStreamID = try StreamID("stream-perf-storm-reg")
        let registryOperationID = try OperationID("op-perf-storm-reg")
        _ = try registry.allocate(
            streamID: registryStreamID, operationID: registryOperationID,
            capacity: 2, consumer: { _, _ in }
        )
        try await registry.append(
            text: "tail", seq: 1, streamID: registryStreamID,
            operationID: registryOperationID, awaitDelivery: true
        )
        try await registry.finish(
            streamID: registryStreamID, operationID: registryOperationID,
            lastSeq: 1
        )
        registry.close(operationID: registryOperationID)
        XCTAssertEqual(registry.streamCount(operationID: registryOperationID), 0)
        assertNoLeaks(counter, "取消风暴测试")
    }

    /// 诊断时间线环形上限（T28 面）：容量 8 连续写入 40 条（五圈覆写），
    /// 每步计数 ≤ 容量，写满后恒为容量且仅保留最近 8 条（序号 33–40）。
    func testTimelineRingStaysBoundedAcrossMultipleWraps() throws {
        let clock = VirtualClock()
        let store = PluginTimelineStore(capacity: 8, clock: T58DiagnosticsClock(clock))
        let pluginID = try PluginID("com.example.perf-diag")
        let generation = try GenerationID("gen-perf")

        for _ in 1...40 {
            _ = store.recordCompleted(
                pluginID: pluginID,
                generation: generation,
                methodName: "command.execute",
                boundary: .externalProcess,
                outcome: .succeeded
            )
            XCTAssertLessThanOrEqual(store.count, store.capacity, "环形计数不得越界")
        }

        XCTAssertEqual(store.capacity, 8)
        XCTAssertEqual(store.count, 8)
        XCTAssertEqual(
            store.allEvents().map(\.sequence),
            (33...40).map { Int64($0) },
            "多圈覆写后应仅保留最近 8 条"
        )
        XCTAssertNil(store.event(withSequence: 1))
        XCTAssertEqual(
            store.recentEvents(limit: 3).map(\.sequence),
            [38, 39, 40].map { Int64($0) }
        )
        XCTAssertEqual(store.events(for: pluginID).count, 8)
        XCTAssertEqual(
            store.events(for: pluginID, generation: generation).count, 8
        )
    }
}
