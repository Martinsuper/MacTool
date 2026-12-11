import SwiftUI

struct PermissionsSettingsView: View {
  @State private var permissions = AppPermissions.shared
  @State private var showHelp = false

  private var targets: [PermissionTarget] {
    guard let target = permissions.target else { return PermissionTarget.allCases }
    return [target] + PermissionTarget.allCases.filter { $0 != target }
  }

  var body: some View {
    ScrollViewReader { proxy in
      MTSettingsScaffold {
        HStack(alignment: .firstTextBaseline) {
          Text("按功能授权，返回此窗口后自动更新状态。")
            .font(.system(size: 12)).foregroundStyle(.secondary)
          Spacer(minLength: 8)
          Button(permissions.isRefreshing ? "检测中…" : "重新检测权限") {
            permissions.refresh(showFeedback: true)
          }
          .controlSize(.small)
          .disabled(permissions.isRefreshing || permissions.requestingFinder)
          .accessibilityIdentifier("permissions-refresh")
        }
        if let target = permissions.target {
          Label(target.reason, systemImage: "info.circle")
            .font(.system(size: 13, weight: .medium))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(target.reason)
            .accessibilityIdentifier("permissions-context")
        }
        if let error = permissions.actionError {
          Label(error, systemImage: "exclamationmark.triangle")
            .font(.system(size: 12)).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .id("permissions-error")
            .accessibilityIdentifier("permissions-error")
        }
        if let feedback = permissions.feedback {
          Text(feedback).font(.system(size: 12)).foregroundStyle(.secondary)
            .accessibilityIdentifier("permissions-feedback")
        }
        ForEach(targets, id: \.self) { target in
          permissionCard(target)
            .id(target)
        }
        DisclosureGroup("授权遇到问题", isExpanded: $showHelp) {
          VStack(alignment: .leading, spacing: 8) {
            Text("请确认系统授权列表中的 MacTool 是当前版本。若存在旧副本，可移除旧条目，再添加当前应用。授权后如系统提示重新打开应用，请按提示操作。")
              .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Button("在访达中显示当前应用") {
              NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
          }
          .padding(.top, 8)
        }
        .font(.system(size: 12))
        .accessibilityIdentifier("permissions-help")
      }
      .onAppear { permissions.refresh() }
      .onChange(of: permissions.actionError) {
        if permissions.actionError != nil { proxy.scrollTo("permissions-error", anchor: .top) }
      }
      .onChange(of: permissions.navigationID) {
        if let target = permissions.target { proxy.scrollTo(target, anchor: .top) }
      }
    }
  }

  private func granted(_ target: PermissionTarget) -> Bool {
    switch target {
    case .accessibility: permissions.accessibility
    case .screenRecording: permissions.screenRecording
    case .finderAutomation: permissions.finderAutomation == .granted
    }
  }

  private func status(_ target: PermissionTarget) -> String {
    if target == .finderAutomation { return permissions.finderAutomation.title }
    return granted(target) ? "已授权" : "未授权"
  }

  private func explanation(_ target: PermissionTarget) -> String {
    switch target {
    case .accessibility: "用于自动粘贴、平滑滚动与按键绑定。未授权时仍可记录剪贴板历史、启动应用。"
    case .screenRecording: "用于截取屏幕画面。未授权时仍可编辑已有图片。"
    case .finderAutomation: "用于钉住 Finder 所选图片、上传所选文件。首次使用可点击“授权 Finder…”。"
    }
  }

  private func permissionCard(_ target: PermissionTarget) -> some View {
    let isGranted = granted(target)
    let expanded = !isGranted || permissions.target == target
    return MTSettingsSection {
      HStack(spacing: 10) {
        Text(target.title).font(.system(size: 13, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
        Spacer(minLength: 4)
        Label {
          Text(status(target)).foregroundStyle(.primary)
        } icon: {
          Image(systemName: isGranted ? "checkmark.circle.fill" : "info.circle")
            .foregroundStyle(isGranted ? Color(nsColor: .systemGreen) : .secondary)
        }
          .font(.system(size: 12, weight: .medium))
          .fixedSize()
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("\(target.title)：\(status(target))")
          .accessibilityIdentifier("permissions-\(target.rawValue)-status")
        if isGranted {
          Button("管理…") { openSettings(target) }
            .controlSize(.small)
            .accessibilityLabel("管理\(target.title)权限")
            .accessibilityIdentifier(actionIdentifier(target))
        }
      }
      if expanded {
        Text(explanation(target)).font(.system(size: 12)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if !isGranted { permissionAction(target) }
      }
      if target == .finderAutomation { finderGuidance }
      if target == .accessibility { listenerStatus }
    }
    .overlay {
      if permissions.target == target {
        RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor, lineWidth: 1.5)
          .allowsHitTesting(false)
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func actionIdentifier(_ target: PermissionTarget) -> String {
    switch target {
    case .accessibility: "permissions-accessibility-settings"
    case .screenRecording: "permissions-screen-recording-settings"
    default: "permissions-\(target.rawValue)-settings"
    }
  }

  @ViewBuilder
  private func permissionAction(_ target: PermissionTarget) -> some View {
    HStack(spacing: 10) {
      if target == .finderAutomation && permissions.finderAutomation != .denied {
        Button(permissions.requestingFinder ? "等待系统授权…" : "授权 Finder…") { permissions.requestFinderAutomation() }
          .disabled(permissions.requestingFinder || permissions.isRefreshing)
          .accessibilityIdentifier("permissions-finder-request")
      } else if target == .accessibility || target == .screenRecording {
        Button("前往授权…") { openSettings(target) }
          .buttonStyle(.borderedProminent)
          .accessibilityIdentifier(actionIdentifier(target))
      } else {
        Button("前往授权…") { openSettings(target) }
          .accessibilityIdentifier(actionIdentifier(target))
      }
      if target == .finderAutomation && permissions.finderAutomation != .denied {
        Button("打开自动化设置…") { permissions.openAutomationSettings() }
      }
    }
    .controlSize(.small)
  }

  @ViewBuilder private var finderGuidance: some View {
    if permissions.finderAutomation == .denied {
      Text("在系统设置 → 隐私与安全性 → 自动化中，开启 MacTool 下的 Finder。")
        .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
    } else if case .unavailable(let code) = permissions.finderAutomation {
      Text("检测失败（\(code)）。请确认 Finder 已打开后重试。")
        .font(.system(size: 12))
    }
  }

  private var listenerStatus: some View {
    let controller = FeatureRuntimeController.shared?.features.compactMap { $0 as? any InputListenerReporting }.first
    let status = InputMonitorStatus(tapActive: controller?.inputTapActive ?? false,
                                    enabled: controller?.isEnabled ?? false,
                                    accessibility: permissions.accessibility,
                                    creationFailed: permissions.inputListenerFailed)
    return VStack(alignment: .leading, spacing: 6) {
      Divider()
      HStack {
        Label(status.title, systemImage: status.symbol).font(.system(size: 12))
          .accessibilityIdentifier("permissions-listener-status")
        Spacer(minLength: 4)
        if !status.isReady && (controller?.isEnabled ?? false) {
          Button("重新启用输入监听") { permissions.retryInputListener() }
            .controlSize(.small)
            .disabled(!permissions.accessibility)
            .accessibilityIdentifier("permissions-listener-retry")
        }
      }
      if let footer = status.footer {
        Text(footer).font(.system(size: 12)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func openSettings(_ target: PermissionTarget) {
    switch target {
    case .accessibility: permissions.requestAccessibility()
    case .screenRecording: permissions.requestScreenRecording()
    case .finderAutomation: permissions.openAutomationSettings()
    }
  }
}
