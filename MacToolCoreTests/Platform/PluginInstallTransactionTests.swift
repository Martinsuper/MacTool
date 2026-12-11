//
// PluginInstallTransactionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T32 安装与首次激活事务单元测试（docs/plugin-implementation-tasks.md
// T32；docs/plugin-architecture.md 第 10 节）：
// - 完整成功：记录活动版本正确、安装阶段意图 false、目录含清单、
//   暂存为空；激活全授权后意图 true 并保存授权快照；
// - 完整性篡改、信任拒绝、需确认无确认/确认不匹配、依赖缺失/自环、
//   目录冲突：分别断言记录（含字节口径）与目录与事务前一致、暂存为空；
// - 管理落盘失败注入（升级场景）：旧活动版本与旧目录清单不变，
//   恢复后端后重试成功；升级成功切换活动版本且意图恒 false、授权
//   快照保留旧值；
// - 首次激活门禁：缺一项声明能力拒绝、额外未声明能力拒绝、意图不变、
//   错误不回显配置内容；全覆盖激活成功；
// - 并发双安装（TaskBarrier 编排）：同插件串行收敛，最终记录版本与
//   目录清单版本一致、单条记录、无暂存残留；
// - 全部真实临时目录包文件 + 假信任策略 + 内存管理后端，时间走注入
//   VirtualClock，严禁真实 Task.sleep；每用例结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（T32 前缀，避免跨文件耦合）

/// 假签名验证器：算法匹配且签名等于确定性夹具值时通过（同 T30 口径）。
private struct T32FakeSignatureVerifier: PackageSignatureVerifier {
    static let algorithm = "fake-ed25519"

    static func expectedSignature(for signedBytes: Data) -> Data {
        Data("valid-signature:\(ResourceObjectStore.sha256Hex(signedBytes))".utf8)
    }

    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        if signature.algorithm == Self.algorithm,
            signature.signature == Self.expectedSignature(for: signedBytes) {
            return .valid(algorithm: signature.algorithm)
        }
        return .invalid(algorithm: signature.algorithm, reason: "fake signature mismatch")
    }
}

/// 后端失败哨兵：验证管理落盘失败原样透传、不包装。
private struct T32BackendSentinel: Error, Equatable {
    let marker: String
}

/// 可切换失败的内存管理后端：字节存储 + 写失败开关 + 字节快照口径。
private final class T32SwitchableManagementBackend: PluginManagementBackend, @unchecked Sendable {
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
            throw T32BackendSentinel(marker: "write-sentinel")
        }
        storedData = data
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T32VirtualClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T32VirtualDeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T32VirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 假信任策略：可配置裁决，可选经 TaskBarrier 挂起（并发编排用），
/// 并记录评估次数与最近身份（验证步骤顺序与触达面）。
private final class T32FakeTrustPolicy: PackageTrustPolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var verdictStorage: PackageTrustVerdict = .trusted
    private var barrierStorage: TaskBarrier?
    private var evaluationCountStorage = 0
    private var lastIdentityStorage: PluginIdentity?

    var verdict: PackageTrustVerdict {
        get {
            lock.lock()
            defer { lock.unlock() }
            return verdictStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            verdictStorage = newValue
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

    var evaluationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return evaluationCountStorage
    }

    var lastIdentity: PluginIdentity? {
        lock.lock()
        defer { lock.unlock() }
        return lastIdentityStorage
    }

    func evaluateTrust(
        for identity: PluginIdentity,
        verificationReport: PackageVerificationReport
    ) async -> PackageTrustVerdict {
        let (currentVerdict, currentBarrier) = recordEvaluation(for: identity)
        if let currentBarrier {
            _ = try? await currentBarrier.arriveAndWait(at: "trust")
        }
        return currentVerdict
    }

    /// 同步记账并取出本轮裁决与屏障（异步等待不在锁内执行）。
    private func recordEvaluation(
        for identity: PluginIdentity
    ) -> (verdict: PackageTrustVerdict, barrier: TaskBarrier?) {
        lock.lock()
        defer { lock.unlock() }
        evaluationCountStorage += 1
        lastIdentityStorage = identity
        return (verdictStorage, barrierStorage)
    }
}

