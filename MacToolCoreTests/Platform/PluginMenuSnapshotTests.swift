//
// PluginMenuSnapshotTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T40 动态菜单快照与宿主命令入口单元测试（docs/plugin-implementation-tasks.md T40）：
// - 快照规则全表（纯模型）：保留排除、缺失命令排除、重复命令裁决、
//   快捷键冲突裁决、未激活禁用原因、排序确定性、位置分区；
// - 宿主入口（假激活器）：休眠插件调用先激活后执行（次序断言）、已激活
//   直执、激活失败不执行、缺省执行实现诚实拒绝、重复调用幂等、
//   关闭后拒绝、未经 bootstrap 的单插件装配；
// - 严禁真实 Task.sleep：全部时间由 VirtualClock 驱动；宿主用例以
//   ResourceCounter 断言结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

// MARK: - 文件级夹具辅助

private func t40PluginID(_ raw: String) throws -> PluginID {
    try PluginID(raw)
}

private func t40CommandID(_ raw: String) throws -> CommandID {
    try CommandID(raw)
}

/// 由声明构造清单（直接经强类型解码，不做语义校验，故可构造菜单引用
/// 未声明命令的防御性夹具，供快照构建器缺失排除规则测试）。
private func t40MakeManifest(
    pluginID: String,
    commands: [(id: String, title: String)],
    menus: [(location: String, command: String)]
) throws -> PluginManifest {
    let objectSchema: JSONValue = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false)
    ])
    let json: JSONValue = .object([
        "manifestVersion": .number(.int(1)),
        "id": .string(pluginID),
        "name": .string(pluginID),
        "version": .string("1.0.0"),
        "hostAPI": .string(">=1.0.0 <2.0.0"),
        "execution": .object([
            "mode": .string("inProcess"),
            "module": .string("MenuTestModule"),
            "entrySymbol": .string("menu_test_entry")
        ]),
        "activation": .array([.string("onStartup")]),
        "capabilities": .array([]),
        "requires": .array([]),
        "provides": .array([]),
        "contributions": .object([
            "commands": .array(commands.map { command in
                .object([
                    "id": .string(command.id),
                    "title": .string(command.title),
                    "inputSchema": objectSchema,
                    "outputSchema": objectSchema
                ])
            }),
            "menus": .array(menus.map { menu in
                .object([
                    "location": .string(menu.location),
                    "command": .string(menu.command)
                ])
            })
        ])
    ])
    return try PluginManifest(json: json, path: .root)
}

// MARK: - 快照模型测试

final class PluginMenuSnapshotTests: XCTestCase {
    private func entry(
        in snapshot: PluginMenuSnapshot, pluginID: String, commandID: String
    ) -> PluginMenuEntry? {
        snapshot.entries.first {
            $0.pluginID.rawValue == pluginID && $0.commandID.rawValue == commandID
        }
    }

    /// 宿主保留命令 ID：条目绝不进入快照，且计数诊断与排除明细记录原因。
    func testReservedCommandExcludedAndCounted() throws {
        let pluginID = "com.example.alpha"
        let commandID = "com.example.alpha.run"
        let manifest = try t40MakeManifest(
            pluginID: pluginID,
            commands: [(commandID, "运行")],
            menus: [("tools", commandID)]
        )
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [try t40CommandID(commandID)],
            activatedPluginIDs: [try t40PluginID(pluginID)]
        )

