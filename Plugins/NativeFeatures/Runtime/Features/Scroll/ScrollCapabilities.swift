#if MACTOOL_FEATURE_SCROLL || MACTOOL_UI_TEST_HOST
import SwiftUI

extension ScrollController: SettingsAttachable {}

extension ScrollController: InputListenerReporting {
    var inputTapActive: Bool { tapActive }

    func reconnectInputListener() { reconnect() }
}

extension ScrollController: FeatureSettingsProviding {
    func makeSettingsView(for pane: SettingsPaneID) -> AnyView? {
        switch pane {
        case .input:
            return AnyView(ScrollingSettingsView(controller: self))
        case .buttons:
            return AnyView(ButtonsSettingsView(controller: self))
        default:
            return nil
        }
    }
}

#endif