/// 记录型暂存登记：计数登记/注销次数， proving 失败路径不触达暂存。
private final class T32RecordingStagingRegistry: StagedPackageRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var recordsByID: [String: StagedPackageRecord] = [:]
    private var registerCountStorage = 0
    private var removeCountStorage = 0

    var registerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return registerCountStorage
    }

    var removeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return removeCountStorage
    }

    func registerStagedPackage(_ record: StagedPackageRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        registerCountStorage += 1
        recordsByID[record.stagingID] = record
    }

    func removeStagedPackage(stagingID: String) {
        lock.lock()
        defer { lock.unlock() }
        removeCountStorage += 1
        recordsByID.removeValue(forKey: stagingID)
    }

    func stagedPackages() -> [StagedPackageRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recordsByID.values.sorted {
            if $0.pluginID.rawValue != $1.pluginID.rawValue {
                return $0.pluginID.rawValue < $1.pluginID.rawValue
            }
            if $0.pluginVersion != $1.pluginVersion {
                return $0.pluginVersion < $1.pluginVersion
            }
            return $0.stagingID < $1.stagingID
        }
    }
}

/// 并发完成标志（证明第二安装在首安装暂停期未越锁完成）。
private final class T32CompletionFlag: @unchecked Sendable {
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

/// 测试装配：目录、存储、时钟、信任/签名替身、暂存登记与资源记账。
private final class T32Harness: @unchecked Sendable {
    let counter = ResourceCounter()
    let clock = VirtualClock(startingAtMilliseconds: 1_000)
    let catalog = PluginCatalog()
    let managementBackend = T32SwitchableManagementBackend()
    let stagingRegistry = T32RecordingStagingRegistry()
    let trustPolicy = T32FakeTrustPolicy()
    let signatureVerifier = T32FakeSignatureVerifier()
    private(set) var storages: [TemporaryPluginStorage] = []

    lazy var store = PluginManagementStore(
        backend: managementBackend,
        clock: T32VirtualClockAdapter(virtualClock: clock)
    )

    lazy var transaction = PluginInstallTransaction(
        catalog: catalog,
        managementStore: store,
        trustPolicy: trustPolicy,
        signatureVerifier: signatureVerifier,
        stagingRegistry: stagingRegistry
    )

    func makeStorage() throws -> TemporaryPluginStorage {
        let storage = try TemporaryPluginStorage(counter: counter)
        storages.append(storage)
        return storage
    }

    func cleanup() {
        for storage in storages {
            storage.cleanup()
        }
    }
}

/// 包夹具：真实临时存储 + 目录后端 + 完整性清单三元组。
private struct T32Package {
    let storage: TemporaryPluginStorage
    let backend: DirectoryPackageFileSystemBackend
    let integrityManifest: PackageIntegrityManifest
}

/// 状态快照：目录清单、管理记录与落盘字节三口径（事务失败不变断言）。
private struct T32Snapshot {
    let manifests: [PluginManifest]
    let records: [ManagedPluginRecord]
    let bytes: Data?
}

// MARK: - 测试集

/// @unchecked Sendable 盒子：让非 Sendable 测试对象跨入 Task 闭包（测试串行执行）。
private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

final class PluginInstallTransactionTests: XCTestCase {
    private let hostArchitecture = "macos-arm64"

    // MARK: 夹具辅助

