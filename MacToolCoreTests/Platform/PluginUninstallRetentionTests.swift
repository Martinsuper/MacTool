//
// PluginUninstallRetentionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T34 卸载与数据保留事务单元测试（docs/plugin-implementation-tasks.md
// T34；docs/plugin-architecture.md 第 8、10 节）：
// - 依赖阻塞：已启用依赖者必需依赖目标时拒绝且目录/记录/保留状态
//   不变；依赖者已停用时放行（口径：停用插件不运行）；可选依赖不阻塞；
// - 保留模式：卸载后无目录/记录/贡献残留、保留条目可查；重新安装
//   （目录登记）后恢复入口还原记录逐项一致（时间戳以恢复时钟刷新），
//   重复恢复拒绝覆盖；无保留条目恢复拒绝；
// - 清除模式：凭据与设置清除缝隙均被调用、既有保留条目被移除；
// - 清除失败注入（凭据/设置各一）：整单回滚，目录、记录与保留
//   状态与事务前一致；包删除失败注入（保留模式）：回滚且无保留
//   条目产生、重试成功；
// - 未安装（或单边缺失）插件卸载结构化拒绝；重复卸载拒绝；
// - 保留条目篡改（密钥形态配置）与不可解码字节恢复结构化拒绝；
// - 并发：卸载暂停期恢复被同插件锁挡住，收敛后一致无残留；
// - 文件 retained 后端往返与文件包删除幂等；
// - 全部真实临时目录包文件 + 记录型假缝隙，时间走注入
//   VirtualClock，严禁真实 Task.sleep；每用例结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（T34 前缀，避免跨文件耦合）

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T34VirtualClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T34VirtualDeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T34VirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 缝隙/后端失败哨兵：验证失败透传且触发回滚、不包装。
private struct T34Sentinel: Error, Equatable {
    let marker: String
}

/// 记录型凭据清除缝隙：记录调用插件 ID，可注入失败。
private final class T34FakeCredentialPurge: PluginCredentialPurgeSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage: [String] = []
    private var failStorage = false

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    var shouldFail: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return failStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            failStorage = newValue
        }
    }

    func purgeCredentials(for pluginID: PluginID) async throws {
        let fail = lock.withLock { () -> Bool in
            callsStorage.append(pluginID.rawValue)
            return failStorage
        }
        if fail {
            throw T34Sentinel(marker: "credential-purge-sentinel")
        }
    }
}

/// 记录型设置清除缝隙：记录调用插件 ID，可注入失败与屏障挂起。
private final class T34FakeSettingsPurge: PluginSettingsPurgeSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage: [String] = []
    private var failStorage = false
    private var barrierStorage: TaskBarrier?

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    var shouldFail: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return failStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            failStorage = newValue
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

    func purgeSettings(for pluginID: PluginID) async throws {
        let (fail, barrier) = recordCall(for: pluginID)
        if let barrier {
            _ = try? await barrier.arriveAndWait(at: "settings-purge")
        }
        if fail {
            throw T34Sentinel(marker: "settings-purge-sentinel")
        }
    }

    private func recordCall(for pluginID: PluginID) -> (fail: Bool, barrier: TaskBarrier?) {
        lock.lock()
        defer { lock.unlock() }
        callsStorage.append(pluginID.rawValue)
        return (failStorage, barrierStorage)
    }
}

/// 记录型包删除后端：记录 (插件 ID, 版本)，可注入失败；
/// 成功时真实删除临时存储 `packages/<ID>/<版本>/` 下的包目录。
private final class T34FakePackageDeleter: PluginPackageDeleting, @unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage: [String] = []
    private var failStorage = false

    /// 临时包根目录（成功时按布局真实删除；nil 表示仅记录）。
    var packagesRoot: URL?

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    var shouldFail: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return failStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            failStorage = newValue
        }
    }

    func deletePackageFiles(pluginID: PluginID, version: SemanticVersion) throws {
        let lockGuard4 = LockGuardBox(lock)
        callsStorage.append("\(pluginID.rawValue)@\(version.description)")
        let fail = failStorage
        if fail {
            throw T34Sentinel(marker: "package-delete-sentinel")
        }
        guard let packagesRoot else { return }
        let url = packagesRoot
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent(version.description)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// 记录型暂存登记：卸载事务不应产生任何暂存登记（成功口径）。
private final class T34RecordingStagingRegistry: StagedPackageRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var recordsByID: [String: StagedPackageRecord] = [:]

    func registerStagedPackage(_ record: StagedPackageRecord) throws {
        let lockGuard3 = LockGuardBox(lock)
        defer { lock.unlock() }
        recordsByID[record.stagingID] = record
    }

    func removeStagedPackage(stagingID: String) {
        let lockGuard2 = LockGuardBox(lock)
        defer { lock.unlock() }
        recordsByID.removeValue(forKey: stagingID)
    }

    func stagedPackages() -> [StagedPackageRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recordsByID.values.sorted {
            if $0.pluginID.rawValue != $1.pluginID.rawValue {
                return $0.pluginID.rawValue < $1.pluginID.rawValue
            }
            return $0.stagingID < $1.stagingID
        }
    }
}

