//
// PluginPackageEndToEndAcceptanceTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T56 包与宿主端到端验收（docs/plugin-implementation-tasks.md T56；
// docs/plugin-architecture.md 第 10 节；docs/plugin-development.md
// 第 10、12 节）：在干净临时根（TemporaryPluginStorage 独立命名空间，
// 与生产命名空间完全隔离）完整走通并逐项断言可观测结果——
// - 打包：以文本整理示例包为源（清单 + 入口文件），经完整性清单构建
//   （目录枚举 + PackageFileEntry 摘要 + 假签名 + integrity.json，
//   与 MacToolPluginTool/PackageToolCore 的 package 等价面同口径：
//   本测试目标不直编 PackageTool 源码，故以核心 API 等价面调用，
//   见 MacToolPluginTool/PackageToolIntegrityJSON.swift 格式）产出包
//   目录，清单摘要与文件枚举一致；
// - 校验与篡改：完整性验证通过基线；篡改一字节、增删文件分别被拒，
//   且经安装事务在激活前拦截（目录/记录零落盘）；
// - 安装与激活：经 PluginInstallTransaction 落盘管理记录、依赖计划
//   解析、PluginPlatformHost.bootstrap 激活（原生形态经真实
//   PluginLifecycleManager + CommandRouter）与命令调用成功；外部
//   形态以打包内真实子进程二进制沿 T21 先例（共享 SPM 构建夹具 +
//   ExternalPluginLifecycleCoordinator + ExternalCommandRouter）
//   完成握手/执行/取消，不另造进程通道；
// - 更新：合法升级切换版本并保留意图/授权口径；健康检查失败整单
//   回滚、崩溃检查点（目录切换后）恢复收敛，旧版逐字节完整还原；
// - 卸载：保留模式后记录/目录/包无残留且保留数据可恢复复安装；
//   清除模式凭据/设置清除缝隙被调用且保留条目无残留；
// - 取消：长任务命令取消后结构化 .cancelled 终态、无残留操作与
//   登记（原生与外部子进程分别断言）；
// - 数据隔离：全部写入只落注入临时根内，控制存储（代表生产命名
//   空间）全程零写入对比断言。
// 纪律：严禁真实 Task.sleep（期限走 VirtualClock / TaskBarrier）；
// 子进程仅沿 T21 既有夹具先例（测试内自构建并回收）；每用例以
// ResourceCounter 断言结尾资源计数归零。//

import CoreTypes
import Darwin
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - T56 替身与适配器（T56 前缀，避免跨文件耦合）

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T56OperationClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T56DeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T56DeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 虚拟时钟的 PluginPlatformClock 适配器（睡眠经 armSleep 注册）。
private struct T56PlatformClockAdapter: PluginPlatformClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func sleep(untilMilliseconds deadline: Int64) async {
        await clock.armSleep(untilMilliseconds: deadline).wait()
    }
}

/// 确定性假签名（与 T30/T36 同口径，不冒充真实密码学）。
private enum T56FakeSigner {
    static let algorithm = "fake-ed25519"

    static func sign(_ signedBytes: Data) -> PackagePublisherSignature {
        PackagePublisherSignature(
            algorithm: algorithm,
            signature: Data(
                "valid-signature:\(ResourceObjectStore.sha256Hex(signedBytes))".utf8
            )
        )
    }
}

/// 假验签器：仅当签名等于确定性期望值时通过。
private struct T56FakeSignatureVerifier: PackageSignatureVerifier {
    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        let expected = T56FakeSigner.sign(signedBytes)
        if signature.algorithm == T56FakeSigner.algorithm,
            signature.signature == expected.signature {
            return .valid(algorithm: signature.algorithm)
        }
        return .invalid(algorithm: signature.algorithm, reason: "fake signature mismatch")
    }
}

/// 恒可信信任策略（验收注入面；生产策略不在本波次范围）。
private struct T56AlwaysTrustPolicy: PackageTrustPolicy {
    func evaluateTrust(
        for identity: PluginIdentity,
        verificationReport: PackageVerificationReport
    ) async -> PackageTrustVerdict {
        .trusted
    }
}

/// 排除 integrity.json 本体的后端装饰（与 T36 verify 等价面同口径：
/// integrity.json 不登记于自身清单，枚举视图须排除）。
private struct T56ExcludingIntegrityBackend: PackageFileSystemBackend {
    let base: DirectoryPackageFileSystemBackend

    func enumeratePackageEntries() throws -> [PackageEnumeratedEntry] {
        try base.enumeratePackageEntries()
            .filter { $0.relativePath != "integrity.json" }
    }

    func readPackageFileBytes(relativePath: String) throws -> Data {
        try base.readPackageFileBytes(relativePath: relativePath)
    }
}

/// 宿主完整性核验缝隙真实实现：目录后端（排除 integrity.json）+
/// T30 验证器，与生产组装同口径。
private struct T56HostPackageVerifier: PluginPackageVerifying {
    let hostArchitecture: String

    func verifyPackage(
        packageDirectory: URL,
        manifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport {
        let verifier = PackageIntegrityVerifier(
            fileSystem: T56ExcludingIntegrityBackend(
                base: DirectoryPackageFileSystemBackend(rootURL: packageDirectory)
            ),
            signatureVerifier: T56FakeSignatureVerifier(),
            hostArchitecture: hostArchitecture
        )
        return try verifier.verify(
            integrityManifest: integrityManifest, pluginManifest: manifest, mode: mode
        )
    }
}

/// 内存诊断汇：记录宿主组装诊断事件供断言。
private final class T56RecordingDiagnostics: PluginPlatformDiagnosticsSink,
    @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [PluginPlatformDiagnosticEvent] = []

    var events: [PluginPlatformDiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    func record(_ event: PluginPlatformDiagnosticEvent) {
        lock.lock()
        recordedEvents.append(event)
        lock.unlock()
    }

    func contains(stage: PluginPlatformDiagnosticStage, pluginID: String? = nil) -> Bool {
        events.contains { event in
            event.stage == stage
                && (pluginID == nil || event.pluginID?.rawValue == pluginID)
        }
    }
}

/// 操作协调器观察者：登记记 .task 资源，终态提交核销并记录快照。
private final class T56CountingOperationObserver:
    OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter

    private let lock = NSLock()
    private var committed: [OperationTerminalSnapshot] = []

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func committedSnapshots() -> [OperationTerminalSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return committed
    }

    func committedStatuses() -> [OperationTerminalStatus] {
        committedSnapshots().map(\.status)
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        lock.lock()
        committed.append(snapshot)
        lock.unlock()
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }
}

/// 作用域回收观察者：把令牌类别映射到 ResourceCounter 记账。
private final class T56ScopeObserver: ManagedScopeReclaimObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    private func category(for kind: ScopeTokenKind) -> TrackedResourceCategory {
        switch kind {
        case .listener: return .subscription
        case .hotkey: return .hotkey
        case .window: return .window
        case .lease: return .lease
        case .task: return .task
        }
    }

    func scopeDidTrackToken(_ token: ScopeTrackedToken) async {
        counter.acquire(category(for: token.kind), identifier: token.identifier)
    }

    func scopeDidReleaseToken(_ token: ScopeTrackedToken) async {
        counter.release(category(for: token.kind), identifier: token.identifier)
    }

    func scopeDidResidualToken(_ token: ScopeTrackedToken) async {
        // 残留：记账保持不释放（即视为泄漏事实）。
    }

    func scopeDidSpawnTask(identifier: String?) async {
        counter.acquire(.task, identifier: identifier ?? "task")
    }

    func scopeDidFinishTask(identifier: String?, timedOut: Bool) async {
        if !timedOut {
            counter.release(.task, identifier: identifier ?? "task")
        }
    }
}

