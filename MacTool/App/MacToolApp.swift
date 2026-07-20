import SwiftUI

@main
struct MacToolApp: App {
  @NSApplicationDelegateAdaptor(MacToolAppDelegate.self) var appDelegate

  // A sceneless SwiftUI app is impossible, so we keep one always-hidden
  // MenuBarExtra scene. The real, visible status item is created by
  // MacToolAppDelegate so that all four features share one control icon.
  @State private var hiddenMenu = false

  var body: some Scene {
    MenuBarExtra("", isInserted: $hiddenMenu) {
      EmptyView()
    }
  }
}
