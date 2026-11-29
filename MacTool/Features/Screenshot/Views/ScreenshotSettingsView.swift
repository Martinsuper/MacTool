//  ScreenshotSettingsView.swift
//  MacTool
//
//  截图设置页：快捷键录制与保存行为。

import SwiftUI

struct ScreenshotSettingsView: View {
  @State private var savePNGToDesktop = ScreenshotSettings.savePNGToDesktop
  @State private var permissions = AppPermissions.shared
  /// 嵌入中心页时为 true：跳过自带 scaffold，只返回 sections，由 hub 统一滚动。
  var embedded: Bool = true

  @ViewBuilder
  private var sections: some View {
    MTSettingsSection("快捷键") {
      HotkeyRecorder(name: .screenshotCapture)
      Text("在任意界面按下快捷键即可开始截图：悬停点击截取整个窗口，拖拽框选任意区域，Esc 或右键取消。")
        .font(.system(size: 12)).foregroundStyle(.secondary)
      Text("提示：F1–F12 单键默认被系统用作媒体键（亮度、音量等），按了不生效。请改用带修饰键的组合，或在「系统设置 → 键盘」开启「将 F1、F2 等键用作标准功能键」。")
        .font(.system(size: 12)).foregroundStyle(.secondary)
      if !permissions.screenRecording {
        HStack {
          Label("截图需要“屏幕录制”权限。", systemImage: "lock.shield")
            .font(.system(size: 12)).foregroundStyle(.secondary)
          Spacer()
          Button("前往授权…") { permissions.requestScreenRecording() }
            .controlSize(.small)
        }
      }
    }

    MTSettingsSection("保存", footer: "截图始终自动复制进剪贴板，并出现在剪贴板历史中。") {
      Toggle("同时保存 PNG 到桌面", isOn: $savePNGToDesktop)
        .onChange(of: savePNGToDesktop) { _, newValue in
          ScreenshotSettings.savePNGToDesktop = newValue
        }
    }
    .onAppear {
      permissions.refresh()
      savePNGToDesktop = ScreenshotSettings.savePNGToDesktop
    }
  }

  var body: some View {
    if embedded {
      sections
      ScreenshotProviderSettingsView()
    } else {
      MTSettingsScaffold {
        sections
        ScreenshotProviderSettingsView()
      }
    }
  }
}
