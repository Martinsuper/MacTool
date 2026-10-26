//  LauncherGeneralView.swift
//  MacTool
//  启动器「通用」设置页。
//  含:开机启动、启用快捷键、切换热键、双击修饰键临时停用及其延时。

import SwiftUI
import KeyboardShortcuts
import LaunchAtLogin

struct LauncherGeneralView: View {
  @State private var enableShortcut = defaults[.EnableShortcut]
  @State private var enableDeactivateKey = defaults[.EnableDeactivateKey]
  @State private var deactivateKeyIndex = defaults[.DeactivateKey]
  @State private var delayInterval = defaults[.DelayInterval]
  /// 嵌入中心页时为 true:跳过自带 scaffold,只返回 sections,由 hub 统一滚动。
  var embedded: Bool = false

  /// 与 LauncherController.supportedModifiers 顺序一致。
  private let deactivateKeyTitles = ["Control", "Option", "Command", "Shift"]

  @ViewBuilder
  private var sections: some View {
    MTSettingsSection("通用") {
      Toggle("启用应用启动快捷键", isOn: $enableShortcut)
        .onChange(of: enableShortcut) { _, newValue in
          defaults[.EnableShortcut] = newValue
          if newValue {
            LauncherController.shared?.registerAppShortcuts()
          } else {
            LauncherController.shared?.unregisterAppShortcuts()
          }
        }
    }

    MTSettingsSection(
      "临时停用",
      footer: "双击所选修饰键可临时停用所有启动快捷键,经过设定的延时后自动恢复。"
    ) {
      Toggle("启用双击修饰键停用", isOn: $enableDeactivateKey)
        .onChange(of: enableDeactivateKey) { _, newValue in
          defaults[.EnableDeactivateKey] = newValue
        }

      MTSettingsRow("修饰键") {
        Picker("", selection: $deactivateKeyIndex) {
          ForEach(deactivateKeyTitles.indices, id: \.self) { idx in
            Text(deactivateKeyTitles[idx]).tag(idx)
          }
        }
        .labelsHidden()
        .frame(width: 140)
        .disabled(!enableDeactivateKey)
        .onChange(of: deactivateKeyIndex) { _, newValue in
          defaults[.DeactivateKey] = newValue
        }
      }

      MTSettingsRow("恢复延时") {
        HStack {
          Slider(value: $delayInterval, in: 0.1...2.0)
            .frame(width: 160)
            .disabled(!enableDeactivateKey)
            .onChange(of: delayInterval) { _, newValue in
              defaults[.DelayInterval] = newValue
            }
          Text(String(
            format: NSLocalizedString("seconds_one_decimal", value: "%.1f seconds", comment: ""),
            delayInterval
          ))
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
      }
    }
  }

  var body: some View {
    if embedded {
      sections
    } else {
      MTSettingsScaffold { sections }
    }
  }
}