        XCTAssertTrue(snapshot.isEmpty)
        XCTAssertEqual(snapshot.entries, [])
        XCTAssertEqual(snapshot.diagnostics.reservedConflictCount, 1)
        XCTAssertEqual(snapshot.diagnostics.commandMissingCount, 0)
        XCTAssertEqual(snapshot.diagnostics.exclusions, [
            PluginMenuExclusion(
                pluginID: try t40PluginID(pluginID),
                commandID: try t40CommandID(commandID),
                location: "tools",
                reason: .reservedConflict
            )
        ])
    }

    /// 菜单引用本清单未声明命令：条目排除并记诊断；已声明条目正常进入。
    func testMissingCommandExcludedAndCounted() throws {
        let pluginID = "com.example.alpha"
        let commandID = "com.example.alpha.run"
        let ghostID = "com.example.alpha.ghost"
        let manifest = try t40MakeManifest(
            pluginID: pluginID,
            commands: [(commandID, "运行")],
            menus: [("tools", commandID), ("tools", ghostID)]
        )
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: [try t40PluginID(pluginID)]
        )

        XCTAssertEqual(snapshot.entries.map(\.commandID.rawValue), [commandID])
        XCTAssertEqual(snapshot.diagnostics.commandMissingCount, 1)
        XCTAssertEqual(snapshot.diagnostics.exclusions, [
            PluginMenuExclusion(
                pluginID: try t40PluginID(pluginID),
                commandID: try t40CommandID(ghostID),
                location: "tools",
                reason: .commandMissing
            )
        ])
    }

    /// 跨插件重复命令：仅排序首个可用条目可用，其余禁用（输入次序无关）。
    func testDuplicateCommandFirstSortedWins() throws {
        let sharedID = "com.example.shared.run"
        let alpha = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(sharedID, "甲命令")],
            menus: [("tools", sharedID)]
        )
        let beta = try t40MakeManifest(
            pluginID: "com.example.beta",
            commands: [(sharedID, "乙命令")],
            menus: [("tools", sharedID)]
        )
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [beta, alpha],
            reservedCommandIDs: [],
            activatedPluginIDs: [
                try t40PluginID("com.example.alpha"),
                try t40PluginID("com.example.beta")
            ]
        )

        XCTAssertEqual(snapshot.entries.count, 2)
        XCTAssertNil(entry(
            in: snapshot, pluginID: "com.example.alpha", commandID: sharedID
        )?.invalidReason)
        XCTAssertEqual(
            entry(in: snapshot, pluginID: "com.example.beta", commandID: sharedID)?.invalidReason,
            .duplicateCommand
        )
        XCTAssertEqual(snapshot.diagnostics.duplicateCommandCount, 1)
    }

    /// 重复命令的首个可用语义：排序首个插件未激活时，由首个已激活条目
    /// 胜出，未激活条目按 pluginNotActivated 记账（不产重复裁决）。
    func testDuplicateCommandFirstAvailableWinsWhenFirstInactive() throws {
        let sharedID = "com.example.shared.run"
        let alpha = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(sharedID, "甲命令")],
            menus: [("tools", sharedID)]
        )
        let beta = try t40MakeManifest(
            pluginID: "com.example.beta",
            commands: [(sharedID, "乙命令")],
            menus: [("tools", sharedID)]
        )
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [alpha, beta],
            reservedCommandIDs: [],
            activatedPluginIDs: [try t40PluginID("com.example.beta")]
        )

        XCTAssertNil(entry(
            in: snapshot, pluginID: "com.example.beta", commandID: sharedID
        )?.invalidReason)
        XCTAssertEqual(
            entry(in: snapshot, pluginID: "com.example.alpha", commandID: sharedID)?.invalidReason,
            .pluginNotActivated
        )
        XCTAssertEqual(snapshot.diagnostics.duplicateCommandCount, 0)
        XCTAssertEqual(snapshot.diagnostics.pluginNotActivatedCount, 1)
    }

    /// 快捷键重复：仅排序首个可用条目可用，其余 shortcutConflict 禁用。
    func testShortcutConflictFirstWins() throws {
        let alphaRun = "com.example.alpha.run"
        let betaRun = "com.example.beta.run"
        let alpha = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(alphaRun, "甲运行")],
            menus: [("tools", alphaRun)]
        )
        let beta = try t40MakeManifest(
            pluginID: "com.example.beta",
            commands: [(betaRun, "乙运行")],
            menus: [("tools", betaRun)]
        )
        let key = PluginMenuKeyEquivalent(key: "k", modifiers: .command)
        let alphaKeyID = try t40CommandID(alphaRun)
        let betaKeyID = try t40CommandID(betaRun)
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [beta, alpha],
            reservedCommandIDs: [],
            activatedPluginIDs: [
                try t40PluginID("com.example.alpha"),
                try t40PluginID("com.example.beta")
            ],
            keyEquivalents: [alphaKeyID: key, betaKeyID: key]
        )

        XCTAssertNil(entry(
            in: snapshot, pluginID: "com.example.alpha", commandID: alphaRun
        )?.invalidReason)
        XCTAssertEqual(
            entry(in: snapshot, pluginID: "com.example.beta", commandID: betaRun)?.invalidReason,
            .shortcutConflict
        )
        XCTAssertEqual(snapshot.diagnostics.shortcutConflictCount, 1)
        XCTAssertEqual(
            entry(in: snapshot, pluginID: "com.example.alpha", commandID: alphaRun)?.keyEquivalent,
            key
        )
    }

    /// 快捷键裁决不被未激活条目消耗：排序更靠前的未激活条目不占快捷键位。
    func testShortcutNotConsumedByInactivePlugin() throws {
        let gammaRun = "com.example.aardvark.run"
        let alphaRun = "com.example.alpha.run"
        let gamma = try t40MakeManifest(
            pluginID: "com.example.aardvark",
            commands: [(gammaRun, "前置运行")],
            menus: [("tools", gammaRun)]
        )
        let alpha = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(alphaRun, "甲运行")],
            menus: [("tools", alphaRun)]
        )
        let key = PluginMenuKeyEquivalent(key: "k", modifiers: .command)
        let gammaKeyID = try t40CommandID(gammaRun)
        let alphaKeyID = try t40CommandID(alphaRun)
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [alpha, gamma],
            reservedCommandIDs: [],
            activatedPluginIDs: [try t40PluginID("com.example.alpha")],
            keyEquivalents: [gammaKeyID: key, alphaKeyID: key]
        )

        XCTAssertEqual(
            entry(in: snapshot, pluginID: "com.example.aardvark", commandID: gammaRun)?.invalidReason,
            .pluginNotActivated
        )
        XCTAssertNil(entry(
            in: snapshot, pluginID: "com.example.alpha", commandID: alphaRun
        )?.invalidReason)
        XCTAssertEqual(snapshot.diagnostics.shortcutConflictCount, 0)
    }

    /// 未激活插件条目保留展示但禁用，标题与快捷键原样保留并注明原因。
    func testNotActivatedEntryRetainedDisabled() throws {
        let pluginID = "com.example.alpha"
        let commandID = "com.example.alpha.run"
        let manifest = try t40MakeManifest(
            pluginID: pluginID,
            commands: [(commandID, "运行")],
            menus: [("tools", commandID)]
        )
        let key = PluginMenuKeyEquivalent(key: "r", modifiers: [.command, .option])
        let keyCommandID = try t40CommandID(commandID)
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: [],
            keyEquivalents: [keyCommandID: key]
        )

        XCTAssertEqual(snapshot.entries.count, 1)
        let stored = try XCTUnwrap(entry(
            in: snapshot, pluginID: pluginID, commandID: commandID
        ))
        XCTAssertEqual(stored.title, "运行")
        XCTAssertEqual(stored.invalidReason, .pluginNotActivated)
        XCTAssertFalse(stored.isEnabled)
        XCTAssertEqual(stored.keyEquivalent, key)
        XCTAssertEqual(snapshot.diagnostics.pluginNotActivatedCount, 1)
    }

    /// 构建结果与输入顺序无关：清单次序与菜单次序颠倒后两次构建全等。
    func testBuildDeterministicRegardlessOfInputOrder() throws {
        let alphaRun = "com.example.alpha.run"
        let betaRun = "com.example.beta.run"
        let alphaMenus: [(location: String, command: String)] = [
            ("tools", alphaRun), ("widgets", alphaRun)
        ]
        let alpha = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(alphaRun, "甲运行")],
            menus: alphaMenus
        )
        let alphaReversed = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(alphaRun, "甲运行")],
            menus: Array(alphaMenus.reversed())
        )
        let beta = try t40MakeManifest(
            pluginID: "com.example.beta",
            commands: [(betaRun, "乙运行")],
            menus: [("tools", betaRun)]
        )
        let activated: Set<PluginID> = [
            try t40PluginID("com.example.alpha"),
            try t40PluginID("com.example.beta")
        ]
        let alphaKeyID = try t40CommandID(alphaRun)
        let keyEquivalents = [
            alphaKeyID: PluginMenuKeyEquivalent(key: "a", modifiers: .command)
        ]

        let first = PluginMenuSnapshotBuilder.build(
            manifests: [alpha, beta],
            reservedCommandIDs: [],
            activatedPluginIDs: activated,
            keyEquivalents: keyEquivalents
        )
        let second = PluginMenuSnapshotBuilder.build(
            manifests: [beta, alphaReversed],
            reservedCommandIDs: [],
            activatedPluginIDs: activated,
            keyEquivalents: keyEquivalents
        )

        XCTAssertEqual(first, second)
        // 同一命令在两位置声明：按位置序首个胜出，后者 duplicateCommand。
        XCTAssertEqual(first.diagnostics.duplicateCommandCount, 1)
    }

    /// 位置分区：区段按位置升序，区内按（插件 ID, 命令 ID）升序。
    func testSectionsPartitionedAndSorted() throws {
        let alphaRun = "com.example.alpha.run"
        let betaRun = "com.example.beta.run"
        let betaExtra = "com.example.beta.extra"
        let gammaRun = "com.example.gamma.run"
        let alpha = try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [(alphaRun, "甲运行")],
            menus: [("tools", alphaRun)]
        )
        let beta = try t40MakeManifest(
            pluginID: "com.example.beta",
            commands: [(betaRun, "乙运行"), (betaExtra, "乙额外")],
            menus: [("widgets", betaExtra), ("tools", betaRun)]
        )
        let gamma = try t40MakeManifest(
            pluginID: "com.example.gamma",
            commands: [(gammaRun, "丙运行")],
            menus: [("widgets", gammaRun)]
        )
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [gamma, beta, alpha],
            reservedCommandIDs: [],
            activatedPluginIDs: [
                try t40PluginID("com.example.alpha"),
                try t40PluginID("com.example.beta"),
                try t40PluginID("com.example.gamma")
            ]
        )

        XCTAssertEqual(snapshot.sections.map(\.location), ["tools", "widgets"])
        XCTAssertEqual(
            snapshot.sections[0].entries.map(\.pluginID.rawValue),
            ["com.example.alpha", "com.example.beta"]
        )
        XCTAssertEqual(
            snapshot.sections[1].entries.map(\.pluginID.rawValue),
            ["com.example.beta", "com.example.gamma"]
        )
        XCTAssertEqual(snapshot.enabledEntryCount, 4)
    }

    /// 空输入得到空快照且诊断计数全零。
    func testEmptyInputProducesEmptySnapshot() throws {
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [],
            reservedCommandIDs: [],
            activatedPluginIDs: []
        )

        XCTAssertTrue(snapshot.isEmpty)
        XCTAssertEqual(snapshot.entries, [])
        XCTAssertEqual(snapshot.diagnostics, PluginMenuDiagnostics())
    }

    /// 快捷键值归一化：大小写不敏感、单字符口径明确。
    func testKeyEquivalentNormalization() {
        let upper = PluginMenuKeyEquivalent(key: "K", modifiers: .command)
        let lower = PluginMenuKeyEquivalent(key: "k", modifiers: .command)

        XCTAssertEqual(upper, lower)
        XCTAssertTrue(upper.isWellFormed)
        XCTAssertFalse(
            PluginMenuKeyEquivalent(key: "kk", modifiers: .command).isWellFormed
        )
    }
}

