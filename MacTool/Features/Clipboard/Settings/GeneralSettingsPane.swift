import SwiftUI
import Defaults
import KeyboardShortcuts

struct GeneralSettingsPane: View {
  @Default(.searchMode) private var searchMode
  @State private var copyModifier = HistoryItemAction.copy.modifierFlags.description
  @State private var pasteModifier = HistoryItemAction.paste.modifierFlags.description
  @State private var pasteWithoutFormatting = HistoryItemAction.pasteWithoutFormatting.modifierFlags.description

  var body: some View {
    VStack(alignment: .leading, spacing: MTSettingsMetrics.sectionSpacing) {
      MTSettingsSection("快捷键") {
        MTSettingsRow("打开剪贴板") {
          KeyboardShortcuts.Recorder(for: .popup, onChange: { shortcut in
            if shortcut == nil { AppState.shared.popup.deinitEventsMonitor() }
            else { AppState.shared.popup.initEventsMonitor() }
          })
        }
        MTSettingsRow("固定内容") { KeyboardShortcuts.Recorder(for: .pin) }
        MTSettingsRow("删除内容") { KeyboardShortcuts.Recorder(for: .delete) }
        MTSettingsRow("显示预览") { KeyboardShortcuts.Recorder(for: .togglePreview) }
      }
      MTSettingsSection("搜索") {
        MTSettingsRow("匹配方式") {
          Picker("", selection: $searchMode) {
            ForEach(Search.Mode.allCases) { mode in Text(mode.description) }
          }
          .labelsHidden().frame(width: 180)
        }
      }
      MTSettingsSection("粘贴行为") {
        Defaults.Toggle(key: .pasteByDefault) {
          Text("PasteAutomatically", tableName: "GeneralSettings")
        }.onChange(refreshModifiers)
        Defaults.Toggle(key: .removeFormattingByDefault) {
          Text("PasteWithoutFormatting", tableName: "GeneralSettings")
        }.onChange(refreshModifiers)
        Text(String(format: NSLocalizedString("Modifiers", tableName: "GeneralSettings", comment: ""),
                    copyModifier, pasteModifier, pasteWithoutFormatting))
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func refreshModifiers(_ sender: Sendable) {
    copyModifier = HistoryItemAction.copy.modifierFlags.description
    pasteModifier = HistoryItemAction.paste.modifierFlags.description
    pasteWithoutFormatting = HistoryItemAction.pasteWithoutFormatting.modifierFlags.description
  }
}
