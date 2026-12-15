//
// ExtensionHostHotkeysTests.swift
// MacToolCoreTests（宿主快捷键自定义与持久化测试面）
//
// 覆盖：
// - ShortcutDescriptor Carbon 修饰键往返与 displayLabel 可读展示；
// - ExtensionHostHotkeyOverridesStore 自定义/清除/恢复默认写盘与重读；
// - ExtensionHostHotkeyRegistry 合并覆盖表（默认 → 自定义 → 清除 → 恢复默认）；
// - 仅声明 contributions.hotkeys 的 extensionHost 插件在管理条目中
//   hasHostSettings == true。
//

import AppKit
import Carbon
import Foundation
@testable import MacTool
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

@MainActor
final class ExtensionHostHotkeysTests: XCTestCase {
    // MARK: 描述符 Carbon 往返与展示标签

    func testShortcutDescriptorCarbonModifiersRoundTripAndDisplayLabel() throws {
        let parsedOpen = try XCTUnwrap(ShortcutDescriptor.parse("Option+Command+P"))
        XCTAssertEqual(parsedOpen.keyCode, 35)
        XCTAssertEqual(parsedOpen.carbonModifiers, UInt32(optionKey | cmdKey))
        XCTAssertEqual(parsedOpen.displayLabel, "⌥⌘P")

        let roundTripOpen = ShortcutDescriptor(
            keyCode: parsedOpen.keyCode,
            carbonModifiers: parsedOpen.carbonModifiers
        )
        XCTAssertEqual(roundTripOpen, parsedOpen)

        let parsedQuick = try XCTUnwrap(ShortcutDescriptor.parse("Option+Shift+P"))
        XCTAssertEqual(parsedQuick.carbonModifiers, UInt32(optionKey | shiftKey))
        XCTAssertEqual(parsedQuick.displayLabel, "⌥⇧P")

        let allModifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        let custom = ShortcutDescriptor(keyCode: 40, carbonModifiers: allModifiers)
        XCTAssertEqual(custom.displayLabel, "⌃⌥⇧⌘K")
        XCTAssertEqual(custom.carbonModifiers, allModifiers)

        let fnKey = try XCTUnwrap(ShortcutDescriptor.parse("Option+F5"))
        XCTAssertEqual(fnKey.displayLabel, "⌥F5")
    }

    // MARK: 覆盖存储持久化

    func testOverridesStorePersistsCustomClearedAndReset() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-hotkey-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("extension-host-hotkeys.json")
        let store = ExtensionHostHotkeyOverridesStore(fileURL: fileURL)
        XCTAssertTrue(store.load().isEmpty)

        let commandID = try CommandID("com.example.hotkey-store.open")
        try store.setCustom(commandID: commandID, keyCode: 40, carbonModifiers: UInt32(cmdKey | shiftKey))
        let reloadedCustom = store.override(for: commandID)
        XCTAssertEqual(
            reloadedCustom,
            .custom(keyCode: 40, carbonModifiers: UInt32(cmdKey | shiftKey))
        )

        try store.clear(commandID: commandID)
        XCTAssertEqual(store.override(for: commandID), .cleared)

        try store.resetToDefault(commandID: commandID)
        XCTAssertNil(store.override(for: commandID))

