//
// PluginUpdateRecoveryTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T33 更新与数据恢复事务单元测试（docs/plugin-implementation-tasks.md
// T33；docs/plugin-architecture.md 第 10 节）：
// - 正常更新（内存 + 文件双后端）：记录与目录同步切换新版本、日志
//   清除、迁移字段生效；新增能力场景意图 false 且授权被裁剪并经
//   T32 精确门禁重新授权，无新增能力场景意图与授权保留；
// - 逐切换点崩溃注入（备份后、日志准备后、迁移后、记录切换后、目录
//   切换后、健康检查后）：`recoverPendingTransactions()` 在新服务
//   实例上恢复后记录字节、目录清单、意图/授权三口径与预期一致，
//   重复恢复幂等；已提交后崩溃向前收敛为新版一致状态；
// - 迁移失败、健康检查失败：二进制与数据同时还原旧版且日志清除；
// - 无待办恢复零副作用；日志落盘失败拒绝切换且现状不变；恢复与进
//   行中事务互斥（屏障编排）；
// - 时间一律走注入 VirtualClock（同步检查点触发崩溃，无真实等待）；
//   每用例结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（T33 前缀，避免跨文件耦合）

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T33VirtualClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T33VirtualDeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T33VirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 日志后端失败哨兵：验证落盘失败原样透传、不包装。
private struct T33JournalSentinel: Error, Equatable {
    let marker: String
}

/// 可切换失败的内存日志后端：字节存储 + 写失败开关。
private final class T33SwitchableJournalBackend:
    PluginUpdateJournalBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var writeFailure = false

    func setFailWrite(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        writeFailure = value
    }

    func currentData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    func readUpdateJournalData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    func writeUpdateJournalData(_ data: Data?) throws {
        lock.lock()
        defer { lock.unlock() }
        if writeFailure {
            throw T33JournalSentinel(marker: "journal-write-sentinel")
        }
        storedData = data
    }
}

/// 可切换失败的内存管理后端：字节存储 + 写失败开关（口径同 T32）。
private final class T33SwitchableManagementBackend:
    PluginManagementBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var writeFailure = false

    func setFailWrite(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        writeFailure = value
    }

    func currentData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    func readManagementData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    func writeManagementData(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if writeFailure {
            throw T33JournalSentinel(marker: "management-write-sentinel")
        }
        storedData = data
    }
}

/// 崩溃检查点替身：在目标检查点同步抛出专用崩溃信号（无真实等待）。
private final class T33CrashCheckpointDouble:
    PluginUpdateCrashCheckpointing, @unchecked Sendable {
    private let lock = NSLock()
    private var targetStorage: PluginUpdateCrashCheckpoint?
    private var reachedStorage: [PluginUpdateCrashCheckpoint] = []

    var target: PluginUpdateCrashCheckpoint? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return targetStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            targetStorage = newValue
        }
    }

    var reachedCheckpoints: [PluginUpdateCrashCheckpoint] {
        lock.lock()
        defer { lock.unlock() }
        return reachedStorage
    }

    func reachedUpdateCheckpoint(_ checkpoint: PluginUpdateCrashCheckpoint) throws {
        lock.lock()
        reachedStorage.append(checkpoint)
        let currentTarget = targetStorage
        lock.unlock()
        if currentTarget == checkpoint {
            throw PluginUpdateCrashSignal(checkpoint: checkpoint)
        }
    }
}

/// 字段级迁移替身：元数据键 `legacyMode` 改名为 `mode`（值不变）。
private struct T33RenameMigrator: PluginDataMigrating {
    func migrateManagedRecord(
        _ record: ManagedPluginRecord,
        toVersion: SemanticVersion
    ) throws -> ManagedPluginRecord {
        var object: [String: JSONValue] = [:]
        if case .object(let existing) = record.configurationMetadata {
            object = existing
        }
        if let legacy = object.removeValue(forKey: "legacyMode") {
            object["mode"] = legacy
        }
        return try ManagedPluginRecord(
            pluginID: record.pluginID,
            activeVersion: record.activeVersion,
            enabledIntent: record.enabledIntent,
            grantedCapabilities: record.grantedCapabilities,
            configurationMetadata: .object(object),
            schemaVersion: record.schemaVersion,
            updatedAtMilliseconds: record.updatedAtMilliseconds
        )
    }
}

/// 迁移失败替身：模式不兼容时结构化拒绝（不回显配置内容）。
private struct T33FailingMigrator: PluginDataMigrating {
    func migrateManagedRecord(
        _ record: ManagedPluginRecord,
        toVersion: SemanticVersion
    ) throws -> ManagedPluginRecord {
        throw PluginError.invalidState("数据迁移失败：旧数据模式不兼容，拒绝切换")
    }
}