// MARK: - 宿主命令入口测试替身

/// T07 VirtualClock 到 OperationClock 的适配器（同 T39 口径）。
private struct T40OperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T40DeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private final class T40DeadlineHandle: OperationDeadlineHandle, @unchecked Sendable {
    private let timer: VirtualTimerHandle

    init(timer: VirtualTimerHandle) { self.timer = timer }

    func cancel() { timer.cancel() }
}

/// 虚拟时钟的 PluginPlatformClock 适配器（同 T39 口径，绝不真实等待）。
private struct T40VirtualPlatformClock: PluginPlatformClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func sleep(untilMilliseconds deadline: Int64) async {
        await clock.armSleep(untilMilliseconds: deadline).wait()
    }
}

/// 假激活器：记录 activate/deactivate/execute 次序事件，可注入激活
/// 失败集合；激活登记 .task 计数，停用核销（资源归零断言用）。
private final class T40FakeActivator: PluginPlatformActivator, @unchecked Sendable {
    private let counter: ResourceCounter
    private let lock = NSLock()
    private var eventsStorage: [String] = []
    private var failingActivationIDs: Set<String>

    init(counter: ResourceCounter, failingActivationIDs: Set<String> = []) {
        self.counter = counter
        self.failingActivationIDs = failingActivationIDs
    }

