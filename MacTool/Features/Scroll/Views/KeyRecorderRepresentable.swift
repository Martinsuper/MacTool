//  KeyRecorderRepresentable.swift
//  MacTool
//  把 MacTool 自制的 KeyRecorder(CGEventTap 引擎,支持滚轮修饰键/鼠标键)桥接进 SwiftUI。
//  录制机制完全复用 —— 这类滚轮修饰键无法用 KeyboardShortcuts 表达,只统一其外观。
//  录制结果通过 onRecord 回调交给调用方写回 Options。

import SwiftUI
import AppKit

struct KeyRecorderRepresentable: NSViewRepresentable {
  /// 当前热键(用于展示 displayName)。
  let hotkey: ScrollHotkey?
  /// 录制完成回调。
  let onRecord: (ScrollHotkey) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(onRecord: onRecord)
  }

  func makeNSView(context: Context) -> NSButton {
    let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.startRecording(_:)))
    button.bezelStyle = .rounded
    button.setButtonType(.momentaryPushIn)
    context.coordinator.button = button
    return button
  }

  func updateNSView(_ nsView: NSButton, context: Context) {
    context.coordinator.onRecord = onRecord
    nsView.title = hotkey?.displayName ?? "点按录制"
  }

  final class Coordinator: NSObject, KeyRecorderDelegate {
    private let recorder = KeyRecorder()
    var onRecord: (ScrollHotkey) -> Void
    weak var button: NSButton?

    init(onRecord: @escaping (ScrollHotkey) -> Void) {
      self.onRecord = onRecord
      super.init()
      recorder.delegate = self
    }

    @objc func startRecording(_ sender: NSButton) {
      recorder.startRecording(from: sender, mode: .singleKey)
    }

    func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
      onRecord(ScrollHotkey(from: event))
    }
  }
}
