import Foundation
@testable import NativeFeatureRuntime
import XCTest

final class InputSettingsTests: XCTestCase {
    @MainActor
    func testDecodesExistingConfigurationIgnoringRemovedFields() throws {
        let suite = "MacTool.CoreTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyPayload: [String: Any] = [
            "wheel": [
                "reverse": true,
                "reverseVertical": true,
                "reverseHorizontal": true,
                "smooth": false,
                "smoothVertical": false,
                "smoothHorizontal": false,
                "smoothContinuous": true,
                "minimumStep": 42.0,
                "gain": 3.5,
                "duration": 0.3
            ],
            "allowlist": true,
            "profiles": [],
            "rules": [
                [
                    "id": UUID().uuidString,
                    "trigger": ["key": ["type": "mouse", "code": 3], "modifiers": 0],
                    "action": "copy",
                    "path": "",
                    "arguments": [],
                    "enabled": true
                ]
            ],
            "unsupportedRules": 1
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: legacyPayload), forKey: "mactool.input.configuration")

        let settings = InputSettings(defaults: defaults)
        XCTAssertTrue(settings.configuration.wheel.reverse)
        XCTAssertFalse(settings.configuration.wheel.smooth)
        XCTAssertEqual(settings.configuration.wheel.gain, 3.5)
        XCTAssertEqual(settings.configuration.rules.first?.action, .copy)
        XCTAssertEqual(settings.configuration.rules.first?.trigger?.key.code, 3)
        XCTAssertEqual(InputSettings(defaults: defaults).configuration, settings.configuration)

        let wheelData = try JSONEncoder().encode(settings.configuration.wheel)
        let wheel = try XCTUnwrap(JSONSerialization.jsonObject(with: wheelData) as? [String: Any])
        XCTAssertEqual(Set(wheel.keys), ["smooth", "reverse", "gain"])
    }
}
