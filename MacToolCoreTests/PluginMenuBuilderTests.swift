import Foundation
@testable import MacTool
import NativeFeatureContracts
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
                    try entry(plugin: alpha, command: alpha + ".editor", title: "Alpha 编辑器…", location: "native-alpha")
                ]),
                PluginMenuSection(location: "tools", entries: [
                    try entry(plugin: beta, command: beta + ".open", title: "打开 Beta", location: "tools")
                ])
            ],
            diagnostics: PluginMenuDiagnostics()
        )

        let groups = PluginMenuBuilder.groupedEntries(in: snapshot)

        XCTAssertEqual(groups.map { $0.pluginID.rawValue }, [alpha, beta])
        XCTAssertEqual(groups.map { $0.entries.map(\.title) }, [
            ["开始 Alpha…", "Alpha 编辑器…"],
            ["打开 Beta"]
        ])
    }

    func testSamePluginAcrossSectionsMergesIntoOneGroup() throws {
        let alpha = "com.example.alpha"
        let beta = "com.example.beta"
        let snapshot = PluginMenuSnapshot(
            sections: [
                PluginMenuSection(location: "tools", entries: [
                    try entry(plugin: alpha, command: alpha + ".open", title: "打开 Alpha", location: "tools"),
                    try entry(plugin: beta, command: beta + ".open", title: "打开 Beta", location: "tools")
                ]),
                PluginMenuSection(location: "widgets", entries: [
                    try entry(plugin: alpha, command: alpha + ".settings", title: "Alpha 设置…", location: "widgets")
                ])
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

    func testOrderedCommandIDsPrefersUserOrderWithinPlugin() throws {
        let alpha = try PluginID("com.example.alpha")
        let beta = try PluginID("com.example.beta")
        let open = try CommandID(alpha.rawValue + ".open")
        let editor = try CommandID(alpha.rawValue + ".editor")
        let settings = try CommandID(alpha.rawValue + ".settings")
        let foreign = try CommandID(beta.rawValue + ".open")

        var customization = StatusMenuCustomization()
        XCTAssertEqual(
            customization.orderedCommandIDs([open, editor, settings], pluginID: alpha),
            [open, editor, settings]
        )

        customization.setCommandOrder([settings, foreign, open], pluginID: alpha)
        // 组内优先序生效、外插件命令忽略、未列入者按原序追加。
        XCTAssertEqual(
            customization.orderedCommandIDs([open, editor, settings], pluginID: alpha),
            [settings, open, editor]
        )
        // 其他插件的组内顺序不受影响。
        XCTAssertEqual(customization.orderedCommandIDs([foreign], pluginID: beta), [foreign])
    }

    func testCustomizationDecodesLegacyJSONWithoutCommandOrder() throws {
        // 旧版本持久化形态（无 commandOrder 键）应逐项取缺省而非整份失败。
        let legacy = Data(#"{"defaultCollapsed":false,"pluginOrder":["com.example.beta"]}"#.utf8)
        let decoded = try JSONDecoder().decode(StatusMenuCustomization.self, from: legacy)
        XCTAssertFalse(decoded.defaultCollapsed)
        XCTAssertEqual(decoded.pluginOrder, ["com.example.beta"])
        XCTAssertEqual(decoded.commandOrder, [:])
        XCTAssertTrue(decoded.hiddenPluginIDs.isEmpty)
    }

    func testClipboardManifestPassesValidation() throws {
        let manifest = try NativeFeatureCatalog.manifest(for: .clipboard)
        let issues = ManifestValidator.validateManifest(json: manifest.jsonRepresentation)
        XCTAssertTrue(issues.isEmpty, "清单校验失败：\(issues)")
    }

    func testJSONSchemaDisplayMetadataRoundTrip() throws {
        let text = """
        {"type":"object","x-fieldOrder":["b","a"],"properties":{
          "a":{"type":"string","title":"甲","description":"说明甲"},
          "b":{"type":"string","enum":["x","y"],"x-enumTitles":{"x":"选项一","y":"选项二"}}
        }}
        """
        let schema = try JSONSchema.parse(text)
        XCTAssertEqual(schema.fieldOrder, ["b", "a"])
        XCTAssertEqual(schema.properties?["a"]?.title, "甲")
        XCTAssertEqual(schema.properties?["a"]?.description, "说明甲")
        XCTAssertEqual(schema.properties?["b"]?.enumTitles, ["x": "选项一", "y": "选项二"])
        // 表示往返：解析编码后结构相等且元信息不丢失。
        XCTAssertEqual(try JSONSchema.parse(schema.jsonRepresentation), schema)

        // 非法形态拒绝：x-fieldOrder 重复、x-enumTitles 值非字符串。
        XCTAssertThrowsError(try JSONSchema.parse(#"{"x-fieldOrder":["a","a"]}"#))
        XCTAssertThrowsError(try JSONSchema.parse(#"{"x-enumTitles":{"x":1}}"#))
    }

    @MainActor
    func testFormFieldsUseTitlesOrderAndEnumTitles() throws {
        let schema = try JSONSchema.parse("""
        {"type":"object","x-fieldOrder":["pause","mode"],"properties":{
          "mode":{"type":"string","title":"模式","enum":["cursor","center"],"x-enumTitles":{"cursor":"指针附近","center":"屏幕中央"}},
          "pause":{"type":"boolean","title":"暂停记录","description":"开启后停止记录"}
        }}
        """)
        let contribution = try SettingsContribution(json: .object([
            "route": .string("com.example.demo.general"),
            "title": .string("通用"),
            "schema": schema.jsonRepresentation
        ]), path: .root)
        let form = DeclarativeSettingsFormModel(contribution: contribution)
        XCTAssertEqual(form.fields.map(\.name), ["pause", "mode"])
        XCTAssertEqual(form.fields.map(\.displayTitle), ["暂停记录", "模式"])
        XCTAssertEqual(form.fields.first?.description, "开启后停止记录")
        XCTAssertEqual(form.fields.last?.enumTitles, ["cursor": "指针附近", "center": "屏幕中央"])
        // 无 title 时回退字段名（既有声明式插件行为不变）。
        let plainContribution = try SettingsContribution(json: .object([
            "route": .string("com.example.demo.plain"),
            "title": .string("纯"),
            "schema": try JSONSchema.parse(#"{"type":"object","properties":{"plainKey":{"type":"boolean"}}}"#).jsonRepresentation
        ]), path: .root)
        let plain = DeclarativeSettingsFormModel(contribution: plainContribution)
        XCTAssertEqual(plain.fields.first?.displayTitle, "plainKey")
    }

    func testClipboardManifestDeclaresSettingsContribution() throws {
        let manifest = try NativeFeatureCatalog.manifest(for: .clipboard)
        XCTAssertEqual(manifest.contributions.settings.map(\.route), [NativeFeatureCatalog.clipboardSettingsRouteRaw])
        let properties = manifest.contributions.settings.first?.schema.properties ?? [:]
        for key in ["pauseRecording", "pasteByDefault", "checkInterval", "historySize", "retentionDays", "popupPosition"] {
            XCTAssertNotNil(properties[key], "缺少声明字段：\(key)")
        }
        // 其余原生功能各声明自己的标量设置路由（复杂项仍在插件窗口）。
        let expectedRoutes: [(NativeFeatureKind, String)] = [
            (.screenshot, NativeFeatureCatalog.screenshotSettingsRouteRaw),
            (.launcher, NativeFeatureCatalog.launcherSettingsRouteRaw),
            (.scroll, NativeFeatureCatalog.scrollSettingsRouteRaw)
        ]
        for (kind, route) in expectedRoutes {
            let manifest = try NativeFeatureCatalog.manifest(for: kind)
            XCTAssertEqual(manifest.contributions.settings.map(\.route), [route], "\(kind.rawValue) 路由不符")
            XCTAssertTrue(
                ManifestValidator.validateManifest(json: manifest.jsonRepresentation).isEmpty,
                "\(kind.rawValue) 清单校验失败"
            )
        }
    }

    func testDeclarativeSettingsRouting() throws {
        let alpha = try PluginID("com.example.alpha")
        let settings = try CommandID(alpha.rawValue + ".settings")
        let open = try CommandID(alpha.rawValue + ".open")

        // 声明式插件的 .settings 命令 → 跳宿主统一页 tab。
        XCTAssertEqual(
            PluginMenuBuilder.declarativeSettingsPluginID(
                for: settings, pluginID: alpha, declarativeSettingsCount: 1
            ),
            alpha
        )
        // 富 UI 插件（无设置贡献）保持命令直达。
        XCTAssertNil(
            PluginMenuBuilder.declarativeSettingsPluginID(
                for: settings, pluginID: alpha, declarativeSettingsCount: 0
            )
        )
        // 非 .settings 命令不分流。
        XCTAssertNil(
            PluginMenuBuilder.declarativeSettingsPluginID(
                for: open, pluginID: alpha, declarativeSettingsCount: 2
            )
        )
    }

    func testStatusItemVisibilityDefaultsShownAndHonorsExplicitChoice() throws {
        // 缺失（从未设置/旧配置升级、无 showStatusItem 键）默认显示图标。
        XCTAssertTrue(StatusMenuCustomization().showsStatusItem)
        let legacy = Data(#"{"defaultCollapsed":true}"#.utf8)
        let decoded = try JSONDecoder().decode(StatusMenuCustomization.self, from: legacy)
        XCTAssertNil(decoded.showStatusItem)
        XCTAssertTrue(decoded.showsStatusItem)

        // 显式关闭/开启按用户选择生效，且旧遗留键（feature.menuBar.enabled /
        // hideStatusItem）不参与解析：其存在不影响默认显示结论。
        XCTAssertFalse(StatusMenuCustomization(showStatusItem: false).showsStatusItem)
        XCTAssertTrue(StatusMenuCustomization(showStatusItem: true).showsStatusItem)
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

    func testStatusDetailItemsRenderFractionLayerLines() {
        let descriptor = PluginManagementDescriptor(status: [
            .init(key: "quota", label: "AI 额度", value: "GPT 42%", fraction: 0.42),
            .init(key: "quotaGPT", label: "GPT 额度", value: "剩余 42%", fraction: 0.42,
                  fractions: [0.8, 0.42, -1], fractionLabels: ["5 小时", "7 天", "30 天"],
                  fractionResetTexts: ["2h15m 后重置", ""]),
            .init(key: "quotaGo", label: "OpenCode Go 额度", value: "剩余 62%",
                  fractions: [0.62, 0.88])
        ])
        let items = PluginMenuBuilder.makeStatusDetailItems(displayName: "语音输入", descriptor: descriptor)
        // 单条自定义视图项承载全部分组；无分层行（quota 总览行）不入明细。
        XCTAssertEqual(items.count, 1)
        XCTAssertFalse(items[0].isEnabled)
        let view = items[0].view as? StatusDetailMenuView
        XCTAssertNotNil(view)
        XCTAssertEqual(view?.displayName, "语音输入")
        XCTAssertEqual(view?.sections, [
            StatusDetailMenuView.Section(title: "GPT 额度", layers: [
                .init(label: "5 小时", fraction: 0.8, resetText: "2h15m 后重置"),
                .init(label: "7 天", fraction: 0.42, resetText: "")
            ]),
            StatusDetailMenuView.Section(title: "OpenCode Go 额度", layers: [
                .init(label: "第1层", fraction: 0.62, resetText: ""),
                .init(label: "第2层", fraction: 0.88, resetText: "")
            ])
        ])
        // 无描述/无分层行时不渲染明细段。
        XCTAssertTrue(PluginMenuBuilder.makeStatusDetailItems(displayName: "x", descriptor: nil).isEmpty)
        XCTAssertTrue(
            PluginMenuBuilder.makeStatusDetailItems(displayName: "x", descriptor: PluginManagementDescriptor()).isEmpty
        )
    }
}