/// 操作 ID 生成器（锁保护计数，任意域可调用）。
private final class T56OperationIDGenerator: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() throws -> OperationID {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try OperationID("op-\(count)")
    }
}

/// 本代次实例记录器（MainActor）：验证按需激活工厂创建次数。
@MainActor
private final class T56InstanceRecorder {
    private(set) var createdCount = 0
    private(set) var latestPlugin: TextToolsNativeExamplePlugin?

    func record(plugin: TextToolsNativeExamplePlugin) {
        createdCount += 1
        latestPlugin = plugin
    }
}

/// 原生宿主激活桥：enable + 真实生命周期激活；executeCommand 经
/// 真实 CommandRouter 执行罐头输入并记录输出（宿主命令入口缝隙）。
@MainActor
private final class T56NativeActivator: PluginPlatformActivator, @unchecked Sendable {
    private let manager: PluginLifecycleManager
    private let router: CommandRouter
    private let definition: CommandDefinition<
        TextToolsNormalizeInput, TextToolsNormalizeOutput
    >

    private(set) var executedTexts: [String] = []

    init(
        manager: PluginLifecycleManager,
        router: CommandRouter,
        definition: CommandDefinition<TextToolsNormalizeInput, TextToolsNormalizeOutput>
    ) {
        self.manager = manager
        self.router = router
        self.definition = definition
    }

    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        _ = try await manager.enable(pluginID: pluginID)
        _ = try await manager.activateIfNeeded(pluginID: pluginID)
    }

    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        _ = try await manager.deactivate(pluginID: pluginID, reason: reason)
    }

    func executeCommand(pluginID: PluginID, commandID: CommandID) async throws {
        let call = try await router.start(
            definition,
            input: TextToolsNormalizeInput(
                text: " hello \r\n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        let output = try await call.result()
        executedTexts.append(output.text)
    }
}

/// 健康检查替身：可配置健康/失败并计数。
private final class T56FakeHealthChecker:
    PluginUpdateHealthChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var healthyStorage = true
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
        lock.lock()
        callCountStorage += 1
        let currentHealthy = healthyStorage
        lock.unlock()
        if !currentHealthy {
            throw PluginError.invalidState("更新后健康检查失败，拒绝提交")
        }
    }
}

/// 崩溃检查点替身：在目标检查点同步抛出专用崩溃信号（无真实等待）。
private final class T56CrashCheckpointDouble:
    PluginUpdateCrashCheckpointing, @unchecked Sendable {
    private let lock = NSLock()
    private var targetStorage: PluginUpdateCrashCheckpoint?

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

    func reachedUpdateCheckpoint(_ checkpoint: PluginUpdateCrashCheckpoint) throws {
        lock.lock()
        let currentTarget = targetStorage
        lock.unlock()
        if currentTarget == checkpoint {
            throw PluginUpdateCrashSignal(checkpoint: checkpoint)
        }
    }
}

/// 记录型凭据清除缝隙：记录调用插件 ID。
private final class T56RecordingCredentialPurge:
    PluginCredentialPurgeSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage: [String] = []

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    func purgeCredentials(for pluginID: PluginID) async throws {
        lock.lock()
        callsStorage.append(pluginID.rawValue)
        lock.unlock()
    }
}

/// 记录型设置清除缝隙：记录调用插件 ID。
private final class T56RecordingSettingsPurge:
    PluginSettingsPurgeSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage: [String] = []

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    func purgeSettings(for pluginID: PluginID) async throws {
        lock.lock()
        callsStorage.append(pluginID.rawValue)
        lock.unlock()
    }
}

/// 外部会话适配器强引用盒（生命周期断线后保留诊断引用至清理）。
private final class T56ExternalAdapterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TextToolsExternalSessionAdapter?

    func store(_ adapter: TextToolsExternalSessionAdapter) {
        lock.lock()
        stored = adapter
        lock.unlock()
    }

    func load() -> TextToolsExternalSessionAdapter? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func clear() {
        lock.lock()
        stored = nil
        lock.unlock()
    }
}

/// 外部会话序号生成盒（每次激活分配唯一定向 SessionID）。
private final class T56ExternalSessionSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

// MARK: - 验收夹具容器

/// 单用例干净临时根夹具：主存储（注入基目录）+ 控制存储（代表生产
/// 命名空间，须全程零写入）+ 平台/管理/日志注入目录。
@MainActor
private struct T56AcceptanceHarness {
    let counter: ResourceCounter
    let storage: TemporaryPluginStorage
    let controlStorage: TemporaryPluginStorage
    let clock: VirtualClock
    /// 注入平台目录（packages 布局根，位于主存储内）。
    let platformDirectory: URL
    /// 管理数据文件目录（位于主存储内）。
    let managementDirectory: URL
    /// 更新恢复日志目录（位于主存储内）。
    let journalDirectory: URL

    var clockAdapter: T56OperationClockAdapter {
        T56OperationClockAdapter(virtualClock: clock)
    }

    /// 数据隔离断言：控制存储为空、注入目录均在主存储根之下。
    func assertIsolation(
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let controlContents = try controlStorage.listContents()
        XCTAssertTrue(
            controlContents.isEmpty,
            "控制存储（生产命名空间替身）必须零写入，实际：\(controlContents)",
            file: file, line: line
        )
        let rootPath = storage.rootDirectoryURL.standardizedFileURL.path
        for directory in [platformDirectory, managementDirectory, journalDirectory] {
            let path = directory.standardizedFileURL.path
            XCTAssertTrue(
                path == rootPath || path.hasPrefix(rootPath + "/"),
                "注入目录必须位于临时根之内：\(path)",
                file: file, line: line
            )
        }
    }

    /// 统一收尾（幂等）：隔离断言 → 清理双存储 → 泄漏断言记录失败。
    /// 已清理时跳过隔离复核（目录已删），重复收尾安全。
    func finish(_ testCase: XCTestCase) {
        if !controlStorage.isCleanedUp {
            do {
                try assertIsolation()
            } catch {
                XCTFail("隔离断言失败（控制存储不可列）：\(error)")
            }
        }
        controlStorage.cleanup()
        storage.cleanup()
        testCase.assertNoLeaks(counter)
    }
}

// MARK: - 测试主体

@MainActor
final class PluginPackageEndToEndAcceptanceTests: XCTestCase {
    private let hostArchitecture = "macos-arm64"

    override class func tearDown() {
        TextToolsExternalProcessBuilder.removeSharedBuildDirectory()
        super.tearDown()
    }

    // MARK: 夹具构造辅助

