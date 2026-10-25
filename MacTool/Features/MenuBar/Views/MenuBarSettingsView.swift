//  MenuBarSettingsView.swift
//  MacTool
//  菜单栏设置页,取代 General.xib + GeneralVC。
//  绑定到 MenuBarIcons.shared 的属性(其 didSet 负责实际显隐逻辑)。
//  切换热键改用 KeyboardShortcuts,替代 MASShortcutView。

import SwiftUI
import KeyboardShortcuts
import Defaults

extension KeyboardShortcuts.Name {
  /// 显示/隐藏菜单栏图标的切换热键。
  static let toggleMenuBarIcons = Self("toggleMenuBarIcons")
}

struct MenuBarSettingsView: View {
  @Default(.hideAtLaunchEnabled) private var hideAtLaunch
  @Default(.hideAfterDelayEnabled) private var hideAfterDelay
  @Default(.hideAfterDelay) private var hideAfterDelaySeconds
  @Default(.noIconMode) private var noIconMode
  @Default(.removeIconEnabled) private var removeIconEnabled
  @Default(.showIconAndMenuEnabled) private var showIconAndMenu
  @Default(.smartRevealEnabled) private var smartReveal
  @Default(.iconSize) private var iconSize
  @Default(.buttonPadding) private var buttonPadding
  @Default(.isShortcutSet) private var isShortcutSet
  @State private var hasAccessibilityPermission = AXIsProcessTrusted()
  @State private var accessibilityItems: [MenuBarAccessibilityItem] = []
  @State private var scanError: String?
  /// 嵌入中心页时为 true:跳过自带 scaffold,只返回 sections,由 hub 统一滚动。
  var embedded: Bool = false

  private let secondsOptions = [3, 5, 10, 15, 20, 30]
  private let fontSizeOptions = [4, 5, 6, 7, 8, 9, 10]
  private let paddingOptions: [CGFloat] = [10, 15, 20, 25, 30, 35, 40]

  @ViewBuilder
  private var sections: some View {
    MTSettingsSection("隐藏行为") {
      Toggle("启动时隐藏图标", isOn: $hideAtLaunch)
        .onChange(of: hideAtLaunch) { _, v in MenuBarIcons.shared.hideStatusBarIconsAtLaunch = v }

      Toggle("延时后自动隐藏", isOn: $hideAfterDelay)
        .onChange(of: hideAfterDelay) { _, v in MenuBarIcons.shared.hideStatusBarIconsAfterDelay = v }

      Toggle("切换应用或移入菜单栏时临时展开", isOn: $smartReveal)
        .onChange(of: smartReveal) { _, v in MenuBarIcons.shared.smartRevealEnabled = v }

      if hideAfterDelay {
        MTSettingsRow("延时") {
          Picker("", selection: $hideAfterDelaySeconds) {
            ForEach(secondsOptions, id: \.self) { s in
            Text(String(
              format: NSLocalizedString("seconds_integer", value: "%d seconds", comment: ""),
              s
            )).tag(TimeInterval(s))
            }
          }
          .labelsHidden()
          .frame(width: 120)
          .onChange(of: hideAfterDelaySeconds) { _, _ in MenuBarIcons.shared.resetTimer() }
        }
      }
    }

    MTSettingsSection("切换热键", footer: "按下热键可一次性显示/隐藏所有菜单栏图标。") {
      MTSettingsRow("切换热键") {
        KeyboardShortcuts.Recorder(for: .toggleMenuBarIcons) { shortcut in
          isShortcutSet = (shortcut != nil)
        }
      }

      Toggle("完全隐藏所有图标", isOn: $noIconMode)
        .onChange(of: noIconMode) { _, v in MenuBarIcons.shared.hideBothMenuBarIcons = v }
        .disabled(!isShortcutSet)
    }

    MTSettingsSection("图标") {
      Toggle("启用「移除」图标", isOn: $removeIconEnabled)
        .onChange(of: removeIconEnabled) { _, v in MenuBarIcons.shared.enableRemoveIcon = v }

      Toggle("同时显示图标与菜单", isOn: $showIconAndMenu)
        .onChange(of: showIconAndMenu) { _, v in MenuBarIcons.shared.enableIconAndMenu = v }

      MTSettingsRow("图标字号") {
        Picker("", selection: $iconSize) {
          ForEach(fontSizeOptions, id: \.self) { s in Text("\(s) px").tag(s) }
        }
        .labelsHidden()
        .frame(width: 100)
        .onChange(of: iconSize) { _, v in MenuBarIcons.shared.iconFontSize = v }
      }

      MTSettingsRow("图标间距") {
        Picker("", selection: $buttonPadding) {
          ForEach(paddingOptions, id: \.self) { p in Text("\(Int(p)) px").tag(p) }
        }
        .labelsHidden()
        .frame(width: 100)
        .onChange(of: buttonPadding) { _, v in MenuBarIcons.shared.buttonPadding = v }
      }
    }
    DisclosureGroup("高级 · 菜单栏诊断") {
    MTSettingsSection("实验性：指定图标诊断", footer: "仅扫描系统菜单栏可访问性元素及其可写属性，不会修改或隐藏任何图标。") {
      MTSettingsRow("辅助功能权限") {
        Text(hasAccessibilityPermission ? "已授权" : "未授权")
          .foregroundStyle(hasAccessibilityPermission ? .green : .secondary)
      }

      HStack {
        Button(hasAccessibilityPermission ? "扫描当前菜单栏图标" : "打开系统设置授权") {
          if hasAccessibilityPermission {
            scanMenuBarItems()
          } else {
            Utils.requireAccessibilityPermissions()
            hasAccessibilityPermission = AXIsProcessTrusted()
          }
        }

        if !hasAccessibilityPermission {
          Button("重新检测") {
            hasAccessibilityPermission = AXIsProcessTrusted()
          }
          .buttonStyle(.link)
        }
      }

      if let scanError {
        Text(scanError)
          .font(.caption)
          .foregroundStyle(.red)
      }

      ForEach(accessibilityItems) { item in
        VStack(alignment: .leading, spacing: 2) {
          Text(item.name)
          Text("\(item.role) · x: \(Int(item.position.x)) · \(item.writableAttributes.isEmpty ? "无可写候选属性" : item.writableAttributes.joined(separator: ", "))")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    }

  }

  private func scanMenuBarItems() {
    do {
      accessibilityItems = try MenuBarAccessibilityInspector.scan()
      scanError = nil
    } catch {
      accessibilityItems = []
      scanError = error.localizedDescription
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
