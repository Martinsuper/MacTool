#if MACTOOL_FEATURE_LAUNCHER || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI

extension LauncherController: SettingsAttachable {}

extension LauncherController: FeatureSettingsProviding {
    func makeSettingsView(for pane: SettingsPaneID) -> AnyView? {
        switch pane {
        case .launcherShortcuts:
            return AnyView(LauncherGeneralView(controller: self))
        case .launcher:
            return AnyView(LauncherAppListView(controller: self))
        default:
            return nil
        }
    }
}

extension LauncherController {
    func performPrimaryAction() {
        guard let menu = menuActions().first?.submenu else { return }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

#endif