    private func makeHarness(
        startingMilliseconds: Int64 = 1_000
    ) throws -> T56AcceptanceHarness {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        let controlStorage = try TemporaryPluginStorage(counter: counter)
        let root = storage.rootDirectoryURL
        return T56AcceptanceHarness(
            counter: counter,
            storage: storage,
            controlStorage: controlStorage,
            clock: VirtualClock(startingAtMilliseconds: startingMilliseconds),
            platformDirectory: root.appendingPathComponent("platform", isDirectory: true),
            managementDirectory: root
                .appendingPathComponent("platform/management", isDirectory: true),
            journalDirectory: root
                .appendingPathComponent("platform/journal", isDirectory: true)
        )
    }

    /// 由包根相对路径得到 URL（逐分量拼接，不经 shell）。
    private func url(_ root: URL, _ relativePath: String) -> URL {
        var result = root
        for component in relativePath.split(separator: "/") {
            result = result.appendingPathComponent(String(component))
        }
        return result
    }

    private func writeText(_ root: URL, _ relativePath: String, _ text: String) throws {
        let destination = url(root, relativePath)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: destination, options: [.atomic])
    }

    /// integrity.json 的 JSON 值（与 T36 PackageToolIntegrityJSON 同格式）。
    private func integrityJSONValue(
        _ manifest: PackageIntegrityManifest
    ) -> JSONValue {
        let files: [JSONValue] = manifest.files
            .sorted { $0.relativePath < $1.relativePath }
            .map { entry in
                var object: [String: JSONValue] = [
                    "relativePath": .string(entry.relativePath),
                    "byteCount": .number(.int(entry.byteCount)),
                    "sha256Hex": .string(entry.sha256Hex),
                    "kind": .string(entry.kind.rawValue)
                ]
                if let linkTarget = entry.linkTarget {
                    object["linkTarget"] = .string(linkTarget)
                }
                return .object(object)
            }
        var root: [String: JSONValue] = [
            "pluginID": .string(manifest.pluginID.rawValue),
            "packageVersion": .string(manifest.packageVersion.description),
            "declaredArchitectures": .array(
                manifest.declaredArchitectures.sorted().map { .string($0) }
            ),
            "files": .array(files)
        ]
        if let signature = manifest.publisherSignature {
            root["publisherSignature"] = .object([
                "algorithm": .string(signature.algorithm),
                "signature": .string(signature.signature.base64EncodedString())
            ])
        }
        return .object(root)
    }

    /// 打包（T36 package 等价面）：枚举源目录 → 条目摘要 → 假签名 →
    /// 复制文件树到输出目录并写 integrity.json（输出须为空/不存在）。
    private func packageSource(
        sourceDirectory: URL,
        outputDirectory: URL,
        manifest: PluginManifest
    ) throws -> PackageIntegrityManifest {
        let backend = DirectoryPackageFileSystemBackend(rootURL: sourceDirectory)
        let enumerated = try backend.enumeratePackageEntries()
        var entries: [PackageFileEntry] = []
        for entry in enumerated {
            switch entry.kind {
            case .regularFile:
                let data = try backend.readPackageFileBytes(
                    relativePath: entry.relativePath
                )
                entries.append(
                    .regularFile(relativePath: entry.relativePath, contents: data)
                )
            case .symbolicLink:
                entries.append(
                    .symbolicLink(
                        relativePath: entry.relativePath,
                        linkTarget: entry.linkTarget ?? ""
                    )
                )
            }
        }
        let unsigned = PackageIntegrityManifest(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            declaredArchitectures: [hostArchitecture],
            files: entries.sorted { $0.relativePath < $1.relativePath },
            publisherSignature: nil
        )
        let signed = PackageIntegrityManifest(
            pluginID: unsigned.pluginID,
            packageVersion: unsigned.packageVersion,
            declaredArchitectures: unsigned.declaredArchitectures,
            files: unsigned.files,
            publisherSignature: T56FakeSigner.sign(unsigned.canonicalSignedBytes)
        )

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: outputDirectory, withIntermediateDirectories: true
        )
        for entry in enumerated {
            let sourceURL = url(sourceDirectory, entry.relativePath)
            let destinationURL = url(outputDirectory, entry.relativePath)
            try fileManager.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            switch entry.kind {
            case .regularFile:
                try fileManager.copyItem(at: sourceURL, to: destinationURL)
            case .symbolicLink:
                try fileManager.createSymbolicLink(
                    atPath: destinationURL.path,
                    withDestinationPath: entry.linkTarget ?? ""
                )
            }
        }
        let integrityData = Data(StrictJSON.encode(integrityJSONValue(signed)))
        try integrityData.write(
            to: url(outputDirectory, "integrity.json"), options: [.atomic]
        )
        return signed
    }

    /// 以排除 integrity.json 的后端核验已打包目录（T30 验证器）。
    private func verifyPackaged(
        _ packageDirectory: URL,
        integrity: PackageIntegrityManifest,
        manifest: PluginManifest,
        mode: PackageVerificationMode = .release
    ) throws -> PackageVerificationReport {
        let verifier = PackageIntegrityVerifier(
            fileSystem: T56ExcludingIntegrityBackend(
                base: DirectoryPackageFileSystemBackend(rootURL: packageDirectory)
            ),
            signatureVerifier: T56FakeSignatureVerifier(),
            hostArchitecture: hostArchitecture
        )
        return try verifier.verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: mode
        )
    }

    /// 断言完整性验证被以指定类别拒绝且信息含/不含期望子串。
    private func assertVerifyThrows(
        kind: PlatformErrorKind,
        containing substring: String,
        forbidden: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> PackageVerificationReport
    ) {
        do {
            _ = try body()
            XCTFail("应被拒绝但验证成功通过", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, "错误类别应为 \(kind)：\(error)", file: file, line: line)
            XCTAssertTrue(
                error.message.contains(substring),
                "错误信息应含「\(substring)」：\(error.message)",
                file: file, line: line
            )
            if let forbidden {
                XCTAssertFalse(
                    error.message.contains(forbidden),
                    "错误信息绝不回显「\(forbidden)」：\(error.message)",
                    file: file, line: line
                )
            }
        } catch {
            XCTFail("应抛 PluginError，实际：\(error)", file: file, line: line)
        }
    }

    /// 捕获异步操作抛出的 PluginError。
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

    /// 管理文件 URL（文件后端固定文件名）。
    private func managementFileURL(_ harness: T56AcceptanceHarness) -> URL {
        harness.managementDirectory
            .appendingPathComponent(FilePluginManagementBackend.fileName)
    }

    /// 安装原生文本整理 v1 并完成首次激活（空能力集精确匹配），
    /// 返回清单、激活后记录、安装事务与包目录。供更新/卸载用例复用。
    private func installNativeTextToolsV1(
        _ harness: T56AcceptanceHarness
    ) async throws -> (
        catalog: PluginCatalog,
        store: PluginManagementStore,
        installTransaction: PluginInstallTransaction,
        manifest: PluginManifest,
        record: ManagedPluginRecord,
        packageDirectory: URL,
        integrityManifest: PackageIntegrityManifest
    ) {
        let manifest = try TextToolsManifestBuilder.manifest()
        let sourceDirectory = url(harness.storage.rootDirectoryURL, "src-native")
        try writeText(sourceDirectory, "manifest.json", TextToolsManifestBuilder.manifestJSON())
        try writeText(sourceDirectory, "resources/readme.txt", "t56-native-v1")
        let packageDirectory = PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: harness.platformDirectory,
            pluginID: manifest.id,
            version: manifest.version
        )
        let integrity = try packageSource(
            sourceDirectory: sourceDirectory,
            outputDirectory: packageDirectory,
            manifest: manifest
        )

        let catalog = PluginCatalog()
        let store = PluginManagementStore(
            directory: harness.managementDirectory, clock: harness.clockAdapter
        )
        let installTransaction = PluginInstallTransaction(
            catalog: catalog,
            managementStore: store,
            trustPolicy: T56AlwaysTrustPolicy(),
            signatureVerifier: T56FakeSignatureVerifier()
        )
        _ = try await installTransaction.install(
            candidateManifest: manifest,
            integrityManifest: integrity,
            fileSystem: T56ExcludingIntegrityBackend(
                base: DirectoryPackageFileSystemBackend(rootURL: packageDirectory)
            ),
            mode: .release,
            hostArchitecture: hostArchitecture
        )
        let record = try await installTransaction.activateFirstTime(
            pluginID: manifest.id, grantedCapabilities: []
        )
        return (catalog, store, installTransaction, manifest, record, packageDirectory, integrity)
    }

    /// 文本整理清单的版本变体（其余字段与单点来源一致）。
    private func textToolsManifest(version: String) throws -> PluginManifest {
        var object: [String: JSONValue] = [:]
        if case .object(let existing) = TextToolsManifestBuilder.manifestJSONValue() {
            object = existing
        }
        object["version"] = .string(version)
        let json = JSONValue.object(object)
        XCTAssertTrue(
            ManifestValidator.validateManifest(json: json).isEmpty,
            "版本变体清单应通过校验"
        )
        return try PluginManifest(json: json, path: .root)
    }

    // MARK: - 验收 1：打包 / 校验 / 篡改 / 增删 / 安装前拦截

    func testPackagingMatchesEnumerationAndTamperInterceptedBeforeInstall() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }

        // 源包：process 形态文本整理清单 + 双架构入口 + 资源。
        let manifest = try TextToolsExternalManifestBuilder.manifest()
        XCTAssertTrue(
            ManifestValidator.validateManifest(
                TextToolsExternalManifestBuilder.manifestJSON()
            ).isEmpty
        )
        let sourceDirectory = url(harness.storage.rootDirectoryURL, "src-process")
        try writeText(
            sourceDirectory, "manifest.json",
            TextToolsExternalManifestBuilder.manifestJSON()
        )
        try writeText(sourceDirectory, "bin/macos-arm64/text-tools", "arm64-binary-content")
        try writeText(sourceDirectory, "bin/macos-x86_64/text-tools", "x86-binary-content")
        try writeText(sourceDirectory, "resources/readme.txt", "hello package")

        let packageDirectory = url(harness.storage.rootDirectoryURL, "pkg-process")
        let integrity = try packageSource(
            sourceDirectory: sourceDirectory,
            outputDirectory: packageDirectory,
            manifest: manifest
        )

        // 清单摘要与文件枚举一致：条目路径、字节数、SHA-256 逐项核对。
        let enumerated = try DirectoryPackageFileSystemBackend(rootURL: packageDirectory)
            .enumeratePackageEntries()
            .filter { $0.relativePath != "integrity.json" }
        XCTAssertEqual(
            integrity.files.map(\.relativePath).sorted(),
            enumerated.map(\.relativePath).sorted(),
            "完整性条目须与包枚举精确一致"
        )
        for entry in integrity.files {
            let data = try Data(
                contentsOf: url(packageDirectory, entry.relativePath)
            )
            XCTAssertEqual(entry.byteCount, Int64(data.count), entry.relativePath)
            XCTAssertEqual(
                entry.sha256Hex, ResourceObjectStore.sha256Hex(data), entry.relativePath
            )
        }
        XCTAssertEqual(
            integrity.files.map(\.relativePath).sorted(),
            [
                "bin/macos-arm64/text-tools", "bin/macos-x86_64/text-tools",
                "manifest.json", "resources/readme.txt"
            ]
        )

        // 基线验证通过（发布口径 + 假签名已验签）。
        let baseline = try verifyPackaged(
            packageDirectory, integrity: integrity, manifest: manifest
        )
        XCTAssertEqual(baseline.pluginID, manifest.id)
        XCTAssertEqual(baseline.packageVersion, manifest.version)
        XCTAssertEqual(baseline.fileCount, 4)
        XCTAssertEqual(baseline.signatureStatus, .verified(algorithm: T56FakeSigner.algorithm))
        XCTAssertEqual(baseline.mode, .release)

        // 安装事务夹具（篡改拦截须零落盘）。
        let catalog = PluginCatalog()
        let store = PluginManagementStore(
            directory: harness.managementDirectory, clock: harness.clockAdapter
        )
        let installTransaction = PluginInstallTransaction(
            catalog: catalog,
            managementStore: store,
            trustPolicy: T56AlwaysTrustPolicy(),
            signatureVerifier: T56FakeSignatureVerifier()
        )
        let tamperedBackend = T56ExcludingIntegrityBackend(
            base: DirectoryPackageFileSystemBackend(rootURL: packageDirectory)
        )

        // 篡改一字节（同长异字节）：验证拒绝且安装在激活前拦截。
        try writeText(packageDirectory, "resources/readme.txt", "hello packagX")
        assertVerifyThrows(
            kind: .invalidState, containing: "resources/readme.txt",
            forbidden: "hello packagX"
        ) {
            try verifyPackaged(packageDirectory, integrity: integrity, manifest: manifest)
        }
        let tamperError = await capturePluginError {
            _ = try await installTransaction.install(
                candidateManifest: manifest,
                integrityManifest: integrity,
                fileSystem: tamperedBackend,
                mode: .release,
                hostArchitecture: self.hostArchitecture
            )
        }
        XCTAssertEqual(tamperError.kind, .invalidState, "\(tamperError)")
        XCTAssertTrue(tamperError.message.contains("resources/readme.txt"))
        XCTAssertTrue(catalog.isEmpty, "完整性拦截后目录不得登记")
        XCTAssertTrue(try store.allRecords().isEmpty, "完整性拦截后不得落盘记录")
        XCTAssertTrue(installTransaction.stagedPackages.isEmpty, "暂存登记不得残留")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: managementFileURL(harness).path),
            "拦截后管理文件不得产生"
        )

        // 增文件：未登记文件被拒。
        try writeText(packageDirectory, "resources/readme.txt", "hello package")
        try writeText(packageDirectory, "resources/extra.txt", "unlisted")
        assertVerifyThrows(kind: .invalidState, containing: "resources/extra.txt") {
            try verifyPackaged(packageDirectory, integrity: integrity, manifest: manifest)
        }
        try FileManager.default.removeItem(
            at: url(packageDirectory, "resources/extra.txt")
        )

        // 删文件：已登记文件缺失被拒。
        try FileManager.default.removeItem(
            at: url(packageDirectory, "resources/readme.txt")
        )
        assertVerifyThrows(kind: .invalidState, containing: "resources/readme.txt") {
            try verifyPackaged(packageDirectory, integrity: integrity, manifest: manifest)
        }
        try writeText(packageDirectory, "resources/readme.txt", "hello package")

        // 恢复基线后安装成功：记录落盘、目录登记、意图 false。
        let restored = try verifyPackaged(
            packageDirectory, integrity: integrity, manifest: manifest
        )
        XCTAssertEqual(restored.fileCount, 4)
        let outcome = try await installTransaction.install(
            candidateManifest: manifest,
            integrityManifest: integrity,
            fileSystem: tamperedBackend,
            mode: .release,
            hostArchitecture: hostArchitecture
        )
        XCTAssertEqual(outcome.record.activeVersion, manifest.version)
        XCTAssertFalse(outcome.record.enabledIntent, "安装阶段启用意图恒为 false")
        XCTAssertEqual(outcome.dependencyPlan.startupOrder, [manifest.id])
        XCTAssertEqual(catalog.manifest(for: manifest.id), manifest)
        XCTAssertEqual(try store.record(for: manifest.id), outcome.record)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: managementFileURL(harness).path),
            "安装后管理记录须落盘"
        )

        try harness.assertIsolation()
        harness.finish(self)
    }

    // MARK: - 验收 2：原生安装 → bootstrap 激活 → 命令 → 取消

    func testNativeInstallBootstrapExecuteAndCancelEndToEnd() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }

        // 安装阶段（独立目录 + 首次激活落盘启用意图）。
        let installed = try await installNativeTextToolsV1(harness)
        XCTAssertTrue(installed.record.enabledIntent)
        XCTAssertEqual(installed.record.activeVersion.description, "1.0.0")

        // 落盘重读：新存储实例读出同一记录（重启保留意图）。
        let reloadedStore = PluginManagementStore(
            directory: harness.managementDirectory, clock: harness.clockAdapter
        )
        XCTAssertEqual(
            try reloadedStore.record(for: installed.manifest.id), installed.record
        )

        // 宿主阶段：全新目录 + 真实生命周期/路由/设置组装。
        let catalog = PluginCatalog()
        let settingsStore = PluginSettingsStore(
            storageDirectory: url(harness.storage.rootDirectoryURL, "settings")
        )
        guard let contribution = installed.manifest.contributions.settings.first else {
            throw PluginError.invalidState("T56 清单缺少设置贡献")
        }
        try await settingsStore.register(
            pluginID: installed.manifest.id, contribution: contribution
        )
        let barrier = TaskBarrier(name: "t56-native-e2e")
        let gate = TextToolsExecutionGate(barrier: barrier)
        let recorder = T56InstanceRecorder()
        let manager = PluginLifecycleManager(
            sessionID: try SessionID("session-t56-native"),
            catalog: catalog,
            environment: PluginActivationEnvironment(
                settings: settingsStore,
                services: ServiceClientsDouble()
            ),
            makeInstance: { _ in
                let module = try TextToolsPluginModule(gate: gate)
                let plugin = TextToolsNativeExamplePlugin(module: module)
                recorder.record(plugin: plugin)
                return NativePluginInstance(module: module, plugin: plugin)
            },
            scopeObserver: T56ScopeObserver(counter: harness.counter)
        )
        let observer = T56CountingOperationObserver(counter: harness.counter)
        let coordinator = OperationCoordinator(
            clock: harness.clockAdapter, observer: observer
        )
        let idGenerator = T56OperationIDGenerator()
        let router = CommandRouter(
            catalog: catalog,
            lifecycle: manager,
            coordinator: coordinator,
            sessionID: try SessionID("session-t56-native"),
            settings: settingsStore,
            makeOperationID: { try idGenerator.next() }
        )
        let definition = try TextToolsPluginModule(gate: gate).commandDefinition
        let activator = T56NativeActivator(
            manager: manager, router: router, definition: definition
        )
        let diagnostics = T56RecordingDiagnostics()
        let host = PluginPlatformHost(
            platformDirectory: harness.platformDirectory,
            catalog: catalog,
            managementStore: reloadedStore,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: T56HostPackageVerifier(hostArchitecture: hostArchitecture),
            verificationMode: .release,
            activator: activator,
            diagnostics: diagnostics,
            clock: T56PlatformClockAdapter(clock: harness.clock)
        )

        // bootstrap：真实核验打包目录后激活原生插件（依赖计划单插件）。
        let report = await host.bootstrap()
        XCTAssertEqual(report.activatedPluginIDs, [installed.manifest.id])
        XCTAssertTrue(report.skippedPlugins.isEmpty, "\(report.skippedPlugins)")
        XCTAssertFalse(report.managementDataCorrupted)
        XCTAssertFalse(report.isHostShutdown)
        XCTAssertEqual(manager.state(for: installed.manifest.id), .active)
        XCTAssertEqual(manager.generation(for: installed.manifest.id)?.sequence, 1)
        XCTAssertEqual(recorder.createdCount, 1)
        XCTAssertEqual(catalog.manifest(for: installed.manifest.id), installed.manifest)
        XCTAssertFalse(
            diagnostics.contains(stage: .integrityVerifiedUnsigned),
            "假签名已验签，不得标记开发未签名"
        )

        // 宿主命令入口（缝隙执行真实路由）+ 类型化直调（含 Unicode）。
        let commandID = try CommandID(TextToolsManifestBuilder.commandIDRaw)
        try await host.invokeCommand(commandID: commandID)
        XCTAssertEqual(activator.executedTexts, ["hello\n"])

        let typedCall = try await router.start(
            definition,
            input: TextToolsNormalizeInput(
                text: " e\u{0301} \r\n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        let typedOutput = try await typedCall.result()
        XCTAssertEqual(
            Array(typedOutput.text.unicodeScalars),
            Array("e\u{0301}\n".unicodeScalars)
        )
        XCTAssertTrue(typedOutput.changed)

        // 长任务取消：accepted 非终态 → .cancelled 唯一终态、无残留操作。
        gate.arm()
        let blockedCall = try await router.start(
            definition,
            input: TextToolsNormalizeInput(text: "cancel-me\r\n"),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await barrier.waitForArrivals(1, at: gate.phase)
        XCTAssertEqual(coordinator.activeOperationCount, 1)
        let ack = try await blockedCall.cancel()
        XCTAssertEqual(ack, .accepted)
        do {
            _ = try await blockedCall.result()
            XCTFail("执行中取消后不应成功交付结果")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled, "取消终态应为 cancelled：\(error)")
        } catch {
            XCTFail("取消后应抛 PluginError，实际：\(error)")
        }
        XCTAssertEqual(coordinator.activeOperationCount, 0)
        XCTAssertTrue(
            observer.committedStatuses().contains(.cancelled),
            "协调器应提交 cancelled 终态：\(observer.committedStatuses())"
        )
        gate.disarm()
        barrier.releaseAll()

        // 有界关闭：宿主逆序停用原生插件并干净回收。
        let shutdownReport = await host.shutdown(deadlineMilliseconds: 5_000)
        XCTAssertEqual(shutdownReport.deactivatedPluginIDs, [installed.manifest.id])
        XCTAssertFalse(shutdownReport.timedOut)
        XCTAssertFalse(shutdownReport.alreadyShutdown)
        XCTAssertEqual(manager.state(for: installed.manifest.id), .dormant)
        XCTAssertEqual(recorder.latestPlugin?.deactivationReasons, [.shutdown])
        XCTAssertEqual(recorder.latestPlugin?.trackedTokens.count, 0)
        let repeatedShutdown = await host.shutdown(deadlineMilliseconds: 5_000)
        XCTAssertTrue(repeatedShutdown.alreadyShutdown)

        try harness.assertIsolation()
        harness.finish(self)
    }

    // MARK: - 验收 3：合法更新保留意图/授权

    func testLegalUpdatePreservesIntentAndAuthorization() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }
        let installed = try await installNativeTextToolsV1(harness)

        // 预置配置元数据标记（更新须保留，失败回滚须还原）。
        let marker: JSONValue = .object(["label": .string("t56-update-marker")])
        let markedRecord = try installed.store.upsert(try ManagedPluginRecord(
            pluginID: installed.manifest.id,
            activeVersion: installed.record.activeVersion,
            enabledIntent: installed.record.enabledIntent,
            grantedCapabilities: installed.record.grantedCapabilities,
            configurationMetadata: marker,
            updatedAtMilliseconds: installed.record.updatedAtMilliseconds
        ))
        let journal = UpdateRecoveryJournal(
            directory: harness.journalDirectory, clock: harness.clockAdapter
        )
        let updateTransaction = PluginUpdateTransaction(
            catalog: installed.catalog,
            managementStore: installed.store,
            journal: journal,
            clock: harness.clockAdapter
        )
        let health = T56FakeHealthChecker()
        harness.clock.advance(toMilliseconds: 2_000)

        let candidate = try textToolsManifest(version: "1.1.0")
        let outcome = try await updateTransaction.update(
            candidateManifest: candidate,
            migrator: IdentityPluginDataMigrator(),
            healthChecker: health
        )

        XCTAssertFalse(outcome.hadNewCapabilities, "无新增能力不应检出新增能力")
        XCTAssertEqual(outcome.record.activeVersion.description, "1.1.0")
        XCTAssertTrue(outcome.record.enabledIntent, "无新增能力须保留启用意图")
        XCTAssertEqual(
            outcome.record.grantedCapabilities, markedRecord.grantedCapabilities,
            "无新增能力须保留授权快照"
        )
        XCTAssertEqual(outcome.record.configurationMetadata, marker)
        XCTAssertEqual(outcome.manifest, candidate)
        XCTAssertEqual(health.callCount, 1)
        XCTAssertEqual(installed.catalog.manifest(for: candidate.id), candidate)
        XCTAssertEqual(try installed.store.record(for: candidate.id), outcome.record)
        XCTAssertTrue(try journal.allEntries().isEmpty, "提交后日志须清除")
        XCTAssertEqual(try updateTransaction.pendingJournalEntries().count, 0)

        // 落盘重读一致（跨实例）。
        let reloaded = PluginManagementStore(
            directory: harness.managementDirectory, clock: harness.clockAdapter
        )
        XCTAssertEqual(try reloaded.record(for: candidate.id), outcome.record)

        try harness.assertIsolation()
        harness.finish(self)
    }

    // MARK: - 验收 4：健康失败回滚 + 崩溃恢复旧版完整还原

    func testFailedUpdateHealthFailureAndCrashRecoverOldExactly() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }
        let installed = try await installNativeTextToolsV1(harness)
        let manifestV1 = installed.manifest
        let recordV1 = installed.record
        let bytesBefore = try Data(contentsOf: managementFileURL(harness))

        let journal = UpdateRecoveryJournal(
            directory: harness.journalDirectory, clock: harness.clockAdapter
        )
        let crash = T56CrashCheckpointDouble()
        let updateTransaction = PluginUpdateTransaction(
            catalog: installed.catalog,
            managementStore: installed.store,
            journal: journal,
            clock: harness.clockAdapter,
            crashCheckpoint: crash
        )
        let candidate = try textToolsManifest(version: "1.1.0")

        // 健康检查失败：整单回滚，旧版逐项与逐字节还原、日志清除。
        harness.clock.advance(toMilliseconds: 2_000)
        let failingHealth = T56FakeHealthChecker()
        failingHealth.healthy = false
        let healthError = await capturePluginError {
            _ = try await updateTransaction.update(
                candidateManifest: candidate,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: failingHealth
            )
        }
        XCTAssertEqual(healthError.kind, .invalidState, "\(healthError)")
        XCTAssertTrue(healthError.message.contains("健康检查失败"))
        XCTAssertEqual(failingHealth.callCount, 1)
        XCTAssertEqual(installed.catalog.manifest(for: manifestV1.id), manifestV1)
        XCTAssertEqual(try installed.store.record(for: manifestV1.id), recordV1)
        XCTAssertEqual(
            try Data(contentsOf: managementFileURL(harness)), bytesBefore,
            "健康失败回滚须逐字节还原管理数据"
        )
        XCTAssertTrue(try journal.allEntries().isEmpty)

        // 崩溃注入（目录切换后、健康检查前）：现状冻结，日志待恢复。
        harness.clock.advance(toMilliseconds: 3_000)
        crash.target = .afterDirectorySwitch
        do {
            _ = try await updateTransaction.update(
                candidateManifest: candidate,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: T56FakeHealthChecker()
            )
            XCTFail("预期检查点崩溃信号")
        } catch let signal as PluginUpdateCrashSignal {
            XCTAssertEqual(signal.checkpoint, .afterDirectorySwitch)
        } catch {
            XCTFail("应抛专用崩溃信号，实际：\(error)")
        }
        let pending = try journal.allEntries()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.phase, .directorySwitched)
        XCTAssertEqual(
            installed.catalog.manifest(for: manifestV1.id), candidate,
            "崩溃冻结态目录应为新清单（待恢复收敛）"
        )

        // 新服务实例恢复：未提交回滚旧版，重复恢复幂等。
        let recovery = PluginUpdateTransaction(
            catalog: installed.catalog,
            managementStore: installed.store,
            journal: journal,
            clock: harness.clockAdapter
        )
        let results = try await recovery.recoverPendingTransactions()
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.disposition, .rolledBack)
        XCTAssertEqual(results.first?.pluginID, manifestV1.id)
        XCTAssertEqual(installed.catalog.manifest(for: manifestV1.id), manifestV1)
        XCTAssertEqual(try installed.store.record(for: manifestV1.id), recordV1)
        XCTAssertEqual(
            try Data(contentsOf: managementFileURL(harness)), bytesBefore,
            "崩溃恢复须逐字节还原旧版管理数据"
        )
        XCTAssertTrue(try journal.allEntries().isEmpty)

        let secondResults = try await recovery.recoverPendingTransactions()
        XCTAssertTrue(secondResults.isEmpty, "重复恢复必须幂等收敛")
        XCTAssertEqual(try installed.store.record(for: manifestV1.id), recordV1)

        try harness.assertIsolation()
        harness.finish(self)
    }

    // MARK: - 验收 5：保留模式卸载与恢复复安装

    func testRetainUninstallLeavesNoResidueAndRestoreAfterReinstall() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }
        let installed = try await installNativeTextToolsV1(harness)
        let manifest = installed.manifest

        let marker: JSONValue = .object(["label": .string("t56-retain-marker")])
        let preRecord = try installed.store.upsert(try ManagedPluginRecord(
            pluginID: manifest.id,
            activeVersion: installed.record.activeVersion,
            enabledIntent: installed.record.enabledIntent,
            grantedCapabilities: installed.record.grantedCapabilities,
            configurationMetadata: marker,
            updatedAtMilliseconds: installed.record.updatedAtMilliseconds
        ))

        let retainedStore = RetainedPluginDataStore(
            directory: harness.storage.rootDirectoryURL, clock: harness.clockAdapter
        )
        let credentialPurge = T56RecordingCredentialPurge()
        let settingsPurge = T56RecordingSettingsPurge()
        let uninstallTransaction = PluginUninstallTransaction(
            catalog: installed.catalog,
            managementStore: installed.store,
            retainedStore: retainedStore,
            credentialPurge: credentialPurge,
            settingsPurge: settingsPurge,
            packageDeleter: FilePluginPackageDeleting(
                packagesDirectory: harness.platformDirectory
                    .appendingPathComponent("packages", isDirectory: true)
            )
        )

        harness.clock.advance(toMilliseconds: 5_000)
        let outcome = try await uninstallTransaction.uninstall(
            pluginID: manifest.id, dataDisposition: .retainData
        )
        XCTAssertEqual(outcome.record, preRecord)
        XCTAssertEqual(outcome.retainedEntry?.record, preRecord)
        XCTAssertEqual(outcome.retainedEntry?.retainedAtMilliseconds, 5_000)

        // 无残留：目录/记录/贡献/包目录均已消失，保留模式不触清除缝隙。
        XCTAssertNil(installed.catalog.manifest(for: manifest.id))
        XCTAssertNil(
            installed.catalog.command(
                for: try CommandID(TextToolsManifestBuilder.commandIDRaw)
            )
        )
        XCTAssertNil(try installed.store.record(for: manifest.id))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: installed.packageDirectory.path),
            "保留卸载后包目录须删除"
        )
        XCTAssertTrue(credentialPurge.calls.isEmpty)
        XCTAssertTrue(settingsPurge.calls.isEmpty)
        XCTAssertEqual(
            try uninstallTransaction.retainedEntry(for: manifest.id),
            outcome.retainedEntry
        )

        // 恢复复安装：清单重登记（重装描述）后恢复保留记录。
        try installed.catalog.register(manifest)
        XCTAssertNil(try installed.store.record(for: manifest.id))
        harness.clock.advance(toMilliseconds: 9_000)
        let restored = try await uninstallTransaction.restoreRetainedData(
            for: manifest.id
        )
        XCTAssertEqual(restored.activeVersion, preRecord.activeVersion)
        XCTAssertEqual(restored.enabledIntent, preRecord.enabledIntent)
        XCTAssertEqual(restored.grantedCapabilities, preRecord.grantedCapabilities)
        XCTAssertEqual(restored.configurationMetadata, marker)
        XCTAssertEqual(restored.schemaVersion, preRecord.schemaVersion)
        XCTAssertEqual(restored.updatedAtMilliseconds, 9_000, "时间戳以恢复时刻刷新")
        XCTAssertEqual(try installed.store.record(for: manifest.id), restored)

        try harness.assertIsolation()
        harness.finish(self)
    }

    // MARK: - 验收 6：清除模式卸载

    func testPurgeUninstallCallsClearSeamsAndLeavesNoResidue() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }
        let installed = try await installNativeTextToolsV1(harness)
        let manifest = installed.manifest
        let preRecord = installed.record

        let retainedStore = RetainedPluginDataStore(
            directory: harness.storage.rootDirectoryURL, clock: harness.clockAdapter
        )
        // 预置既有保留条目：清除模式须移除。
        _ = try retainedStore.save(record: preRecord)
        XCTAssertNotNil(try retainedStore.entry(for: manifest.id))

        let credentialPurge = T56RecordingCredentialPurge()
        let settingsPurge = T56RecordingSettingsPurge()
        let uninstallTransaction = PluginUninstallTransaction(
            catalog: installed.catalog,
            managementStore: installed.store,
            retainedStore: retainedStore,
            credentialPurge: credentialPurge,
            settingsPurge: settingsPurge,
            packageDeleter: FilePluginPackageDeleting(
                packagesDirectory: harness.platformDirectory
                    .appendingPathComponent("packages", isDirectory: true)
            )
        )

        let outcome = try await uninstallTransaction.uninstall(
            pluginID: manifest.id, dataDisposition: .purgeData
        )
        XCTAssertEqual(outcome.dataDisposition, .purgeData)
        XCTAssertNil(outcome.retainedEntry)
        XCTAssertEqual(credentialPurge.calls, [manifest.id.rawValue])
        XCTAssertEqual(settingsPurge.calls, [manifest.id.rawValue])
        XCTAssertNil(try retainedStore.entry(for: manifest.id))
        XCTAssertTrue(try retainedStore.allEntries().isEmpty)
        XCTAssertNil(installed.catalog.manifest(for: manifest.id))
        XCTAssertNil(
            installed.catalog.command(
                for: try CommandID(TextToolsManifestBuilder.commandIDRaw)
            )
        )
        XCTAssertNil(try installed.store.record(for: manifest.id))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: installed.packageDirectory.path),
            "清除卸载后包目录须删除"
        )

        try harness.assertIsolation()
        harness.finish(self)
    }

    // MARK: - 验收 7：外部打包二进制真实子进程握手/执行/取消

    func testExternalPackagedBinaryHandshakeExecuteCancelAndExit() async throws {
        let harness = try makeHarness()
        defer { harness.finish(self) }

        // 打包：以 T21 共享构建的真实子进程二进制为 arm64 入口源。
        let sharedBinaryURL = try await TextToolsExternalProcessBuilder.sharedBinaryURL()
        let manifest = try TextToolsExternalManifestBuilder.manifest()
        let sourceDirectory = url(harness.storage.rootDirectoryURL, "src-external")
        try writeText(
            sourceDirectory, "manifest.json",
            TextToolsExternalManifestBuilder.manifestJSON()
        )
        let arm64Entry = url(sourceDirectory, "bin/macos-arm64/text-tools")
        try FileManager.default.createDirectory(
            at: arm64Entry.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: sharedBinaryURL, to: arm64Entry)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: arm64Entry.path
        )
        try writeText(sourceDirectory, "bin/macos-x86_64/text-tools", "x86-placeholder")

        let packageDirectory = PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: harness.platformDirectory,
            pluginID: manifest.id,
            version: manifest.version
        )
        let integrity = try packageSource(
            sourceDirectory: sourceDirectory,
            outputDirectory: packageDirectory,
            manifest: manifest
        )
        let packagedBinaryURL = url(packageDirectory, "bin/macos-arm64/text-tools")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: packagedBinaryURL.path))

        // 安装事务落盘（发布口径假签名验签 + 依赖计划）。
        let catalog = PluginCatalog()
        let store = PluginManagementStore(
            directory: harness.managementDirectory, clock: harness.clockAdapter
        )
        let installTransaction = PluginInstallTransaction(
            catalog: catalog,
            managementStore: store,
            trustPolicy: T56AlwaysTrustPolicy(),
            signatureVerifier: T56FakeSignatureVerifier()
        )
        let installOutcome = try await installTransaction.install(
            candidateManifest: manifest,
            integrityManifest: integrity,
            fileSystem: T56ExcludingIntegrityBackend(
                base: DirectoryPackageFileSystemBackend(rootURL: packageDirectory)
            ),
            mode: .release,
            hostArchitecture: hostArchitecture
        )
        XCTAssertEqual(installOutcome.record.activeVersion, manifest.version)
        XCTAssertEqual(installOutcome.dependencyPlan.startupOrder, [manifest.id])
        let activated = try await installTransaction.activateFirstTime(
            pluginID: manifest.id, grantedCapabilities: []
        )
        XCTAssertTrue(activated.enabledIntent)

        // 外部运行时（T21 先例同一装配）：真实子进程会话工厂直启
        // 打包内二进制（不经 shell）、设置反向桥、门闩能力处理器。
        let barrier = TaskBarrier(name: "t56-external-e2e")
        let settingsStore = PluginSettingsStore(
            storageDirectory: harness.storage.rootDirectoryURL
        )
        guard let contribution = manifest.contributions.settings.first else {
            throw PluginError.invalidState("T56 外部清单缺少设置贡献")
        }
        try await settingsStore.register(pluginID: manifest.id, contribution: contribution)
        let settingsBridge = ExternalSettingsInboundBridge(
            pluginID: manifest.id,
            store: settingsStore,
            routeOwner: { [settingsStore] route in
                await settingsStore.pluginID(for: route)
            },
            capabilityHandler: { _ in
                barrier.arrive(at: TextToolsExternalGate.cancelledHoldingPhase)
                try await barrier.arriveAndWait(
                    at: TextToolsExternalGate.cancelledHoldingPhase
                )
                throw PluginError.cancelled(
                    "宿主门闩放行，交付取消终态", operationID: nil
                )
            }
        )
        let observer = T56CountingOperationObserver(counter: harness.counter)
        let coordinator = OperationCoordinator(
            clock: harness.clockAdapter, observer: observer
        )
        let idGenerator = T56OperationIDGenerator()
        let adapterBox = T56ExternalAdapterBox()
        let sessionSequence = T56ExternalSessionSequence()
        let workingDirectory = harness.storage.rootDirectoryURL
        let externalClock = harness.clock
        let externalCounter = harness.counter
        let lifecycle = ExternalPluginLifecycleCoordinator(
            catalog: catalog,
            operations: coordinator,
            makeSession: { _ in
                let sessionID = try SessionID(
                    "session-t56-ext-\(sessionSequence.next())"
                )
                let adapter = try await TextToolsExternalProcessBuilder.launchSession(
                    binaryURL: packagedBinaryURL,
                    workingDirectoryURL: workingDirectory,
                    sessionID: sessionID,
                    barrier: barrier,
                    clock: externalClock,
                    counter: externalCounter
                )
                adapterBox.store(adapter)
                return adapter
            },
            settingsInbound: settingsBridge,
            deactivateGracePeriodMs: 200
        )
        let router = ExternalCommandRouter(
            catalog: catalog,
            lifecycle: lifecycle,
            coordinator: coordinator,
            makeOperationID: { try idGenerator.next() }
        )
        let definition = try TextToolsExternalPluginModule().commandDefinition
        try lifecycle.enable(pluginID: manifest.id)

        // 真实执行（含设置默认值生效与 Unicode）。
        let firstCall = try await router.start(
            definition,
            input: TextToolsNormalizeInput(text: "  a\r\n\r\n🙂  \n"),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        let firstOutput = try await firstCall.result()
        XCTAssertEqual(firstOutput.text, "a\n\n🙂\n")
        XCTAssertTrue(firstOutput.changed)

        // 握手事实：只握手一次、摘要与清单交叉一致、进程存活。
        let adapter = try XCTUnwrap(adapterBox.load())
        let summary = await adapter.handshakeSummaryValuePublic()
        XCTAssertEqual(summary?.pluginID, manifest.id)
        XCTAssertEqual(summary?.pluginVersion.description, "1.0.0")
        XCTAssertEqual(summary?.protocolVersion, .v1)
        XCTAssertTrue(summary?.declaredFeatures.contains("typedCommands") == true)
        XCTAssertEqual(lifecycle.snapshot(for: manifest.id)?.phase, .active)
        let pidOptional = await adapter.processIdentifierValue()
        let pid = try XCTUnwrap(pidOptional)
        XCTAssertEqual(kill(pid, 0), 0, "真实子进程应存活 (pid \(pid))")

        // 长任务取消（task.cancel）：accepted 非终态 → cancelled 终态。
        let prefix = TextToolsExternalGate.blockedTextPrefix
        let blockedCall = try await router.start(
            definition,
            input: TextToolsNormalizeInput(text: "\(prefix)t56-cancel"),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await barrier.waitForArrivals(1, at: TextToolsExternalGate.enteredPhase)
        let externalCall = try XCTUnwrap(
            blockedCall as? ExternalOperationCall<TextToolsNormalizeOutput>
        )
        XCTAssertFalse(externalCall.isTerminal, "子进程挂起时不应终态")
        XCTAssertEqual(coordinator.activeOperationCount, 1)
        let ack = try await blockedCall.cancel()
        XCTAssertEqual(ack, .accepted)
        try await barrier.waitForArrivals(
            1, at: TextToolsExternalGate.cancelledHoldingPhase
        )
        XCTAssertFalse(externalCall.isTerminal, "取消确认（accepted）不是终态")
        barrier.release(phase: TextToolsExternalGate.cancelledHoldingPhase)
        do {
            _ = try await blockedCall.result()
            XCTFail("task.cancel 后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled, "取消终态应为 cancelled：\(error)")
        } catch {
            XCTFail("应抛 PluginError，实际：\(error)")
        }
        XCTAssertEqual(coordinator.activeOperationCount, 0)
        XCTAssertTrue(
            observer.committedStatuses().contains(.cancelled),
            "协调器应提交 cancelled 终态：\(observer.committedStatuses())"
        )

        // 取消后会话仍可用；健康检查经真实子进程。
        let aliveCall = try await router.start(
            definition,
            input: TextToolsNormalizeInput(text: " alive \r\n", trimLines: true),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        let aliveText = try await aliveCall.result().text
        XCTAssertEqual(aliveText, "alive\n")
        let health = await lifecycle.healthCheck(pluginID: manifest.id)
        XCTAssertEqual(health?.state, .active)
        XCTAssertEqual(health?.activeOperations, 0)

        // 优雅停用：进程以 0 退出并彻底消亡、stderr 独立捕获。
        let deactivateSummary = try await lifecycle.deactivate(
            pluginID: manifest.id, reason: .disabled
        )
        XCTAssertEqual(deactivateSummary?.released, true)
        let exitStatus = await adapter.waitForExitStatus()
        XCTAssertEqual(exitStatus, 0, "优雅停用后子进程应以 0 退出")
        let childRunningAfterExit = await adapter.isChildRunning()
        XCTAssertFalse(childRunningAfterExit)
        let killResult = kill(pid, 0)
        let savedErrno = errno
        XCTAssertEqual(killResult, -1, "子进程应已彻底消亡 (pid \(pid))")
        XCTAssertEqual(savedErrno, ESRCH, "杀确认应为 ESRCH，实际 errno=\(savedErrno)")
        let stderrText = await adapter.stderrTextValue()
        XCTAssertTrue(
            stderrText.contains("external plugin process entry started"),
            "stderr 应捕获子进程启动诊断：\(stderrText.prefix(200))"
        )

        // 收尾兜底：适配器终止幂等 → 屏障放行 → 隔离与泄漏断言。
        await adapter.terminate(gracePeriodMs: 200)
        adapterBox.clear()
        barrier.releaseAll()
        try harness.assertIsolation()
        harness.finish(self)
    }
}