/// 并发完成标志（证明并发恢复在卸载暂停期未越锁完成）。
private final class T34CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var completedFlag = false

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completedFlag
    }

    func markCompleted() {
        let lockGuard1 = LockGuardBox(lock)
        defer { lock.unlock() }
        completedFlag = true
    }
}

/// 测试装配：目录、存储、时钟、记录型缝隙与资源记账。
private final class T34Harness: @unchecked Sendable {
    let counter = ResourceCounter()
    let clock = VirtualClock(startingAtMilliseconds: 1_000)
    let catalog = PluginCatalog()
    let managementBackend = InMemoryPluginManagementBackend()
    let retainedBackend: InMemoryRetainedPluginDataBackend
    let credentialPurge = T34FakeCredentialPurge()
    let settingsPurge = T34FakeSettingsPurge()
    let packageDeleter = T34FakePackageDeleter()
    let stagingRegistry = T34RecordingStagingRegistry()
    private(set) var storages: [TemporaryPluginStorage] = []
    private var packageStorage: TemporaryPluginStorage?

    init(retainedInitialData: Data? = nil) {
        retainedBackend = InMemoryRetainedPluginDataBackend(
            initialData: retainedInitialData
        )
    }

    func adapter() -> T34VirtualClockAdapter {
        T34VirtualClockAdapter(virtualClock: clock)
    }

    lazy var store = PluginManagementStore(
        backend: managementBackend, clock: adapter()
    )

    lazy var retainedStore = RetainedPluginDataStore(
        backend: retainedBackend, clock: adapter()
    )

    lazy var transaction = PluginUninstallTransaction(
        catalog: catalog,
        managementStore: store,
        retainedStore: retainedStore,
        credentialPurge: credentialPurge,
        settingsPurge: settingsPurge,
        packageDeleter: packageDeleter
    )

    func makeStorage() throws -> TemporaryPluginStorage {
        let storage = try TemporaryPluginStorage(counter: counter)
        storages.append(storage)
        return storage
    }

    /// 在临时存储写 `packages/<ID>/<版本>/payload.txt` 并接通删除后端。
    func createPackageFiles(pluginID: String, version: String) throws {
        let storage = try makeStorage()
        packageStorage = storage
        packageDeleter.packagesRoot = storage.rootDirectoryURL
            .appendingPathComponent("packages")
        try storage.write(
            Data("payload".utf8),
            to: "packages/\(pluginID)/\(version)/payload.txt"
        )
    }

    func packageExists(pluginID: String, version: String) throws -> Bool {
        guard let packageStorage else { return false }
        return try packageStorage.fileExists(
            at: "packages/\(pluginID)/\(version)/payload.txt"
        )
    }

    func cleanup() {
        for storage in storages {
            storage.cleanup()
        }
    }
}

/// 状态快照：目录、管理记录、落盘字节与保留条目四口径。
private struct T34Snapshot {
    let manifests: [PluginManifest]
    let records: [ManagedPluginRecord]
    let bytes: Data?
    let retainedEntries: [RetainedPluginDataEntry]
}

// MARK: - 测试集

final class PluginUninstallRetentionTests: XCTestCase {
    private let echoContract = "com.example.contract.echo"

    // MARK: 夹具辅助

    /// 生成最小完整 inProcess 清单（版本/能力/依赖/提供/命令可配）。
    /// 与 T32 夹具同口径构造方式，本测试文件内独立复制避免耦合。
    private func t34Manifest(
        pluginID: String,
        version: String = "1.0.0",
        capabilities: [String] = [],
        requires: [(contract: String, range: String, optional: Bool)] = [],
        provides: [(contract: String, version: String, providerID: String)] = [],
        commandID: String? = nil
    ) throws -> PluginManifest {
        let capabilitiesJSON = capabilities.map { capability in
            """
              { "id": "\(capability)", "purpose": "T34 测试能力" }
            """
        }.joined(separator: ",\n")
        let requiresJSON = requires.map { requirement in
            """
              {
                "contract": "\(requirement.contract)",
                "versionRange": "\(requirement.range)",
                "optional": \(requirement.optional)
              }
            """
        }.joined(separator: ",\n")
        let providesJSON = provides.map { providing in
            """
              {
                "contract": "\(providing.contract)",
                "contractVersion": "\(providing.version)",
                "providerID": "\(providing.providerID)"
              }
            """
        }.joined(separator: ",\n")
        let activationJSON = commandID.map { "[\"onCommand:\($0)\"]" } ?? "[]"
        let contributionsJSON: String
        if let commandID {
            contributionsJSON = """
            {
              "commands": [{
                "id": "\(commandID)",
                "title": "T34 测试命令",
                "inputSchema": {
                  "type": "object",
                  "additionalProperties": false,
                  "required": ["text"],
                  "properties": { "text": { "type": "string" } }
                },
                "outputSchema": {
                  "type": "object",
                  "additionalProperties": false,
                  "required": ["text", "changed"],
                  "properties": {
                    "text": { "type": "string" },
                    "changed": { "type": "boolean" }
                  }
                }
              }]
            }
            """
        } else {
            contributionsJSON = "{}"
        }
        let json = """
        {
          "manifestVersion": 1,
          "id": "\(pluginID)",
          "name": "\(pluginID)",
          "version": "\(version)",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "T34TestModule",
            "entrySymbol": "t34_test_entry"
          },
          "activation": \(activationJSON),
          "capabilities": [\(capabilitiesJSON)],
          "requires": [\(requiresJSON)],
          "provides": [\(providesJSON)],
          "contributions": \(contributionsJSON)
        }
        """
        let issues = ManifestValidator.validateManifest(json)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
        return try PluginManifest(json: StrictJSON.parse(json), path: .root)
    }

