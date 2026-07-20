import Cocoa
import Defaults
import Settings

class NormalStatusIcon: HelperstatusIcon {
    override init() {
        super.init()
        type = .normal
    }

    override func statusIconClicked(_: AnyObject?) {
        guard let currentEvent = NSApp.currentEvent else {
            return
        }

        if currentEvent.modifierFlags.contains(.option) &&
            !currentEvent.modifierFlags.contains(.control) &&
            !currentEvent.modifierFlags.contains(.command) {
            MenuBarIcons.shared.handleOptionClick()

            return
        }

        switch currentEvent.type {
        case .leftMouseDown:
            MenuBarIcons.shared.toggle()
        case .rightMouseDown:
            MainActor.assumeIsolated {
                UnifiedSettings.shared.show(.menuBarGeneral)
            }
        default:
            break
        }
    }
}