    /// 生成最小完整 inProcess 清单（版本/能力/依赖/提供/命令可配）。
    private func t32Manifest(
        pluginID: String,
        version: String = "1.0.0",
        capabilities: [String] = [],
        requires: [(contract: String, range: String, optional: Bool)] = [],
        provides: [(contract: String, version: String, providerID: String)] = [],
        commandID: String? = nil
    ) throws -> PluginManifest {
        let capabilitiesJSON = capabilities.map { capability in
            """
              { "id": "\(capability)", "purpose": "T32 测试能力" }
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
                "title": "T32 测试命令",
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
            "module": "T32TestModule",
            "entrySymbol": "t32_test_entry"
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

    /// 真实临时目录包：写文件、建完整性条目、可选假签名。
    private func makePackage(
        harness: T32Harness,
        manifest: PluginManifest,
        files: [(path: String, contents: String)],
        signed: Bool = false
    ) throws -> T32Package {
        let storage = try harness.makeStorage()
        for file in files {
            try storage.write(Data(file.contents.utf8), to: file.path)
        }
        let entries = files.map {
            PackageFileEntry.regularFile(
                relativePath: $0.path, contents: Data($0.contents.utf8)
            )
        }
        let base = PackageIntegrityManifest(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            declaredArchitectures: [hostArchitecture],
            files: entries,
            publisherSignature: nil
        )
        let integrity: PackageIntegrityManifest
        if signed {
            let signature = PackagePublisherSignature(
                algorithm: T32FakeSignatureVerifier.algorithm,
                signature: T32FakeSignatureVerifier.expectedSignature(
                    for: base.canonicalSignedBytes
                )
            )
            integrity = PackageIntegrityManifest(
                pluginID: base.pluginID,
                packageVersion: base.packageVersion,
                declaredArchitectures: base.declaredArchitectures,
                files: base.files,
                publisherSignature: signature
            )
        } else {
            integrity = base
        }
        return T32Package(
            storage: storage,
            backend: DirectoryPackageFileSystemBackend(
                rootURL: storage.rootDirectoryURL
            ),
            integrityManifest: integrity
        )
    }

    private func capabilitySet(_ capabilities: [String]) throws -> Set<CapabilityID> {
        Set(try capabilities.map { try CapabilityID($0) })
    }

    private func snapshot(_ harness: T32Harness) throws -> T32Snapshot {
        T32Snapshot(
            manifests: harness.catalog.allManifests,
            records: try harness.store.allRecords(),
            bytes: harness.managementBackend.currentData()
        )
    }

    /// 断言目录、记录、落盘字节与快照完全一致且暂存为空。
    private func assertSnapshotUnchanged(
        _ before: T32Snapshot,
        _ harness: T32Harness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(harness.catalog.allManifests, before.manifests, "目录快照应不变", file: file, line: line)
        XCTAssertEqual(try harness.store.allRecords(), before.records, "管理记录应不变", file: file, line: line)
        XCTAssertEqual(
            harness.managementBackend.currentData(), before.bytes,
            "落盘字节应不变", file: file, line: line
        )
        XCTAssertTrue(
            harness.stagingRegistry.stagedPackages().isEmpty,
            "暂存应为空", file: file, line: line
        )
        XCTAssertTrue(
            harness.transaction.stagedPackages.isEmpty,
            "事务暂存观测面应为空", file: file, line: line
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

    /// 断言异步操作以指定类别拒绝，可附加消息包含/不包含子串核对。
    private func assertAsyncPluginError(
        kind expectedKind: PlatformErrorKind,
        messageContains substring: String? = nil,
        messageNotContains forbidden: String? = nil,
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let error = await capturePluginError(operation, file: file, line: line)
        XCTAssertEqual(error.kind, expectedKind, "\(error)", file: file, line: line)
        if let substring {
            XCTAssertTrue(
                error.message.contains(substring),
                "错误信息应含「\(substring)」：\(error.message)",
                file: file, line: line
            )
        }
        if let forbidden {
            XCTAssertFalse(
                error.message.contains(forbidden),
                "错误信息绝不回显「\(forbidden)」：\(error.message)",
                file: file, line: line
            )
        }
    }

    // MARK: 完整成功：安装 + 全授权首次激活

    func testSuccessfulInstallThenFirstActivationFullGrant() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifest = try t32Manifest(
            pluginID: "com.example.alpha",
            capabilities: ["clipboard.read", "clipboard.write"]
        )
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "alpha-v1")], signed: true
        )

        let outcome = try await harness.transaction.install(
            candidateManifest: manifest,
            integrityManifest: package.integrityManifest,
            fileSystem: package.backend,
            mode: .release,
            hostArchitecture: hostArchitecture
        )

        XCTAssertEqual(outcome.record.activeVersion.description, "1.0.0")
        XCTAssertFalse(outcome.record.enabledIntent, "安装阶段启用意图恒为 false")
        XCTAssertEqual(outcome.record.grantedCapabilities, [], "新装授权快照为空集")
        XCTAssertEqual(outcome.manifest, manifest)
        XCTAssertEqual(outcome.verificationReport.mode, .release)
        XCTAssertTrue(outcome.verificationReport.signatureStatus.isVerified)
        XCTAssertEqual(outcome.trustVerdict, .trusted)
        XCTAssertEqual(harness.catalog.manifest(for: manifest.id), manifest)
        XCTAssertEqual(try harness.store.record(for: manifest.id), outcome.record)
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 1)
        XCTAssertEqual(harness.stagingRegistry.removeCount, 1)
        XCTAssertEqual(harness.trustPolicy.evaluationCount, 1)
        XCTAssertEqual(harness.trustPolicy.lastIdentity?.pluginID, manifest.id)
        XCTAssertEqual(
            harness.trustPolicy.lastIdentity?.pluginVersion.description, "1.0.0"
        )

        let fullGrant = try capabilitySet(["clipboard.read", "clipboard.write"])
        let activated = try await harness.transaction.activateFirstTime(
            pluginID: manifest.id, grantedCapabilities: fullGrant
        )
        XCTAssertTrue(activated.enabledIntent, "全授权首次激活应置启用意图 true")
        XCTAssertEqual(activated.grantedCapabilities, fullGrant, "激活应保存授权快照")
        XCTAssertEqual(activated.activeVersion.description, "1.0.0")
        XCTAssertEqual(try harness.store.record(for: manifest.id), activated)
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)
    }

    // MARK: 失败回滚：完整性篡改

    func testIntegrityTamperRejectedAndStateUnchanged() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifest = try t32Manifest(pluginID: "com.example.alpha")
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "original-bytes")]
        )
        // 同长异字节篡改（仅摘要不符）。长度须与原文一致："original-bytes"。
        try package.storage.write(
            Data("tampered-bytes".utf8), to: "resources/readme.txt"
        )
        let before = try snapshot(harness)

        await assertAsyncPluginError(
            kind: .invalidState, messageContains: "resources/readme.txt",
            messageNotContains: "tampered"
        ) {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture
            )
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 0, "完整性失败不得触达暂存")
        XCTAssertEqual(harness.trustPolicy.evaluationCount, 0, "完整性须先于信任裁决")
    }

    // MARK: 失败回滚：信任拒绝与需确认

    func testTrustRejectedDoesNotTouchStagingAndStateUnchanged() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        harness.trustPolicy.verdict = .rejected
        let manifest = try t32Manifest(pluginID: "com.example.alpha")
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        let before = try snapshot(harness)

        await assertAsyncPluginError(kind: .permissionDenied, messageContains: "信任") {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture,
                trustConfirmation: PackageTrustConfirmation(
                    pluginID: manifest.id, pluginVersion: manifest.version
                )
            )
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.trustPolicy.evaluationCount, 1)
        XCTAssertEqual(
            harness.stagingRegistry.registerCount, 0,
            "策略拒绝绝不触达暂存提交"
        )
    }

    func testConfirmationRequiredWithoutConfirmationRejected() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        harness.trustPolicy.verdict = .confirmationRequired
        let manifest = try t32Manifest(pluginID: "com.example.alpha")
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        let before = try snapshot(harness)

        await assertAsyncPluginError(kind: .permissionDenied, messageContains: "确认") {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture
            )
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 0)
    }

    func testConfirmationRequiredMismatchedConfirmationRejected() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        harness.trustPolicy.verdict = .confirmationRequired
        let manifest = try t32Manifest(pluginID: "com.example.alpha")
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        let before = try snapshot(harness)

        // 版本不匹配（插件 ID 对、版本错）。
        await assertAsyncPluginError(kind: .permissionDenied, messageContains: "确认") {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture,
                trustConfirmation: PackageTrustConfirmation(
                    pluginID: manifest.id,
                    pluginVersion: try SemanticVersion(parsing: "9.9.9")
                )
            )
        }
        try assertSnapshotUnchanged(before, harness)

        // 插件 ID 不匹配（版本对、ID 错）。
        await assertAsyncPluginError(kind: .permissionDenied, messageContains: "确认") {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture,
                trustConfirmation: PackageTrustConfirmation(
                    pluginID: try PluginID("com.example.other"),
                    pluginVersion: manifest.version
                )
            )
        }
        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 0)
        XCTAssertEqual(harness.trustPolicy.evaluationCount, 2)
    }

    func testConfirmationRequiredExactMatchSucceeds() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        harness.trustPolicy.verdict = .confirmationRequired
        let manifest = try t32Manifest(pluginID: "com.example.alpha")
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "alpha-v1")]
        )

        let outcome = try await harness.transaction.install(
            candidateManifest: manifest,
            integrityManifest: package.integrityManifest,
            fileSystem: package.backend,
            mode: .development,
            hostArchitecture: hostArchitecture,
            trustConfirmation: PackageTrustConfirmation(
                pluginID: manifest.id, pluginVersion: manifest.version
            )
        )

        XCTAssertEqual(outcome.trustVerdict, .confirmationRequired)
        XCTAssertEqual(outcome.record.activeVersion, manifest.version)
        XCTAssertEqual(harness.catalog.manifest(for: manifest.id), manifest)
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 1)
        XCTAssertEqual(harness.stagingRegistry.removeCount, 1)
    }

    // MARK: 失败回滚：依赖校验

    func testMissingRequiredDependencyRejectedAndStateUnchanged() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifest = try t32Manifest(
            pluginID: "com.example.consumer",
            requires: [("com.example.contract.echo", ">=1.0.0 <2.0.0", false)]
        )
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "consumer-v1")]
        )
        let before = try snapshot(harness)

        await assertAsyncPluginError(
            kind: .dependencyUnavailable,
            messageContains: "com.example.contract.echo"
        ) {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture
            )
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(
            harness.stagingRegistry.registerCount, 0,
            "依赖校验须先于暂存登记"
        )
    }

    func testSelfLoopDependencyRejectedAndStateUnchanged() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifest = try t32Manifest(
            pluginID: "com.example.self",
            requires: [("com.example.contract.self", ">=1.0.0 <2.0.0", false)],
            provides: [("com.example.contract.self", "1.0.0", "com.example.self.echo")]
        )
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "self-v1")]
        )
        let before = try snapshot(harness)

        await assertAsyncPluginError(kind: .invalidState, messageContains: "循环依赖") {
            _ = try await harness.transaction.install(
                candidateManifest: manifest,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture
            )
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 0)
    }

    func testDependencySatisfiedByEnabledProviderInstalls() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        // 先安装并首次激活 Provider（无声明能力，空授权集精确匹配）。
        let providerManifest = try t32Manifest(
            pluginID: "com.example.provider",
            provides: [("com.example.contract.echo", "1.2.0", "com.example.provider.echo")]
        )
        let providerPackage = try makePackage(
            harness: harness, manifest: providerManifest,
            files: [("resources/readme.txt", "provider-v1")]
        )
        _ = try await harness.transaction.install(
            candidateManifest: providerManifest,
            integrityManifest: providerPackage.integrityManifest,
            fileSystem: providerPackage.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )
        let activatedProvider = try await harness.transaction.activateFirstTime(
            pluginID: providerManifest.id, grantedCapabilities: []
        )
        XCTAssertTrue(activatedProvider.enabledIntent)

        // 消费方必需依赖由已启用 Provider 满足，安装成功。
        let consumerManifest = try t32Manifest(
            pluginID: "com.example.consumer",
            requires: [("com.example.contract.echo", ">=1.0.0 <2.0.0", false)]
        )
        let consumerPackage = try makePackage(
            harness: harness, manifest: consumerManifest,
            files: [("resources/readme.txt", "consumer-v1")]
        )
        let outcome = try await harness.transaction.install(
            candidateManifest: consumerManifest,
            integrityManifest: consumerPackage.integrityManifest,
            fileSystem: consumerPackage.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )

        XCTAssertEqual(outcome.record.pluginID, consumerManifest.id)
        XCTAssertEqual(outcome.dependencyPlan.startupOrder.first, providerManifest.id)
        XCTAssertEqual(
            harness.catalog.manifest(for: consumerManifest.id), consumerManifest
        )
        XCTAssertEqual(try harness.store.allRecords().count, 2)
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)
    }

    // MARK: 失败回滚：目录冲突

    func testCatalogConflictRejectedAndStateUnchanged() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let existing = try t32Manifest(
            pluginID: "com.example.alpha",
            commandID: "com.example.alpha.run"
        )
        try harness.catalog.register(existing)
        let before = try snapshot(harness)
        XCTAssertEqual(before.manifests, [existing])
        XCTAssertTrue(before.records.isEmpty)

        // 候选与既有插件命令 ID 冲突：候选目录构造即拒绝。
        let candidate = try t32Manifest(
            pluginID: "com.example.beta",
            commandID: "com.example.alpha.run"
        )
        let package = try makePackage(
            harness: harness, manifest: candidate,
            files: [("resources/readme.txt", "beta-v1")]
        )

        await assertAsyncPluginError(kind: .invalidState) {
            _ = try await harness.transaction.install(
                candidateManifest: candidate,
                integrityManifest: package.integrityManifest,
                fileSystem: package.backend,
                mode: .development,
                hostArchitecture: hostArchitecture
            )
        }

        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 0)
    }

    // MARK: 升级事务

    func testUpgradeSuccessSwitchesActiveVersionSingleRecord() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifestV1 = try t32Manifest(
            pluginID: "com.example.alpha", version: "1.0.0",
            capabilities: ["clipboard.read"]
        )
        let packageV1 = try makePackage(
            harness: harness, manifest: manifestV1,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        _ = try await harness.transaction.install(
            candidateManifest: manifestV1,
            integrityManifest: packageV1.integrityManifest,
            fileSystem: packageV1.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )
        _ = try await harness.transaction.activateFirstTime(
            pluginID: manifestV1.id,
            grantedCapabilities: try capabilitySet(["clipboard.read"])
        )

        // 升级：活动版本切换、单条记录、意图恒 false、授权快照保留旧值。
        let manifestV2 = try t32Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read", "clipboard.write"]
        )
        let packageV2 = try makePackage(
            harness: harness, manifest: manifestV2,
            files: [("resources/readme.txt", "alpha-v2")]
        )
        let outcome = try await harness.transaction.install(
            candidateManifest: manifestV2,
            integrityManifest: packageV2.integrityManifest,
            fileSystem: packageV2.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )

        XCTAssertEqual(outcome.record.activeVersion.description, "2.0.0")
        XCTAssertFalse(outcome.record.enabledIntent, "安装阶段启用意图恒为 false")
        XCTAssertEqual(
            outcome.record.grantedCapabilities,
            try capabilitySet(["clipboard.read"]),
            "授权快照保留既有记录值"
        )
        let records = try harness.store.allRecords()
        XCTAssertEqual(records.count, 1, "升级后仍为单条管理记录")
        XCTAssertEqual(records.first, outcome.record)
        XCTAssertEqual(harness.catalog.manifest(for: manifestV2.id), manifestV2)
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)

        // 新增能力须重新授权：仅旧授权集激活 v2 应被拒且记录不变。
        let beforeBadActivation = try snapshot(harness)
        await assertAsyncPluginError(kind: .permissionDenied) {
            _ = try await harness.transaction.activateFirstTime(
                pluginID: manifestV2.id,
                grantedCapabilities: try capabilitySet(["clipboard.read"])
            )
        }
        try assertSnapshotUnchanged(beforeBadActivation, harness)

        let reactivated = try await harness.transaction.activateFirstTime(
            pluginID: manifestV2.id,
            grantedCapabilities: try capabilitySet(["clipboard.read", "clipboard.write"])
        )
        XCTAssertTrue(reactivated.enabledIntent)
        XCTAssertEqual(
            reactivated.grantedCapabilities,
            try capabilitySet(["clipboard.read", "clipboard.write"])
        )
    }

    func testManagementWriteFailureOnUpgradeRestoresOldStateAndRetrySucceeds() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifestV1 = try t32Manifest(
            pluginID: "com.example.alpha", version: "1.0.0",
            capabilities: ["clipboard.read"]
        )
        let packageV1 = try makePackage(
            harness: harness, manifest: manifestV1,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        let installedV1 = try await harness.transaction.install(
            candidateManifest: manifestV1,
            integrityManifest: packageV1.integrityManifest,
            fileSystem: packageV1.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )
        let before = try snapshot(harness)

        let manifestV2 = try t32Manifest(
            pluginID: "com.example.alpha", version: "2.0.0",
            capabilities: ["clipboard.read"]
        )
        let packageV2 = try makePackage(
            harness: harness, manifest: manifestV2,
            files: [("resources/readme.txt", "alpha-v2")]
        )

        harness.managementBackend.setFailWrite(true)
        do {
            _ = try await harness.transaction.install(
                candidateManifest: manifestV2,
                integrityManifest: packageV2.integrityManifest,
                fileSystem: packageV2.backend,
                mode: .development,
                hostArchitecture: hostArchitecture
            )
            XCTFail("管理落盘失败时安装应被拒绝")
        } catch let error as T32BackendSentinel {
            XCTAssertEqual(error.marker, "write-sentinel", "后端错误应原样透传")
        } catch {
            XCTFail("应原样透传后端哨兵错误，实际：\(error)")
        }

        // 旧活动版本、旧目录清单、落盘字节与事务前完全一致，暂存无残留。
        try assertSnapshotUnchanged(before, harness)
        XCTAssertEqual(
            try harness.store.record(for: manifestV1.id), installedV1.record,
            "旧活动版本记录不变"
        )
        XCTAssertEqual(harness.catalog.manifest(for: manifestV1.id), manifestV1)

        harness.managementBackend.setFailWrite(false)
        let retried = try await harness.transaction.install(
            candidateManifest: manifestV2,
            integrityManifest: packageV2.integrityManifest,
            fileSystem: packageV2.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )
        XCTAssertEqual(retried.record.activeVersion, manifestV2.version)
        XCTAssertEqual(harness.catalog.manifest(for: manifestV2.id), manifestV2)
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)
    }

    // MARK: 首次激活门禁

    func testFirstActivationGatesMissingAndExtraCapabilities() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let manifest = try t32Manifest(
            pluginID: "com.example.alpha",
            capabilities: ["clipboard.read", "clipboard.write"]
        )
        let package = try makePackage(
            harness: harness, manifest: manifest,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        _ = try await harness.transaction.install(
            candidateManifest: manifest,
            integrityManifest: package.integrityManifest,
            fileSystem: package.backend,
            mode: .development,
            hostArchitecture: hostArchitecture
        )

        // 预置带标记的配置元数据：激活失败错误绝不回显该内容。
        let markerMetadata: JSONValue = .object([
            "label": .string("cfg-marker-alpha-7391")
        ])
        let installed = try XCTUnwrap(try harness.store.record(for: manifest.id))
        _ = try harness.store.upsert(try ManagedPluginRecord(
            pluginID: manifest.id,
            activeVersion: installed.activeVersion,
            enabledIntent: installed.enabledIntent,
            grantedCapabilities: installed.grantedCapabilities,
            configurationMetadata: markerMetadata,
            updatedAtMilliseconds: installed.updatedAtMilliseconds
        ))
        let before = try snapshot(harness)

        // 缺一项声明能力：拒绝且意图不变。
        let missingError = await capturePluginError {
            _ = try await harness.transaction.activateFirstTime(
                pluginID: manifest.id,
                grantedCapabilities: try capabilitySet(["clipboard.read"])
            )
        }
        XCTAssertEqual(missingError.kind, .permissionDenied)
        XCTAssertFalse(
            missingError.message.contains("cfg-marker-alpha-7391"),
            "错误绝不回显配置内容：\(missingError.message)"
        )
        XCTAssertFalse(
            "\(missingError.details ?? .null)".contains("cfg-marker-alpha-7391"),
            "错误细节绝不回显配置内容"
        )
        try assertSnapshotUnchanged(before, harness)
        XCTAssertFalse(
            try XCTUnwrap(try harness.store.record(for: manifest.id)).enabledIntent,
            "缺授权拒绝后启用意图须不变"
        )

        // 额外未声明能力（防放大）：拒绝且意图不变。
        let extraError = await capturePluginError {
            _ = try await harness.transaction.activateFirstTime(
                pluginID: manifest.id,
                grantedCapabilities: try capabilitySet([
                    "clipboard.read", "clipboard.write", "screen.capture"
                ])
            )
        }
        XCTAssertEqual(extraError.kind, .permissionDenied)
        XCTAssertFalse(extraError.message.contains("cfg-marker-alpha-7391"))
        try assertSnapshotUnchanged(before, harness)
        XCTAssertFalse(
            try XCTUnwrap(try harness.store.record(for: manifest.id)).enabledIntent
        )

        // 全覆盖精确匹配：激活成功，配置元数据保留，授权快照落盘。
        let activated = try await harness.transaction.activateFirstTime(
            pluginID: manifest.id,
            grantedCapabilities: try capabilitySet(["clipboard.read", "clipboard.write"])
        )
        XCTAssertTrue(activated.enabledIntent)
        XCTAssertEqual(activated.configurationMetadata, markerMetadata)
        XCTAssertEqual(
            activated.grantedCapabilities,
            try capabilitySet(["clipboard.read", "clipboard.write"])
        )
        XCTAssertEqual(try harness.store.record(for: manifest.id), activated)
    }

    func testFirstActivationWithoutRecordRejected() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        await assertAsyncPluginError(kind: .invalidState, messageContains: "管理记录不存在") {
            _ = try await harness.transaction.activateFirstTime(
                pluginID: try PluginID("com.example.ghost"),
                grantedCapabilities: []
            )
        }
        XCTAssertTrue(try harness.store.allRecords().isEmpty, "拒绝不得凭空建记录")
        XCTAssertTrue(harness.catalog.isEmpty)
    }

    // MARK: 并发双安装（TaskBarrier 编排）

    func testConcurrentDualInstallSerializesToConsistentSingleActiveVersion() async throws {
        let harness = T32Harness()
        defer {
            harness.cleanup()
            assertNoLeaks(harness.counter)
        }
        let barrier = TaskBarrier(name: "t32-concurrent-install")
        harness.trustPolicy.barrier = barrier

        let manifestV1 = try t32Manifest(
            pluginID: "com.example.alpha", version: "1.0.0"
        )
        let manifestV2 = try t32Manifest(
            pluginID: "com.example.alpha", version: "1.1.0"
        )
        let packageV1 = try makePackage(
            harness: harness, manifest: manifestV1,
            files: [("resources/readme.txt", "alpha-v1")]
        )
        let packageV2 = try makePackage(
            harness: harness, manifest: manifestV2,
            files: [("resources/readme.txt", "alpha-v2")]
        )
        let transaction = harness.transaction
        let secondCompleted = T32CompletionFlag()

        // 首安装进入信任裁决并挂起（持有插件锁）。
        let backendBox = SendableBox(value: packageV1.backend)
        let transactionBox = SendableBox(value: transaction)
        let manifestV1Box = SendableBox(value: manifestV1)
        let firstIntegrity = packageV1.integrityManifest
        let hostArch = hostArchitecture
        let firstTask = Task {
            try await transactionBox.value.install(
                candidateManifest: manifestV1Box.value,
                integrityManifest: firstIntegrity,
                fileSystem: backendBox.value,
                mode: .development,
                hostArchitecture: hostArch
            )
        }
        try await barrier.waitForArrivals(1, at: "trust")

        // 第二安装启动后应被插件锁挡住，直到首安装收敛。
        let manifestV2Box = SendableBox(value: manifestV2)
        let secondBackendBox = SendableBox(value: packageV2.backend)
        let secondIntegrity = packageV2.integrityManifest
        let secondTask = Task {
            barrier.arrive(at: "second-started")
            let outcome = try await transactionBox.value.install(
                candidateManifest: manifestV2Box.value,
                integrityManifest: secondIntegrity,
                fileSystem: secondBackendBox.value,
                mode: .development,
                hostArchitecture: hostArch
            )
            secondCompleted.markCompleted()
            return outcome
        }
        try await barrier.waitForArrivals(1, at: "second-started")

        XCTAssertFalse(
            secondCompleted.isCompleted,
            "首安装持锁暂停时第二安装绝不能越锁完成"
        )
        XCTAssertTrue(
            harness.stagingRegistry.stagedPackages().isEmpty,
            "暂停期（信任步）暂存尚未登记、亦无残留"
        )

        barrier.release(phase: "trust")
        let firstOutcome = try await firstTask.value
        let secondOutcome = try await secondTask.value
        XCTAssertEqual(firstOutcome.record.activeVersion, manifestV1.version)
        XCTAssertEqual(secondOutcome.record.activeVersion, manifestV2.version)

        // 串行收敛：锁后执行者（v2）为最终活动版本，记录与目录一致。
        let finalRecord = try XCTUnwrap(try harness.store.record(for: manifestV1.id))
        let finalManifest = try XCTUnwrap(harness.catalog.manifest(for: manifestV1.id))
        XCTAssertEqual(finalRecord.activeVersion, finalManifest.version)
        XCTAssertEqual(finalRecord.activeVersion, manifestV2.version)
        XCTAssertEqual(try harness.store.allRecords().count, 1, "不得产生两条活动记录")
        XCTAssertEqual(harness.catalog.count, 1, "目录中不得有两个活动清单")
        XCTAssertTrue(harness.stagingRegistry.stagedPackages().isEmpty)
        XCTAssertEqual(harness.stagingRegistry.registerCount, 2)
        XCTAssertEqual(harness.stagingRegistry.removeCount, 2)
    }
}
