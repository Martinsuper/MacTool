import AppKit

struct Accessibility {
  static var isAllowed: Bool { AXIsProcessTrusted() }

  @discardableResult
  static func check() -> Bool {
    guard !isAllowed else { return true }
    Task { @MainActor in UnifiedSettings.shared.showPermissions() }
    return false
  }
}
