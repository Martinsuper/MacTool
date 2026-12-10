//
// PluginManagementPersistenceTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T31 插件管理数据持久化单元测试（内存 + 文件双后端，时间一律走注入
// 的 VirtualClock，严禁真实睡眠）：
// - 往返与重启保留：启用意图、活动版本、授权集合、配置元数据与
//   时间戳在新建存储实例后全等；
// - upsert 替换、启用意图/活动版本切换的时间戳刷新与重复 ID 拒绝；
// - 损坏数据：加载诊断（字节数/类别/期望模式版本）、普通保存被拒且
//   原字节不变、显式替换成功；未来模式版本与重复 ID 同样诊断；
// - 无数据加载为空；后端读写失败透传且内存快照不变；
// - 疑似密钥配置元数据被拒；序列化键集白名单（无运行句柄）锁定；
// - 并发 upsert 不丢失更新；临时存储用例结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身

/// T07 VirtualClock 到 OperationClock 的适配器（读数与期限均由
/// 虚拟时钟 advance 驱动，不使用真实睡眠）。
private struct T31VirtualClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T31VirtualDeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T31VirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 后端失败哨兵错误：验证存储层原样透传、不包装。
private struct T31BackendSentinel: Error, Equatable {
    let marker: String
}

/// 可切换失败的后端：内存字节存储 + 读/写失败开关。
private final class T31SwitchableBackend: PluginManagementBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var readFailure = false
    private var writeFailure = false

    init(initialData: Data? = nil) {
        storedData = initialData
    }

    func setFailRead(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        readFailure = value
    }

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
        if readFailure {
            throw T31BackendSentinel(marker: "read-sentinel")
        }
        return storedData
    }

    func writeManagementData(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if writeFailure {
            throw T31BackendSentinel(marker: "write-sentinel")
        }
        storedData = data
    }
}

/// 并发 upsert 结果收集。
private enum T31UpsertOutcome: Sendable {
    case success(ManagedPluginRecord)
    case failure(String)
}

final class PluginManagementPersistenceTests: XCTestCase {
    // MARK: - 夹具与断言辅助

    private func makeAdapter(_ clock: VirtualClock) -> T31VirtualClockAdapter {
        T31VirtualClockAdapter(virtualClock: clock)
    }

    private func makeRecord(
        pluginIDRaw: String = "com.example.alpha",
        version: String = "1.2.3",
        enabledIntent: Bool = true,
        capabilities: [String] = ["clipboard.write", "clipboard.read"],
        metadata: JSONValue = .object([
            "label": .string("Alpha"),
            "threshold": .number(.int(3)),
            "nested": .object(["flag": .bool(true)])
        ]),
        updatedAtMilliseconds: Int64 = 500
    ) throws -> ManagedPluginRecord {
        try ManagedPluginRecord(
            pluginID: try PluginID(pluginIDRaw),
            activeVersion: try SemanticVersion(parsing: version),
            enabledIntent: enabledIntent,
            grantedCapabilities: Set(try capabilities.map { try CapabilityID($0) }),
            configurationMetadata: metadata,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
    }

    /// 断言操作抛出指定 kind 的 `PluginError`。
    private func assertThrowsPluginError(
        kind expectedKind: PlatformErrorKind,
        _ operation: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try operation()
            XCTFail("预期抛出 PluginError(kind: \(expectedKind.rawValue))", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, expectedKind, file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    /// 断言操作抛出损坏诊断：kind 为 invalidState，details 仅含
    /// 字节数、失败类别与期望模式版本。
    private func assertThrowsCorruption(
        category expectedCategory: PluginManagementCorruptionCategory,
        byteCount expectedByteCount: Int,
        _ operation: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try operation()
            XCTFail("预期抛出损坏诊断（\(expectedCategory.rawValue)）", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState, file: file, line: line)
            XCTAssertEqual(
                error.details?["category"], .string(expectedCategory.rawValue),
                file: file, line: line
            )
            XCTAssertEqual(
                error.details?["byteCount"], .number(.int(Int64(expectedByteCount))),
                file: file, line: line
            )
            XCTAssertEqual(
                error.details?["expectedSchemaVersion"], .number(.int(1)),
                file: file, line: line
            )
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    /// 断言操作原样透传指定标记的后端哨兵错误。
    private func assertThrowsSentinel(
        _ marker: String,
        _ operation: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try operation()
            XCTFail("预期透传哨兵错误 \(marker)", file: file, line: line)
        } catch let error as T31BackendSentinel {
            XCTAssertEqual(error.marker, marker, file: file, line: line)
        } catch {
            XCTFail("错误类型不符（未透传）：\(error)", file: file, line: line)
        }
    }

    private func stringField(_ json: JSONValue, _ key: String) -> String? {
        guard let value = json[key], case .string(let string) = value else {
            return nil
        }
        return string
    }

    // MARK: - 往返与重启保留

    func testRoundTripPreservesAllFieldsViaMemoryBackend() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))

        let recordA = try makeRecord(updatedAtMilliseconds: 500)
        let recordB = try makeRecord(
            pluginIDRaw: "com.example.beta",
            version: "2.0.0",
            enabledIntent: false,
            capabilities: ["screen.capture"],
            metadata: .object(["label": .string("Beta")]),
            updatedAtMilliseconds: 700
        )
        try store.save(records: [recordB, recordA])

        // 新建存储实例（模拟重启）：全部字段全等保留。
        let reopened = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let loaded = try reopened.load()
        XCTAssertEqual(loaded, [recordA, recordB])
        XCTAssertEqual(loaded[0].enabledIntent, true)
        XCTAssertEqual(loaded[0].activeVersion, recordA.activeVersion)
        XCTAssertEqual(loaded[0].grantedCapabilities, recordA.grantedCapabilities)
        XCTAssertEqual(loaded[0].configurationMetadata, recordA.configurationMetadata)
        XCTAssertEqual(loaded[0].updatedAtMilliseconds, 500)
        XCTAssertEqual(loaded[1].enabledIntent, false)
        XCTAssertEqual(loaded[1].updatedAtMilliseconds, 700)
        XCTAssertEqual(try reopened.allRecords(), [recordA, recordB])
    }

