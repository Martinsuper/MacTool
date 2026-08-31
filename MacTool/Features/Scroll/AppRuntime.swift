//  AppRuntime.swift
//  MacTool

import Cocoa

enum AppRuntime {
    static var isRunningUITest: Bool {
        ProcessInfo.processInfo.arguments.contains("--ui-test-mode") ||
        ProcessInfo.processInfo.environment["UI_TESTING"] == "1"
    }

    static var isRunningXCTest: Bool {
        isRunningXCTest(environment: ProcessInfo.processInfo.environment) ||
        isXCTestLoaded ||
        isRunningUITest
    }

    static func isRunningXCTest(environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil ||
        environment["XCTestBundlePath"] != nil ||
        environment.keys.contains { $0.hasPrefix("XCTest") }
    }

    static var shouldRunAppStartupSideEffects: Bool {
        shouldRunAppStartupSideEffects(
            environment: ProcessInfo.processInfo.environment,
            isXCTestLoaded: isXCTestLoaded
        )
    }

    static func shouldRunAppStartupSideEffects(
        environment: [String: String],
        isXCTestLoaded: Bool = false
    ) -> Bool {
        let isRunningTests = isRunningXCTest(environment: environment) ||
            isXCTestLoaded ||
            ProcessInfo.processInfo.arguments.contains("--ui-test-mode") ||
            environment["UI_TESTING"] == "1"
        guard isRunningTests else { return true }
        return environment["MOS_TEST_ENABLE_APP_STARTUP"] == "1"
    }

    private static var isXCTestLoaded: Bool {
        NSClassFromString("XCTestCase") != nil ||
        NSClassFromString("XCTest.XCTestCase") != nil
    }
}
