//  ScrollingSettingsView.swift
//  MacTool
//  滚动「滚动」设置页,取代 PreferencesScrollingViewController + storyboard 场景。
//  绑定到 OptionsBindable(包 Options.shared.scroll),滚动引擎逻辑完全复用。

import SwiftUI

struct ScrollingSettingsView: View {
  @ObservedObject private var options = OptionsBindable.shared
  /// 嵌入中心页时为 true:跳过自带 scaffold,只返回 sections,由 hub 统一滚动。
  var embedded: Bool = false

  @ViewBuilder
  private var sections: some View {
    MTSettingsSection("滚动") {
      Toggle("启用平滑滚动", isOn: options.smooth)
      Toggle("反转滚动方向", isOn: options.reverse)
    }

    MTSettingsSection("修饰键", footer: "按住对应按键可临时改变滚动行为。点按录制,或用清除按钮移除。") {
      hotkeyRow("加速键", hotkey: options.dash, description: "加快在长页面时的滚动速度")
      hotkeyRow("转换键", hotkey: options.toggle, description: "按下时将垂直滚动变为水平滚动")
      hotkeyRow("禁用键", hotkey: options.block, description: "按下时禁用平滑滚动")
    }

    MTSettingsSection("参数") {
      sliderRow("最短步长", value: options.step, range: 10...100, description: "控制单次滚动的最短距离")
      sliderRow("速度增益", value: options.speed, range: 1...10, description: "控制持续滚动的跟踪速度增益")
      sliderRow("持续时间", value: options.duration, range: 1...5, description: "控制滚动的缓动持续时间")
    }
  }

  var body: some View {
    if embedded {
      sections
    } else {
      MTSettingsScaffold { sections }
    }
  }

  private func hotkeyRow(_ label: String, hotkey: Binding<ScrollHotkey?>, description: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      MTSettingsRow(label) {
        HStack(spacing: 6) {
          KeyRecorderRepresentable(hotkey: hotkey.wrappedValue) { recorded in
            hotkey.wrappedValue = recorded
          }
          .frame(width: 120, height: 24)

          Button {
            hotkey.wrappedValue = nil
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
      .buttonStyle(.borderless)
      .help("清除")
      .accessibilityLabel("清除")
      .disabled(hotkey.wrappedValue == nil)
        }
      }
    Text(LocalizedStringKey(description))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.leading, MTSettingsMetrics.labelColumnWidth + 10)
    }
  }

  private func sliderRow(
    _ label: String,
    value: Binding<Double>,
    range: ClosedRange<Double>,
    description: String
  ) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      MTSettingsRow(label) {
        HStack {
          Slider(value: value, in: range)
            .frame(width: 200)
          Text(String(format: "%.2f", value.wrappedValue))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(width: 48, alignment: .trailing)
        }
      }
    Text(LocalizedStringKey(description))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.leading, MTSettingsMetrics.labelColumnWidth + 10)
    }
  }
}
