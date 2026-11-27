import Foundation
import XCTest
@testable import MacTool

final class InputSettingsTests: XCTestCase {
    @MainActor
    func testImportsStoredPreferencesAndLeavesUnknownDeviceRulesInPlace() async throws {
        let suite = "MacTool.CoreTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: "reverse")
        defaults.set(true, forKey: "reverseHorizontal")
        defaults.set(false, forKey: "smooth")
        let oldBindings = try JSONSerialization.data(withJSONObject: [
            ["triggerEvent": ["type": "mouse", "code": 3, "modifiers": 0], "systemShortcutName": "copy"],
            ["triggerEvent": ["type": "mouse", "code": 4, "deviceFilter": ["vendorID": 1133]], "systemShortcutName": "paste"]
        ])
        defaults.set(oldBindings, forKey: "buttonBindings")

        let settings = InputSettings(defaults: defaults)
        XCTAssertTrue(settings.configuration.wheel.reverse)
        XCTAssertTrue(settings.configuration.wheel.reverseHorizontal)
        XCTAssertFalse(settings.configuration.wheel.smooth)
        XCTAssertEqual(settings.configuration.rules.first?.action, .copy)
        XCTAssertEqual(settings.configuration.rules.first?.trigger?.key.code, 3)
        XCTAssertEqual(settings.configuration.unsupportedRules, 1)
        XCTAssertEqual(defaults.data(forKey: "buttonBindings"), oldBindings)
        XCTAssertEqual(InputSettings(defaults: defaults).configuration, settings.configuration)
    }
}
