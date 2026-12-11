import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

/// 进程内装配测试（路线 A）：在临时平台目录中复刻宿主生产装配的最小输入
/// （packages 目录 + plugin-management.json），断言
/// 「记录启用意图 → 菜单快照含可用条目」的装配链路与生产宿主口径一致。
///
/// 为什么不做 XCUITest 点击状态栏：实测 XCUITest 枚举不到生产宿主的
/// NSStatusItem（元素树无 statusBars），osascript 桥接在当前会话上下文
/// 拿不到 menu bar 2。宿主自身的菜单点击测试走 TestHost 的
/// --ui-test-open-menu 直开分支，生产宿主无此分支。
/// 本测试验证的是同一条装配链路的逻辑结果（菜单快照），
/// 完整性由 MacToolPluginTool verify 已在打包期覆盖。
final class VoiceInputPlatformTests: XCTestCase {
    private let pluginID = "com.folo.voiceinput"
    private let pluginVersion = VoiceInputCatalog.version

    /// 固定时钟替身：管理存储 upsert 只读毫秒时间戳，期限回调不触发。
    private final class FixedClock: OperationClock, @unchecked Sendable {
        var nowMilliseconds: Int64 { 1_700_000_000_000 }
        func scheduleDeadline(
            deadlineMilliseconds: Int64,
            identifier: String,
            fire: @escaping @Sendable () -> Void
        ) -> any OperationDeadlineHandle {
            NoopDeadlineHandle()
        }
    }
    private struct NoopDeadlineHandle: OperationDeadlineHandle {
        func cancel() {}
    }

    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceinput-platform-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    /// 正向：启用意图为真 → 快照含两条可用菜单条目。
    func testEnabledIntentProducesEnabledMenuEntries() throws {
        let manifest = try VoiceInputCatalog.manifest()
        try preseed(manifest: manifest, enabledIntent: true)

        let store = PluginManagementStore(directory: tmpRoot, clock: FixedClock())
        let records = try store.allRecords()
        XCTAssertEqual(records.map(\.pluginID.rawValue), [pluginID])
        XCTAssertEqual(records.first?.enabledIntent, true)

        let catalog = try PluginCatalog(manifests: [manifest])
        let enabled = Set(records.filter(\.enabledIntent).map(\.pluginID))
        let pluginIDValue = try PluginID(pluginID)
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: catalog.allManifests,
            reservedCommandIDs: [],
            activatedPluginIDs: [pluginIDValue],
            enabledPluginIDs: enabled)

        XCTAssertFalse(snapshot.isEmpty)
        XCTAssertEqual(snapshot.sections.count, 1)
        let section = try XCTUnwrap(snapshot.sections.first)
        XCTAssertEqual(section.location, "native-voiceinput")
        XCTAssertEqual(section.entries.map(\.title), ["打开面板", "语音输入设置…"])
        XCTAssertTrue(section.entries.allSatisfy({ $0.isEnabled && $0.invalidReason == nil }))
        XCTAssertEqual(snapshot.enabledEntryCount, 2)
    }

    /// 宿主管理：清单声明 manage 命令且不进菜单（菜单条目数不变）。
    func testManifestDeclaresManageCommandOutsideMenus() throws {
        let manifest = try VoiceInputCatalog.manifest()
        let manageID = "\(pluginID).\(VoiceInputCatalog.manageActionID)"
        XCTAssertTrue(manifest.contributions.commands.contains { $0.id.rawValue == manageID })
        XCTAssertFalse(manifest.contributions.menus.contains { $0.command.rawValue == manageID })
        XCTAssertEqual(manifest.contributions.menus.count, 2)
    }

    /// 负向：启用意图为假 → 条目保留展示但禁用，原因是 pluginNotActivated。
    func testDisabledIntentDisablesMenuEntries() throws {
        let manifest = try VoiceInputCatalog.manifest()
        try preseed(manifest: manifest, enabledIntent: false)

        let store = PluginManagementStore(directory: tmpRoot, clock: FixedClock())
        let records = try store.allRecords()
        XCTAssertEqual(records.first?.enabledIntent, false)

        let catalog = try PluginCatalog(manifests: [manifest])
        let enabled = Set(records.filter(\.enabledIntent).map(\.pluginID))
        let pluginIDValue = try PluginID(pluginID)
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: catalog.allManifests,
            reservedCommandIDs: [],
            activatedPluginIDs: [pluginIDValue],
            enabledPluginIDs: enabled)

        let entries = snapshot.sections.flatMap(\.entries)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.allSatisfy { !$0.isEnabled && $0.invalidReason == .pluginNotActivated })
        XCTAssertEqual(snapshot.enabledEntryCount, 0)
    }

    /// 在临时平台目录写出生产口径的最小输入：packages/<ID>/<版本>/manifest.json
    /// 与 plugin-management.json（一条记录）。完整性清单不在装配快照的读取面，
    /// 打包期完整性已由 MacToolPluginTool verify 覆盖，本处不重复。
    private func preseed(manifest: PluginManifest, enabledIntent: Bool) throws {
        let fm = FileManager.default
        let packageDir = tmpRoot
            .appendingPathComponent("packages/\(pluginID)/\(pluginVersion)", isDirectory: true)
        try fm.createDirectory(at: packageDir, withIntermediateDirectories: true)
        let manifestData = Data(StrictJSON.encode(manifest.jsonRepresentation))
        try manifestData.write(to: packageDir.appendingPathComponent("manifest.json"))

        let record: [String: Any] = [
            "activeVersion": pluginVersion,
            "configurationMetadata": [String: Any](),
            "enabledIntent": enabledIntent,
            "grantedCapabilities": ["input.post", "bluetooth.access", "audio.output", "keychain.write"],
            "pluginID": pluginID,
            "schemaVersion": 1,
            "updatedAtMilliseconds": Int64(1_700_000_000_000),
        ]
        let payload: [String: Any] = ["records": [record], "schemaVersion": 1]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: tmpRoot.appendingPathComponent("plugin-management.json"))
    }
}
