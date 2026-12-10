//
// ModuleBoundaryTests.swift
// MacTool 插件平台 · 独立测试入口
//
// 验证 T01 建立的构建边界（真实工程事实，不依赖只为测试创造的常量）：
// - 七个平台模块可独立于 MacTool 应用宿主构建、链接并被导入；
// - PluginUI 可使用原生 UI 框架；
// - 独立测试入口不加载 MacTool.app 作为宿主。
//
// 模块间依赖方向不再由源码常量断言，而由真实配置验证：
// Scripts/check-module-boundaries.sh 解析 project.yml（真实 YAML）与生成的
// MacTool.xcodeproj/project.pbxproj（真实构建图），并经独立负例验证有效性。
//
// 本文件只覆盖 T01 工程边界；类型语义、协议与 SDK 行为属于 T02 及后续任务。
//

import CoreTypes
import ExtensionTransport
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI
import ServiceContracts
import XCTest

/// 平台模块边界测试：每个用例都验证 T01 交付的真实工程事实。
final class ModuleBoundaryTests: XCTestCase {
    // MARK: 模块链接与导入（证明 target 依赖真实生效）

    func testAllPlatformModulesAreImportableAndLinked() {
        XCTAssertEqual(CoreTypesModule.moduleName, "CoreTypes")
        XCTAssertEqual(ServiceContractsModule.moduleName, "ServiceContracts")
        XCTAssertEqual(PluginSDKModule.moduleName, "PluginSDK")
        XCTAssertEqual(PluginKernelModule.moduleName, "PluginKernel")
        XCTAssertEqual(PluginUIModule.moduleName, "PluginUI")
        XCTAssertEqual(PlatformServicesModule.moduleName, "PlatformServices")
        XCTAssertEqual(ExtensionTransportModule.moduleName, "ExtensionTransport")
    }

    // MARK: 原生 UI 框架边界

    func testPluginUICanUseNativeUIFramework() {
        // PluginUI 允许 AppKit/SwiftUI；此处验证该能力真实可用。
        XCTAssertTrue(PluginUIModule.isNativeUIFrameworkAvailable)
    }

    // MARK: 独立测试入口

    func testTestBundleRunsStandaloneWithoutAppHost() {
        let bundle = Bundle.main
        XCTAssertNotEqual(bundle.bundleIdentifier, "com.mactool.MacTool")
        let executablePath = bundle.executableURL?.path ?? ""
        XCTAssertFalse(
            executablePath.contains("MacTool.app"),
            "独立测试入口不应以 MacTool.app 为宿主，实际宿主：\(executablePath)"
        )
    }
}