        // 损坏 JSON 文件应安全回落空字典而不崩溃。
        try Data("{broken json".utf8).write(to: fileURL)
        XCTAssertTrue(store.load().isEmpty)
    }

    // MARK: 注册表合并覆盖

    func testRegistryMergesOverridesCustomClearedAndResetToDefault() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-hotkey-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ExtensionHostHotkeyOverridesStore(
            fileURL: root.appendingPathComponent("extension-host-hotkeys.json")
        )
        let registry = ExtensionHostHotkeyRegistry(allowsMonitors: false, overridesStore: store)
        let pluginID = "com.example.hotkeys"
        let openCommand = try CommandID("\(pluginID).open")
        let searchCommand = try CommandID("\(pluginID).search")
        let manifest = try makeHotkeysOnlyManifest(
            pluginID: pluginID,
            hotkeys: [
                ("\(pluginID).open", "Option+Command+P"),
                ("\(pluginID).search", "Option+Shift+P")
            ]
        )

        // 1. 无覆盖：沿用清单默认绑定。
        registry.refresh(manifests: [manifest])
        XCTAssertEqual(registry.bindings.count, 2)
        let defaultOpen = try XCTUnwrap(ShortcutDescriptor.parse("Option+Command+P"))
        XCTAssertEqual(
            registry.matchingBinding(keyCode: defaultOpen.keyCode, modifiers: defaultOpen.modifiers)?.commandID,
            openCommand
        )

        // 2. 自定义替换：原默认 ⌥⌘P 失效，改为 ⇧⌘K 命中。
        try store.setCustom(commandID: openCommand, keyCode: 40, carbonModifiers: UInt32(cmdKey | shiftKey))
        registry.refresh(manifests: [manifest])
        XCTAssertNil(registry.matchingBinding(keyCode: defaultOpen.keyCode, modifiers: defaultOpen.modifiers))
        let customBinding = registry.matchingBinding(keyCode: 40, modifiers: [.command, .shift])
        XCTAssertEqual(customBinding?.commandID, openCommand)
        XCTAssertEqual(customBinding?.rawShortcut, "⇧⌘K")

        // 3. 显式清除：移除该命令绑定，仅保留另一条热键。
        try store.clear(commandID: openCommand)
        registry.refresh(manifests: [manifest])
        XCTAssertNil(registry.matchingBinding(keyCode: 40, modifiers: [.command, .shift]))
        XCTAssertEqual(registry.bindings.map(\.commandID), [searchCommand])

        // 4. 恢复默认：重新回到 ⌥⌘P。
        try store.resetToDefault(commandID: openCommand)
        registry.refresh(manifests: [manifest])
        XCTAssertEqual(
            registry.matchingBinding(keyCode: defaultOpen.keyCode, modifiers: defaultOpen.modifiers)?.commandID,
            openCommand
        )
    }

    // MARK: 管理条目 hasHostSettings 判定

    func testManagementEntryMarksHotkeysOnlyExtensionHostAsHasHostSettings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-hotkey-entry-\(UUID().uuidString)", isDirectory: true)
        let baseDirectory = root.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let platform = try XCTUnwrap(ProductionPluginPlatform.makeIfAvailable(
            baseDirectory: baseDirectory, presentsPanels: false
        ))
        do {
            let pluginID = "com.example.hotkey-only-ts"
            let manifest = try makeHotkeysOnlyManifest(
                pluginID: pluginID,
                hotkeys: [("\(pluginID).open", "Option+Command+J")]
            )
            try platform.catalog.register(manifest)
            let record = try ManagedPluginRecord(
                pluginID: manifest.id,
                activeVersion: manifest.version,
                enabledIntent: false,
                grantedCapabilities: [],
                configurationMetadata: .object([:]),
                updatedAtMilliseconds: 0
            )
            _ = try platform.managementStore.upsert(record)
            let entries = try await platform.makePluginManagementPageHandler().loadEntries()
            let entry = try XCTUnwrap(entries.first { $0.pluginID == manifest.id })
            XCTAssertTrue(entry.isExtensionHost)
            XCTAssertFalse(entry.hasSettings)
            XCTAssertTrue(entry.hasHostSettings, "仅声明 contributions.hotkeys 的插件也应开放宿主设置页")
        } catch {
            await platform.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        await platform.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: 夹具

    private func makeHotkeysOnlyManifest(
        pluginID: String,
        hotkeys: [(command: String, shortcut: String)]
    ) throws -> PluginManifest {
        let commands = hotkeys.map { item in
            JSONValue.object([
                "id": .string(item.command),
                "title": .string("热键命令 \(item.command)"),
                "inputSchema": .object(["type": .string("object")]),
                "outputSchema": .object(["type": .string("object")]),
                "effect": .string("localMutation")
            ])
        }
        let hotkeyJSON = hotkeys.map { item in
            JSONValue.object([
                "command": .string(item.command),
                "defaultShortcut": .string(item.shortcut)
            ])
        }
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID),
            "name": .string("Hotkey Only TS"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("extensionHost"),
                "entry": .string("dist/index.mjs")
            ]),
            "platform": .object(["os": .string("macos"), "minimumVersion": .string("14.0")]),
            "activation": .array(hotkeys.prefix(1).map { .string("onCommand:\($0.command)") }),
            "capabilities": .array([]),
            "contributions": .object([
                "commands": .array(commands),
                "hotkeys": .array(hotkeyJSON)
            ])
        ]))
    }
}