    /// 事件次序（activate:/execute:/deactivate: 前缀 + 原始 ID）。
    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return eventsStorage
    }

    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        lock.lock()
        eventsStorage.append("activate:\(pluginID.rawValue)")
        let failing = failingActivationIDs.contains(pluginID.rawValue)
        lock.unlock()
        guard !failing else {
            throw PluginError.businessFailure("假激活失败")
        }
        counter.acquire(.task, identifier: pluginID.rawValue)
    }

    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        lock.lock()
        eventsStorage.append("deactivate:\(pluginID.rawValue)")
        lock.unlock()
        counter.release(.task, identifier: pluginID.rawValue)
    }

    func executeCommand(pluginID: PluginID, commandID: CommandID) async throws {
        lock.lock()
        eventsStorage.append(
            "execute:\(pluginID.rawValue):\(commandID.rawValue)"
        )
        lock.unlock()
    }
}

/// 仅实现启停、不实现命令执行的激活器：用于验证缺省执行实现拒绝。
private final class T40DefaultSeamActivator: PluginPlatformActivator,
    @unchecked Sendable {
    private let counter: ResourceCounter
    private let lock = NSLock()
    private var activatedStorage: [String] = []

    init(counter: ResourceCounter) { self.counter = counter }

    var activatedOrder: [String] {
        lock.lock()
        defer { lock.unlock() }
        return activatedStorage
    }

    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        lock.lock()
        activatedStorage.append(pluginID.rawValue)
        lock.unlock()
        counter.acquire(.task, identifier: pluginID.rawValue)
    }

    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        counter.release(.task, identifier: pluginID.rawValue)
    }
}

