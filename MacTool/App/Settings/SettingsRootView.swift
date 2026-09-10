import SwiftUI

struct SettingsRootView: View {
  @Binding var selection: SettingsPaneID

  var body: some View {
    NavigationSplitView {
      List(selection: $selection) {
        ForEach(SettingsPaneID.Group.allCases) { group in
          Section(group.title) {
            ForEach(panes(in: group)) { pane in
              Label(pane.title, systemImage: pane.systemImage)
                .tag(pane)
                .accessibilityIdentifier("settings-sidebar-\(pane.rawValue)")
            }
          }
        }
      }
      .listStyle(.sidebar)
      .navigationSplitViewColumnWidth(min: MTSettingsMetrics.sidebarWidth, ideal: MTSettingsMetrics.sidebarWidth)
      .accessibilityIdentifier("settings-sidebar")
    } detail: {
      detail
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(
      minWidth: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth,
      minHeight: MTSettingsMetrics.windowContentHeight
    )
    .accessibilityIdentifier("settings-root")
  }

  private func panes(in group: SettingsPaneID.Group) -> [SettingsPaneID] {
    SettingsPaneID.allCases.filter { $0.group == group }
  }

  @ViewBuilder
  private var detail: some View {
    switch selection {
    case .clipboardGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        GeneralSettingsPane().mtLegacySettingsSurface()
      }
    case .clipboardStorage:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        StorageSettingsPane().mtLegacySettingsSurface()
      }
    case .clipboardRules:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        IgnoreSettingsPane().mtLegacySettingsSurface()
        AdvancedSettingsPane().mtLegacySettingsSurface()
      }
    case .clipboardPins:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        PinsSettingsPane()
          .environment(AppState.shared)
          .modelContainer(Storage.shared.container)
          .mtLegacySettingsSurface()
      }
    case .clipboardQuickPhrases:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        QuickPhrasesSettingsPane()
          .environment(AppState.shared)
          .modelContainer(Storage.shared.container)
          .mtLegacySettingsSurface()
      }
    case .clipboardAppearance:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        AppearanceSettingsPane().mtLegacySettingsSurface()
      }
    case .input:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        ScrollingSettingsView(embedded: true)
        ButtonsSettingsView(embedded: true)
      }
    case .launcher:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        LauncherAppListView(embedded: true)
        LauncherGeneralView(embedded: true)
      }
    case .menuBarGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        MenuBarSettingsView(embedded: true)
      }
    case .about:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        AboutPage()
      }
    }
  }
}

private struct SettingsPage<Content: View>: View {
  let title: String
  let identifier: String
  @ViewBuilder let content: Content

  var body: some View {
    MTSettingsScaffold {
      MTSettingsCompactTitle(title)
      content
    }
    .navigationTitle(title)
    .accessibilityIdentifier("settings-page-\(identifier)")
  }
}

private struct AboutPage: View {
  var body: some View {
    Form {
      Section {
        LabeledContent("Version", value: appVersion)
        LabeledContent("Data & Privacy", value: "Local-first")
        LabeledContent("Keyboard Shortcuts", value: "Configured in each feature")
      }
    }
    .formStyle(.grouped)
  }

  private var appVersion: String {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    return build.isEmpty ? version : "\(version) (\(build))"
  }
}
