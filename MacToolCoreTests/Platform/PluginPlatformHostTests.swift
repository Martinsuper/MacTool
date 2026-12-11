//
// PluginPlatformHostTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T39 宿主组装核心单元测试（docs/plugin-implementation-tasks.md T39）：
// - 临时包目录（TemporaryPluginStorage）+ 内存管理后端 + 假激活器/
//   假验证器/内存诊断汇组装 PluginPlatformHost；
// - 空宿主 bootstrap 成功零激活；多插件按依赖计划次序激活（验证器/
//   激活器调用记录）；
// - 单包完整性失败隔离；依赖未满足的消费方跳过、提供者不受影响；
//   提供者激活失败时消费方按依赖口径跳过；
// - 管理数据损坏降级：bootstrap 不抛、诊断存在、零激活；
// - 停用意图不激活；未签名开发报告记录标记诊断；
// - 关闭逆序、重复关闭幂等、关闭超时（虚拟时钟推进）必返回且未
//   停完者有诊断、关闭后激活被拒；
// - 严禁真实 Task.sleep：全部等待由 VirtualClock advance 驱动；
// 每用例以 ResourceCounter 断言结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身

/// T07 VirtualClock 到 OperationClock 的适配器（读数为虚拟毫秒，
/// 期限注册为虚拟定时器，advance 驱动触发）。
private struct T39OperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T39DeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

/// 虚拟定时器句柄包装（OperationDeadlineHandle）。
private final class T39DeadlineHandle: OperationDeadlineHandle, @unchecked Sendable {
    private let timer: VirtualTimerHandle

    init(timer: VirtualTimerHandle) {
        self.timer = timer
    }

    func cancel() {
        timer.cancel()
    }
}

/// 虚拟时钟的 PluginPlatformClock 适配器：睡眠经 armSleep 注册，
/// 由测试 advance 推进（绝不使用真实等待）。
private struct T39VirtualPlatformClock: PluginPlatformClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func sleep(untilMilliseconds deadline: Int64) async {
        await clock.armSleep(untilMilliseconds: deadline).wait()
    }
}

/// 假激活器：记录激活/停用次序；可注入激活失败与挂起停用；以
/// ResourceCounter 记账（激活登记 .task，停用完成核销）。
private final class T39FakeActivator: PluginPlatformActivator, @unchecked Sendable {
    private let counter: ResourceCounter
    private let failingActivationIDs: Set<String>
    private let hangingDeactivationIDs: Set<String>

    private let lock = NSLock()
    private var activatedStorage: [String] = []
    private var deactivatedStorage: [String] = []
    private var hangContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var deactivationEnteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var cleanedStorage: Set<String> = []
    private var cleanupWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    init(
        counter: ResourceCounter,
        failingActivationIDs: Set<String> = [],
        hangingDeactivationIDs: Set<String> = []
    ) {
        self.counter = counter
        self.failingActivationIDs = failingActivationIDs
        self.hangingDeactivationIDs = hangingDeactivationIDs
    }

    /// 激活次序（插件 ID 原始字符串）。
    var activatedOrder: [String] {
        lock.lock()
        defer { lock.unlock() }
        return activatedStorage
    }

    /// 停用次序（插件 ID 原始字符串）。
    var deactivatedOrder: [String] {
        lock.lock()
        defer { lock.unlock() }
        return deactivatedStorage
    }