/// 假完整性验证器：恒已验签通过（记录核验次序）。
private final class T40FakeVerifier: PluginPackageVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private var verifiedStorage: [String] = []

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
        lock.lock()
        verifiedStorage.append(manifest.id.rawValue)
        lock.unlock()
        return PackageVerificationReport(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            fileCount: 2,
            totalByteCount: 0,
            mode: mode,
            signatureStatus: .verified(algorithm: "t40-fake"),
            hostArchitecture: "macos-arm64",
            declaredArchitectures: ["macos-arm64"]
        )
    }
}

/// 内存诊断汇。
private final class T40RecordingDiagnostics: PluginPlatformDiagnosticsSink,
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

    func contains(
        stage: PluginPlatformDiagnosticStage, pluginID: String? = nil
    ) -> Bool {
        events.contains { event in
            event.stage == stage
                && (pluginID == nil || event.pluginID?.rawValue == pluginID)
        }
    }
}

// MARK: - 宿主命令入口测试

final class PluginMenuCommandInvocationTests: XCTestCase {
    private let platformPrefix = "platform"

    // MARK: 夹具构造

    private func makeRecord(
        id: String, version: String = "1.0.0", enabled: Bool = true
    ) throws -> ManagedPluginRecord {
        try ManagedPluginRecord(
            pluginID: try t40PluginID(id),
            activeVersion: try SemanticVersion(parsing: version),
            enabledIntent: enabled,
            grantedCapabilities: [],
            configurationMetadata: .object([:]),
            updatedAtMilliseconds: 0
        )
    }

