import Foundation
@testable import MacTool
import PluginSDK
import PluginUI
import XCTest

/// 状态栏插件菜单折叠口径：顶级菜单按插件分组（多命令插件进子菜单、
/// 单命令插件平铺），分组本身是纯函数，在此单测顺序与合并规则；
/// AppKit 子菜单装配由宿主构建与人工验收覆盖。
@MainActor
final class PluginMenuBuilderTests: XCTestCase {
    private func entry(
        plugin: String, command: String, title: String, location: String
    ) throws -> PluginMenuEntry {
        PluginMenuEntry(
            commandID: try CommandID(command),
            pluginID: try PluginID(plugin),
            title: title,
            location: location,
            keyEquivalent: nil,
            invalidReason: nil
        )
    }

    func testGroupsByPluginPreservingSnapshotOrder() throws {
        let alpha = "com.example.alpha"
        let beta = "com.example.beta"
        let snapshot = PluginMenuSnapshot(
            sections: [
                PluginMenuSection(location: "native-alpha", entries: [
                    try entry(plugin: alpha, command: alpha + ".open", title: "开始 Alpha…", location: "native-alpha"),
                    try entry(plugin: alpha, command: alpha + ".editor", title: "Alpha 编辑器…", location: "native-alpha"),
                ]),
                PluginMenuSection(location: "tools", entries: [
                    try entry(plugin: beta, command: beta + ".open", title: "打开 Beta", location: "tools"),
                ]),
            ],
            diagnostics: PluginMenuDiagnostics()
        )

        let groups = PluginMenuBuilder.groupedEntries(in: snapshot)

        XCTAssertEqual(groups.map { $0.pluginID.rawValue }, [alpha, beta])
        XCTAssertEqual(groups.map { $0.entries.map(\.title) }, [
            ["开始 Alpha…", "Alpha 编辑器…"],
            ["打开 Beta"],
        ])
    }

    func testSamePluginAcrossSectionsMergesIntoOneGroup() throws {
        let alpha = "com.example.alpha"
        let beta = "com.example.beta"
        let snapshot = PluginMenuSnapshot(
            sections: [
                PluginMenuSection(location: "tools", entries: [
                    try entry(plugin: alpha, command: alpha + ".open", title: "打开 Alpha", location: "tools"),
                    try entry(plugin: beta, command: beta + ".open", title: "打开 Beta", location: "tools"),
                ]),
                PluginMenuSection(location: "widgets", entries: [
                    try entry(plugin: alpha, command: alpha + ".settings", title: "Alpha 设置…", location: "widgets"),
                ]),
            ],
            diagnostics: PluginMenuDiagnostics()
        )

        let groups = PluginMenuBuilder.groupedEntries(in: snapshot)

        XCTAssertEqual(groups.map { $0.pluginID.rawValue }, [alpha, beta])
        XCTAssertEqual(groups.first?.entries.map(\.title), ["打开 Alpha", "Alpha 设置…"])
    }

    func testEmptySnapshotProducesNoGroups() {
        let snapshot = PluginMenuSnapshot(sections: [], diagnostics: PluginMenuDiagnostics())
        XCTAssertTrue(PluginMenuBuilder.groupedEntries(in: snapshot).isEmpty)
    }

    // MARK: - 状态栏菜单自定义（折叠跟随/覆盖、两级展示、顺序、持久化）

    func testCollapsedFollowsGlobalUnlessOverridden() throws {
        let alpha = try PluginID("com.example.alpha")
        var customization = StatusMenuCustomization()
        XCTAssertTrue(customization.isCollapsed(alpha))

        customization.defaultCollapsed = false
        XCTAssertFalse(customization.isCollapsed(alpha))

        customization.setCollapsed(true, pluginID: alpha)
        XCTAssertTrue(customization.isCollapsed(alpha))
        XCTAssertTrue(customization.hasCollapsedOverride(alpha))

        // 与全局默认相同即自动清除覆盖，回到跟随全局。
        customization.setCollapsed(false, pluginID: alpha)
        XCTAssertFalse(customization.hasCollapsedOverride(alpha))
        XCTAssertFalse(customization.isCollapsed(alpha))

        // 覆盖存在时改全局默认不影响该插件的有效值。
        customization.setCollapsed(true, pluginID: alpha)
        customization.defaultCollapsed = true
        XCTAssertTrue(customization.isCollapsed(alpha))
        customization.clearCollapsedOverride(pluginID: alpha)
        XCTAssertFalse(customization.hasCollapsedOverride(alpha))
        XCTAssertTrue(customization.isCollapsed(alpha))
    }

    func testVisibilityTogglesAtPluginAndCommandLevel() throws {
        let alpha = try PluginID("com.example.alpha")
        let command = try CommandID(alpha.rawValue + ".open")
        var customization = StatusMenuCustomization()
        XCTAssertTrue(customization.isPluginVisible(alpha))
        XCTAssertTrue(customization.isCommandVisible(command))

        customization.setPluginVisible(false, pluginID: alpha)
        customization.setCommandVisible(false, commandID: command)
        XCTAssertFalse(customization.isPluginVisible(alpha))
        XCTAssertFalse(customization.isCommandVisible(command))

        // 重复隐藏不产生重复项；恢复插件可见不连带恢复命令可见性。
        customization.setCommandVisible(false, commandID: command)
        XCTAssertEqual(customization.hiddenCommandIDs, [command.rawValue])
        customization.setPluginVisible(true, pluginID: alpha)
        XCTAssertTrue(customization.isPluginVisible(alpha))
        XCTAssertFalse(customization.isCommandVisible(command))
    }

    func testOrderedPluginIDsPrefersUserOrderAndAppendsUnlistedInInputOrder() throws {
        let alpha = try PluginID("com.example.alpha")
        let beta = try PluginID("com.example.beta")
        let charlie = try PluginID("com.example.charlie")

        var customization = StatusMenuCustomization(
            pluginOrder: [charlie.rawValue, "com.example.gone", alpha.rawValue]
        )
        XCTAssertEqual(customization.orderedPluginIDs([alpha, beta, charlie]), [charlie, alpha, beta])
        XCTAssertEqual(StatusMenuCustomization().orderedPluginIDs([alpha, beta, charlie]), [alpha, beta, charlie])

        customization.setPluginOrder([beta, alpha])
        XCTAssertEqual(customization.orderedPluginIDs([alpha, beta, charlie]), [beta, alpha, charlie])
    }

    func testCustomizationStoreRoundTripsAndCorruptDataFallsBackToDefault() throws {
        let alpha = try PluginID("com.example.alpha")
        let beta = try PluginID("com.example.beta")
        let suiteName = "mactool.test.statusmenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = StatusMenuCustomizationStore(defaults: defaults)

        XCTAssertEqual(store.load(), StatusMenuCustomization())

        var custom = StatusMenuCustomization(defaultCollapsed: false)
        custom.setPluginVisible(false, pluginID: alpha)
        custom.setPluginOrder([beta, alpha])
        store.save(custom)
        XCTAssertEqual(store.load(), custom)

        defaults.set(Data("not json".utf8), forKey: StatusMenuCustomizationStore.defaultsKey)
        XCTAssertEqual(store.load(), StatusMenuCustomization())
    }
}