/// 健康检查替身：可配置健康/失败，可选经 TaskBarrier 挂起（并发编排）。
private final class T33FakeHealthChecker:
    PluginUpdateHealthChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var healthyStorage = true
    private var barrierStorage: TaskBarrier?
    private var callCountStorage = 0

    var healthy: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return healthyStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            healthyStorage = newValue
        }
    }

    var barrier: TaskBarrier? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return barrierStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            barrierStorage = newValue
        }
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCountStorage
    }

    func checkUpdateHealth(
        pluginID: PluginID,
        manifest: PluginManifest,
        record: ManagedPluginRecord
    ) async throws {
        let (currentHealthy, currentBarrier) = recordCall()
        if let currentBarrier {
            _ = try? await currentBarrier.arriveAndWait(at: "health")
        }
        if !currentHealthy {
            throw PluginError.invalidState("更新后健康检查失败，拒绝提交")
        }
    }

    private func recordCall() -> (healthy: Bool, barrier: TaskBarrier?) {
        lock.lock()
        defer { lock.unlock() }
        callCountStorage += 1
        return (healthyStorage, barrierStorage)
    }
}

/// 并发完成标志（证明互斥等待期间未越锁完成）。
private final class T33CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var completedFlag = false

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completedFlag
    }

    func markCompleted() {
        lock.lock()
        defer { lock.unlock() }
        completedFlag = true
    }
}

/// 恒信任策略替身（仅供 T32 首次激活精确门禁复用，激活不触达信任步）。
private struct T33AlwaysTrustPolicy: PackageTrustPolicy {
    func evaluateTrust(
        for identity: PluginIdentity,
        verificationReport: PackageVerificationReport
    ) async -> PackageTrustVerdict {
        .trusted
    }
}

/// 虚拟签名验证器替身（仅供 T32 装配复用，激活不触达验签步）。
private struct T33DummySignatureVerifier: PackageSignatureVerifier {
    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        .valid(algorithm: signature.algorithm)
    }
}

/// 测试装配：目录、内存存储/日志双后端、时钟与三类替身。
private final class T33Harness: @unchecked Sendable {
    let counter = ResourceCounter()
    let clock = VirtualClock(startingAtMilliseconds: 1_000)
    let catalog = PluginCatalog()
    let managementBackend = T33SwitchableManagementBackend()
    let journalBackend = T33SwitchableJournalBackend()
    let crashCheckpoint = T33CrashCheckpointDouble()
    let healthChecker = T33FakeHealthChecker()

    var clockAdapter: T33VirtualClockAdapter {
        T33VirtualClockAdapter(virtualClock: clock)
    }

    lazy var store = PluginManagementStore(
        backend: managementBackend,
        clock: clockAdapter
    )

    lazy var journal = UpdateRecoveryJournal(
        backend: journalBackend,
        clock: clockAdapter
    )

    lazy var transaction = PluginUpdateTransaction(
        catalog: catalog,
        managementStore: store,
        journal: journal,
        clock: clockAdapter,
        crashCheckpoint: crashCheckpoint
    )

    /// 新服务实例（与崩溃实例仅共享目录/存储/日志现状，检查点无操作）。
    func makeRecoveryTransaction() -> PluginUpdateTransaction {
        PluginUpdateTransaction(
            catalog: catalog,
            managementStore: store,
            journal: journal,
            clock: clockAdapter,
            crashCheckpoint: PluginUpdateNoCrashCheckpoint()
        )
    }
}

// MARK: - 测试集

final class PluginUpdateRecoveryTests: XCTestCase {
    // MARK: 夹具辅助

    /// 生成最小完整 inProcess 清单（版本/能力可配，口径同 T32 夹具）。
    private func t33Manifest(
        pluginID: String,
        version: String = "1.0.0",
        capabilities: [String] = []
    ) throws -> PluginManifest {
        let capabilitiesJSON = capabilities.map { capability in
            """
              { "id": "\(capability)", "purpose": "T33 测试能力" }
            """
        }.joined(separator: ",\n")
        let json = """
        {
          "manifestVersion": 1,
          "id": "\(pluginID)",
          "name": "\(pluginID)",
          "version": "\(version)",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "T33TestModule",
            "entrySymbol": "t33_test_entry"
          },
          "activation": [],
          "capabilities": [\(capabilitiesJSON)],
          "requires": [],
          "provides": [],
          "contributions": {}
        }
        """
        let issues = ManifestValidator.validateManifest(json)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
        return try PluginManifest(json: StrictJSON.parse(json), path: .root)
    }

    private func capabilitySet(_ capabilities: [String]) throws -> Set<CapabilityID> {
        Set(try capabilities.map { try CapabilityID($0) })
    }

    /// 播种旧版本现状：目录登记 v1 清单 + 管理记录落盘（整份保存，
    /// 时间戳恒为播种值 1000，便于逐字节回滚断言）。
    private func seedOldPlugin(
        harness: T33Harness,
        pluginID: String = "com.example.alpha",
        capabilities: [String] = ["clipboard.read"],
        granted: [String] = ["clipboard.read"],
        enabledIntent: Bool = true
    ) throws -> (manifest: PluginManifest, record: ManagedPluginRecord) {
        let manifest = try t33Manifest(
            pluginID: pluginID, version: "1.0.0", capabilities: capabilities
        )
        let record = try ManagedPluginRecord(
            pluginID: try PluginID(pluginID),
            activeVersion: try SemanticVersion(parsing: "1.0.0"),
            enabledIntent: enabledIntent,
            grantedCapabilities: try capabilitySet(granted),
            configurationMetadata: .object([
                "legacyMode": .string("fast"),
                "label": .string("alpha")
            ]),
            updatedAtMilliseconds: 1_000
        )
        try harness.catalog.register(manifest)
        _ = try harness.store.save(records: [record])
        return (manifest, record)
    }

