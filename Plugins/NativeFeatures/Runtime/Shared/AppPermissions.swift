import AppKit
import ApplicationServices
import CoreGraphics
import Observation

enum PermissionTarget: String, CaseIterable {
  case accessibility, screenRecording, finderAutomation

  var title: String {
    switch self {
    case .accessibility: "辅助功能"
    case .screenRecording: "屏幕录制"
    case .finderAutomation: "Finder 自动化"
    }
  }

  var reason: String {
    switch self {
    case .accessibility: "自动粘贴和鼠标增强需要辅助功能权限。"
    case .screenRecording: "截图需要屏幕录制权限。授权后，请再次使用截图快捷键。"
    case .finderAutomation: "读取 Finder 中选中的图片或文件需要自动化权限。"
    }
  }
}

/// Permission checks never prompt. Requests happen only from an explicit user action.
@MainActor
@Observable
final class AppPermissions {
  static let shared = AppPermissions()

  private(set) var accessibility = AXIsProcessTrusted()
  private(set) var screenRecording = CGPreflightScreenCaptureAccess()
  private(set) var inputListenerFailed = false
  private(set) var finderAutomation: FinderAutomationStatus = .checking
  private(set) var isRefreshing = false
  private(set) var requestingFinder = false
  private(set) var feedback: String?
  private(set) var actionError: String?
  @ObservationIgnored private var requestErrorTarget: PermissionTarget?
  var target: PermissionTarget?
  // Each navigation gets a token so repeated jumps to the same permission scroll again.
  private(set) var navigationID = UUID()
  @ObservationIgnored private var refreshTask: Task<Void, Never>?

  func focus(_ target: PermissionTarget?) {
    self.target = target
    navigationID = UUID()
    feedback = nil
    actionError = nil
    requestErrorTarget = nil
  }

  func refresh(showFeedback: Bool = false) {
    if showFeedback { actionError = nil }
    accessibility = AXIsProcessTrusted()
    screenRecording = CGPreflightScreenCaptureAccess()
    // Coalesce activation and appearance checks while a system request is pending.
    guard !isRefreshing else { return }
    isRefreshing = true
    if showFeedback { feedback = nil }
    refreshTask = Task {
      let finderStatus = await FinderAutomationAuthorization.shared.status()
      if !requestingFinder { finderAutomation = finderStatus }
      if requestErrorTarget == .finderAutomation && finderAutomation == .granted {
        actionError = nil
        requestErrorTarget = nil
      }
      isRefreshing = false
      refreshTask = nil
      if showFeedback {
        feedback = "检测完成。权限状态已更新；输入监听状态单独显示。"
      }
    }
  }

  func reportInputListenerFailure() { inputListenerFailed = true }
  func markInputListenerRecovered() { inputListenerFailed = false }

  func requestAccessibility() {
    if !accessibility {
      // 字面量与 kAXTrustedCheckOptionPrompt 等值（Swift 6 下全局符号不可并发引用）。
      let options = ["AXTrustedCheckOptionPrompt": true]
      _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
    openSettings("Privacy_Accessibility")
    refresh()
  }

  func requestScreenRecording() {
    if !screenRecording { _ = CGRequestScreenCaptureAccess() }
    openSettings("Privacy_ScreenCapture")
    refresh()
  }

  func requestFinderAutomation() {
    guard !requestingFinder else { return }
    requestingFinder = true
    actionError = nil
    requestErrorTarget = .finderAutomation
    Task {
      // AEDeterminePermissionToAutomateTarget requires a running target.
      if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty {
        do {
          guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
            throw CocoaError(.fileNoSuchFile)
          }
          let configuration = NSWorkspace.OpenConfiguration()
          configuration.activates = false
          _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
          actionError = "无法启动 Finder，请先打开 Finder 后重试。"
          requestingFinder = false
          return
        }
      }
      finderAutomation = await FinderAutomationAuthorization.shared.status(askUser: true)
      requestingFinder = false
      switch finderAutomation {
      case .denied:
        actionError = "Finder 自动化未获授权。请在系统设置 → 隐私与安全性 → 自动化中开启 MacTool 下的 Finder。"
      case .unavailable(let code):
        actionError = "无法检测 Finder 自动化权限（\(code)），请稍后重试。"
      case .finderNotRunning:
        actionError = "Finder 尚未就绪，请稍后重试。"
      default: break
      }
    }
  }

  func openAutomationSettings() { openSettings("Privacy_Automation") }

  func retryInputListener() {
    requestErrorTarget = nil
    actionError = nil
    feedback = nil
    refresh()
    guard let controller = FeatureRuntimeController.shared?.features.compactMap({ $0 as? any InputListenerReporting }).first else {
      actionError = "输入监听尚未初始化，请重新打开 MacTool 后重试。"
      return
    }
    controller.reconnectInputListener()
    let status = InputMonitorStatus(tapActive: controller.inputTapActive, enabled: controller.isEnabled,
                                    accessibility: accessibility, creationFailed: inputListenerFailed)
    feedback = status.title
  }

  private func openSettings(_ anchor: String) {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
    open(url)
  }

  private func open(_ url: URL) {
    requestErrorTarget = nil
    actionError = nil
    if !NSWorkspace.shared.open(url) {
      actionError = "无法打开系统设置，请手动前往系统设置检查权限。"
    }
  }
}
