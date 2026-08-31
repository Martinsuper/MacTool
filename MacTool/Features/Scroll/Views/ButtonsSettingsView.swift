//  ButtonsSettingsView.swift
//  MacTool
//  滚动「按键」设置页,取代 PreferencesButtonsViewController + storyboard 场景。
//  列出鼠标按键绑定(触发键 → 动作),支持启用/停用与删除。
//  逻辑层(ButtonCore / SystemShortcut / Options.buttons)完全复用。

import SwiftUI

struct ButtonsSettingsView: View {
  @ObservedObject private var options = OptionsBindable.shared
  /// 嵌入中心页时为 true:跳过自带 scaffold,只返回 sections,由 hub 统一滚动。
  var embedded: Bool = false
  @State private var isCreatingBinding = false
  @State private var draftTrigger: RecordedEvent?
  @State private var draftActionName = SystemShortcut.copy.identifier
  @State private var creationError: String?

  private var availableActions: [SystemShortcut.Shortcut] {
    SystemShortcut.shortcutsByCategory
      .flatMap(\.shortcuts)
      .filter(\.isAvailable)
  }

  @ViewBuilder
  private var sections: some View {
    MTSettingsSection(
      "按键绑定",
      footer: "为鼠标按键绑定系统动作。按下所绑定的按键即触发对应动作。"
    ) {
      HStack {
        Spacer()
        Button(action: beginCreatingBinding) {
          Label("添加按键绑定", systemImage: "plus")
        }
        .accessibilityIdentifier("scroll-add-button-binding")
      }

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

    if isCreatingBinding {
      MTSettingsSection(
        "新增按键绑定",
        footer: "点按录制后，按下鼠标键、组合键或 Logitech 鼠标按键。"
      ) {
        MTSettingsRow("触发按键") {
          ButtonBindingRecorderRepresentable(
            trigger: draftTrigger,
            canRecord: { !options.hasBinding(for: $0) },
            onRecord: { event, isDuplicate in
              draftTrigger = event
              creationError = isDuplicate ? "该按键已绑定，请录制其他按键。" : nil
            }
          )
          .frame(width: 160, height: 24)
        }

        MTSettingsRow("执行动作") {
          Picker("执行动作", selection: $draftActionName) {
            ForEach(SystemShortcut.shortcutsByCategory, id: \.category) { group in
              Section(group.category) {
                ForEach(group.shortcuts.filter(\.isAvailable), id: \.identifier) { shortcut in
                  Text(shortcut.localizedName).tag(shortcut.identifier)
                }
              }
            }
          }
          .labelsHidden()
          .frame(width: 250, alignment: .leading)
          .accessibilityIdentifier("scroll-binding-action")
        }

        if let creationError {
          Text(creationError)
            .font(.system(size: 11))
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        HStack {
          Spacer()
          Button("取消", action: cancelCreatingBinding)
          Button("保存", action: saveBinding)
            .keyboardShortcut(.defaultAction)
            .disabled(draftTrigger == nil || creationError != nil)
            .accessibilityIdentifier("scroll-save-button-binding")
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

  private func bindingRow(_ binding: ButtonBinding) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(binding.triggerEvent.displayComponents.joined(separator: " "))
          .font(.system(size: 13, weight: .medium))
        Text(LocalizedStringKey(actionName(for: binding)))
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
      .accessibilityIdentifier("scroll-toggle-button-binding-\(binding.id.uuidString)")

      Button(role: .destructive) {
        options.deleteBinding(id: binding.id)
      } label: {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
      .help("删除")
      .accessibilityLabel("删除")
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

  private func beginCreatingBinding() {
    draftTrigger = nil
    draftActionName = availableActions.first?.identifier ?? SystemShortcut.copy.identifier
    creationError = nil
    isCreatingBinding = true
  }

  private func cancelCreatingBinding() {
    isCreatingBinding = false
    draftTrigger = nil
    creationError = nil
  }

  private func saveBinding() {
    guard let draftTrigger else { return }
    guard options.addBinding(triggerEvent: draftTrigger, systemShortcutName: draftActionName) else {
      creationError = "该按键已绑定，或所选动作不可用。"
      return
    }
    cancelCreatingBinding()
  }
}
