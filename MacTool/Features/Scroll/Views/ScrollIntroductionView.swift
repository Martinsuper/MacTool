//  ScrollIntroductionView.swift
//  MacTool
//  滚动功能的辅助功能权限引导页(取代 IntroductionViewController + storyboard 场景)。
//  用户未授予辅助功能权限时弹出:说明 + 授权按钮 + 轮询,授权后自动关闭。
//  权限检查/请求逻辑复用 Utils。

import SwiftUI

struct ScrollIntroductionView: View {
  /// 授权成功后的回调(用于关闭承载窗口)。
  var onAuthorized: () -> Void

  @State private var isAuthorized = Utils.isHadAccessibilityPermissions()
  private let pollTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "cursorarrow.motionlines")
        .font(.system(size: 48))
        .foregroundStyle(.tint)

      Text("需要辅助功能权限")
        .font(.system(size: 18, weight: .semibold))

      Text("MacTool 的滚动增强需要辅助功能权限才能拦截并平滑鼠标滚轮事件。请在系统设置中授权后返回。")
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)

      Button {
        Utils.requireAccessibilityPermissions()
      } label: {
        Text(isAuthorized ? "已授权" : "打开系统设置授权")
          .frame(minWidth: 160)
      }
      .controlSize(.large)
      .buttonStyle(.borderedProminent)
      .disabled(isAuthorized)
    }
    .padding(32)
    .frame(width: 420, height: 300)
    .onReceive(pollTimer) { _ in
      let authorized = Utils.isHadAccessibilityPermissions()
      isAuthorized = authorized
      if authorized {
        onAuthorized()
      }
    }
  }
}
