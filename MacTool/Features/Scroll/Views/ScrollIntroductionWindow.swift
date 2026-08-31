//  ScrollIntroductionWindow.swift
//  MacTool
//  用 NSWindow + NSHostingController 承载 SwiftUI 版滚动权限引导页,
//  取代 storyboard 的 introductionWindowController 场景。

import AppKit
import SwiftUI

@MainActor
enum ScrollIntroductionWindow {
  private static var window: NSWindow?

  static func show(_ requirement: ScrollPermissionRequirement = .accessibility) {
    if let existing = window {
      existing.contentViewController = NSHostingController(
        rootView: ScrollIntroductionView(requirement: requirement, onAuthorized: { close() })
      )
      existing.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }

    let root = ScrollIntroductionView(requirement: requirement, onAuthorized: { close() })
    let win = NSWindow(
      contentRect: .zero,
      styleMask: [.titled, .closable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    win.contentViewController = NSHostingController(rootView: root)
    win.title = ""
    win.titlebarAppearsTransparent = true
    win.isReleasedWhenClosed = false
    win.setContentSize(NSSize(width: 420, height: 300))
    win.center()
    window = win

    win.makeKeyAndOrderFront(nil)
    if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(win.frame) }) {
      win.center()
    }
    NSApp.activate(ignoringOtherApps: true)
  }

  static func close() {
    window?.close()
    window = nil
  }
}
