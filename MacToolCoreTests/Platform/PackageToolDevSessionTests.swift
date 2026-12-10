//
// PackageToolDevSessionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T37 实现开发调试与重载工具单元测试（docs/plugin-implementation-tasks.md T37）：
// - 启动：合法 process 包记录 PID/代次 1、重复启动拒绝、清单非法拒绝启动、
//   首次启动失败无半截活跃实例；
// - 重载次序：变更后控制器严格「先停旧 PID 后启新 PID」、代次递增、同时
//   仅一个活跃实例；清单变更非法时旧代次继续运行且错误入日志；
// - 启动失败注入：无半截活跃实例、旧进程已停的状态可观测（错误记录）；
// - 原生路径：重建成功递增宿主代次、重建失败保留旧代次（含首次构建拒绝）；
// - 日志：进程行秘密形态被脱敏、环形容量覆盖、查询顺序确定；
// - stop 幂等且停后监听/进程零残留；dev 子命令解析与帮助断言。
// 全部经假控制器/假监听/假重建器与手动事件触发，严禁真实进程拉起、
// 真实文件监听等待与真实 Task.sleep；每用例以 ResourceCounter 断言归零。
//
// 接线说明：本文件由独立的 MacToolPluginToolTests 目标承载（工具核心与
// Dev 源文件直编入该测试束，同 PackageToolCommandTests 先例）；父终端
// 集成时须将本文件从 MacToolPlatformTests 源中排除（见 oc-t37 报告）。

import Foundation
import XCTest

// MARK: - 测试替身

/// 确定性假时钟盒：每次读数 +1000ms（生产代码以注入时钟读取）。
private final class T37ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64

    init(startingAtMilliseconds: Int64 = 0) {
        self.value = startingAtMilliseconds
    }

    func next() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        value += 1000
        return value
    }
}

/// 假进程控制器：按序记录 launch/stop 调用（供次序断言），失败可注入。
private final class T37FakeProcessController: DevProcessControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [String] = []
    private var runningPIDs: Set<Int32> = []
    private var nextPID: Int32 = 1001

    /// 为 true 时 launch 记录失败并抛结构化启动错误。
    var shouldFailLaunches = false
    /// 启动成功时同步回传的进程行（默认 nil）。
    var lineToEmit: String?

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }

    var launchCount: Int {
        calls.filter { $0.hasPrefix("launch:") }.count
    }

    var stopCount: Int {
        calls.filter { $0.hasPrefix("stop:") }.count
    }

    func launch(
        executableURL: URL,
        workingDirectory: URL,
        onLogLine: @escaping @Sendable (String) -> Void
    ) throws -> Int32 {
        lock.lock()
        if shouldFailLaunches {
            recordedCalls.append("launchFailed")
            lock.unlock()
            throw DevProcessLaunchError.launchFailed("fake launch exploded")
        }
        let pid = nextPID
        nextPID += 1
        runningPIDs.insert(pid)
        recordedCalls.append("launch:\(pid)")
        let line = lineToEmit
        lock.unlock()
        if let line { onLogLine(line) }
        return pid
    }

    func stop(processIdentifier pid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        runningPIDs.remove(pid)
        recordedCalls.append("stop:\(pid)")
    }

    func isRunning(processIdentifier pid: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningPIDs.contains(pid)
    }
}

/// 手动假监听：start/stop 记账，trigger 同步转发变更事件（无真实等待）。
private final class T37FakeWatcher: DevDirectoryWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Set<String>) -> Void)?
    private var runningFlag = false
    private var starts = 0
    private var stops = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningFlag
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    func start(onChange: @escaping @Sendable (Set<String>) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        handler = onChange
        runningFlag = true
        starts += 1
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        runningFlag = false
        handler = nil
        stops += 1
    }

    /// 手动触发一次变更事件（监听停止时无副作用）。
    func trigger(_ changedPaths: Set<String>) {
        lock.lock()
        let current = runningFlag ? handler : nil
        lock.unlock()
        current?(changedPaths)
    }
}

