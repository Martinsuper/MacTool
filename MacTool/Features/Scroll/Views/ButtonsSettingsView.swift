//  ButtonsSettingsView.swift
//  MacTool
//  滚动「按键」设置页,取代 PreferencesButtonsViewController + storyboard 场景。
//  列出鼠标按键绑定(触发键 → 动作),支持启用/停用与删除。
//  逻辑层(ButtonCore / SystemShortcut / Options.buttons)完全复用。

import SwiftUI

struct ButtonsSettingsView: View {
  @ObservedObject private var options = OptionsBindable.shared

  var body: some View {
    MTSettingsScaffold {
      MTSettingsSection(
        "按键绑定",
        footer: "为鼠标按键绑定系统动作。按下所绑定的按键即触发对应动作。"
      ) {
        if options.buttonBindings.isEmpty {
          HStack {
            Spacer()
            Text("尚无按键绑定")
              .foregroundStyle(.secondary)
              .font(.system(size: 12))
            Spacer()
          }
          .padding(.vertical, 12)
        } else {
          ForEach(options.buttonBindings, id: \.id) { binding in
            bindingRow(binding)
            if binding.id != options.buttonBindings.last?.id {
              Divider()
            }
          }
        }
      }
    }
  }

  private func bindingRow(_ binding: ButtonBinding) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(binding.triggerEvent.displayComponents.joined(separator: " "))
          .font(.system(size: 13, weight: .medium))
        Text(actionName(for: binding))
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }

      Spacer()

      Toggle("", isOn: Binding(
        get: { binding.isEnabled },
        set: { options.setBindingEnabled(id: binding.id, enabled: $0) }
      ))
      .labelsHidden()
      .toggleStyle(.switch)
      .controlSize(.small)

      Button(role: .destructive) {
        options.deleteBinding(id: binding.id)
      } label: {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
      .help("删除")
    }
    .padding(.vertical, 4)
  }

  /// 绑定动作的显示名。系统快捷键用其本地化名;自定义/打开应用给出通用标签。
  private func actionName(for binding: ButtonBinding) -> String {
    if let shortcut = binding.systemShortcut {
      return shortcut.localizedName
    }
    if binding.systemShortcutName == ButtonBinding.openTargetSentinel {
      return "打开应用"
    }
    if binding.isCustomBinding {
      return "自定义快捷键"
    }
    return binding.systemShortcutName
  }
}