    /// 假激活：失败集合中的插件抛结构化错误；成功登记 .task 计数。
    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        let lockGuard5 = LockGuardBox(lock)
        activatedStorage.append(pluginID.rawValue)
        guard !failingActivationIDs.contains(pluginID.rawValue) else {
            throw PluginError.businessFailure("假激活失败")
        }
        counter.acquire(.task, identifier: pluginID.rawValue)
    }

    /// 假停用：挂起集合中的插件挂起（只能被宿主竞速取消唤醒，模
    /// 拟无限期不返回的停用）；完成核销 .task 计数并标记已清理。
    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        let identifier = pluginID.rawValue
        let enteredWaiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            deactivatedStorage.append(identifier)
            return deactivationEnteredWaiters.removeValue(forKey: identifier)
        }
        enteredWaiter?.resume()

        if hangingDeactivationIDs.contains(identifier) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    // 取消先于登记到达时 onCancel 已空转（无续延可唤醒），
                    // 必须在登记处复查取消状态并立即恢复，否则永久挂起。
                    if Task.isCancelled {
                        lock.unlock()
                        cont.resume()
                        return
                    }
                    hangContinuations[identifier] = cont
                    lock.unlock()
                }
            } onCancel: {
                self.resumeHang(identifier)
            }
        }
        counter.release(.task, identifier: identifier)
        markCleaned(identifier)
        if Task.isCancelled {
            throw PluginError.cancelled("假停用已取消")
        }
    }

    /// 确定性等待：指定插件的停用已进入（deactivate 已被调用登记）。
    /// 防止测试在期限竞速开始前推进时钟、使宿主跳过该插件停用。
    func waitUntilDeactivationEntered(_ identifier: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let lockGuard4 = LockGuardBox(lock)
            if deactivatedStorage.contains(identifier) {
                cont.resume()
                return
            }
            deactivationEnteredWaiters[identifier] = cont
        }
    }

    /// 确定性等待：指定插件的停用清理完成（计数已核销之后）。
    func waitUntilCleaned(_ identifier: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let lockGuard3 = LockGuardBox(lock)
            if cleanedStorage.contains(identifier) {
                cont.resume()
                return
            }
            cleanupWaiters[identifier] = cont
        }
    }

    private func resumeHang(_ identifier: String) {
        let lockGuard2 = LockGuardBox(lock)
        let cont = hangContinuations.removeValue(forKey: identifier)
        cont?.resume()
    }

    private func markCleaned(_ identifier: String) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            cleanedStorage.insert(identifier)
            return cleanupWaiters.removeValue(forKey: identifier)
        }
        waiter?.resume()
    }
}

/// 假完整性验证器：记录核验次序；失败集合抛结构化错误；未签名
/// 集合返回开发未签名报告（其余返回已验签报告）。
private final class T39FakeVerifier: PluginPackageVerifying, @unchecked Sendable {
    private let failingIDs: Set<String>
    private let unsignedIDs: Set<String>
    private let lock = NSLock()
    private var verifiedStorage: [String] = []

    init(failingIDs: Set<String> = [], unsignedIDs: Set<String> = []) {
        self.failingIDs = failingIDs
        self.unsignedIDs = unsignedIDs
    }

    /// 核验次序（插件 ID 原始字符串）。
    var verifiedOrder: [String] {
        lock.lock()
        defer { lock.unlock() }
        return verifiedStorage
    }

    func verifyPackage(
        packageDirectory: URL,
        manifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport {
        lock.withLock {
        verifiedStorage.append(manifest.id.rawValue)
        }
        guard !failingIDs.contains(manifest.id.rawValue) else {
            throw PluginError.permissionDenied(
                "假完整性核验失败",
                details: .object([
                    "reason": .string("signatureVerificationFailed")
                ])
            )
        }
        return PackageVerificationReport(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            fileCount: 2,
            totalByteCount: 0,
            mode: mode,
            signatureStatus: unsignedIDs.contains(manifest.id.rawValue)
                ? .unsignedDevelopment
                : .verified(algorithm: "t39-fake"),
            hostArchitecture: "macos-arm64",
            declaredArchitectures: ["macos-arm64"]
        )
    }
}

/// 内存诊断汇：记录全部组装诊断事件供断言。
private final class T39RecordingDiagnostics: PluginPlatformDiagnosticsSink,
    @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [PluginPlatformDiagnosticEvent] = []

    /// 已记录事件（按记录次序）。
    var events: [PluginPlatformDiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    func record(_ event: PluginPlatformDiagnosticEvent) {
        let lockGuard1 = LockGuardBox(lock)
        recordedEvents.append(event)
    }

    /// 是否存在指定阶段（与插件原始 ID 可选匹配）的诊断事件。
    func contains(
        stage: PluginPlatformDiagnosticStage, pluginID: String? = nil
    ) -> Bool {
        events.contains { event in
            event.stage == stage
                && (pluginID == nil || event.pluginID?.rawValue == pluginID)
        }
    }
}

// MARK: - 夹具构造

/// 单个测试包的声明（清单 provides/requires 与落盘目录）。
private struct T39PackageSpec {
    let id: String
    let version: String
    var provides: [(contract: String, contractVersion: String, providerID: String)]
    var requires: [(contract: String, versionRange: String, optional: Bool)]

