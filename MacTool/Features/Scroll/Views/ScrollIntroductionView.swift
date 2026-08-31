//  ScrollIntroductionView.swift
//  MacTool
//  滚动功能的辅助功能权限引导页(取代 IntroductionViewController + storyboard 场景)。
//  用户未授予辅助功能权限时弹出:说明 + 授权按钮 + 轮询,授权后自动关闭。
//  权限检查/请求逻辑复用 Utils。

import SwiftUI

enum ScrollPermissionRequirement {
  case accessibility
  case inputMonitoring
}

struct ScrollIntroductionView: View {
  let requirement: ScrollPermissionRequirement
  /// 授权成功后的回调(用于关闭承载窗口)。
  var onAuthorized: () -> Void

  @State private var isAuthorized = Utils.isHadAccessibilityPermissions()
  private let pollTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "cursorarrow.motionlines")
        .font(.system(size: 48))
        .foregroundStyle(.tint)

      Text(title)
        .font(.system(size: 18, weight: .semibold))

      Text(message)
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)

      Button {
        openRequiredSystemSettings()
      } label: {
        Text(primaryButtonTitle)
          .frame(minWidth: 160)
      }
      .controlSize(.large)
      .buttonStyle(.borderedProminent)
      .disabled(requirement == .accessibility && isAuthorized)

      if requirement == .inputMonitoring {
        Button("授权后重新检测") {
          NotificationCenter.default.post(name: .mtHIDDeviceAccessRetryRequested, object: nil)
        }
        .buttonStyle(.link)
      }
    }
    .padding(32)
    .frame(width: 420, height: 300)
    .onReceive(pollTimer) { _ in
      if requirement == .accessibility {
        let authorized = Utils.isHadAccessibilityPermissions()
        isAuthorized = authorized
        if authorized {
          onAuthorized()
        }
      }
    }
  }

  private var title: String {
    switch requirement {
    case .accessibility:
      return "需要辅助功能权限"
    case .inputMonitoring:
      return "需要输入监控权限"
    }
  }

  private var message: String {
    switch requirement {
    case .accessibility:
      return "MacTool 的滚动增强需要辅助功能权限才能拦截并平滑鼠标滚轮事件。请在系统设置中授权后返回。"
    case .inputMonitoring:
      return "MacTool 无法打开鼠标的底层 HID 接口，因此 Logitech 鼠标的按键映射和设备级滚动控制暂不可用。重新安装或重新签名后，请在“系统设置 > 隐私与安全性 > 输入监控”中重新开启 MacTool，然后回到此处重新检测。"
    }
  }

  private var primaryButtonTitle: String {
    switch requirement {
    case .accessibility:
      return isAuthorized ? "已授权" : "打开系统设置授权"
    case .inputMonitoring:
      return "打开输入监控设置"
    }
  }

  private func openRequiredSystemSettings() {
    switch requirement {
    case .accessibility:
      Utils.requireAccessibilityPermissions()
    case .inputMonitoring:
      guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else { return }
      NSWorkspace.shared.open(url)
    }
  }
}