    /// 迁移后配置元数据期望：`legacyMode` 改名为 `mode`。
    private var migratedMetadata: JSONValue {
        .object([
            "label": .string("alpha"),
            "mode": .string("fast")
        ])
    }

    private var legacyMetadata: JSONValue {
        .object([
            "legacyMode": .string("fast"),
            "label": .string("alpha")
        ])
    }

    /// 预期新记录（更新已推进到 2000ms 时组装；字段可配）。
    private func expectedNewRecord(
        version: String,
        enabledIntent: Bool,
        granted: [String],
        metadata: JSONValue,
        pluginID: String = "com.example.alpha"
    ) throws -> ManagedPluginRecord {
        try ManagedPluginRecord(
            pluginID: try PluginID(pluginID),
            activeVersion: try SemanticVersion(parsing: version),
            enabledIntent: enabledIntent,
            grantedCapabilities: try capabilitySet(granted),
            configurationMetadata: metadata,
            updatedAtMilliseconds: 2_000
        )
    }

    /// 断言旧状完全恢复：目录清单、记录值（含时间戳）与落盘字节不变、
    /// 日志为空（三口径逐项一致）。
    private func assertOldRestored(
        _ harness: T33Harness,
        oldManifest: PluginManifest,
        oldRecord: ManagedPluginRecord,
        beforeBytes: Data?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(
            harness.catalog.manifest(for: oldManifest.id), oldManifest,
            "目录清单应还原旧版", file: file, line: line
        )
        XCTAssertEqual(
            try harness.store.record(for: oldManifest.id), oldRecord,
            "管理记录应逐字段还原旧版", file: file, line: line
        )
        XCTAssertEqual(
            harness.managementBackend.currentData(), beforeBytes,
            "管理落盘字节应不变", file: file, line: line
        )
        XCTAssertTrue(
            try harness.journal.allEntries().isEmpty,
            "恢复日志应已清除", file: file, line: line
        )
    }

    /// 断言新状一致：目录为新清单、记录为预期新记录、日志为空。
    private func assertNewState(
        _ harness: T33Harness,
        newManifest: PluginManifest,
        expectedRecord: ManagedPluginRecord,
        expectJournalEmpty: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(
            harness.catalog.manifest(for: newManifest.id), newManifest,
            "目录清单应为新版", file: file, line: line
        )
        XCTAssertEqual(
            try harness.store.record(for: newManifest.id), expectedRecord,
            "管理记录应为预期新记录", file: file, line: line
        )
        if expectJournalEmpty {
            XCTAssertTrue(
                try harness.journal.allEntries().isEmpty,
                "恢复日志应已清除", file: file, line: line
            )
        }
    }

