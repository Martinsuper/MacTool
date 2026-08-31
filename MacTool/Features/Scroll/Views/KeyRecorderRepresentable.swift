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
    nsView.title = hotkey?.displayName
      ?? NSLocalizedString("scroll_click_to_record", value: "Click to Record", comment: "")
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

/// Records the full trigger used by a mouse-button binding. Unlike the scroll
/// hotkey recorder it preserves modifiers and accepts mouse, keyboard, and
/// Logitech HID++ events through KeyRecorder's adaptive mode.
struct ButtonBindingRecorderRepresentable: NSViewRepresentable {
  let trigger: RecordedEvent?
  let canRecord: (RecordedEvent) -> Bool
  let onRecord: (RecordedEvent, Bool) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(canRecord: canRecord, onRecord: onRecord)
  }

  func makeNSView(context: Context) -> NSButton {
    let button = NSButton(
      title: "",
      target: context.coordinator,
      action: #selector(Coordinator.startRecording(_:))
    )
    button.bezelStyle = .rounded
    button.setButtonType(.momentaryPushIn)
    context.coordinator.button = button
    return button
  }

  func updateNSView(_ nsView: NSButton, context: Context) {
    context.coordinator.canRecord = canRecord
    context.coordinator.onRecord = onRecord
    nsView.title = trigger?.displayComponents.joined(separator: " ")
      ?? NSLocalizedString("scroll_click_to_record", value: "Click to Record", comment: "")
    nsView.setAccessibilityIdentifier("scroll-record-button-trigger")
  }

  final class Coordinator: NSObject, KeyRecorderDelegate {
    private let recorder = KeyRecorder()
    var canRecord: (RecordedEvent) -> Bool
    var onRecord: (RecordedEvent, Bool) -> Void
    weak var button: NSButton?

    init(
      canRecord: @escaping (RecordedEvent) -> Bool,
      onRecord: @escaping (RecordedEvent, Bool) -> Void
    ) {
      self.canRecord = canRecord
      self.onRecord = onRecord
      super.init()
      recorder.delegate = self
    }

    @objc func startRecording(_ sender: NSButton) {
      recorder.startRecording(from: sender, mode: .adaptive)
    }

    func validateRecordedEvent(_ recorder: KeyRecorder, event: InputEvent) -> Bool {
      canRecord(RecordedEvent(from: event))
    }

    func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
      onRecord(RecordedEvent(from: event), isDuplicate)
    }
  }
}
