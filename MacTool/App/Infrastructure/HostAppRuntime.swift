import Foundation

enum HostAppRuntime {
    static var isRunningUITest: Bool {
        CommandLine.arguments.contains("--ui-test-mode") || ProcessInfo.processInfo.environment["UI_TESTING"] == "1"
    }

    static var isRunningXCTest: Bool {
        isRunningUITest || ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("XCTest") }
            || NSClassFromString("XCTestCase") != nil || NSClassFromString("XCTest.XCTestCase") != nil
    }

    static var shouldRunAppStartupSideEffects: Bool { !isRunningXCTest }
}