    init(
        id: String,
        version: String = "1.0.0",
        provides: [(contract: String, contractVersion: String, providerID: String)] = [],
        requires: [(contract: String, versionRange: String, optional: Bool)] = []
    ) {
        self.id = id
        self.version = version
        self.provides = provides
        self.requires = requires
    }
}

/// 组装夹具：宿主与其全部替身、存储、时钟与计数器。
private struct T39HostFixture {
    let host: PluginPlatformHost
    let activator: T39FakeActivator
    let verifier: T39FakeVerifier
    let diagnostics: T39RecordingDiagnostics
    let storage: TemporaryPluginStorage
    let clock: VirtualClock
    let counter: ResourceCounter
}

// MARK: - 测试

final class PluginPlatformHostTests: XCTestCase {
    // MARK: 夹具辅助

    /// 平台子目录相对前缀（临时存储根下）。
    private let platformPrefix = "platform"

    private func makeRecord(
        id: String, version: String = "1.0.0", enabled: Bool = true
    ) throws -> ManagedPluginRecord {
        try ManagedPluginRecord(
            pluginID: try PluginID(id),
            activeVersion: try SemanticVersion(parsing: version),
            enabledIntent: enabled,
            grantedCapabilities: [],
            configurationMetadata: .object([:]),
            updatedAtMilliseconds: 0
        )
    }