    /// 捕获并断言更新以指定检查点崩溃信号拒绝。
    private func assertCrash(
        at checkpoint: PluginUpdateCrashCheckpoint,
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("预期在检查点 \(checkpoint.rawValue) 模拟崩溃，但操作成功", file: file, line: line)
        } catch let signal as PluginUpdateCrashSignal {
            XCTAssertEqual(
                signal.checkpoint, checkpoint,
                "崩溃信号检查点应为目标切换点", file: file, line: line
            )
        } catch {
            XCTFail("应抛专用崩溃信号，实际：\(error)", file: file, line: line)
        }
    }

    /// 捕获 PluginError（非该类型或未抛错即失败）。
    private func capturePluginError(
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> PluginError {
        do {
            try await operation()
            XCTFail("预期抛出 PluginError，但操作成功", file: file, line: line)
            return PluginError.invalidState("unreachable")
        } catch let error as PluginError {
            return error
        } catch {
            XCTFail("错误类型不符（应为 PluginError）：\(error)", file: file, line: line)
            return PluginError.invalidState("unreachable")
        }
    }

    // MARK: 正常更新：无新增能力保留意图与授权

    func testNormalUpdateWithoutNewCapabilitiesPreservesIntentAndGrant() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        _ = try seedOldPlugin(harness: harness)
        harness.clock.advance(toMilliseconds: 2_000)

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let expected = try expectedNewRecord(
            version: "2.0.0", enabledIntent: true,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )

        let outcome = try await harness.transaction.update(
            candidateManifest: newManifest,
            migrator: T33RenameMigrator(),
            healthChecker: harness.healthChecker
        )

        XCTAssertFalse(outcome.hadNewCapabilities, "无新增能力不应检出新增")
        XCTAssertEqual(outcome.record, expected, "意图与授权保留、字段已迁移")
        XCTAssertEqual(outcome.manifest, newManifest)
        XCTAssertFalse(outcome.transactionID.isEmpty)
        XCTAssertEqual(harness.healthChecker.callCount, 1)
        try assertNewState(harness, newManifest: newManifest, expectedRecord: expected)

        // 无待办恢复：新服务实例重复恢复零副作用。
        let recoveryResults = try await harness.makeRecoveryTransaction()
            .recoverPendingTransactions()
        XCTAssertTrue(recoveryResults.isEmpty, "已提交清日志后无待恢复事务")
        try assertNewState(harness, newManifest: newManifest, expectedRecord: expected)
    }

    // MARK: 正常更新：新增能力重新授权

    func testNormalUpdateWithNewCapabilitiesResetsIntentTrimsAndRequiresReauthorization() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        _ = try seedOldPlugin(harness: harness)
        harness.clock.advance(toMilliseconds: 2_000)

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read", "clipboard.write"]
        )
        let expected = try expectedNewRecord(
            version: "2.0.0", enabledIntent: false,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )

        let outcome = try await harness.transaction.update(
            candidateManifest: newManifest,
            migrator: T33RenameMigrator(),
            healthChecker: harness.healthChecker
        )

        XCTAssertTrue(outcome.hadNewCapabilities, "新增 clipboard.write 应检出")
        XCTAssertEqual(outcome.record, expected, "意图 false 且授权裁剪为旧授权 ∩ 新声明集")
        try assertNewState(harness, newManifest: newManifest, expectedRecord: expected)

        // 待 T32 首次激活精确门禁重新授予：仅旧授权集被拒绝且记录不变；
        // 全量新授权集精确匹配后意图置 true 并保存授权快照。
        let installTransaction = PluginInstallTransaction(
            catalog: harness.catalog,
            managementStore: harness.store,
            trustPolicy: T33AlwaysTrustPolicy(),
            signatureVerifier: T33DummySignatureVerifier()
        )
        let denied = await capturePluginError {
            _ = try await installTransaction.activateFirstTime(
                pluginID: newManifest.id,
                grantedCapabilities: try capabilitySet(["clipboard.read"])
            )
        }
        XCTAssertEqual(denied.kind, .permissionDenied, "未重新授权新能力不得激活：\(denied)")
        XCTAssertEqual(
            try harness.store.record(for: newManifest.id), expected,
            "拒绝重新授权后记录不变"
        )

        let reactivated = try await installTransaction.activateFirstTime(
            pluginID: newManifest.id,
            grantedCapabilities: try capabilitySet(["clipboard.read", "clipboard.write"])
        )
        XCTAssertTrue(reactivated.enabledIntent, "精确门禁全量授权后应可启用")
        XCTAssertEqual(
            reactivated.grantedCapabilities,
            try capabilitySet(["clipboard.read", "clipboard.write"])
        )
        XCTAssertEqual(reactivated.configurationMetadata, migratedMetadata)
        XCTAssertEqual(try harness.store.record(for: newManifest.id), reactivated)
    }

    func testUpdateReplacingCapabilityTrimsGrantToEmptyIntersection() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        _ = try seedOldPlugin(harness: harness)
        harness.clock.advance(toMilliseconds: 2_000)

        // 旧能力被新能力替换：新增 screen.capture 检出，旧授权交集为空。
        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["screen.capture"]
        )
        let outcome = try await harness.transaction.update(
            candidateManifest: newManifest,
            migrator: IdentityPluginDataMigrator(),
            healthChecker: harness.healthChecker
        )

        XCTAssertTrue(outcome.hadNewCapabilities)
        XCTAssertFalse(outcome.record.enabledIntent, "新增能力的更新结果意图必须为 false")
        XCTAssertEqual(outcome.record.grantedCapabilities, [], "授权快照应裁剪为空集")
        XCTAssertEqual(
            outcome.record.configurationMetadata, legacyMetadata,
            "恒等迁移不改元数据"
        )
    }

    // MARK: 迁移失败与健康检查失败：双侧回滚

    func testMigrationFailureRestoresBinaryAndDataAndClearsJournal() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()
        harness.clock.advance(toMilliseconds: 2_000)

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let error = await capturePluginError {
            _ = try await harness.transaction.update(
                candidateManifest: newManifest,
                migrator: T33FailingMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertTrue(
            error.message.contains("数据迁移失败"),
            "应透传迁移失败：\(error.message)"
        )
        XCTAssertEqual(harness.healthChecker.callCount, 0, "迁移失败不得触达健康检查")
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )

        let results = try await harness.makeRecoveryTransaction()
            .recoverPendingTransactions()
        XCTAssertTrue(results.isEmpty, "迁移失败已回滚清日志，恢复无待办")
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )
    }

    func testHealthCheckFailureRestoresBinaryAndDataAndClearsJournal() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()
        harness.clock.advance(toMilliseconds: 2_000)
        harness.healthChecker.healthy = false

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let error = await capturePluginError {
            _ = try await harness.transaction.update(
                candidateManifest: newManifest,
                migrator: T33RenameMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertTrue(
            error.message.contains("健康检查失败"),
            "应透传健康检查失败：\(error.message)"
        )
        XCTAssertEqual(harness.healthChecker.callCount, 1)
        // 元数据迁移曾作用于新意图，回滚后必须还原旧字段值（legacyMode）。
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )

        let results = try await harness.makeRecoveryTransaction()
            .recoverPendingTransactions()
        XCTAssertTrue(results.isEmpty, "健康失败已回滚清日志，恢复无待办")
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )
    }

    // MARK: 逐切换点崩溃注入与幂等恢复

    func testCrashAtEachUncommittedCheckpointRecoversToOldIdempotently() async throws {
        let checkpoints: [PluginUpdateCrashCheckpoint] = [
            .afterBackup,
            .afterJournalPrepared,
            .afterMigration,
            .afterRecordSwitch,
            .afterDirectorySwitch,
            .afterHealthCheck
        ]
        for checkpoint in checkpoints {
            let harness = T33Harness()
            let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
            let beforeBytes = harness.managementBackend.currentData()
            harness.clock.advance(toMilliseconds: 2_000)
            harness.crashCheckpoint.target = checkpoint

            let newManifest = try t33Manifest(
                pluginID: "com.example.alpha", version: "2.0.0",
                capabilities: ["clipboard.read"]
            )
            let expectedFinal = try expectedNewRecord(
                version: "2.0.0", enabledIntent: true,
                granted: ["clipboard.read"], metadata: migratedMetadata
            )
            let expectedPreliminary = try expectedNewRecord(
                version: "2.0.0", enabledIntent: true,
                granted: ["clipboard.read"], metadata: legacyMetadata
            )

            await assertCrash(at: checkpoint) {
                _ = try await harness.transaction.update(
                    candidateManifest: newManifest,
                    migrator: T33RenameMigrator(),
                    healthChecker: harness.healthChecker
                )
            }

            // 现状冻结在该检查点：日志阶段、快照字节与双侧混合态可核对。
            let entries = try harness.journal.allEntries()
            let crashedTransactionID: String?
            if checkpoint == .afterBackup {
                XCTAssertTrue(entries.isEmpty, "备份后崩溃：日志尚未落盘")
                crashedTransactionID = nil
            } else {
                XCTAssertEqual(entries.count, 1, "\(checkpoint.rawValue) 后应有一条日志")
                let entry = try XCTUnwrap(entries.first)
                crashedTransactionID = entry.transactionID
                XCTAssertEqual(entry.pluginID, oldManifest.id)
                XCTAssertEqual(entry.oldVersion.description, "1.0.0")
                XCTAssertEqual(entry.newVersion.description, "2.0.0")
                XCTAssertEqual(entry.updatedAtMilliseconds, 2_000)
                XCTAssertEqual(
                    try StrictJSON.parse(entry.oldRecordSnapshotBytes),
                    oldRecord.jsonRepresentation,
                    "快照字节应解码回旧记录"
                )
                switch checkpoint {
                case .afterJournalPrepared:
                    XCTAssertEqual(entry.phase, .prepared)
                    XCTAssertEqual(
                        entry.newRecordIntent, expectedPreliminary,
                        "已准备条目意图为迁移前组装值"
                    )
                case .afterMigration:
                    XCTAssertEqual(entry.phase, .prepared)
                    XCTAssertEqual(entry.newRecordIntent, expectedFinal)
                case .afterRecordSwitch:
                    XCTAssertEqual(entry.phase, .recordSwitched)
                    XCTAssertEqual(entry.newRecordIntent, expectedFinal)
                case .afterDirectorySwitch, .afterHealthCheck:
                    XCTAssertEqual(entry.phase, .directorySwitched)
                    XCTAssertEqual(entry.newRecordIntent, expectedFinal)
                default:
                    XCTFail("未预期的检查点：\(checkpoint.rawValue)")
                }
            }
            switch checkpoint {
            case .afterBackup, .afterJournalPrepared, .afterMigration:
                XCTAssertEqual(harness.catalog.manifest(for: oldManifest.id), oldManifest)
                XCTAssertEqual(try harness.store.record(for: oldManifest.id), oldRecord)
            case .afterRecordSwitch:
                XCTAssertEqual(harness.catalog.manifest(for: oldManifest.id), oldManifest)
                XCTAssertEqual(
                    try harness.store.record(for: oldManifest.id), expectedFinal,
                    "记录切换后目录仍为旧清单（冻结中间态）"
                )
            case .afterDirectorySwitch, .afterHealthCheck:
                XCTAssertEqual(harness.catalog.manifest(for: oldManifest.id), newManifest)
                XCTAssertEqual(try harness.store.record(for: oldManifest.id), expectedFinal)
            default:
                XCTFail("未预期的检查点：\(checkpoint.rawValue)")
            }

            // 新服务实例恢复：未提交者回滚旧状三口径，重复恢复幂等。
            let recovery = harness.makeRecoveryTransaction()
            let results = try await recovery.recoverPendingTransactions()
            if checkpoint == .afterBackup {
                XCTAssertTrue(results.isEmpty, "备份后崩溃无日志，恢复零待办")
            } else {
                XCTAssertEqual(results.count, 1)
                XCTAssertEqual(results.first?.transactionID, crashedTransactionID)
                XCTAssertEqual(results.first?.disposition, .rolledBack)
                XCTAssertEqual(results.first?.pluginID, oldManifest.id)
            }
            try assertOldRestored(
                harness, oldManifest: oldManifest, oldRecord: oldRecord,
                beforeBytes: beforeBytes
            )

            let secondResults = try await recovery.recoverPendingTransactions()
            XCTAssertTrue(secondResults.isEmpty, "重复恢复必须幂等收敛")
            try assertOldRestored(
                harness, oldManifest: oldManifest, oldRecord: oldRecord,
                beforeBytes: beforeBytes
            )
            assertNoLeaks(harness.counter)
        }
    }

    func testCrashAfterCommitRecoversForwardToNewIdempotently() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        _ = try seedOldPlugin(harness: harness)
        harness.clock.advance(toMilliseconds: 2_000)
        harness.crashCheckpoint.target = .afterCommit

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let expected = try expectedNewRecord(
            version: "2.0.0", enabledIntent: true,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )

        await assertCrash(at: .afterCommit) {
            _ = try await harness.transaction.update(
                candidateManifest: newManifest,
                migrator: T33RenameMigrator(),
                healthChecker: harness.healthChecker
            )
        }

        // 提交后崩溃：日志呈已提交阶段，双侧已是新版（待向前收敛确认）。
        let entries = try harness.journal.allEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.phase, .committed)
        XCTAssertEqual(entries.first?.newRecordIntent, expected)
        try assertNewState(
            harness, newManifest: newManifest, expectedRecord: expected,
            expectJournalEmpty: false
        )

        let recovery = harness.makeRecoveryTransaction()
        let results = try await recovery.recoverPendingTransactions()
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.disposition, .committedForward)
        XCTAssertEqual(results.first?.transactionID, entries.first?.transactionID)
        try assertNewState(
            harness, newManifest: newManifest, expectedRecord: expected
        )

        let secondResults = try await recovery.recoverPendingTransactions()
        XCTAssertTrue(secondResults.isEmpty, "重复恢复必须幂等收敛")
        try assertNewState(
            harness, newManifest: newManifest, expectedRecord: expected
        )
    }

    // MARK: 其余拒绝与零副作用路径

    func testJournalWriteFailureRejectsSwitchAndRetrySucceeds() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()
        harness.clock.advance(toMilliseconds: 2_000)

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        harness.journalBackend.setFailWrite(true)
        do {
            _ = try await harness.transaction.update(
                candidateManifest: newManifest,
                migrator: T33RenameMigrator(),
                healthChecker: harness.healthChecker
            )
            XCTFail("日志落盘失败时更新应被拒绝")
        } catch let error as T33JournalSentinel {
            XCTAssertEqual(error.marker, "journal-write-sentinel", "后端错误应原样透传")
        } catch {
            XCTFail("应原样透传日志后端哨兵错误，实际：\(error)")
        }
        harness.journalBackend.setFailWrite(false)

        // 拒绝开始切换：双侧现状与落盘字节不变、无日志残留、迁移/健康未触达。
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )
        XCTAssertNil(harness.journalBackend.currentData(), "失败写入不得留下日志字节")
        XCTAssertEqual(harness.healthChecker.callCount, 0)

        // 恢复后端后重试成功收敛为新版。
        let outcome = try await harness.transaction.update(
            candidateManifest: newManifest,
            migrator: T33RenameMigrator(),
            healthChecker: harness.healthChecker
        )
        let expected = try expectedNewRecord(
            version: "2.0.0", enabledIntent: true,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )
        XCTAssertEqual(outcome.record, expected)
        try assertNewState(harness, newManifest: newManifest, expectedRecord: expected)
    }

    func testRecoveryWithNoPendingTransactionsHasZeroSideEffects() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()

        let recovery = harness.makeRecoveryTransaction()
        let results = try await recovery.recoverPendingTransactions()
        XCTAssertTrue(results.isEmpty, "无待办恢复应为空结果")
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )

        let secondResults = try await recovery.recoverPendingTransactions()
        XCTAssertTrue(secondResults.isEmpty)
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )
    }

    func testPendingTransactionBlocksNewUpdateUntilRecovered() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()
        harness.clock.advance(toMilliseconds: 2_000)
        harness.crashCheckpoint.target = .afterRecordSwitch

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let expectedFinal = try expectedNewRecord(
            version: "2.0.0", enabledIntent: true,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )
        await assertCrash(at: .afterRecordSwitch) {
            _ = try await harness.transaction.update(
                candidateManifest: newManifest,
                migrator: T33RenameMigrator(),
                healthChecker: harness.healthChecker
            )
        }

        // 待恢复期间新更新被拒绝，冻结中间态不变。
        let recovery = harness.makeRecoveryTransaction()
        let manifestV3 = try t33Manifest(
            pluginID: "com.example.alpha", version: "3.0.0",
            capabilities: ["clipboard.read"]
        )
        let error = await capturePluginError {
            _ = try await recovery.update(
                candidateManifest: manifestV3,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertTrue(
            error.message.contains("未恢复"),
            "应提示先恢复：\(error.message)"
        )
        XCTAssertEqual(harness.catalog.manifest(for: oldManifest.id), oldManifest)
        XCTAssertEqual(try harness.store.record(for: oldManifest.id), expectedFinal)
        XCTAssertEqual(try harness.journal.allEntries().count, 1)

        // 恢复后回到旧版逐字节一致。
        let results = try await recovery.recoverPendingTransactions()
        XCTAssertEqual(results.first?.disposition, .rolledBack)
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )
    }

    func testSameVersionUpdateRejectedAndStateUnchanged() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()

        let sameManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "1.0.0",
            capabilities: ["clipboard.read"]
        )
        let error = await capturePluginError {
            _ = try await harness.transaction.update(
                candidateManifest: sameManifest,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertTrue(error.message.contains("相同"), "\(error.message)")
        try assertOldRestored(
            harness, oldManifest: oldManifest, oldRecord: oldRecord,
            beforeBytes: beforeBytes
        )
    }

    func testCorruptJournalRejectedWithoutOverwriting() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        let (oldManifest, oldRecord) = try seedOldPlugin(harness: harness)
        let beforeBytes = harness.managementBackend.currentData()
        let garbage = Data("not-a-journal".utf8)
        try harness.journalBackend.writeUpdateJournalData(garbage)

        let recovery = harness.makeRecoveryTransaction()
        let recoverError = await capturePluginError {
            _ = try await recovery.recoverPendingTransactions()
        }
        XCTAssertEqual(recoverError.kind, .invalidState, "\(recoverError)")
        XCTAssertTrue(
            recoverError.message.contains("更新恢复日志已损坏"),
            "\(recoverError.message)"
        )
        XCTAssertFalse(
            recoverError.message.contains("not-a-journal"),
            "诊断绝不回显日志原文"
        )

        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let updateError = await capturePluginError {
            _ = try await recovery.update(
                candidateManifest: newManifest,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        XCTAssertEqual(updateError.kind, .invalidState, "\(updateError)")

        // 损坏日志原字节保留、双侧现状不变（不静默覆盖）。
        XCTAssertEqual(harness.journalBackend.currentData(), garbage)
        XCTAssertEqual(harness.catalog.manifest(for: oldManifest.id), oldManifest)
        XCTAssertEqual(try harness.store.record(for: oldManifest.id), oldRecord)
        XCTAssertEqual(harness.managementBackend.currentData(), beforeBytes)
    }

    // MARK: 文件双后端：正常更新与跨实例崩溃恢复

    func testFileBackendsNormalUpdateAndCrashRecoveryAcrossInstances() async throws {
        let counter = ResourceCounter()
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let adapter = T33VirtualClockAdapter(virtualClock: clock)
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let managementDirectory = storage.rootDirectoryURL
            .appendingPathComponent("management", isDirectory: true)
        let journalDirectory = storage.rootDirectoryURL
            .appendingPathComponent("journal", isDirectory: true)
        let journalFileURL = journalDirectory
            .appendingPathComponent(FilePluginUpdateJournalBackend.fileName)

        let catalog = PluginCatalog()
        let store = PluginManagementStore(
            backend: FilePluginManagementBackend(directory: managementDirectory),
            clock: adapter
        )
        let journal = UpdateRecoveryJournal(directory: journalDirectory, clock: adapter)
        let transaction = PluginUpdateTransaction(
            catalog: catalog, managementStore: store, journal: journal, clock: adapter
        )

        // 播种 v1（临时存储根内文件后端，时间戳 1000 落盘）。
        let manifestV1 = try t33Manifest(
            pluginID: "com.example.alpha", version: "1.0.0",
            capabilities: ["clipboard.read"]
        )
        let recordV1 = try ManagedPluginRecord(
            pluginID: try PluginID("com.example.alpha"),
            activeVersion: try SemanticVersion(parsing: "1.0.0"),
            enabledIntent: true,
            grantedCapabilities: try capabilitySet(["clipboard.read"]),
            configurationMetadata: legacyMetadata,
            updatedAtMilliseconds: 1_000
        )
        try catalog.register(manifestV1)
        _ = try store.save(records: [recordV1])

        // 正常更新 v1 → v2：文件日志用后清除，新存储实例可读出新记录。
        clock.advance(toMilliseconds: 2_000)
        let manifestV2 = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let health = T33FakeHealthChecker()
        let outcomeV2 = try await transaction.update(
            candidateManifest: manifestV2,
            migrator: T33RenameMigrator(),
            healthChecker: health
        )
        XCTAssertEqual(outcomeV2.record.activeVersion.description, "2.0.0")
        XCTAssertEqual(catalog.manifest(for: manifestV1.id), manifestV2)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: journalFileURL.path),
            "提交后文件日志应已清除"
        )
        let reloadedStore = PluginManagementStore(
            backend: FilePluginManagementBackend(directory: managementDirectory),
            clock: adapter
        )
        XCTAssertEqual(
            try reloadedStore.record(for: manifestV1.id), outcomeV2.record,
            "新存储实例应读出落盘新记录"
        )

        // 崩溃更新 v2 → v3（目录切换后），再以全新存储/日志实例恢复。
        clock.advance(toMilliseconds: 3_000)
        let manifestV3 = try t33Manifest(
            pluginID: "com.example.alpha", version: "3.0.0",
            capabilities: ["clipboard.read"]
        )
        let crash = T33CrashCheckpointDouble()
        crash.target = .afterDirectorySwitch
        let crashingTransaction = PluginUpdateTransaction(
            catalog: catalog,
            managementStore: reloadedStore,
            journal: UpdateRecoveryJournal(directory: journalDirectory, clock: adapter),
            clock: adapter,
            crashCheckpoint: crash
        )
        await assertCrash(at: .afterDirectorySwitch) {
            _ = try await crashingTransaction.update(
                candidateManifest: manifestV3,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: health
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalFileURL.path))
        XCTAssertEqual(catalog.manifest(for: manifestV1.id), manifestV3)

        let restartedStore = PluginManagementStore(
            backend: FilePluginManagementBackend(directory: managementDirectory),
            clock: adapter
        )
        let restartedRecovery = PluginUpdateTransaction(
            catalog: catalog,
            managementStore: restartedStore,
            journal: UpdateRecoveryJournal(directory: journalDirectory, clock: adapter),
            clock: adapter
        )
        let results = try await restartedRecovery.recoverPendingTransactions()
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.disposition, .rolledBack)
        XCTAssertEqual(catalog.manifest(for: manifestV1.id), manifestV2)
        XCTAssertEqual(try restartedStore.record(for: manifestV1.id), outcomeV2.record)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalFileURL.path))

        let secondResults = try await restartedRecovery.recoverPendingTransactions()
        XCTAssertTrue(secondResults.isEmpty, "跨实例重复恢复必须幂等")
        XCTAssertEqual(try restartedStore.record(for: manifestV1.id), outcomeV2.record)
    }

    // MARK: 并发互斥（屏障编排，无真实等待）

    func testConcurrentRecoveryWaitsForInProgressUpdate() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        _ = try seedOldPlugin(harness: harness)
        harness.clock.advance(toMilliseconds: 2_000)

        let barrier = TaskBarrier(name: "t33-recovery-mutex")
        harness.healthChecker.barrier = barrier
        let transaction = harness.transaction
        let newManifest = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let expected = try expectedNewRecord(
            version: "2.0.0", enabledIntent: true,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )

        // 更新在健康检查处挂起（持有插件锁，日志呈已切换目录阶段）。
        let updateTask = Task {
            try await transaction.update(
                candidateManifest: newManifest,
                migrator: T33RenameMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        try await barrier.waitForArrivals(1, at: "health")
        XCTAssertEqual(try harness.journal.allEntries().first?.phase, .directorySwitched)

        // 同实例恢复应被插件锁挡住，直到更新收敛。
        let recoveryCompleted = T33CompletionFlag()
        let recoveryTask = Task {
            barrier.arrive(at: "recovery-started")
            let results = try await transaction.recoverPendingTransactions()
            recoveryCompleted.markCompleted()
            return results
        }
        try await barrier.waitForArrivals(1, at: "recovery-started")
        XCTAssertFalse(
            recoveryCompleted.isCompleted,
            "更新持锁暂停时恢复绝不能越锁完成"
        )

        barrier.release(phase: "health")
        let outcome = try await updateTask.value
        let results = try await recoveryTask.value
        XCTAssertEqual(outcome.record, expected)
        XCTAssertTrue(
            results.isEmpty,
            "更新已提交并清日志后，等待中的恢复应为零待办幂等返回"
        )
        XCTAssertTrue(recoveryCompleted.isCompleted)
        try assertNewState(harness, newManifest: newManifest, expectedRecord: expected)
    }

    func testConcurrentDualUpdateSerializesToConsistentFinalVersion() async throws {
        let harness = T33Harness()
        defer { assertNoLeaks(harness.counter) }
        _ = try seedOldPlugin(harness: harness)
        harness.clock.advance(toMilliseconds: 2_000)

        let barrier = TaskBarrier(name: "t33-dual-update")
        harness.healthChecker.barrier = barrier
        let transaction = harness.transaction
        let manifestV2 = try t33Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let manifestV3 = try t33Manifest(
            pluginID: "com.example.alpha", version: "3.0.0",
            capabilities: ["clipboard.read"]
        )
        let secondCompleted = T33CompletionFlag()

        let firstTask = Task {
            try await transaction.update(
                candidateManifest: manifestV2,
                migrator: T33RenameMigrator(),
                healthChecker: harness.healthChecker
            )
        }
        try await barrier.waitForArrivals(1, at: "health")

        let secondTask = Task {
            barrier.arrive(at: "second-started")
            let outcome = try await transaction.update(
                candidateManifest: manifestV3,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: harness.healthChecker
            )
            secondCompleted.markCompleted()
            return outcome
        }
        try await barrier.waitForArrivals(1, at: "second-started")
        XCTAssertFalse(
            secondCompleted.isCompleted,
            "首更新持锁暂停时第二更新绝不能越锁完成"
        )

        barrier.release(phase: "health")
        let firstOutcome = try await firstTask.value
        let secondOutcome = try await secondTask.value
        XCTAssertEqual(firstOutcome.record.activeVersion, manifestV2.version)
        XCTAssertEqual(secondOutcome.record.activeVersion, manifestV3.version)

        // 串行收敛：后执行者（v3）为最终活动版本，记录与目录一致、无日志。
        let expectedV3 = try expectedNewRecord(
            version: "3.0.0", enabledIntent: true,
            granted: ["clipboard.read"], metadata: migratedMetadata
        )
        XCTAssertEqual(secondOutcome.record, expectedV3)
        try assertNewState(harness, newManifest: manifestV3, expectedRecord: expectedV3)
    }
}