/// 假原生重建器：成功计数，失败可注入为结构化错误。
private final class T37FakeNativeRebuilder: DevNativeRebuilding, @unchecked Sendable {
    private let lock = NSLock()
    private var rebuilds = 0

    var shouldFail = false

    var rebuildCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rebuilds
    }

    func rebuild(packageDirectory: URL, pluginID: String) throws {
        lock.lock()
        rebuilds += 1
        let fails = shouldFail
        lock.unlock()
        if fails {
            throw DevNativeRebuildError.failed("fake rebuild exploded")
        }
    }
}

// MARK: - 测试

final class PackageToolDevSessionTests: XCTestCase {
    private let hostArchitecture = "macos-arm64"

    // MARK: 辅助

    private func rootURL(_ storage: TemporaryPluginStorage, _ relativePath: String) -> URL {
        var url = storage.rootDirectoryURL
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        return url
    }

    private func writeText(_ storage: TemporaryPluginStorage, _ relativePath: String, _ text: String) throws {
        try storage.write(Data(text.utf8), to: relativePath)
    }

    private func brokenProcessManifest() -> String {
        ManifestFixtures.replacing(
            ManifestFixtures.processManifestJSON, "\"id\": \"com.example.text-tools\",", ""
        )
    }

    private func writeProcessPackage(
        _ storage: TemporaryPluginStorage, in directory: String = "src"
    ) throws {
        try writeText(storage, "\(directory)/manifest.json", ManifestFixtures.processManifestJSON)
        try writeText(storage, "\(directory)/bin/macos-arm64/text-tools", "arm64-binary")
        try writeText(storage, "\(directory)/bin/macos-x86_64/text-tools", "x86-binary")
    }

    private func makeSession(
        directory: URL,
        controller: T37FakeProcessController,
        watcher: T37FakeWatcher,
        rebuilder: T37FakeNativeRebuilder,
        logStore: DevLogStore
    ) -> DevSession {
        DevSession(
            packageDirectory: directory,
            tool: PackageTool(hostArchitecture: hostArchitecture),
            controller: controller,
            watcher: watcher,
            rebuilder: rebuilder,
            logStore: logStore
        )
    }

    private func assertThrowsDevError<T>(
        _ expectedCategory: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> T
    ) {
        do {
            _ = try body()
            XCTFail("期望结构化失败（\(expectedCategory)）但调用成功", file: file, line: line)
        } catch let error as DevSessionError {
            XCTAssertEqual(error.category, expectedCategory, "错误类别不符：\(error)", file: file, line: line)
        } catch {
            XCTFail("应抛 DevSessionError（\(expectedCategory)），实际：\(error)", file: file, line: line)
        }
    }

    private func assertThrowsToolError<T>(
        _ expectedCategory: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> T
    ) {
        do {
            _ = try body()
            XCTFail("期望结构化失败（\(expectedCategory)）但调用成功", file: file, line: line)
        } catch let error as PackageToolError {
            XCTAssertEqual(error.category, expectedCategory, "错误类别不符：\(error)", file: file, line: line)
        } catch {
            XCTFail("应抛 PackageToolError（\(expectedCategory)），实际：\(error)", file: file, line: line)
        }
    }

    private func assertLogContains(
        _ logStore: DevLogStore,
        source: DevLogSource,
        needle: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let matched = logStore.entries().contains { entry in
            entry.source == source && entry.message.contains(needle)
        }
        XCTAssertTrue(matched, "日志应含[\(source.rawValue)]且含'\(needle)'：\(logStore.entries())", file: file, line: line)
    }

    // MARK: 启动

    func testStartLegalProcessRecordsPIDGenerationOne() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let clock = T37ClockBox()
        let logStore = DevLogStore(capacity: 50, timestampProvider: { clock.next() })
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let record = try session.start()

