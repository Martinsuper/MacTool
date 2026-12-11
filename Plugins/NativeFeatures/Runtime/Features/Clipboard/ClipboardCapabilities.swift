#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import SwiftUI

extension ClipboardController: SettingsAttachable {}

extension ClipboardController: FeatureSettingsProviding {
    func makeSettingsView(for pane: SettingsPaneID) -> AnyView? {
        switch pane {
        case .clipboardGeneral, .clipboardStorage, .clipboardRules, .clipboardPins,
             .clipboardQuickPhrases, .clipboardAppearance:
            return AnyView(ClipboardSettingsView(pane: pane, controller: self))
        default:
            return nil
        }
    }
}

extension ClipboardController {
    func performPrimaryAction() { togglePopup() }

    var diagnosticsByteCount: Int64 { ClipboardLibrary.persistentByteCount() }

    func configureUITest(arguments: [String]) {
        // Deterministic in-memory fixture for panel interaction tests; no user
        // clipboard database or persisted phrases are touched.
        if arguments.contains("--ui-test-seed-quick-phrase") {
            savePhrase(ClipPhrase(id: "ui-test-phrase", trigger: "AbC", values: ["alpha", "beta"]))
        }
        if arguments.contains("--ui-test-open-clipboard") {
            DispatchQueue.main.async { [weak self] in
                self?.togglePopup()
            }
        }
    }
}

#endif
