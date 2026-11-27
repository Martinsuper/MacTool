import AppKit
import Foundation
import XCTest
@testable import MacTool

/// 滚动 / 鼠标增强的规则匹配与导入的确定性测试。所有用例只依赖注入的 UserDefaults suite。
@MainActor
final class InputRuleTests: XCTestCase {
    private struct Environment {
        let defaults: UserDefaults
        let suite: String
    }

    private func makeEnvironment(bindings: [[String: Any]]? = nil,
                                 extra: [String: Any] = [:]) throws -> Environment {
        let suite = "MacTool.InputRuleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (key, value) in extra { defaults.set(value, forKey: key) }
        if let bindings {
            defaults.set(try JSONSerialization.data(withJSONObject: bindings), forKey: "buttonBindings")
        }
        return Environment(defaults: defaults, suite: suite)
    }

    private func tearDown(_ environment: Environment) {
        environment.defaults.removePersistentDomain(forName: environment.suite)
    }

    // MARK: - WheelTuning 导入

    func testWheelTuningClampsOutOfRangeValues() {
        let tooHigh = WheelTuning(previous: ["step": 500.0, "speed": 0.5, "duration": 1000.0])
        XCTAssertEqual(tooHigh.minimumStep, 100)
        XCTAssertEqual(tooHigh.gain, 1)
        XCTAssertEqual(tooHigh.duration, 0.8)

        let tooLow = WheelTuning(previous: ["step": -99.0, "speed": 99.0, "duration": 0.0])
        XCTAssertEqual(tooLow.minimumStep, 0)
        XCTAssertEqual(tooLow.gain, 10)
        XCTAssertEqual(tooLow.duration, 0.05)
    }

    func testWheelTuningKeepsDefaultsWhenValuesAreMissing() {
        let tuning = WheelTuning(previous: [:])
        XCTAssertEqual(tuning.minimumStep, 34)
        XCTAssertEqual(tuning.gain, 2.7)
        XCTAssertEqual(tuning.duration, 0.25, accuracy: 0.0001)
        XCTAssertTrue(tuning.smooth)
        XCTAssertFalse(tuning.reverse)
    }

    func testWheelTuningConvertsLegacyDuration() {
        XCTAssertEqual(WheelTuning(previous: ["duration": 4.35]).duration, 0.25, accuracy: 0.0001)
        XCTAssertEqual(WheelTuning(previous: ["duration": 8.7]).duration, 0.5, accuracy: 0.0001)
    }

    func testWheelTuningReadsHorizontalAndSmoothingFlags() {
        let tuning = WheelTuning(previous: [
            "reverse": true, "reverseHorizontal": true, "smooth": false,
            "smoothVertical": false, "smoothHorizontal": true, "smoothSimTrackpad": true
        ])
        XCTAssertTrue(tuning.reverse)
        XCTAssertTrue(tuning.reverseHorizontal)
        XCTAssertFalse(tuning.smooth)
        XCTAssertFalse(tuning.smoothVertical)
        XCTAssertTrue(tuning.smoothHorizontal)
        XCTAssertTrue(tuning.smoothContinuous)
    }

    // MARK: - 按钮 / 滚轮规则导入