        XCTAssertEqual(record.pluginID, "com.example.text-tools")
        XCTAssertEqual(record.version, "1.0.0")
        XCTAssertEqual(record.executionMode, "process")
        XCTAssertEqual(record.processIdentifier, 1001)
        XCTAssertEqual(record.generation, 1)
        XCTAssertEqual(record.startedAtMilliseconds, 1000, "启动时间戳须来自注入时钟(首读)")
        XCTAssertEqual(session.activeRecord, record)
        XCTAssertEqual(session.generationSwitchCount, 0)
        XCTAssertEqual(controller.calls, ["launch:1001"])
        XCTAssertTrue(controller.isRunning(processIdentifier: 1001))
        XCTAssertTrue(watcher.isRunning)
        assertLogContains(logStore, source: .lifecycle, needle: "started plugin=com.example.text-tools")
        assertLogContains(logStore, source: .lifecycle, needle: "generation=1")
    }

    func testDuplicateStartRejectedKeepsSingleInstance() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: DevLogStore()
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let first = try session.start()

        assertThrowsDevError("alreadyActive") { try session.start() }

        XCTAssertEqual(session.activeRecord, first, "重复启动拒绝后活跃记录不变")
        XCTAssertEqual(controller.launchCount, 1, "不得产生第二个实例进程")
        XCTAssertEqual(controller.stopCount, 0)
    }

    func testStartInvalidManifestRejectedWithoutProcessOrWatching() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeText(storage, "src/manifest.json", brokenProcessManifest())
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }

        assertThrowsDevError("validationFailed") { try session.start() }

        XCTAssertNil(session.activeRecord)
        XCTAssertEqual(controller.calls, [], "清单非法不得拉起任何进程")
        XCTAssertFalse(watcher.isRunning)
        XCTAssertEqual(watcher.startCount, 0)
        assertLogContains(logStore, source: .validation, needle: "invalidManifest")
    }

    func testStartProcessLaunchFailureLeavesNoActiveInstance() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        controller.shouldFailLaunches = true
        let watcher = T37FakeWatcher()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }

        assertThrowsDevError("processStartFailed") { try session.start() }

        XCTAssertNil(session.activeRecord, "首次启动失败不得残留半截活跃实例")
        XCTAssertFalse(watcher.isRunning)
        assertLogContains(logStore, source: .process, needle: "launchFailed")
    }

    // MARK: 重载次序与清单再校验

    func testReloadProcessStopsOldBeforeStartingNewAndIncrementsGeneration() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        _ = try session.start()

        watcher.trigger(["manifest.json"])

        XCTAssertEqual(
            controller.calls, ["launch:1001", "stop:1001", "launch:1002"],
            "重载控制器调用必须严格先停旧 PID 后启新 PID"
        )
        XCTAssertFalse(controller.isRunning(processIdentifier: 1001), "旧进程已停")
        XCTAssertTrue(controller.isRunning(processIdentifier: 1002), "仅新进程存活，同时只有一个活跃实例")
        let record = try XCTUnwrap(session.activeRecord)
        XCTAssertEqual(record.processIdentifier, 1002)
        XCTAssertEqual(record.generation, 2)
        XCTAssertEqual(session.generationSwitchCount, 1)
        assertLogContains(logStore, source: .reload, needle: "generation=2")
    }

    func testReloadInvalidManifestKeepsOldGenerationAndRecoversAfterFix() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let first = try session.start()
        try writeText(storage, "src/manifest.json", brokenProcessManifest())

        let outcome = session.handleDirectoryChange(["manifest.json"])

        guard case .keptPreviousInvalidManifest(let category) = outcome else {
            XCTFail("清单非法应保留旧代次，实际：\(outcome)")
            return
        }
        XCTAssertEqual(category, "invalidManifest")
        XCTAssertEqual(session.activeRecord, first, "旧代次记录不变")
        XCTAssertTrue(controller.isRunning(processIdentifier: 1001), "旧进程继续运行，不得被停止")
        XCTAssertEqual(controller.calls, ["launch:1001"], "清单非法不得停旧进程也不得启新进程")
        XCTAssertEqual(session.generationSwitchCount, 0)
        assertLogContains(logStore, source: .validation, needle: "invalidManifest")

        // 清单修复后再次变更应正常重载到代次 2。
        try writeText(storage, "src/manifest.json", ManifestFixtures.processManifestJSON)
        let recovered = session.handleDirectoryChange(["manifest.json"])
        guard case .reloaded(let record) = recovered else {
            XCTFail("清单修复后应重载成功，实际：\(recovered)")
            return
        }
        XCTAssertEqual(record.generation, 2)
        XCTAssertEqual(record.processIdentifier, 1002)
    }

    func testReloadProcessStartFailureLeavesNoActiveAndOldStopped() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        _ = try session.start()
        controller.shouldFailLaunches = true

        let outcome = session.handleDirectoryChange(["manifest.json"])

        guard case .processStartFailed(let detail) = outcome else {
            XCTFail("启动失败应明确返回失败结果，实际：\(outcome)")
            return
        }
        XCTAssertTrue(detail.contains("launchFailed"), "失败诊断须含启动缝隙类别：\(detail)")
        XCTAssertNil(session.activeRecord, "无半截活跃实例")
        XCTAssertEqual(
            controller.calls, ["launch:1001", "stop:1001", "launchFailed"],
            "旧进程已停且新进程启动失败的次序须可观测"
        )
        XCTAssertFalse(controller.isRunning(processIdentifier: 1001), "旧进程已停")
        XCTAssertFalse(watcher.isRunning, "失败后监听应停止，无残留触发面")
        XCTAssertEqual(session.generationSwitchCount, 0)
        assertLogContains(logStore, source: .process, needle: "launchFailed")

        // 失败后再次手动触发为空转（无活跃会话），重启可正常回到代次 1。
        guard case .noActiveSession = session.handleDirectoryChange(["manifest.json"]) else {
            XCTFail("无活跃实例时重载应为空转")
            return
        }
        controller.shouldFailLaunches = false
        let restarted = try session.start()
        XCTAssertEqual(restarted.generation, 1)
        XCTAssertEqual(restarted.processIdentifier, 1002)
    }

    // MARK: 原生与声明式路径

    func testNativeRebuildSuccessIncrementsHostGeneration() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeText(storage, "src/manifest.json", ManifestFixtures.inProcessManifestJSON)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let rebuilder = T37FakeNativeRebuilder()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: rebuilder, logStore: DevLogStore()
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let first = try session.start()
        XCTAssertEqual(first.generation, 1, "首次构建记录宿主代次 1")
        XCTAssertNil(first.processIdentifier)
        XCTAssertEqual(first.executionMode, "inProcess")
        XCTAssertEqual(rebuilder.rebuildCount, 1)
        XCTAssertEqual(controller.calls, [], "原生型不得拉起外部进程")

        let outcome = session.handleDirectoryChange(["Sources/Watcher.swift"])
        guard case .reloaded(let record) = outcome else {
            XCTFail("重建成功应切换代次，实际：\(outcome)")
            return
        }
        XCTAssertEqual(record.generation, 2, "重建成功才递增宿主代次")
        XCTAssertEqual(rebuilder.rebuildCount, 2)
        XCTAssertEqual(session.generationSwitchCount, 1)
    }

    func testNativeRebuildFailureKeepsOldGeneration() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeText(storage, "src/manifest.json", ManifestFixtures.inProcessManifestJSON)
        let rebuilder = T37FakeNativeRebuilder()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: T37FakeProcessController(),
            watcher: T37FakeWatcher(), rebuilder: rebuilder, logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let first = try session.start()
        rebuilder.shouldFail = true

        let outcome = session.handleDirectoryChange(["Sources/Watcher.swift"])

        guard case .keptPreviousNativeRebuildFailure(let detail) = outcome else {
            XCTFail("重建失败应保留旧代次，实际：\(outcome)")
            return
        }
        XCTAssertTrue(detail.contains("fake rebuild exploded"), "失败诊断须可观测：\(detail)")
        XCTAssertEqual(session.activeRecord, first, "旧宿主代次记录不变")
        XCTAssertEqual(session.generationSwitchCount, 0)
        assertLogContains(logStore, source: .native, needle: "fake rebuild exploded")
    }

    func testStartNativeRebuildFailureRejectedWithoutActive() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeText(storage, "src/manifest.json", ManifestFixtures.inProcessManifestJSON)
        let rebuilder = T37FakeNativeRebuilder()
        rebuilder.shouldFail = true
        let watcher = T37FakeWatcher()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: T37FakeProcessController(),
            watcher: watcher, rebuilder: rebuilder, logStore: DevLogStore()
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }

        assertThrowsDevError("nativeRebuildFailed") { try session.start() }

        XCTAssertNil(session.activeRecord)
        XCTAssertFalse(watcher.isRunning)
        XCTAssertEqual(rebuilder.rebuildCount, 1)
    }

    func testDeclarativeStartAndReloadRecordGenerationWithoutProcess() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeText(storage, "src/manifest.json", ManifestFixtures.declarativePathManifestJSON)
        try writeText(storage, "src/workflows/main.json", ManifestFixtures.workflowJSON)
        let controller = T37FakeProcessController()
        let rebuilder = T37FakeNativeRebuilder()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: T37FakeWatcher(),
            rebuilder: rebuilder, logStore: DevLogStore()
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let first = try session.start()
        XCTAssertEqual(first.pluginID, "com.example.flowfile")
        XCTAssertEqual(first.executionMode, "declarative")
        XCTAssertEqual(first.generation, 1)
        XCTAssertNil(first.processIdentifier)

        let outcome = session.handleDirectoryChange(["workflows/main.json"])
        guard case .reloaded(let record) = outcome else {
            XCTFail("声明式重载应仅递增代次，实际：\(outcome)")
            return
        }
        XCTAssertEqual(record.generation, 2)
        XCTAssertNil(record.processIdentifier)
        XCTAssertEqual(controller.calls, [], "声明式不得拉起任何进程")
        XCTAssertEqual(rebuilder.rebuildCount, 0, "声明式不得走原生重建器")
        XCTAssertEqual(session.generationSwitchCount, 1)
    }

    // MARK: 日志面板

    func testProcessLogLineRedactedAndLifecycleLogged() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        controller.lineToEmit = "boot token=supersecretvalue sk-live12345 ready"
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: T37FakeWatcher(),
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        _ = try session.start()

        let processMessages = logStore.entries().filter { $0.source == .process }.map(\.message)
        XCTAssertEqual(processMessages.count, 1, "进程行应入日志存储：\(logStore.entries())")
        let joined = processMessages.joined(separator: " ")
        XCTAssertFalse(joined.contains("supersecretvalue"), "秘密形态不得留存：\(joined)")
        XCTAssertFalse(joined.contains("sk-live12345"), "秘密形态不得留存：\(joined)")
        XCTAssertTrue(joined.contains("[REDACTED]"), "脱敏标记须保留可定位性：\(joined)")
        assertLogContains(logStore, source: .lifecycle, needle: "started")
    }

    func testLogStoreRingCapacityRedactionAndDeterministicOrder() {
        let clock = T37ClockBox()
        let store = DevLogStore(capacity: 3, timestampProvider: { clock.next() })

        store.append(source: .lifecycle, message: "m1")
        store.append(source: .process, message: "m2")
        store.append(source: .reload, message: "m3")
        store.append(source: .process, message: "m4 apiKey=supersecret42 done")
        store.append(source: .validation, message: "m5")

        let entries = store.entries()
        XCTAssertEqual(entries.map(\.message), ["m3", "m4 apiKey=[REDACTED] done", "m5"],
                       "环形容量覆盖最旧且顺序确定（最旧到最新）")
        XCTAssertEqual(entries.map(\.sequence), [3, 4, 5], "序号单调递增不复用")
        XCTAssertEqual(entries.map(\.timestampMilliseconds), [3000, 4000, 5000],
                       "时间戳须来自注入时钟且顺序确定")
        XCTAssertEqual(entries.map(\.source), [.reload, .process, .validation])
        XCTAssertEqual(store.entryCount, 3)
        XCTAssertEqual(store.capacity, 3)
        XCTAssertFalse(entries.map(\.message).joined(separator: " ").contains("supersecret42"))
    }

    // MARK: stop 幂等与零残留

    func testStopIdempotentAndLeavesNoResidualControllerOrWatcher() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try writeProcessPackage(storage)
        let controller = T37FakeProcessController()
        let watcher = T37FakeWatcher()
        let logStore = DevLogStore()
        let session = makeSession(
            directory: rootURL(storage, "src"), controller: controller, watcher: watcher,
            rebuilder: T37FakeNativeRebuilder(), logStore: logStore
        )
        defer {
            session.stop()
            storage.cleanup()
            assertNoLeaks(counter)
        }
        _ = try session.start()

        session.stop()

        XCTAssertNil(session.activeRecord)
        XCTAssertFalse(controller.isRunning(processIdentifier: 1001), "停后进程零残留")
        XCTAssertFalse(watcher.isRunning, "停后监听零残留")
        XCTAssertEqual(controller.stopCount, 1)
        XCTAssertEqual(watcher.stopCount, 1)
        assertLogContains(logStore, source: .lifecycle, needle: "stopped")

        // 幂等：再次 stop 不重复调用停机面；停后触发监听/手动重载均无副作用。
        session.stop()
        watcher.trigger(["manifest.json"])
        let outcome = session.handleDirectoryChange(["manifest.json"])
        guard case .noActiveSession = outcome else {
            XCTFail("停后重载应为空转，实际：\(outcome)")
            return
        }
        XCTAssertEqual(controller.stopCount, 1, "幂等 stop 不得重复停进程")
        XCTAssertEqual(watcher.stopCount, 1, "幂等 stop 不得重复停监听")
        XCTAssertEqual(controller.launchCount, 1, "停后不得再拉起进程")
    }

    // MARK: dev 子命令解析与帮助

    func testDevCommandParsingHelpAndArgumentErrors() throws {
        let tool = PackageTool(hostArchitecture: hostArchitecture)

        XCTAssertEqual(try PackageTool.parseArguments(["dev", "pkg-dir"]), .dev(directory: "pkg-dir"))
        XCTAssertEqual(try PackageTool.parseArguments(["dev", "--help"]), .help)
        XCTAssertEqual(try PackageTool.parseArguments(["dev", "help"]), .help)

        assertThrowsToolError("argumentError") { try PackageTool.parseArguments(["dev"]) }
        assertThrowsToolError("argumentError") { try PackageTool.parseArguments(["dev", "a", "b"]) }
        assertThrowsToolError("argumentError") { try PackageTool.parseArguments(["dev", "--bogus"]) }
        assertThrowsToolError("argumentError") { try PackageTool.parseArguments(["dev", ""]) }
        assertThrowsToolError("argumentError") { try tool.run(arguments: ["dev"]) }

        XCTAssertTrue(PackageTool.usageText.contains("dev <dir>"), "帮助文本须含 dev 行：\(PackageTool.usageText)")
        let helpOutput = try tool.run(arguments: ["--help"])
        XCTAssertTrue(helpOutput.contains("dev <dir>"), helpOutput)
    }
}