    /// 完整性可通过的包清单 JSON（键集与口径对齐 T39 包夹具）。
    private func packageManifestJSONValue(
        pluginID: String, commandID: String
    ) -> JSONValue {
        let objectSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false)
        ])
        return .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID),
            "name": .string("菜单测试插件"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("MenuTestModule"),
                "entrySymbol": .string("menu_test_entry")
            ]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string(commandID),
                    "title": .string("测试命令"),
                    "inputSchema": objectSchema,
                    "outputSchema": objectSchema
                ])]),
                "menus": .array([.object([
                    "location": .string("tools"),
                    "command": .string(commandID)
                ])])
            ])
        ])
    }

    private func integrityJSONValue(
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

    private func writePackage(
        _ storage: TemporaryPluginStorage, pluginID: String, commandID: String
    ) throws {
        let manifestValue = packageManifestJSONValue(
            pluginID: pluginID, commandID: commandID
        )
        let issues = ManifestValidator.validateManifest(json: manifestValue)
        XCTAssertTrue(
            issues.isEmpty,
            "夹具清单应通过冻结校验（问题数 \(issues.count)）：\(pluginID)"
        )
        let manifestText = StrictJSON.encodeString(manifestValue)
        let directory = "\(platformPrefix)/packages/\(pluginID)/1.0.0"
        try storage.write(
            Data(manifestText.utf8), to: "\(directory)/manifest.json"
        )
        let integrityText = StrictJSON.encodeString(
            integrityJSONValue(manifestText: manifestText, pluginID: pluginID)
        )
        try storage.write(
            Data(integrityText.utf8), to: "\(directory)/integrity.json"
        )
    }

    /// 组装宿主：目录由调用方预注册，激活器/记录/包按需注入。
    private func makeHost<A: PluginPlatformActivator>(
        catalog: PluginCatalog,
        activator: A,
        counter: ResourceCounter,
        records: [ManagedPluginRecord] = [],
        packages: [(pluginID: String, commandID: String)] = []
    ) throws -> (
        host: PluginPlatformHost,
        storage: TemporaryPluginStorage,
        clock: VirtualClock,
        diagnostics: T40RecordingDiagnostics
    ) {
        let storage = try TemporaryPluginStorage(counter: counter)
        let clock = VirtualClock()
        for package in packages {
            try writePackage(
                storage, pluginID: package.pluginID, commandID: package.commandID
            )
        }
        let store = PluginManagementStore(
            backend: InMemoryPluginManagementBackend(),
            clock: T40OperationClock(clock: clock)
        )
        let suppliedIDs = Set(records.map(\.pluginID))
        let registeredRecords = try catalog.allManifests.filter { !suppliedIDs.contains($0.id) }.map {
            try ManagedPluginRecord(pluginID: $0.id, activeVersion: $0.version, enabledIntent: true,
                grantedCapabilities: [], configurationMetadata: .object([:]), updatedAtMilliseconds: 0)
        }
        _ = try store.save(records: records + registeredRecords)
        let diagnostics = T40RecordingDiagnostics()
        let host = PluginPlatformHost(
            platformDirectory: storage.rootDirectoryURL
                .appendingPathComponent(platformPrefix, isDirectory: true),
            catalog: catalog,
            managementStore: store,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: T40FakeVerifier(),
            verificationMode: .development,
            activator: activator,
            diagnostics: diagnostics,
            clock: T40VirtualPlatformClock(clock: clock)
        )
        return (host, storage, clock, diagnostics)
    }

    /// 目录直注册夹具：清单直接登记目录、插件处于休眠（未激活）。
    private func makeCatalogFixture(
        manifests: [PluginManifest],
        activatorFailures: Set<String> = []
    ) throws -> (
        host: PluginPlatformHost,
        activator: T40FakeActivator,
        storage: TemporaryPluginStorage,
        counter: ResourceCounter,
        diagnostics: T40RecordingDiagnostics
    ) {
        let counter = ResourceCounter()
        let catalog = PluginCatalog()
        for manifest in manifests {
            try catalog.register(manifest)
        }
        let activator = T40FakeActivator(
            counter: counter, failingActivationIDs: activatorFailures
        )
        let built = try makeHost(
            catalog: catalog, activator: activator, counter: counter
        )
        return (built.host, activator, built.storage, counter, built.diagnostics)
    }

    private func finish(_ storage: TemporaryPluginStorage, _ counter: ResourceCounter) {
        storage.cleanup()
        assertNoLeaks(counter)
    }

    /// 断言 closure 抛出指定类别的 PluginError（结构化透传断言）。
    private func assertPluginError(
        _ kind: PlatformErrorKind,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("应抛 PluginError（\(kind.rawValue)）", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, "\(error)", file: file, line: line)
        } catch {
            XCTFail(
                "应抛 PluginError（\(kind.rawValue)），实际 \(error)",
                file: file, line: line
            )
        }
    }

    private func alphaManifest() throws -> PluginManifest {
        try t40MakeManifest(
            pluginID: "com.example.alpha",
            commands: [("com.example.alpha.run", "运行")],
            menus: [("tools", "com.example.alpha.run")]
        )
    }

    private func betaManifest() throws -> PluginManifest {
        try t40MakeManifest(
            pluginID: "com.example.beta",
            commands: [("com.example.beta.run", "运行")],
            menus: [("tools", "com.example.beta.run")]
        )
    }

    // MARK: - 用例

    /// 休眠插件调用：先激活后执行（假激活器次序断言）。
    func testInvoke_dormantActivatesThenExecutes() async throws {
        let fixture = try makeCatalogFixture(manifests: [alphaManifest()])
        let commandID = try t40CommandID("com.example.alpha.run")

        try await fixture.host.invokeCommand(commandID: commandID)

        XCTAssertEqual(fixture.activator.events, [
            "activate:com.example.alpha",
            "execute:com.example.alpha:com.example.alpha.run"
        ])
        let activatedAfterInvoke = await fixture.host.activatedPluginIDs()
        XCTAssertEqual(
            activatedAfterInvoke.map(\.rawValue),
            ["com.example.alpha"]
        )

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture.storage, fixture.counter)
    }

    /// 已激活插件直执：不重复激活（单插件入口先行激活后调用命令）。
    func testInvoke_alreadyActivatedExecutesWithoutReactivating() async throws {
        let fixture = try makeCatalogFixture(manifests: [alphaManifest()])
        let pluginID = try t40PluginID("com.example.alpha")
        let commandID = try t40CommandID("com.example.alpha.run")

        try await fixture.host.activatePlugin(pluginID: pluginID)
        try await fixture.host.invokeCommand(commandID: commandID)

        XCTAssertEqual(fixture.activator.events, [
            "activate:com.example.alpha",
            "execute:com.example.alpha:com.example.alpha.run"
        ])

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture.storage, fixture.counter)
    }

    /// 激活失败结构化透传且不执行命令；其余插件状态不受影响。
    func testInvoke_activationFailureDoesNotExecuteOrAffectOthers() async throws {
        let fixture = try makeCatalogFixture(
            manifests: [alphaManifest(), betaManifest()],
            activatorFailures: ["com.example.alpha"]
        )
        let alphaCommand = try t40CommandID("com.example.alpha.run")
        let betaID = try t40PluginID("com.example.beta")

        await assertPluginError(.businessFailure) {
            try await fixture.host.invokeCommand(commandID: alphaCommand)
        }
        XCTAssertEqual(fixture.activator.events, ["activate:com.example.alpha"])
        let activatedAfterFailure = await fixture.host.activatedPluginIDs()
        XCTAssertEqual(activatedAfterFailure, [])
        XCTAssertTrue(fixture.diagnostics.contains(
            stage: .activationFailed, pluginID: "com.example.alpha"
        ))

        // 失败不改变其余插件状态：乙插件仍可正常激活。
        try await fixture.host.activatePlugin(pluginID: betaID)
        let activatedAfterBeta = await fixture.host.activatedPluginIDs()
        XCTAssertEqual(
            activatedAfterBeta.map(\.rawValue),
            ["com.example.beta"]
        )

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture.storage, fixture.counter)
    }

    /// 未知命令：invalidState 拒绝，不激活、不执行。
    func testInvoke_unknownCommandThrowsInvalidState() async throws {
        let fixture = try makeCatalogFixture(manifests: [alphaManifest()])
        let ghost = try t40CommandID("com.example.alpha.ghost")

        await assertPluginError(.invalidState) {
            try await fixture.host.invokeCommand(commandID: ghost)
        }
        XCTAssertEqual(fixture.activator.events, [])

        finish(fixture.storage, fixture.counter)
    }

    /// 缺省执行实现诚实拒绝 dependencyUnavailable（禁止假成功）：
    /// 休眠激活仍发生，随后执行被结构化拒绝。
    func testInvoke_defaultSeamHonestlyRejects() async throws {
        let counter = ResourceCounter()
        let catalog = PluginCatalog()
        try catalog.register(alphaManifest())
        let activator = T40DefaultSeamActivator(counter: counter)
        let built = try makeHost(
            catalog: catalog, activator: activator, counter: counter
        )
        let commandID = try t40CommandID("com.example.alpha.run")

        await assertPluginError(.dependencyUnavailable) {
            try await built.host.invokeCommand(commandID: commandID)
        }
        XCTAssertEqual(activator.activatedOrder, ["com.example.alpha"])
        let activatedAfterDefaultSeam = await built.host.activatedPluginIDs()
        XCTAssertEqual(
            activatedAfterDefaultSeam.map(\.rawValue),
            ["com.example.alpha"]
        )

        _ = await built.host.shutdown(deadlineMilliseconds: 1_000)
        finish(built.storage, counter)
    }

    /// 单插件激活幂等：重复调用不重复激活。
    func testActivatePlugin_idempotent() async throws {
        let fixture = try makeCatalogFixture(manifests: [alphaManifest()])
        let pluginID = try t40PluginID("com.example.alpha")

        try await fixture.host.activatePlugin(pluginID: pluginID)
        try await fixture.host.activatePlugin(pluginID: pluginID)

        XCTAssertEqual(fixture.activator.events, ["activate:com.example.alpha"])

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        finish(fixture.storage, fixture.counter)
    }

    /// 未登记插件单插件激活：invalidState 拒绝且无副作用。
    func testActivatePlugin_unknownThrowsInvalidState() async throws {
        let counter = ResourceCounter()
        let activator = T40FakeActivator(counter: counter)
        let built = try makeHost(
            catalog: PluginCatalog(), activator: activator, counter: counter
        )
        let pluginID = try t40PluginID("com.example.alpha")

        await assertPluginError(.invalidState) {
            try await built.host.activatePlugin(pluginID: pluginID)
        }
        XCTAssertEqual(activator.events, [])

        finish(built.storage, counter)
    }

    /// 关闭后命令入口拒绝：invalidState，不再激活、不执行。
    func testInvoke_afterShutdownRejected() async throws {
        let fixture = try makeCatalogFixture(manifests: [alphaManifest()])
        let commandID = try t40CommandID("com.example.alpha.run")

        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        await assertPluginError(.invalidState) {
            try await fixture.host.invokeCommand(commandID: commandID)
        }
        XCTAssertEqual(fixture.activator.events, [])

        finish(fixture.storage, fixture.counter)
    }

    /// bootstrap 已激活的插件：命令入口直执不重复激活（主线集成）。
    func testBootstrapThenInvoke_doesNotReactivate() async throws {
        let pluginID = "com.example.alpha"
        let commandID = "com.example.alpha.run"
        let counter = ResourceCounter()
        let activator = T40FakeActivator(counter: counter)
        let built = try makeHost(
            catalog: PluginCatalog(),
            activator: activator,
            counter: counter,
            records: [try makeRecord(id: pluginID)],
            packages: [(pluginID: pluginID, commandID: commandID)]
        )
        let report = await built.host.bootstrap()
        XCTAssertEqual(report.activatedPluginIDs.map(\.rawValue), [pluginID])

        try await built.host.invokeCommand(commandID: try t40CommandID(commandID))

        XCTAssertEqual(activator.events, [
            "activate:com.example.alpha",
            "execute:com.example.alpha:com.example.alpha.run"
        ])

        _ = await built.host.shutdown(deadlineMilliseconds: 1_000)
        finish(built.storage, counter)
    }

    /// 未经 bootstrap：命令调用经单插件装配路径定位、注册并激活后执行。
    func testInvoke_assemblesDormantPluginWithoutBootstrap() async throws {
        let pluginID = "com.example.alpha"
        let commandID = "com.example.alpha.run"
        let counter = ResourceCounter()
        let catalog = PluginCatalog()
        let activator = T40FakeActivator(counter: counter)
        let built = try makeHost(
            catalog: catalog,
            activator: activator,
            counter: counter,
            records: [try makeRecord(id: pluginID)],
            packages: [(pluginID: pluginID, commandID: commandID)]
        )
        XCTAssertNil(catalog.manifest(for: try t40PluginID(pluginID)))

        try await built.host.invokeCommand(commandID: try t40CommandID(commandID))

        XCTAssertEqual(activator.events, [
            "activate:com.example.alpha",
            "execute:com.example.alpha:com.example.alpha.run"
        ])
        XCTAssertNotNil(catalog.manifest(for: try t40PluginID(pluginID)))

        _ = await built.host.shutdown(deadlineMilliseconds: 1_000)
        finish(built.storage, counter)
    }

    /// 用户停用意图不被休眠激活覆盖：单插件激活以 invalidState 拒绝。
    func testActivatePlugin_disabledIntentRejected() async throws {
        let pluginID = "com.example.alpha"
        let counter = ResourceCounter()
        let activator = T40FakeActivator(counter: counter)
        let built = try makeHost(
            catalog: PluginCatalog(),
            activator: activator,
            counter: counter,
            records: [try makeRecord(id: pluginID, enabled: false)],
            packages: [(pluginID: pluginID, commandID: "com.example.alpha.run")]
        )

        await assertPluginError(.invalidState) {
            try await built.host.activatePlugin(pluginID: try t40PluginID(pluginID))
        }
        XCTAssertEqual(activator.events, [])

        finish(built.storage, counter)
    }
}
