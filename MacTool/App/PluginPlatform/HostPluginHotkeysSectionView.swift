//
// HostPluginHotkeysSectionView.swift
// MacTool App · PluginPlatform（应用组装面，不引用业务 Controller）
//
// 宿主统一设置页的插件快捷键卡片：呈现清单 contributions.hotkeys，
// 经 HostKeyRecorderView 录制自定义组合并持久化到
// ExtensionHostHotkeyOverridesStore，支持清除与恢复默认，实时刷新
// 宿主 Carbon 热键注册并展示跨插件冲突或系统占用警告。
//

import CoreTypes
import Foundation
import PluginSDK
import PluginUI
import SwiftUI

/// 宿主设置页「快捷键」卡片（通用驱动全部声明 contributions.hotkeys 的插件）。
struct HostPluginHotkeysSectionView: View {
    let platform: ProductionPluginPlatform
    let pluginID: PluginID
    let hotkeys: [HotkeyContribution]
    let commandTitles: [CommandID: String]

    @State private var overrides: [String: ExtensionHostHotkeyOverride] = [:]
    @State private var failedCommands: Set<CommandID> = []
    @State private var conflictMessages: [CommandID: String] = [:]
    @State private var errorText: String?

    var body: some View {
        SettingsDesignSectionCard(title: "快捷键") {
            ForEach(Array(hotkeys.enumerated()), id: \.element.command) { index, hotkey in
                hotkeyRow(hotkey)
                if index < hotkeys.count - 1 {
                    Divider().opacity(0.5).padding(.vertical, 4)
                }
            }
            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { reloadSnapshot() }
        .onChange(of: pluginID) { _, _ in reloadSnapshot() }
    }

    @ViewBuilder
    private func hotkeyRow(_ hotkey: HotkeyContribution) -> some View {
        let state = rowState(for: hotkey)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(commandTitles[hotkey.command] ?? hotkey.command.rawValue)
                        .font(.system(size: 13, weight: .medium))
                    if let defaultText = defaultDisplayLabel(for: hotkey.defaultShortcut) {
                        Text("默认：\(defaultText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                HostKeyRecorderView(
                    kind: "hotkey",
                    label: state.recorderLabel,
                    isEnabled: true,
                    onListeningChanged: { listening in
                        platform.extensionHostComposition.hotkeyRegistry.setSuspended(listening)
                    },
                    onCapture: { value in
                        saveCustomShortcut(commandID: hotkey.command, value: value)
                    }
                )
                if state.hasActiveBinding {
                    Button {
                        clearShortcut(commandID: hotkey.command)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("清除此快捷键")
                }
                if state.hasOverride {
                    Button {
                        resetToDefault(commandID: hotkey.command)
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("恢复默认快捷键")
                }
            }
            if let warning = warningMessage(for: hotkey.command) {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private struct RowState {
        let recorderLabel: String?
        let hasActiveBinding: Bool
        let hasOverride: Bool
    }

    private func rowState(for hotkey: HotkeyContribution) -> RowState {
        let override = overrides[hotkey.command.rawValue]
        if let override {
            if override.cleared {
                return RowState(recorderLabel: nil, hasActiveBinding: false, hasOverride: true)
            }
            if let keyCode = override.keyCode, let mods = override.carbonModifiers {
                let descriptor = ShortcutDescriptor(keyCode: keyCode, carbonModifiers: mods)
                return RowState(
                    recorderLabel: descriptor.displayLabel,
                    hasActiveBinding: true,
                    hasOverride: true
                )
            }
        }
        let parsed = ShortcutDescriptor.parse(hotkey.defaultShortcut)
        let label = parsed?.displayLabel
            ?? (hotkey.defaultShortcut.isEmpty ? nil : hotkey.defaultShortcut)
        return RowState(
            recorderLabel: label,
            hasActiveBinding: label != nil,
            hasOverride: false
        )
    }

    private func defaultDisplayLabel(for rawShortcut: String) -> String? {
        if let parsed = ShortcutDescriptor.parse(rawShortcut) {
            return parsed.displayLabel
        }
        return rawShortcut.isEmpty ? nil : rawShortcut
    }

    private func warningMessage(for commandID: CommandID) -> String? {
        if let conflict = conflictMessages[commandID] {
            return conflict
        }
        if failedCommands.contains(commandID) {
            return "该快捷键已被其他应用或旧版插件占用，未能生效；请清除旧插件快捷键或改录其他组合。"
        }
        return nil
    }

    private func saveCustomShortcut(commandID: CommandID, value: JSONValue) {
        guard case .object(let object) = value,
            case .number(let keyNumber)? = object["key"],
            let keyInt = keyNumber.intValue,
            keyInt >= 0, keyInt <= Int(UInt16.max),
            case .number(let modsNumber)? = object["modifiers"],
            let modsInt = modsNumber.intValue,
            modsInt >= 0 else {
            errorText = "未能识别录制的快捷键"
            return
        }
        do {
            try platform.extensionHostComposition.hotkeyOverridesStore.setCustom(
                commandID: commandID,
                keyCode: UInt16(keyInt),
                carbonModifiers: UInt32(modsInt)
            )
            errorText = nil
            platform.extensionHostComposition.refreshCommandPalette()
            reloadSnapshot()
        } catch {
            errorText = "保存快捷键失败"
        }
    }

    private func clearShortcut(commandID: CommandID) {
        do {
            try platform.extensionHostComposition.hotkeyOverridesStore.clear(commandID: commandID)
            errorText = nil
            platform.extensionHostComposition.refreshCommandPalette()
            reloadSnapshot()
        } catch {
            errorText = "清除快捷键失败"
        }
    }

    private func resetToDefault(commandID: CommandID) {
        do {
            try platform.extensionHostComposition.hotkeyOverridesStore.resetToDefault(
                commandID: commandID
            )
            errorText = nil
            platform.extensionHostComposition.refreshCommandPalette()
            reloadSnapshot()
        } catch {
            errorText = "恢复默认快捷键失败"
        }
    }

    private func reloadSnapshot() {
        let composition = platform.extensionHostComposition
        overrides = composition.hotkeyOverridesStore.load()
        let registry = composition.hotkeyRegistry
        failedCommands = Set(registry.registrationFailedBindings.map(\.commandID))
        var nextConflicts: [CommandID: String] = [:]
        for item in registry.conflicts where item.rejected.pluginID == pluginID {
            let keptPluginName = platform.catalog.manifest(for: item.kept.pluginID)?.name
                ?? item.kept.pluginID.rawValue
            nextConflicts[item.rejected.commandID] =
                "当前与「\(keptPluginName)」快捷键 \(item.descriptor.displayLabel) 冲突，未生效。"
        }
        conflictMessages = nextConflicts
    }
}