    func testImportsAliasedMouseAndScrollActions() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 3], "systemShortcutName": "mouseBackClick"],
            ["triggerEvent": ["type": "mouse", "code": 4], "systemShortcutName": "mouseForwardClick"],
            ["triggerEvent": ["type": "mouse", "code": 5], "systemShortcutName": "mouseMiddleClick"],
            ["triggerEvent": ["type": "keyboard", "code": 58], "systemShortcutName": "scrollDash"],
            ["triggerEvent": ["type": "keyboard", "code": 56], "systemShortcutName": "scrollToggle"],
            ["triggerEvent": ["type": "keyboard", "code": 55], "systemShortcutName": "scrollBlock"]
        ])
        defer { tearDown(environment) }
        let settings = InputSettings(defaults: environment.defaults)
        XCTAssertEqual(settings.configuration.rules.map(\.action),
                       [.back, .forward, .middleClick, .speed, .horizontal, .disableSmoothing])
        XCTAssertEqual(settings.configuration.unsupportedRules, 0)
        XCTAssertTrue(settings.configuration.rules.allSatisfy(\.enabled))
    }

    func testImportsDisabledRuleFlag() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 3], "systemShortcutName": "copy", "isEnabled": false]
        ])
        defer { tearDown(environment) }
        let rules = InputSettings(defaults: environment.defaults).configuration.rules
        XCTAssertEqual(rules.count, 1)
        XCTAssertFalse(try XCTUnwrap(rules.first).enabled)
    }

    func testUnknownActionCountsAsUnsupported() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 3], "systemShortcutName": "teleport"],
            ["triggerEvent": ["type": "mouse", "code": 4], "systemShortcutName": "copy"]
        ])
        defer { tearDown(environment) }
        let configuration = InputSettings(defaults: environment.defaults).configuration
        XCTAssertEqual(configuration.rules.map(\.action), [.copy])
        XCTAssertEqual(configuration.unsupportedRules, 1)
    }

    func testDeviceFilteredRuleIsLeftForManualReview() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 3, "deviceFilter": ["vendorID": 1133]],
             "systemShortcutName": "copy"]
        ])
        defer { tearDown(environment) }
        let configuration = InputSettings(defaults: environment.defaults).configuration
        XCTAssertTrue(configuration.rules.isEmpty)
        XCTAssertEqual(configuration.unsupportedRules, 1)
    }

    func testImportsCustomShortcutOutput() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 5],
             "systemShortcutName": "custom::keyboard:36:\(CGEventFlags.maskCommand.rawValue)"]
        ])
        defer { tearDown(environment) }
        let rule = try XCTUnwrap(InputSettings(defaults: environment.defaults).configuration.rules.first)
        XCTAssertEqual(rule.action, .shortcut)
        XCTAssertEqual(rule.output?.key, InputKey.keyboard(36))
        XCTAssertEqual(rule.output?.modifiers, CGEventFlags.maskCommand.rawValue)
    }

    func testRejectsCustomShortcutWithMissingFields() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 5], "systemShortcutName": "custom::keyboard:36"]
        ])
        defer { tearDown(environment) }
        XCTAssertEqual(InputSettings(defaults: environment.defaults).configuration.unsupportedRules, 1)
    }

    func testImportsOpenTargetScriptWithArguments() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 5], "systemShortcutName": "openTarget",
             "openTarget": ["kind": "script", "path": "/usr/bin/say", "arguments": ["hello", "world"]]]
        ])
        defer { tearDown(environment) }
        let rule = try XCTUnwrap(InputSettings(defaults: environment.defaults).configuration.rules.first)
        XCTAssertEqual(rule.action, .script)
        XCTAssertEqual(rule.path, "/usr/bin/say")
        XCTAssertEqual(rule.arguments, ["hello", "world"])
    }

    func testRejectsOpenTargetWithStringArguments() throws {
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 5], "systemShortcutName": "openTarget",
             "openTarget": ["kind": "app", "path": "/Applications/Safari.app", "arguments": "--new-window"]]
        ])
        defer { tearDown(environment) }
        let configuration = InputSettings(defaults: environment.defaults).configuration
        XCTAssertTrue(configuration.rules.isEmpty)
        XCTAssertEqual(configuration.unsupportedRules, 1)
    }

    func testMasksModifierFlagsToSupportedSet() throws {
        let unsupported: UInt64 = 1 << 16 // caps lock
        let raw = CGEventFlags.maskCommand.rawValue | unsupported
        let environment = try makeEnvironment(bindings: [
            ["triggerEvent": ["type": "mouse", "code": 3, "modifiers": NSNumber(value: raw)],
             "systemShortcutName": "copy"]
        ])
        defer { tearDown(environment) }
        let rule = try XCTUnwrap(InputSettings(defaults: environment.defaults).configuration.rules.first)
        XCTAssertEqual(rule.trigger?.modifiers, CGEventFlags.maskCommand.rawValue)
    }

    // MARK: - 滚动增强动作语义

    func testHeldScrollControlOnlyCoversWheelActions() {
        XCTAssertTrue(InputAction.speed.heldScrollControl)
        XCTAssertTrue(InputAction.horizontal.heldScrollControl)
        XCTAssertTrue(InputAction.disableSmoothing.heldScrollControl)
        for action in InputAction.allCases where action != .speed && action != .horizontal && action != .disableSmoothing {
            XCTAssertFalse(action.heldScrollControl, "\(action.rawValue) 不应被当作按住式滚动控制")
        }
    }

    func testKeyboardShortcutsForWheelControlsAreAbsent() {
        XCTAssertNil(InputAction.speed.keyboardShortcut)
        XCTAssertNil(InputAction.horizontal.keyboardShortcut)
        XCTAssertNil(InputAction.disableSmoothing.keyboardShortcut)
        tableViewShortcutAssertions()
    }

    private func tableViewShortcutAssertions(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(InputAction.paste.keyboardShortcut, InputChord(key: .keyboard(9), modifiers: CGEventFlags.maskCommand.rawValue), file: file, line: line)
        XCTAssertEqual(InputAction.nextTab.keyboardShortcut,
                       InputChord(key: .keyboard(124), modifiers: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue),
                       file: file, line: line)
        XCTAssertNil(InputAction.open.keyboardShortcut, file: file, line: line)
    }

    // MARK: - 配置持久化

    func testPersistsConfigurationAcrossInstances() throws {
        let environment = try makeEnvironment()
        defer { tearDown(environment) }
        let settings = InputSettings(defaults: environment.defaults)
        settings.configuration.wheel.reverse = true
        settings.configuration.wheel.minimumStep = 55
        settings.configuration.allowlist = true

        let reloaded = InputSettings(defaults: environment.defaults)
        XCTAssertEqual(reloaded.configuration, settings.configuration)
        XCTAssertTrue(reloaded.configuration.wheel.reverse)
        XCTAssertTrue(reloaded.configuration.allowlist)
        XCTAssertEqual(reloaded.configuration.wheel.minimumStep, 55)
    }

    func testNonPersistentSettingsIgnoreStoredConfiguration() throws {
        let environment = try makeEnvironment()
        defer { tearDown(environment) }
        let persistent = InputSettings(defaults: environment.defaults)
        persistent.configuration.wheel.reverse = true
        XCTAssertNotNil(environment.defaults.data(forKey: "mactool.input.configuration"))

        let transient = InputSettings(defaults: environment.defaults, persistent: false)
        XCTAssertFalse(transient.configuration.wheel.reverse)
        XCTAssertTrue(transient.configuration.rules.isEmpty)
    }

    func testAddProfileCopiesCurrentWheelTuningAndDeduplicates() throws {
        let environment = try makeEnvironment(extra: ["reverse": true, "step": 48.0])
        defer { tearDown(environment) }
        let settings = InputSettings(defaults: environment.defaults)
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        settings.addProfile(url)
        settings.addProfile(url)
        XCTAssertEqual(settings.configuration.profiles.count, 1)
        let profile = try XCTUnwrap(settings.configuration.profiles.first)
        XCTAssertEqual(profile.path, "/Applications/Safari.app")
        XCTAssertEqual(profile.name, "Safari")
        XCTAssertTrue(profile.inherits)
        XCTAssertTrue(profile.wheel.reverse)
        XCTAssertEqual(profile.wheel.minimumStep, 48)
        XCTAssertTrue(profile.rules == nil, "未单独配置按钮的应用继承全局规则")
    }

    func testProfileLookupRejectsMissingApplication() {
        let profile = InputProfile(path: "/Applications/Safari.app", name: "Safari")
        XCTAssertFalse(profile.matches(nil))
    }
}