    /// 目标 Provider 清单（alpha 提供 echo 契约 1.2.0）。
    private func alphaManifest() throws -> PluginManifest {
        try t34Manifest(
            pluginID: "com.example.alpha",
            provides: [(echoContract, "1.2.0", "com.example.alpha.echo")],
            commandID: "com.example.alpha.run"
        )
    }

    /// 消费方清单（beta 必需/可选依赖 echo 契约）。
    private func betaManifest(optional: Bool) throws -> PluginManifest {
        try t34Manifest(
            pluginID: "com.example.beta",
            requires: [(echoContract, ">=1.0.0 <2.0.0", optional)],
            commandID: "com.example.beta.run"
        )
    }

    /// 直接登记目录 + 落盘管理记录（模拟已安装状态，时间戳经
    /// 注入时钟在 upsert 时刷新为当前读数）。
    private func installFixture(
        harness: T34Harness,
        manifest: PluginManifest,
        enabledIntent: Bool,
        granted: [String] = [],
        metadata: JSONValue = .object([:])
    ) throws -> ManagedPluginRecord {
        try harness.catalog.register(manifest)
        let grantedSet = Set(try granted.map { try CapabilityID($0) })
        let record = try ManagedPluginRecord(
            pluginID: manifest.id,
            activeVersion: manifest.version,
            enabledIntent: enabledIntent,
            grantedCapabilities: grantedSet,
            configurationMetadata: metadata,
            updatedAtMilliseconds: 0
        )
        _ = try harness.store.upsert(record)
        return try XCTUnwrap(try harness.store.record(for: manifest.id))
    }

    private func snapshot(_ harness: T34Harness) throws -> T34Snapshot {
        T34Snapshot(
            manifests: harness.catalog.allManifests,
            records: try harness.store.allRecords(),
            bytes: try harness.managementBackend.readManagementData(),
            retainedEntries: try harness.retainedStore.allEntries()
        )
    }

    /// 断言目录、记录、落盘字节与保留条目与快照完全一致且暂存为空。
    private func assertSnapshotUnchanged(
        _ before: T34Snapshot,
        _ harness: T34Harness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(harness.catalog.allManifests, before.manifests, "目录快照应不变", file: file, line: line)
        XCTAssertEqual(try harness.store.allRecords(), before.records, "管理记录应不变", file: file, line: line)
        XCTAssertEqual(
            try harness.managementBackend.readManagementData(), before.bytes,
            "落盘字节应不变", file: file, line: line
        )
        XCTAssertEqual(
            try harness.retainedStore.allEntries(), before.retainedEntries,
            "保留条目应不变", file: file, line: line
        )
        XCTAssertTrue(
            harness.stagingRegistry.stagedPackages().isEmpty,
            "暂存应为空", file: file, line: line
        )
    }

    /// 捕获异步操作抛出的 PluginError（非 PluginError 或未抛错即失败）。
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

    /// 详情字符串字段提取（details 为 JSON 对象时）。
    private func detailString(_ error: PluginError, _ key: String) -> String? {
        guard let details = error.details,
            let value = details[key],
            case .string(let string) = value else {
            return nil
        }
        return string
    }

    private func detailInt(_ error: PluginError, _ key: String) -> Int64? {
        guard let details = error.details,
            let value = details[key],
            case .number(let number) = value else {
            return nil
        }
        return number.intValue
    }

    // MARK: 依赖阻塞

    func testEnabledRequiredDependentBlocksUninstallAndStateUnchanged() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let marker: JSONValue = .object([
            "label": .string("cfg-marker-alpha-7391")
        ])
        let alpha = try alphaManifest()
        let alphaRecord = try installFixture(
            harness: harness, manifest: alpha,
            enabledIntent: true, metadata: marker
        )
        let beta = try betaManifest(optional: false)
        _ = try installFixture(harness: harness, manifest: beta, enabledIntent: true)
        try harness.createPackageFiles(pluginID: "com.example.alpha", version: "1.0.0")
        let before = try snapshot(harness)

