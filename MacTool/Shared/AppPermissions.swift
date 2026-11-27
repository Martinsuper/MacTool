import AppKit
import ApplicationServices
import CoreGraphics
import Observation

/// Permission checks never prompt. Requests happen only from an explicit user action.
@MainActor
@Observable
final class AppPermissions {
  static let shared = AppPermissions()

  private(set) var accessibility = AXIsProcessTrusted()
  private(set) var inputMonitoring = CGPreflightListenEventAccess()
  private(set) var screenRecording = CGPreflightScreenCaptureAccess()
  private(set) var deviceAccessNeedsAttention = false

  func refresh() {
    accessibility = AXIsProcessTrusted()
    inputMonitoring = CGPreflightListenEventAccess()
    screenRecording = CGPreflightScreenCaptureAccess()
  }

  func reportDeviceAccessDenied() {
    deviceAccessNeedsAttention = true
    refresh()
  }

  func requestAccessibility() {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    openSettings("Privacy_Accessibility")
    refresh()
  }

  func requestInputMonitoring() {
    _ = CGRequestListenEventAccess()
    openSettings("Privacy_ListenEvent")
    refresh()
  }

  func requestScreenRecording() {
    _ = CGRequestScreenCaptureAccess()
    openSettings("Privacy_ScreenCapture")
    refresh()
  }

  func openAutomationSettings() { openSettings("Privacy_Automation") }

  func retryDeviceAccess() {
    refresh()
    MacToolAppDelegate.shared?.features.compactMap { $0 as? ScrollController }.first?.reconnect()
  }

  func markDeviceAccessRecovered() {
    deviceAccessNeedsAttention = false
  }

  private func openSettings(_ anchor: String) {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
    NSWorkspace.shared.open(url)
  }
}
