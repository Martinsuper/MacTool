import AppKit
import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// 滚动与按键规则配置的确定性测试。所有用例只依赖注入的 UserDefaults suite。
@MainActor
final class InputRuleTests: XCTestCase {
    private struct Environment {
        let defaults: UserDefaults
        let suite: String
    }

    private func makeEnvironment() throws -> Environment {
        let suite = "MacTool.InputRuleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return Environment(defaults: defaults, suite: suite)
    }

    private func tearDown(_ environment: Environment) {
        environment.defaults.removePersistentDomain(forName: environment.suite)
    }

    // MARK: - WheelTuning 默认值

    func testWheelTuningDefaults() {
        let tuning = WheelTuning()
        XCTAssertEqual(WheelTuning.minimumStep, 34)
        XCTAssertEqual(tuning.gain, 2.7)
        XCTAssertEqual(WheelTuning.duration, 0.25, accuracy: 0.0001)
        XCTAssertTrue(tuning.smooth)
        XCTAssertTrue(tuning.reverse)
    }

    // MARK: - 按键动作语义

    func testKeyboardShortcutsForBuiltInActions() {
        XCTAssertEqual(InputAction.paste.keyboardShortcut, InputChord(key: .keyboard(9), modifiers: CGEventFlags.maskCommand.rawValue))
        XCTAssertEqual(InputAction.nextTab.keyboardShortcut,
                       InputChord(key: .keyboard(124), modifiers: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue))
        XCTAssertNil(InputAction.open.keyboardShortcut)
        XCTAssertNil(InputAction.shortcut.keyboardShortcut)
        XCTAssertNil(InputAction.script.keyboardShortcut)
    }

    // MARK: - 配置持久化

    func testPersistsConfigurationAcrossInstances() throws {
        let environment = try makeEnvironment()
        defer { tearDown(environment) }
        let settings = InputSettings(defaults: environment.defaults)
        settings.configuration.wheel.reverse = false
        settings.configuration.wheel.gain = 5.5
        settings.configuration.rules = [
            InputRule(trigger: InputChord(key: InputKey(kind: .mouse, code: 3)), action: .copy)
        ]

        let reloaded = InputSettings(defaults: environment.defaults)
        XCTAssertEqual(reloaded.configuration, settings.configuration)
        XCTAssertFalse(reloaded.configuration.wheel.reverse)
        XCTAssertEqual(reloaded.configuration.wheel.gain, 5.5)
        XCTAssertEqual(reloaded.configuration.rules.map(\.action), [.copy])
    }

    func testNonPersistentSettingsIgnoreStoredConfiguration() throws {
        let environment = try makeEnvironment()
        defer { tearDown(environment) }
        let persistent = InputSettings(defaults: environment.defaults)
        persistent.configuration.wheel.reverse = false
        XCTAssertNotNil(environment.defaults.data(forKey: "mactool.input.configuration"))

        let transient = InputSettings(defaults: environment.defaults, persistent: false)
        XCTAssertTrue(transient.configuration.wheel.reverse)
        XCTAssertTrue(transient.configuration.rules.isEmpty)
    }
}
