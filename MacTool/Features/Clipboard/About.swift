import AppKit

@MainActor
class About {
  func openAbout(_ sender: NSMenuItem?) {
    UnifiedSettings.shared.showAbout()
  }
}