        let error = await capturePluginError {
            _ = try await harness.transaction.uninstall(
                pluginID: alpha.id, dataDisposition: .retainData
            )
        }
        XCTAssertEqual(error.kind, .dependencyUnavailable, "\(error)")
        XCTAssertEqual(detailInt(error, "blockingDependentCount"), 1)
        XCTAssertEqual(
            error.details?["blockingContractIDs"],
            .array([.string(echoContract)])
        )
        XCTAssertEqual(
            error.details?["blockingDependentIDs"],
            .array([.string("com.example.beta")])
        )
        XCTAssertFalse(error.message.contains("cfg-marker-alpha-7391"))
        XCTAssertFalse(
            "\(error.details ?? .null)".contains("cfg-marker-alpha-7391"),
            "错误绝不回显配置内容"
        )

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(try harness.store.record(for: alpha.id), alphaRecord)
        XCTAssertTrue(harness.credentialPurge.calls.isEmpty)
        XCTAssertTrue(harness.settingsPurge.calls.isEmpty)
        XCTAssertTrue(harness.packageDeleter.calls.isEmpty)
        XCTAssertTrue(
            try harness.packageExists(pluginID: "com.example.alpha", version: "1.0.0"),
            "阻塞拒绝不得删除包文件"
        )
    }

    func testDisabledRequiredDependentAllowsUninstall() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        // 口径：依赖者已停用（启用意图 false）时放行卸载——停用
        // 插件不运行，其必需依赖悬空在再次启用前由宿主校验处理。
        let alpha = try alphaManifest()
        let alphaRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true
        )
        let beta = try betaManifest(optional: false)
        let betaRecord = try installFixture(
            harness: harness, manifest: beta, enabledIntent: false
        )

        let outcome = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .retainData
        )
        XCTAssertEqual(outcome.record, alphaRecord)
        XCTAssertNil(harness.catalog.manifest(for: alpha.id))
        XCTAssertNil(try harness.store.record(for: alpha.id))
        XCTAssertEqual(harness.catalog.manifest(for: beta.id), beta)
        XCTAssertEqual(try harness.store.record(for: beta.id), betaRecord)
        XCTAssertEqual(outcome.retainedEntry?.record, alphaRecord)
    }

    func testOptionalDependentDoesNotBlockUninstall() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        _ = try installFixture(harness: harness, manifest: alpha, enabledIntent: true)
        let beta = try betaManifest(optional: true)
        _ = try installFixture(harness: harness, manifest: beta, enabledIntent: true)

        let outcome = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .purgeData
        )
        XCTAssertEqual(outcome.pluginID, alpha.id)
        XCTAssertNil(harness.catalog.manifest(for: alpha.id))
        XCTAssertNil(try harness.store.record(for: alpha.id))
        XCTAssertEqual(harness.catalog.manifest(for: beta.id), beta)
        XCTAssertEqual(harness.credentialPurge.calls, ["com.example.alpha"])
        XCTAssertEqual(harness.settingsPurge.calls, ["com.example.alpha"])
    }

    // MARK: 保留模式与恢复

    func testRetainUninstallLeavesNoResidueAndRetainedEntryQueryable() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true,
            granted: ["clipboard.read"],
            metadata: .object(["label": .string("Alpha")])
        )
        try harness.createPackageFiles(pluginID: "com.example.alpha", version: "1.0.0")
        XCTAssertEqual(preRecord.updatedAtMilliseconds, 1_000)

        harness.clock.advance(toMilliseconds: 5_000)
        let outcome = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .retainData
        )

        XCTAssertEqual(outcome.pluginID, alpha.id)
        XCTAssertEqual(outcome.manifest, alpha)
        XCTAssertEqual(outcome.record, preRecord)
        XCTAssertEqual(outcome.dataDisposition, .retainData)
        // 保留条目装载卸载前记录值（含原时间戳），保留时刻为卸载时刻。
        XCTAssertEqual(outcome.retainedEntry?.record, preRecord)
        XCTAssertEqual(outcome.retainedEntry?.retainedAtMilliseconds, 5_000)

        // 无遗留绑定：目录无清单、命令/服务贡献查询为空、记录无该插件。
        XCTAssertNil(harness.catalog.manifest(for: alpha.id))
        XCTAssertTrue(harness.catalog.commands(for: alpha.id).isEmpty)
        XCTAssertNil(harness.catalog.command(
            for: try CommandID("com.example.alpha.run")
        ))
        XCTAssertTrue(harness.catalog.contributionIndex
            .serviceProvidings(for: alpha.id).isEmpty)
        XCTAssertNil(harness.catalog.serviceProviding(
            for: try ProviderID("com.example.alpha.echo")
        ))
        XCTAssertNil(try harness.store.record(for: alpha.id))
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)

        // 保留条目可按插件 ID 查询。
        XCTAssertEqual(
            try harness.transaction.retainedEntry(for: alpha.id),
            outcome.retainedEntry
        )
        XCTAssertEqual(try harness.retainedStore.allEntries().count, 1)

        // 保留模式不触达清除缝隙；包文件已删除。
        XCTAssertTrue(harness.credentialPurge.calls.isEmpty)
        XCTAssertTrue(harness.settingsPurge.calls.isEmpty)
        XCTAssertEqual(harness.packageDeleter.calls, ["com.example.alpha@1.0.0"])
        XCTAssertFalse(
            try harness.packageExists(pluginID: "com.example.alpha", version: "1.0.0")
        )
    }

    func testRestoreAfterReinstallRestoresRecordExceptTimestampAndRejectsOverwrite() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let metadata: JSONValue = .object([
            "label": .string("Alpha"),
            "threshold": .number(.int(3)),
            "nested": .object(["flag": .bool(true)])
        ])
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true,
            granted: ["clipboard.read"], metadata: metadata
        )

        harness.clock.advance(toMilliseconds: 2_000)
        _ = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .retainData
        )
        XCTAssertNil(try harness.store.record(for: alpha.id))

        // 重新安装：清单回目录（宿主重新安装包），管理记录尚未建立。
        try harness.catalog.register(alpha)
        XCTAssertNil(try harness.store.record(for: alpha.id))

        harness.clock.advance(toMilliseconds: 9_000)
        let restored = try await harness.transaction.restoreRetainedData(
            for: alpha.id
        )
        XCTAssertEqual(restored.pluginID, preRecord.pluginID)
        XCTAssertEqual(restored.activeVersion, preRecord.activeVersion)
        XCTAssertEqual(restored.enabledIntent, preRecord.enabledIntent)
        XCTAssertEqual(restored.grantedCapabilities, preRecord.grantedCapabilities)
        XCTAssertEqual(restored.configurationMetadata, preRecord.configurationMetadata)
        XCTAssertEqual(restored.schemaVersion, preRecord.schemaVersion)
        XCTAssertEqual(
            restored.updatedAtMilliseconds, 9_000,
            "时间戳以恢复时刻注入时钟刷新"
        )
        XCTAssertEqual(try harness.store.record(for: alpha.id), restored)

        // 重复恢复拒绝覆盖：记录保持首次恢复值不变。
        harness.clock.advance(toMilliseconds: 9_500)
        let error = await capturePluginError {
            _ = try await harness.transaction.restoreRetainedData(for: alpha.id)
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertEqual(detailString(error, "reason"), "recordExists")
        XCTAssertEqual(try harness.store.record(for: alpha.id), restored)
        XCTAssertEqual(restored.updatedAtMilliseconds, 9_000)
    }

    func testRestoreWithoutRetainedEntryRejected() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let ghostID = try PluginID("com.example.alpha")
        XCTAssertNil(try harness.transaction.retainedEntry(for: ghostID))

        let error = await capturePluginError {
            _ = try await harness.transaction.restoreRetainedData(for: ghostID)
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertEqual(detailString(error, "reason"), "retainedEntryMissing")
        XCTAssertNil(try harness.store.record(for: ghostID))
        XCTAssertTrue(harness.catalog.isEmpty)
    }

    // MARK: 清除模式

    func testPurgeUninstallCallsBothSeamsAndRemovesRetainedEntry() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true
        )
        // 既有保留条目（模拟先前保留卸载的残留）：清除模式须移除。
        _ = try harness.retainedStore.save(record: preRecord)
        XCTAssertNotNil(try harness.retainedStore.entry(for: alpha.id))

        let outcome = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .purgeData
        )
        XCTAssertEqual(outcome.dataDisposition, .purgeData)
        XCTAssertNil(outcome.retainedEntry)
        XCTAssertEqual(harness.credentialPurge.calls, ["com.example.alpha"])
        XCTAssertEqual(harness.settingsPurge.calls, ["com.example.alpha"])
        XCTAssertNil(try harness.retainedStore.entry(for: alpha.id))
        XCTAssertTrue(try harness.retainedStore.allEntries().isEmpty)
        XCTAssertNil(harness.catalog.manifest(for: alpha.id))
        XCTAssertNil(try harness.store.record(for: alpha.id))
        XCTAssertEqual(harness.packageDeleter.calls, ["com.example.alpha@1.0.0"])
    }

    func testCredentialPurgeFailureRollsBackWholeTransaction() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true,
            metadata: .object(["label": .string("Alpha")])
        )
        let preEntry = try harness.retainedStore.save(record: preRecord)
        let before = try snapshot(harness)

        harness.credentialPurge.shouldFail = true
        do {
            _ = try await harness.transaction.uninstall(
                pluginID: alpha.id, dataDisposition: .purgeData
            )
            XCTFail("凭据清除失败时卸载应被拒绝")
        } catch let error as T34Sentinel {
            XCTAssertEqual(error.marker, "credential-purge-sentinel", "缝隙错误应原样透传")
        } catch {
            XCTFail("应原样透传缝隙哨兵错误，实际：\(error)")
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(
            try XCTUnwrap(try harness.retainedStore.entry(for: alpha.id)), preEntry,
            "回滚后保留条目保持事务前值"
        )
        XCTAssertTrue(
            try XCTUnwrap(try harness.store.record(for: alpha.id)).enabledIntent,
            "回滚后启用意图恢复事务前值"
        )
        XCTAssertEqual(harness.credentialPurge.calls, ["com.example.alpha"])
        XCTAssertTrue(harness.settingsPurge.calls.isEmpty, "凭据失败不得继续触达设置缝隙")
        XCTAssertTrue(harness.packageDeleter.calls.isEmpty)
    }

    func testSettingsPurgeFailureRollsBackWholeTransaction() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true
        )
        _ = try harness.retainedStore.save(record: preRecord)
        let before = try snapshot(harness)

        harness.settingsPurge.shouldFail = true
        do {
            _ = try await harness.transaction.uninstall(
                pluginID: alpha.id, dataDisposition: .purgeData
            )
            XCTFail("设置清除失败时卸载应被拒绝")
        } catch let error as T34Sentinel {
            XCTAssertEqual(error.marker, "settings-purge-sentinel", "缝隙错误应原样透传")
        } catch {
            XCTFail("应原样透传缝隙哨兵错误，实际：\(error)")
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.credentialPurge.calls, ["com.example.alpha"])
        XCTAssertEqual(harness.settingsPurge.calls, ["com.example.alpha"])
        XCTAssertTrue(harness.packageDeleter.calls.isEmpty)
    }

    // MARK: 包删除失败回滚

    func testPackageDeletionFailureRollsBackAndProducesNoRetainedEntry() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true
        )
        try harness.createPackageFiles(pluginID: "com.example.alpha", version: "1.0.0")
        let before = try snapshot(harness)

        harness.packageDeleter.shouldFail = true
        do {
            _ = try await harness.transaction.uninstall(
                pluginID: alpha.id, dataDisposition: .retainData
            )
            XCTFail("包删除失败时卸载应被拒绝")
        } catch let error as T34Sentinel {
            XCTAssertEqual(error.marker, "package-delete-sentinel", "删除错误应原样透传")
        } catch {
            XCTFail("应原样透传删除哨兵错误，实际：\(error)")
        }

        // 回滚：目录与记录恢复事务前值，保留条目不产生，包文件保留。
        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.catalog.manifest(for: alpha.id), alpha)
        XCTAssertEqual(try harness.store.record(for: alpha.id), preRecord)
        XCTAssertNil(try harness.retainedStore.entry(for: alpha.id))
        XCTAssertTrue(
            try harness.packageExists(pluginID: "com.example.alpha", version: "1.0.0")
        )
        XCTAssertTrue(harness.credentialPurge.calls.isEmpty)
        XCTAssertTrue(harness.settingsPurge.calls.isEmpty)

        // 回滚后状态可用：清除失败注入后重试同参数成功。
        harness.packageDeleter.shouldFail = false
        let outcome = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .retainData
        )
        XCTAssertEqual(outcome.retainedEntry?.record, preRecord)
        XCTAssertNil(harness.catalog.manifest(for: alpha.id))
        XCTAssertNil(try harness.store.record(for: alpha.id))
        XCTAssertFalse(
            try harness.packageExists(pluginID: "com.example.alpha", version: "1.0.0")
        )
    }

    // MARK: 未安装与重复卸载

    func testUninstallRejectsMissingCatalogOrRecord() async throws {
        // 子场景一：目录与记录均不存在（从未安装）。
        do {
            let harness = T34Harness()
            defer {
                harness.cleanup()
                assertNoLeaks(harness.counter)
            }
            let ghostID = try PluginID("com.example.ghost")
            let before = try snapshot(harness)
            let error = await capturePluginError {
                _ = try await harness.transaction.uninstall(
                    pluginID: ghostID, dataDisposition: .retainData
                )
            }
            XCTAssertEqual(error.kind, .invalidState, "\(error)")
            XCTAssertEqual(detailString(error, "reason"), "catalogMissing")
            try assertSnapshotUnchanged(before, harness)
            XCTAssertTrue(harness.packageDeleter.calls.isEmpty)
        }

        // 子场景二：仅目录登记、无管理记录（单边漂移）。
        do {
            let harness = T34Harness()
            defer {
                harness.cleanup()
                assertNoLeaks(harness.counter)
            }
            let alpha = try alphaManifest()
            try harness.catalog.register(alpha)
            let before = try snapshot(harness)
            let error = await capturePluginError {
                _ = try await harness.transaction.uninstall(
                    pluginID: alpha.id, dataDisposition: .purgeData
                )
            }
            XCTAssertEqual(error.kind, .invalidState, "\(error)")
            XCTAssertEqual(detailString(error, "reason"), "recordMissing")
            try assertSnapshotUnchanged(before, harness)
            XCTAssertEqual(harness.catalog.manifest(for: alpha.id), alpha)
            XCTAssertTrue(harness.credentialPurge.calls.isEmpty)
            XCTAssertTrue(harness.settingsPurge.calls.isEmpty)
        }

        // 子场景三：仅管理记录、无目录登记（单边漂移）。
        do {
            let harness = T34Harness()
            defer {
                harness.cleanup()
                assertNoLeaks(harness.counter)
            }
            let alpha = try alphaManifest()
            let dangling = try ManagedPluginRecord(
                pluginID: alpha.id,
                activeVersion: alpha.version,
                enabledIntent: true,
                grantedCapabilities: [],
                configurationMetadata: .object([:]),
                updatedAtMilliseconds: 0
            )
            _ = try harness.store.upsert(dangling)
            let before = try snapshot(harness)
            let error = await capturePluginError {
                _ = try await harness.transaction.uninstall(
                    pluginID: alpha.id, dataDisposition: .retainData
                )
            }
            XCTAssertEqual(error.kind, .invalidState, "\(error)")
            XCTAssertEqual(detailString(error, "reason"), "catalogMissing")
            try assertSnapshotUnchanged(before, harness)
            XCTAssertNotNil(try harness.store.record(for: alpha.id))
        }
    }

    func testDoubleUninstallRejected() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let alpha = try alphaManifest()
        let preRecord = try installFixture(
            harness: harness, manifest: alpha, enabledIntent: true
        )
        let first = try await harness.transaction.uninstall(
            pluginID: alpha.id, dataDisposition: .retainData
        )
        XCTAssertEqual(first.retainedEntry?.record, preRecord)

        let error = await capturePluginError {
            _ = try await harness.transaction.uninstall(
                pluginID: alpha.id, dataDisposition: .retainData
            )
        }
        XCTAssertEqual(error.kind, .invalidState, "\(error)")
        XCTAssertEqual(detailString(error, "reason"), "catalogMissing")
        XCTAssertEqual(
            try harness.retainedStore.entry(for: alpha.id), first.retainedEntry,
            "重复卸载拒绝不得改动首次保留条目"
        )
        XCTAssertEqual(
            harness.packageDeleter.calls, ["com.example.alpha@1.0.0"],
            "重复卸载不得再次删除包文件"
        )
        XCTAssertTrue(harness.credentialPurge.calls.isEmpty)
        XCTAssertTrue(harness.settingsPurge.calls.isEmpty)
    }

    // MARK: 保留条目损坏诊断

    func testCorruptRetainedEntryRestoreRejectedWithDiagnostic() async throws {
        // 子场景一：条目内嵌记录被篡改出密钥形态配置元数据——
        // 解码复核 T31 校验失败归类 invalidShape，绝不回显内容。
        do {
            let alpha = try alphaManifest()
            let baseRecord = try ManagedPluginRecord(
                pluginID: alpha.id,
                activeVersion: alpha.version,
                enabledIntent: true,
                grantedCapabilities: [],
                configurationMetadata: .object(["label": .string("Alpha")]),
                updatedAtMilliseconds: 100
            )
            guard case .object(var recordObject) = baseRecord.jsonRepresentation else {
                XCTFail("记录 JSON 应为对象")
                return
            }
            recordObject["configurationMetadata"] = .object([
                "apiKey": .string("sk-secret-marker-123")
            ])
            let entryJSON: JSONValue = .object([
                "pluginID": .string(alpha.id.rawValue),
                "record": .object(recordObject),
                "retainedAtMilliseconds": .number(.int(500))
            ])
            let top: JSONValue = .object([
                "schemaVersion": .number(.int(1)),
                "entries": .array([entryJSON])
            ])
            let corruptBytes = Data(StrictJSON.encode(top))

            let harness = T34Harness(retainedInitialData: corruptBytes)
            defer {
                harness.cleanup()
                assertNoLeaks(harness.counter)
            }
            try harness.catalog.register(alpha)

            do {
                _ = try harness.retainedStore.entry(for: alpha.id)
                XCTFail("损坏保留数据查询应抛诊断")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .invalidState, "\(error)")
                XCTAssertEqual(detailString(error, "category"), "invalidShape")
                XCTAssertEqual(detailInt(error, "byteCount"), Int64(corruptBytes.count))
                XCTAssertFalse(error.message.contains("sk-secret-marker-123"))
                XCTAssertFalse(
                    "\(error.details ?? .null)".contains("sk-secret-marker-123")
                )
            } catch {
                XCTFail("错误类型不符（应为 PluginError）：\(error)")
            }
            XCTAssertEqual(
                harness.retainedStore.corruptionDiagnostic?.category, .invalidShape
            )

            let restoreError = await capturePluginError {
                _ = try await harness.transaction.restoreRetainedData(for: alpha.id)
            }
            XCTAssertEqual(restoreError.kind, .invalidState, "\(restoreError)")
            XCTAssertEqual(detailString(restoreError, "category"), "invalidShape")
            XCTAssertNil(
                try harness.store.record(for: alpha.id),
                "损坏条目拒绝恢复不得产生记录"
            )
        }

        // 子场景二：不可解码字节——归类 undecodable。
        do {
            let garbage = Data([0xFF, 0x41])
            let harness = T34Harness(retainedInitialData: garbage)
            defer {
                harness.cleanup()
                assertNoLeaks(harness.counter)
            }
            let alpha = try alphaManifest()
            do {
                _ = try harness.retainedStore.entry(for: alpha.id)
                XCTFail("不可解码保留数据查询应抛诊断")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .invalidState, "\(error)")
                XCTAssertEqual(detailString(error, "category"), "undecodable")
                XCTAssertEqual(detailInt(error, "byteCount"), Int64(garbage.count))
            } catch {
                XCTFail("错误类型不符（应为 PluginError）：\(error)")
            }
        }
    }

    // MARK: 并发串行

    func testConcurrentRestoreWaitsForUninstallCompletion() async throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let barrier = TaskBarrier(name: "t34-concurrent-uninstall-restore")
        harness.settingsPurge.barrier = barrier

        let alpha = try alphaManifest()
        _ = try installFixture(harness: harness, manifest: alpha, enabledIntent: true)
        let transaction = harness.transaction
        let restoreFinished = T34CompletionFlag()

        // 卸载进入设置清除缝隙并挂起（持有同插件键锁）。
        let uninstallTask = Task {
            try await transaction.uninstall(
                pluginID: alpha.id, dataDisposition: .purgeData
            )
        }
        try await barrier.waitForArrivals(1, at: "settings-purge")

        // 并发恢复启动后应被键锁挡住，直到卸载收敛。
        let restoreTask = Task { () -> String in
            barrier.arrive(at: "second-started")
            do {
                _ = try await transaction.restoreRetainedData(for: alpha.id)
                restoreFinished.markCompleted()
                return "restored"
            } catch {
                restoreFinished.markCompleted()
                return "rejected"
            }
        }
        try await barrier.waitForArrivals(1, at: "second-started")
        XCTAssertFalse(
            restoreFinished.isCompleted,
            "卸载持锁暂停时并发恢复绝不能越锁完成"
        )

        barrier.release(phase: "settings-purge")
        let outcome = try await uninstallTask.value
        XCTAssertEqual(outcome.dataDisposition, .purgeData)
        let restoreResult = await restoreTask.value
        XCTAssertEqual(
            restoreResult, "rejected",
            "清除卸载收敛后恢复应因无保留条目被拒绝"
        )

        // 收敛后一致：目录、记录与保留条目均无残留。
        XCTAssertNil(harness.catalog.manifest(for: alpha.id))
        XCTAssertNil(try harness.store.record(for: alpha.id))
        XCTAssertTrue(try harness.retainedStore.allEntries().isEmpty)
        XCTAssertEqual(harness.credentialPurge.calls, ["com.example.alpha"])
        XCTAssertEqual(harness.settingsPurge.calls, ["com.example.alpha"])
    }

    // MARK: 文件后端与文件包删除

    func testRetainedFileBackendRoundTripAcrossInstances() throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let storage = try harness.makeStorage()
        harness.clock.advance(toMilliseconds: 4_000)
        let fileStore = RetainedPluginDataStore(
            directory: storage.rootDirectoryURL, clock: harness.adapter()
        )
        let record = try ManagedPluginRecord(
            pluginID: try PluginID("com.example.alpha"),
            activeVersion: try SemanticVersion(parsing: "1.0.0"),
            enabledIntent: true,
            grantedCapabilities: [try CapabilityID("clipboard.read")],
            configurationMetadata: .object(["label": .string("Alpha")]),
            updatedAtMilliseconds: 100
        )
        let entry = try fileStore.save(record: record)
        XCTAssertEqual(entry.retainedAtMilliseconds, 4_000)
        XCTAssertTrue(try storage.fileExists(at: "plugin-retained-data.json"))

        // 新实例指向同一目录：条目逐项保留（含保留时刻）。
        let reopened = RetainedPluginDataStore(
            directory: storage.rootDirectoryURL, clock: harness.adapter()
        )
        XCTAssertEqual(try reopened.allEntries(), [entry])
        XCTAssertEqual(try reopened.entry(for: record.pluginID), entry)

        try reopened.removeEntry(for: record.pluginID)
        let reopenedAgain = RetainedPluginDataStore(
            directory: storage.rootDirectoryURL, clock: harness.adapter()
        )
        XCTAssertTrue(try reopenedAgain.allEntries().isEmpty)
        XCTAssertNil(try reopenedAgain.entry(for: record.pluginID))
    }

    func testFilePackageDeleterDeletesPackageDirectoryIdempotently() throws {
        let harness = T34Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let storage = try harness.makeStorage()
        try storage.write(
            Data("payload".utf8),
            to: "packages/com.example.alpha/1.0.0/payload.txt"
        )
        let deleter = FilePluginPackageDeleting(
            packagesDirectory: storage.rootDirectoryURL
                .appendingPathComponent("packages")
        )
        let pluginID = try PluginID("com.example.alpha")
        let version = try SemanticVersion(parsing: "1.0.0")

        try deleter.deletePackageFiles(pluginID: pluginID, version: version)
        XCTAssertFalse(try storage.fileExists(
            at: "packages/com.example.alpha/1.0.0/payload.txt"
        ))
        // 幂等：已删除时再次删除成功。
        XCTAssertNoThrow(
            try deleter.deletePackageFiles(pluginID: pluginID, version: version)
        )
    }
}