    /// 由声明构造清单 JSONValue（键集与口径对齐 T04 正例夹具）。
    private func manifestJSONValue(for spec: T39PackageSpec) -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(spec.id),
            "name": .string("宿主测试插件"),
            "version": .string(spec.version),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("HostTestModule"),
                "entrySymbol": .string("mactool_host_test_entry")
            ]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([]),
            "requires": .array(spec.requires.map { requirement in
                .object([
                    "contract": .string(requirement.contract),
                    "versionRange": .string(requirement.versionRange),
                    "optional": .bool(requirement.optional)
                ])
            }),
            "provides": .array(spec.provides.map { providing in
                .object([
                    "contract": .string(providing.contract),
                    "contractVersion": .string(providing.contractVersion),
                    "providerID": .string(providing.providerID),
                    "capabilities": .array([])
                ])
            }),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string("\(spec.id).cmd"),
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
    private func integrityJSONValue(manifestText: String, pluginID: String, version: String) -> JSONValue {
        .object([
            "pluginID": .string(pluginID),
            "packageVersion": .string(version),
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
    private func writePackage(
        _ storage: TemporaryPluginStorage, spec: T39PackageSpec
    ) throws {
        let manifestValue = manifestJSONValue(for: spec)
        let issues = ManifestValidator.validateManifest(json: manifestValue)
        XCTAssertTrue(
            issues.isEmpty,
            "夹具清单应通过冻结校验（问题数 \(issues.count)）：\(spec.id)"
        )
        let manifestText = StrictJSON.encodeString(manifestValue)
        let directory = "\(platformPrefix)/packages/\(spec.id)/\(spec.version)"
        try storage.write(
            Data(manifestText.utf8), to: "\(directory)/manifest.json"
        )
        let integrityText = StrictJSON.encodeString(
            integrityJSONValue(
                manifestText: manifestText,
                pluginID: spec.id,
                version: spec.version
            )
        )
        try storage.write(
            Data(integrityText.utf8), to: "\(directory)/integrity.json"
        )
    }

    /// 组装宿主夹具（内存管理后端 + 假激活器/验证器 + 虚拟时钟）。
    private func makeFixture(
        packages: [T39PackageSpec] = [],
        records: [ManagedPluginRecord] = [],
        corruptedManagementData: Bool = false,
        activatorFailures: Set<String> = [],
        activatorHangs: Set<String> = [],
        verifierFailures: Set<String> = [],
        verifierUnsigned: Set<String> = []
    ) throws -> T39HostFixture {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        let clock = VirtualClock()
        for spec in packages {
            try writePackage(storage, spec: spec)
        }
        let backend: InMemoryPluginManagementBackend = corruptedManagementData
            ? InMemoryPluginManagementBackend(
                initialData: Data("损坏的管理数据".utf8)
            )
            : InMemoryPluginManagementBackend()
        let store = PluginManagementStore(
            backend: backend,
            clock: T39OperationClock(clock: clock)
        )
        if !corruptedManagementData {
            _ = try store.save(records: records)
        }
        let catalog = PluginCatalog()
        let resolver = DependencyResolver(catalog: catalog)
        let activator = T39FakeActivator(
            counter: counter,
            failingActivationIDs: activatorFailures,
            hangingDeactivationIDs: activatorHangs
        )
        let verifier = T39FakeVerifier(
            failingIDs: verifierFailures,
            unsignedIDs: verifierUnsigned
        )
        let diagnostics = T39RecordingDiagnostics()
        let host = PluginPlatformHost(
            platformDirectory: storage.rootDirectoryURL
                .appendingPathComponent(platformPrefix, isDirectory: true),
            catalog: catalog,
            managementStore: store,
            dependencyResolver: resolver,
            packageVerifier: verifier,
            verificationMode: .development,
            activator: activator,
            diagnostics: diagnostics,
            clock: T39VirtualPlatformClock(clock: clock)
        )
        return T39HostFixture(
            host: host,
            activator: activator,
            verifier: verifier,
            diagnostics: diagnostics,
            storage: storage,
            clock: clock,
            counter: counter
        )
    }

    /// 结尾清理：临时存储核销并断言资源计数归零。
    private func finish(_ fixture: T39HostFixture) {
        fixture.storage.cleanup()
        assertNoLeaks(fixture.counter)
    }

    // MARK: - bootstrap

    /// 空宿主：无任何管理记录时 bootstrap 空完成、零激活。
    func testBootstrap_emptyHost_completesWithZeroActivations() async throws {
        let fixture = try makeFixture()
        let report = await fixture.host.bootstrap()

        XCTAssertEqual(report.activatedPluginIDs, [])
        XCTAssertEqual(report.skippedPlugins, [])
        XCTAssertFalse(report.managementDataCorrupted)
        XCTAssertFalse(report.isHostShutdown)
        XCTAssertEqual(fixture.activator.activatedOrder, [])
        XCTAssertEqual(fixture.verifier.verifiedOrder, [])
        XCTAssertTrue(fixture.diagnostics.contains(stage: .bootstrapStarted))
        finish(fixture)
    }

    /// 多插件按依赖计划次序激活：提供者（zeta）先于消费方（alpha），
    /// 验证器按记录次序（插件 ID 排序）被调用。
    func testBootstrap_activatesInDependencyOrder() async throws {
        let providerID = "com.example.zeta"
        let consumerID = "com.example.alpha"
        let contract = "com.example.contract.shared"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: providerID, provides: [
                    (contract: contract, contractVersion: "1.0.0",
                     providerID: "com.example.zeta.provider")
                ]),
                T39PackageSpec(id: consumerID, requires: [
                    (contract: contract, versionRange: ">=1.0.0 <2.0.0",
                     optional: false)
                ])
            ],
            records: [
                try makeRecord(id: providerID),
                try makeRecord(id: consumerID)
            ]
        )

        let report = await fixture.host.bootstrap()

        XCTAssertEqual(
            report.activatedPluginIDs.map(\.rawValue),
            [providerID, consumerID],
            "被依赖者应先激活"
        )
        XCTAssertEqual(fixture.activator.activatedOrder, [providerID, consumerID])
        XCTAssertEqual(
            fixture.verifier.verifiedOrder,
            [consumerID, providerID],
            "验证应按管理记录排序逐个执行"
        )
        XCTAssertEqual(report.skippedPlugins, [])

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture)
    }

    /// 单包完整性失败隔离：失败者被跳过并记录，其余插件正常激活。
    func testBootstrap_integrityFailureIsolated() async throws {
        let badID = "com.example.alpha"
        let goodID = "com.example.beta"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: badID),
                T39PackageSpec(id: goodID)
            ],
            records: [
                try makeRecord(id: badID),
                try makeRecord(id: goodID)
            ],
            verifierFailures: [badID]
        )

        let report = await fixture.host.bootstrap()

        XCTAssertEqual(report.activatedPluginIDs.map(\.rawValue), [goodID])
        XCTAssertEqual(
            report.skipCategory(for: try PluginID(badID)),
            .integrityVerificationFailed
        )
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .integrityVerificationFailed, pluginID: badID
        ))
        XCTAssertEqual(fixture.activator.activatedOrder, [goodID])

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture)
    }

    /// 依赖未满足：消费方被跳过并记录，其依赖无关的提供者/独立
    /// 插件激活不受影响。
    func testBootstrap_dependencyUnavailableSkipsConsumerOnly() async throws {
        let consumerID = "com.example.alpha"
        let soloID = "com.example.beta"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: consumerID, requires: [
                    (contract: "com.example.contract.missing",
                     versionRange: ">=1.0.0 <2.0.0", optional: false)
                ]),
                T39PackageSpec(id: soloID)
            ],
            records: [
                try makeRecord(id: consumerID),
                try makeRecord(id: soloID)
            ]
        )

        let report = await fixture.host.bootstrap()

        XCTAssertEqual(report.activatedPluginIDs.map(\.rawValue), [soloID])
        XCTAssertEqual(
            report.skipCategory(for: try PluginID(consumerID)),
            .dependencyUnavailable
        )
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .dependencyPlanFailed, pluginID: consumerID
        ))

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture)
    }

    /// 提供者激活失败：消费方按依赖口径跳过，无关插件继续激活。
    func testBootstrap_activationFailureSkipsDependents() async throws {
        let providerID = "com.example.zeta"
        let consumerID = "com.example.alpha"
        let soloID = "com.example.mid"
        let contract = "com.example.contract.shared"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: providerID, provides: [
                    (contract: contract, contractVersion: "1.0.0",
                     providerID: "com.example.zeta.provider")
                ]),
                T39PackageSpec(id: consumerID, requires: [
                    (contract: contract, versionRange: ">=1.0.0 <2.0.0",
                     optional: false)
                ]),
                T39PackageSpec(id: soloID)
            ],
            records: [
                try makeRecord(id: providerID),
                try makeRecord(id: consumerID),
                try makeRecord(id: soloID)
            ],
            activatorFailures: [providerID]
        )

        let report = await fixture.host.bootstrap()

        XCTAssertEqual(report.activatedPluginIDs.map(\.rawValue), [soloID])
        XCTAssertEqual(
            report.skipCategory(for: try PluginID(providerID)),
            .activationFailed
        )
        XCTAssertEqual(
            report.skipCategory(for: try PluginID(consumerID)),
            .dependencyActivationFailed
        )
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .activationFailed, pluginID: providerID
        ))

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture)
    }

    /// 管理数据损坏降级：bootstrap 不抛、诊断记录存在、零激活。
    func testBootstrap_corruptedManagementDataDegradesWithoutThrowing() async throws {
        let fixture = try makeFixture(corruptedManagementData: true)

        let report = await fixture.host.bootstrap()

        XCTAssertTrue(report.managementDataCorrupted)
        XCTAssertNotNil(report.corruptionCategory)
        XCTAssertEqual(report.activatedPluginIDs, [])
        XCTAssertEqual(fixture.activator.activatedOrder, [])
        XCTAssertEqual(fixture.verifier.verifiedOrder, [])
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .managementDataCorrupted
        ))
        finish(fixture)
    }

    /// 停用意图插件不激活：不核验、不激活，汇总记停用意图类别。
    func testBootstrap_disabledIntentNotActivated() async throws {
        let disabledID = "com.example.alpha"
        let enabledID = "com.example.beta"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: disabledID),
                T39PackageSpec(id: enabledID)
            ],
            records: [
                try makeRecord(id: disabledID, enabled: false),
                try makeRecord(id: enabledID, enabled: true)
            ]
        )

        let report = await fixture.host.bootstrap()

        XCTAssertEqual(report.activatedPluginIDs.map(\.rawValue), [enabledID])
        XCTAssertEqual(
            report.skipCategory(for: try PluginID(disabledID)),
            .disabledByUserIntent
        )
        XCTAssertEqual(fixture.verifier.verifiedOrder, [disabledID, enabledID])
        XCTAssertEqual(fixture.activator.activatedOrder, [enabledID])

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture)
    }

    /// 开发未签名报告：插件仍激活，但记录明确标记诊断（不冒充验签）。
    func testBootstrap_unsignedDevelopmentReportRecordsDiagnostic() async throws {
        let pluginID = "com.example.alpha"
        let fixture = try makeFixture(
            packages: [T39PackageSpec(id: pluginID)],
            records: [try makeRecord(id: pluginID)],
            verifierUnsigned: [pluginID]
        )

        let report = await fixture.host.bootstrap()

        XCTAssertEqual(report.activatedPluginIDs.map(\.rawValue), [pluginID])
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .integrityVerifiedUnsigned, pluginID: pluginID
        ))

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture)
    }

    // MARK: - shutdown

    /// 关闭逆序停用与重复关闭幂等：第二次关闭不重复调用停用。
    func testShutdown_reverseOrderAndIdempotent() async throws {
        let alphaID = "com.example.alpha"
        let betaID = "com.example.beta"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: alphaID),
                T39PackageSpec(id: betaID)
            ],
            records: [
                try makeRecord(id: alphaID),
                try makeRecord(id: betaID)
            ]
        )
        _ = await fixture.host.bootstrap()

        let report = await fixture.host.shutdown(deadlineMilliseconds: 1_000)

        XCTAssertEqual(fixture.activator.deactivatedOrder, [betaID, alphaID])
        XCTAssertEqual(
            report.deactivatedPluginIDs.map(\.rawValue),
            [betaID, alphaID]
        )
        XCTAssertEqual(report.failedPluginIDs, [])
        XCTAssertEqual(report.abandonedPluginIDs, [])
        XCTAssertFalse(report.timedOut)
        XCTAssertFalse(report.alreadyShutdown)

        let repeated = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        XCTAssertTrue(repeated.alreadyShutdown)
        XCTAssertEqual(repeated.deactivatedPluginIDs, report.deactivatedPluginIDs)
        XCTAssertEqual(
            fixture.activator.deactivatedOrder,
            [betaID, alphaID],
            "重复关闭不得重复停用"
        )
        finish(fixture)
    }

    /// 关闭超时：挂起插件在期限内未停完被强行放弃并记录诊断，
    /// shutdown 必在期限内返回（虚拟时钟推进驱动）。
    func testShutdown_timeoutAbandonsHangingPluginAndReturns() async throws {
        let alphaID = "com.example.alpha"
        let betaID = "com.example.beta"
        let fixture = try makeFixture(
            packages: [
                T39PackageSpec(id: alphaID),
                T39PackageSpec(id: betaID)
            ],
            records: [
                try makeRecord(id: alphaID),
                try makeRecord(id: betaID)
            ],
            activatorHangs: [alphaID]
        )
        _ = await fixture.host.bootstrap()

        // 停用次序为逆序 [beta, alpha]：beta 先正常停用（竞态胜出），
        // alpha 挂起；等待 alpha 竞速的期限睡眠登记后推进虚拟时钟
        // 越过 100ms 期限（远小于假停用挂起时长），竞速由期限胜出。
        let shutdownTask = Task {
            await fixture.host.shutdown(deadlineMilliseconds: 100)
        }
        await fixture.activator.waitUntilCleaned(betaID)
        await fixture.activator.waitUntilDeactivationEntered(alphaID)
        await fixture.clock.waitForArmedSleepers(1)
        fixture.clock.advance(byMilliseconds: 200)
        let report = await shutdownTask.value

        XCTAssertTrue(report.timedOut)
        XCTAssertEqual(report.deactivatedPluginIDs.map(\.rawValue), [betaID])
        XCTAssertEqual(report.abandonedPluginIDs.map(\.rawValue), [alphaID])
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .shutdownTimedOut, pluginID: alphaID
        ))

        // 挂起停用被竞速取消后完成清理，计数归零可确定性等待。
        await fixture.activator.waitUntilCleaned(alphaID)
        finish(fixture)
    }

    /// 关闭后不再激活：shutdown 后再次 bootstrap 不触发任何激活。
    func testBootstrap_afterShutdownActivatesNothing() async throws {
        let pluginID = "com.example.alpha"
        let fixture = try makeFixture(
            packages: [T39PackageSpec(id: pluginID)],
            records: [try makeRecord(id: pluginID)]
        )
        _ = await fixture.host.bootstrap()
        XCTAssertEqual(fixture.activator.activatedOrder, [pluginID])

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)

        let afterShutdown = await fixture.host.bootstrap()
        XCTAssertTrue(afterShutdown.isHostShutdown)
        XCTAssertEqual(afterShutdown.activatedPluginIDs, [])
        XCTAssertEqual(
            afterShutdown.skipCategory(for: try PluginID(pluginID)),
            .hostAlreadyShutdown
        )
        XCTAssertEqual(
            fixture.activator.activatedOrder,
            [pluginID],
            "关闭后不得再次激活"
        )
        finish(fixture)
    }
}