    func testRoundTripViaFileBackendAcrossNewStoreInstance() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let store = PluginManagementStore(
            directory: storage.rootDirectoryURL, clock: makeAdapter(clock)
        )

        let stampedA = try store.upsert(try makeRecord(updatedAtMilliseconds: 10))
        XCTAssertEqual(stampedA.updatedAtMilliseconds, 1_000)
        clock.advance(toMilliseconds: 2_000)
        let stampedB = try store.upsert(try makeRecord(
            pluginIDRaw: "com.example.beta",
            version: "2.0.0",
            enabledIntent: false,
            capabilities: ["screen.capture"],
            metadata: .object(["label": .string("Beta")]),
            updatedAtMilliseconds: 10
        ))
        XCTAssertEqual(stampedB.updatedAtMilliseconds, 2_000)
        XCTAssertTrue(try storage.fileExists(at: "plugin-management.json"))

        // 新建存储实例指向同一目录：重启保留用户意图全等。
        let reopened = PluginManagementStore(
            directory: storage.rootDirectoryURL, clock: makeAdapter(clock)
        )
        XCTAssertEqual(try reopened.load(), [stampedA, stampedB])

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - upsert 与记录级变更

    func testUpsertReplacesExistingRecordAndRefreshesTimestamp() throws {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))

        let first = try store.upsert(try makeRecord(updatedAtMilliseconds: 10))
        XCTAssertEqual(first.updatedAtMilliseconds, 1_000)

        clock.advance(toMilliseconds: 2_500)
        let second = try store.upsert(try makeRecord(
            version: "1.3.0",
            enabledIntent: false,
            capabilities: ["clipboard.read"],
            metadata: .object(["label": .string("New")]),
            updatedAtMilliseconds: 10
        ))
        XCTAssertEqual(second.updatedAtMilliseconds, 2_500)
        XCTAssertEqual(second.activeVersion.description, "1.3.0")
        XCTAssertFalse(second.enabledIntent)
        // 替换而非追加：仍只有一条该插件记录。
        XCTAssertEqual(try store.allRecords(), [second])
        XCTAssertEqual(try store.record(for: second.pluginID), second)
    }

    func testSetEnabledIntentAndActiveVersionRefreshTimestamp() throws {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let base = try store.upsert(try makeRecord(updatedAtMilliseconds: 10))

        clock.advance(toMilliseconds: 2_000)
        let disabled = try store.setEnabledIntent(false, for: base.pluginID)
        XCTAssertFalse(disabled.enabledIntent)
        XCTAssertEqual(disabled.updatedAtMilliseconds, 2_000)
        // 其余字段保持不变。
        XCTAssertEqual(disabled.activeVersion, base.activeVersion)
        XCTAssertEqual(disabled.grantedCapabilities, base.grantedCapabilities)
        XCTAssertEqual(disabled.configurationMetadata, base.configurationMetadata)

        clock.advance(toMilliseconds: 3_000)
        let upgraded = try store.setActiveVersion(
            try SemanticVersion(parsing: "2.0.0"), for: base.pluginID
        )
        XCTAssertEqual(upgraded.activeVersion.description, "2.0.0")
        XCTAssertEqual(upgraded.updatedAtMilliseconds, 3_000)
        XCTAssertFalse(upgraded.enabledIntent)
        XCTAssertEqual(try store.record(for: base.pluginID), upgraded)

        // 不存在的记录不可切换。
        let ghostID = try PluginID("com.example.ghost")
        assertThrowsPluginError(kind: .invalidState) {
            _ = try store.setEnabledIntent(true, for: ghostID)
        }
        assertThrowsPluginError(kind: .invalidState) {
            _ = try store.setActiveVersion(
                try SemanticVersion(parsing: "3.0.0"), for: ghostID
            )
        }
    }

    func testSaveRejectsDuplicatePluginIDsAndPreservesState() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let existing = try makeRecord(updatedAtMilliseconds: 500)
        try store.save(records: [existing])
        let bytesBefore = try backend.readManagementData()

        let duplicateA = try makeRecord(version: "1.0.0", updatedAtMilliseconds: 600)
        let duplicateB = try makeRecord(version: "1.1.0", updatedAtMilliseconds: 700)
        assertThrowsPluginError(kind: .invalidState) {
            _ = try store.save(records: [duplicateA, duplicateB])
        }

        XCTAssertEqual(try backend.readManagementData(), bytesBefore)
        XCTAssertEqual(try store.allRecords(), [existing])
    }

    func testEmptyBackendLoadsAsEmpty() throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let pluginID = try PluginID("com.example.alpha")

        XCTAssertEqual(try store.load(), [])
        XCTAssertEqual(try store.allRecords(), [])
        XCTAssertNil(try store.record(for: pluginID))
        XCTAssertNil(store.corruptionDiagnostic)
    }

    // MARK: - 损坏数据诊断与显式替换

    func testUndecodableDataDiagnosedAndOnlyExplicitReplaceOverwrites() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let corruptBytes = Data([0xFF, 0xFE, 0x41, 0x28])
        let backend = InMemoryPluginManagementBackend(initialData: corruptBytes)
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let record = try makeRecord(updatedAtMilliseconds: 500)

        assertThrowsCorruption(category: .undecodable, byteCount: corruptBytes.count) {
            _ = try store.load()
        }
        XCTAssertEqual(
            store.corruptionDiagnostic,
            PluginManagementCorruptionDiagnostic(
                byteCount: corruptBytes.count,
                category: .undecodable,
                expectedSchemaVersion: 1
            )
        )

        // 普通保存/upsert 均被拒，原字节不变。
        assertThrowsCorruption(category: .undecodable, byteCount: corruptBytes.count) {
            _ = try store.save(records: [record])
        }
        assertThrowsCorruption(category: .undecodable, byteCount: corruptBytes.count) {
            _ = try store.upsert(record)
        }
        XCTAssertEqual(try backend.readManagementData(), corruptBytes)

        // 显式替换成功：损坏状态清除，数据可正常加载。
        try store.save(records: [record], replacingCorrupt: true)
        XCTAssertNil(store.corruptionDiagnostic)
        XCTAssertNotEqual(try backend.readManagementData(), corruptBytes)
        let reopened = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        XCTAssertEqual(try reopened.load(), [record])
    }

    func testInvalidShapeDataDiagnosedWithoutEchoingContent() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let bytes = Data("{\"schemaVersion\":1,\"records\":{}}".utf8)
        let backend = InMemoryPluginManagementBackend(initialData: bytes)
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))

        do {
            _ = try store.load()
            XCTFail("预期抛出损坏诊断（invalidShape）")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.details?["category"], .string("invalidShape"))
            XCTAssertEqual(error.details?["byteCount"], .number(.int(Int64(bytes.count))))
            // 诊断消息不回显原始内容中的字段名/正文片段。
            XCTAssertFalse(error.message.contains("records"))
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(try backend.readManagementData(), bytes)
    }

    func testFutureSchemaVersionDiagnosed() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let bytes = Data("{\"schemaVersion\":99,\"records\":[]}".utf8)
        let backend = InMemoryPluginManagementBackend(initialData: bytes)
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let record = try makeRecord(updatedAtMilliseconds: 500)

        assertThrowsCorruption(
            category: .unsupportedSchemaVersion, byteCount: bytes.count
        ) {
            _ = try store.load()
        }
        // 普通保存同样被拒、原字节不变（不按旧形态静默覆盖未来数据）。
        assertThrowsCorruption(
            category: .unsupportedSchemaVersion, byteCount: bytes.count
        ) {
            _ = try store.save(records: [record])
        }
        XCTAssertEqual(try backend.readManagementData(), bytes)
    }

    func testDuplicatePluginIDsInPersistedDataDiagnosed() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let record = try makeRecord(updatedAtMilliseconds: 500)
        let top: JSONValue = .object([
            "schemaVersion": .number(.int(1)),
            "records": .array([record.jsonRepresentation, record.jsonRepresentation])
        ])
        let bytes = Data(StrictJSON.encode(top))
        let backend = InMemoryPluginManagementBackend(initialData: bytes)
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))

        assertThrowsCorruption(category: .duplicatePluginID, byteCount: bytes.count) {
            _ = try store.load()
        }
    }

    func testFileBackendCorruptDataNotOverwrittenUntilExplicitReplace() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let corruptBytes = Data([0xFF, 0x41])
        try storage.write(corruptBytes, to: "plugin-management.json")

        let clock = VirtualClock(startingAtMilliseconds: 100)
        let store = PluginManagementStore(
            directory: storage.rootDirectoryURL, clock: makeAdapter(clock)
        )
        let record = try makeRecord(updatedAtMilliseconds: 500)

        assertThrowsCorruption(category: .undecodable, byteCount: corruptBytes.count) {
            _ = try store.load()
        }
        assertThrowsCorruption(category: .undecodable, byteCount: corruptBytes.count) {
            _ = try store.upsert(record)
        }
        XCTAssertEqual(
            try storage.read(from: "plugin-management.json"), corruptBytes
        )

        try store.save(records: [record], replacingCorrupt: true)
        let reopened = PluginManagementStore(
            directory: storage.rootDirectoryURL, clock: makeAdapter(clock)
        )
        XCTAssertEqual(try reopened.load(), [record])

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 密钥形态拒绝与序列化白名单

    func testSecretLikeConfigurationMetadataRejected() throws {
        let secretMetadatas: [JSONValue] = [
            .object(["apiKey": .string("some-value")]),
            .object(["nested": .object(["db_password": .string("hunter2")])]),
            .object(["note": .string("sk-live-1234567890")]),
            .object(["header": .string("Bearer abcdefghijklmnop")]),
            .object([
                "content": .string("-----BEGIN PRIVATE KEY-----\nMIIB...")
            ]),
            .object(["url": .string("https://user:hunter2@example.com/x")]),
            .object(["client_secret": .string("shh")]),
            // 非对象形态同样拒绝。
            .array([.string("x")]),
            .string("plain")
        ]
        for metadata in secretMetadatas {
            assertThrowsPluginError(kind: .invalidState) {
                _ = try makeRecord(metadata: metadata)
            }
        }

        // 仅保存凭据引用与计数等良性元数据应通过。
        XCTAssertNoThrow {
            _ = try self.makeRecord(metadata: .object([
                "credentialRef": .string("vault://clipboard-account"),
                "tokenCount": .number(.int(3)),
                "label": .string("Alpha")
            ]))
        }
    }

    func testSerializedKeysAllowlistExcludesRuntimeHandles() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let recordA = try makeRecord(updatedAtMilliseconds: 500)
        let recordB = try makeRecord(
            pluginIDRaw: "com.example.beta",
            version: "2.0.0",
            enabledIntent: false,
            capabilities: ["screen.capture"],
            metadata: .object(["label": .string("Beta")]),
            updatedAtMilliseconds: 700
        )
        try store.save(records: [recordB, recordA])

        let raw = try XCTUnwrap(try backend.readManagementData())
        let top = try StrictJSON.parse(raw)
        guard case .object(let topObject) = top else {
            XCTFail("顶层须为单对象"); return
        }
        XCTAssertEqual(Set(topObject.keys), ["records", "schemaVersion"])
        guard case .array(let elements) = topObject["records"] else {
            XCTFail("records 须为数组"); return
        }
        XCTAssertEqual(elements.count, 2)
        // 记录按插件 ID 确定性排序落盘。
        XCTAssertEqual(
            elements.map { stringField($0, "pluginID") },
            ["com.example.alpha", "com.example.beta"]
        )

        let expectedRecordKeys: Set<String> = [
            "activeVersion", "configurationMetadata", "enabledIntent",
            "grantedCapabilities", "pluginID", "schemaVersion",
            "updatedAtMilliseconds"
        ]
        let runtimeKeys: Set<String> = [
            "sessionID", "generation", "operationID", "leaseID",
            "resourceID", "streamID", "handle", "runtimeToken"
        ]
        for element in elements {
            guard case .object(let object) = element else {
                XCTFail("每条记录须为对象"); return
            }
            XCTAssertEqual(Set(object.keys), expectedRecordKeys)
            XCTAssertTrue(Set(object.keys).isDisjoint(with: runtimeKeys))
            XCTAssertEqual(object["schemaVersion"], .number(.int(1)))
        }
        // 授权能力数组按原始字符串排序。
        guard let capabilitiesValue = elements[0]["grantedCapabilities"],
            case .array(let capabilities) = capabilitiesValue else {
            XCTFail("grantedCapabilities 须为数组"); return
        }
        XCTAssertEqual(
            capabilities.map { stringValueOf($0) },
            ["clipboard.read", "clipboard.write"]
        )
    }

    /// JSON 字符串值提取（白名单测试内用）。
    private func stringValueOf(_ json: JSONValue?) -> String {
        if case .string(let string) = json {
            return string
        }
        return ""
    }

    // MARK: - 后端失败透传与快照不变

    func testBackendReadFailurePropagatesAndSnapshotUnchanged() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let backend = T31SwitchableBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let stamped = try store.upsert(try makeRecord(updatedAtMilliseconds: 10))
        let snapshot = try store.allRecords()
        XCTAssertEqual(snapshot, [stamped])

        backend.setFailRead(true)
        // 新实例加载透传哨兵错误（不包装为损坏诊断）。
        let fresh = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        assertThrowsSentinel("read-sentinel") {
            _ = try fresh.load()
        }
        // 已加载实例重载失败透传，且内存快照与损坏状态保持不变。
        assertThrowsSentinel("read-sentinel") {
            _ = try store.load()
        }
        XCTAssertNil(store.corruptionDiagnostic)
        XCTAssertEqual(try store.allRecords(), snapshot)
        XCTAssertEqual(try store.record(for: stamped.pluginID), stamped)

        backend.setFailRead(false)
        XCTAssertEqual(try fresh.load(), snapshot)
    }

    func testBackendWriteFailurePropagatesAndSnapshotUnchanged() throws {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let backend = T31SwitchableBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let stampedA = try store.upsert(try makeRecord(updatedAtMilliseconds: 10))
        let bytesBefore = backend.currentData()
        let recordB = try makeRecord(
            pluginIDRaw: "com.example.beta", updatedAtMilliseconds: 10
        )

        backend.setFailWrite(true)
        assertThrowsSentinel("write-sentinel") {
            _ = try store.upsert(recordB)
        }
        XCTAssertEqual(backend.currentData(), bytesBefore)
        XCTAssertEqual(try store.allRecords(), [stampedA])
        XCTAssertNil(try store.record(for: recordB.pluginID))

        backend.setFailWrite(false)
        _ = try store.upsert(recordB)
        XCTAssertEqual(try store.allRecords().count, 2)
    }

    // MARK: - 并发安全

    func testConcurrentUpsertsOfDistinctPluginsAllPersist() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 5_000)
        let backend = InMemoryPluginManagementBackend()
        let store = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        let records = try (0..<16).map { index in
            try makeRecord(
                pluginIDRaw: "com.example.p\(index)",
                updatedAtMilliseconds: 1
            )
        }

        let outcomes = await withTaskGroup(of: T31UpsertOutcome.self) { group in
            for record in records {
                group.addTask {
                    do {
                        return .success(try store.upsert(record))
                    } catch {
                        return .failure("\(error)")
                    }
                }
            }
            var collected: [T31UpsertOutcome] = []
            for await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        let successCount = outcomes.filter {
            if case .success = $0 { return true }
            return false
        }.count
        XCTAssertEqual(successCount, 16)
        XCTAssertEqual(try store.allRecords().count, 16)

        let reopened = PluginManagementStore(backend: backend, clock: makeAdapter(clock))
        XCTAssertEqual(
            try reopened.load().map(\.pluginID.rawValue),
            records.map(\.pluginID.rawValue).sorted()
        )
    }
}
