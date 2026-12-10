//
// ManifestNegativeTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T04 清单反例测试（docs/plugin-implementation-tasks.md T04）：
// - 不支持的 manifestVersion、未知必需字段、重复 JSON 键；
// - ID 冲突（重复 commandID / providerID / 设置路由 / 菜单项）；
// - 无效引用（菜单/激活引用未声明命令、提供能力未声明）；
// - 包根路径约束（绝对路径、.. 穿越、反斜杠、a/../b、空段、控制字符）；
// - 缺失 process 入口、空 entrypoints、declarative 缺工作流定义、
//   执行方式交叉字段、非法 ID/版本与入口平台键。
//

import CoreTypes
import PluginSDK
import XCTest

final class ManifestNegativeTests: XCTestCase {
    private let process = ManifestFixtures.processManifestJSON
    private let inProcess = ManifestFixtures.inProcessManifestJSON
    private let declarative = ManifestFixtures.declarativeManifestJSON

    // MARK: 断言辅助

    private func assertSingleIssue(
        _ text: String, path expectedPath: String, code expectedCode: ManifestValidationCode,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let found = ManifestValidator.validateManifest(text)
        XCTAssertEqual(found.count, 1, "应只有一个定位错误：\(found)", file: file, line: line)
        guard let issue = found.first else { return }
        XCTAssertEqual(
            issue.path.description, expectedPath,
            "定位路径不符：\(issue.description)", file: file, line: line
        )
        XCTAssertEqual(
            issue.code, expectedCode, "失败类别不符：\(issue.description)",
            file: file, line: line
        )
    }

    private func replacement(
        _ source: String, _ target: String, _ replacement: String,
        file: StaticString = #filePath, line: UInt = #line
    ) -> String {
        guard source.contains(target) else {
            XCTFail("替换目标不存在：\(target)", file: file, line: line)
            return source
        }
        return ManifestFixtures.replacing(source, target, replacement)
    }

    private func isIDConflict(_ code: ManifestValidationCode) -> Bool {
        if case .idConflict = code { return true }
        return false
    }

    private func isInvalidPath(_ code: ManifestValidationCode) -> Bool {
        if case .invalidPath = code { return true }
        return false
    }

    private func isMissingEntrypoint(_ code: ManifestValidationCode) -> Bool {
        if case .missingEntrypoint = code { return true }
        return false
    }

    // MARK: 版本与未知字段

    func testUnsupportedManifestVersion() {
        assertSingleIssue(
            replacement(process, "\"manifestVersion\": 1", "\"manifestVersion\": 2"),
            path: "$.manifestVersion",
            code: .unsupportedManifestVersion(2)
        )
    }

    func testUnknownRequiredFieldAtRoot() {
        assertSingleIssue(
            replacement(
                inProcess, "\"manifestVersion\": 1,", "\"manifestVersion\": 1,\n  \"hostApi2\": 1,"
            ),
            path: "$.hostApi2",
            code: .unknownField("hostApi2")
        )
    }

    func testDuplicateJSONKeyIsRejectedByStrictJSON() {
        let mutated = replacement(
            process,
            "\"version\": \"1.0.0\",",
            "\"version\": \"1.0.0\",\n  \"version\": \"1.0.0\","
        )
        let found = ManifestValidator.validateManifest(mutated)
        XCTAssertEqual(found.count, 1)
        guard case .invalidJSON(let detail) = found[0].code else {
            return XCTFail("应报告 invalidJSON：\(found[0])")
        }
        XCTAssertTrue(detail.contains("重复键"))
        XCTAssertEqual(found[0].path.description, "$.version")
    }

    func testMissingRequiredTopLevelField() {
        assertSingleIssue(
            replacement(inProcess, "\"name\": \"监视器\",", ""),
            path: "$.name",
            code: .schemaFailure("$.name: 缺少必需属性 name")
        )
    }

    // MARK: ID 冲突

    func testDuplicateCommandID() {
        let manifest = #"""
        {
          "manifestVersion": 1,
          "id": "com.example.conflict",
          "name": "冲突示例",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": { "mode": "inProcess" },
          "contributions": {
            "commands": [
              {
                "id": "com.example.conflict.run",
                "title": "首个",
                "inputSchema": { "type": "object", "additionalProperties": false },
                "outputSchema": { "type": "object", "additionalProperties": false }
              },
              {
                "id": "com.example.conflict.run",
                "title": "重复",
                "inputSchema": { "type": "object", "additionalProperties": false },
                "outputSchema": { "type": "object", "additionalProperties": false }
              }
            ]
          }
        }
        """#
        let found = ManifestValidator.validateManifest(manifest)
        let conflicts = found.filter { isIDConflict($0.code) }
        XCTAssertEqual(conflicts.count, 1, "\(found)")
        XCTAssertTrue(
            conflicts[0].path.description.hasPrefix("$.contributions.commands"),
            "\(conflicts[0])"
        )
    }

    func testDuplicateProviderID() {
        let manifest = #"""
        {
          "manifestVersion": 1,
          "id": "com.example.conflict",
          "name": "冲突示例",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": { "mode": "inProcess" },
          "provides": [
            {
              "contract": "com.mactool.contract.one",
              "contractVersion": "1.0.0",
              "providerID": "com.example.conflict.same"
            },
            {
              "contract": "com.mactool.contract.two",
              "contractVersion": "1.0.0",
              "providerID": "com.example.conflict.same"
            }
          ]
        }
        """#
        let found = ManifestValidator.validateManifest(manifest)
        let conflicts = found.filter { isIDConflict($0.code) }
        XCTAssertEqual(conflicts.count, 1, "\(found)")
        XCTAssertTrue(
            conflicts[0].path.description.contains("providerID"), "\(conflicts[0])"
        )
    }

    func testDuplicateSettingsRoute() {
        let manifest = #"""
        {
          "manifestVersion": 1,
          "id": "com.example.conflict",
          "name": "冲突示例",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": { "mode": "inProcess" },
          "contributions": {
            "settings": [
              {
                "route": "com.example.conflict.general",
                "title": "首个",
                "schema": { "type": "object", "additionalProperties": false }
              },
              {
                "route": "com.example.conflict.general",
                "title": "重复",
                "schema": { "type": "object", "additionalProperties": false }
              }
            ]
          }
        }
        """#
        let found = ManifestValidator.validateManifest(manifest)
        let conflicts = found.filter { isIDConflict($0.code) }
        XCTAssertEqual(conflicts.count, 1, "\(found)")
        XCTAssertTrue(conflicts[0].path.description.contains("settings"), "\(conflicts[0])")
    }

    // MARK: 无效引用

    func testMenuReferencesUndeclaredCommand() {
        assertSingleIssue(
            replacement(
                inProcess,
                "\"command\": \"com.example.watcher.toggle\"",
                "\"command\": \"com.example.watcher.missing\""
            ),
            path: "$.contributions.menus[0].command",
            code: .invalidReference("菜单引用未声明命令 com.example.watcher.missing")
        )
    }

    func testActivationReferencesUndeclaredCommand() {
        assertSingleIssue(
            replacement(
                inProcess,
                "\"activation\": [\"onCommand:com.example.watcher.toggle\", \"onStartup\"],",
                "\"activation\": [\"onCommand:com.example.watcher.missing\", \"onStartup\"],"
            ),
            path: "$.activation[0]",
            code: .invalidReference("onCommand 引用未声明命令 com.example.watcher.missing")
        )
    }

    func testActivationReferencesUndeclaredServiceContract() {
        assertSingleIssue(
            replacement(
                declarative,
                "\"activation\": [\"onService:com.mactool.contract.text\"],",
                "\"activation\": [\"onService:com.mactool.contract.missing\"],"
            ),
            path: "$.activation[0]",
            code: .invalidReference("onService 引用未声明服务契约 com.mactool.contract.missing")
        )
    }

    func testProvidesReferencesUndeclaredCapability() {
        assertSingleIssue(
            replacement(
                inProcess,
                "\"capabilities\": [\"clipboard.read\"]",
                "\"capabilities\": [\"clipboard.write\"]"
            ),
            path: "$.provides[0].capabilities[0]",
            code: .invalidReference("提供能力未声明 clipboard.write")
        )
    }

    // MARK: 包根路径约束

    func testAbsolutePathEntrypointRejected() {
        assertSingleIssue(
            replacement(process, "bin/macos-arm64/text-tools", "/usr/bin/foo"),
            path: "$.execution.entrypoints[\"macos-arm64\"]",
            code: .invalidPath("拒绝绝对路径（以 / 开头）")
        )
    }

    func testParentDirectoryEscapeRejected() {
        assertSingleIssue(
            replacement(process, "bin/macos-arm64/text-tools", "../escape"),
            path: "$.execution.entrypoints[\"macos-arm64\"]",
            code: .invalidPath("拒绝目录穿越段 ..")
        )
    }

    func testBackslashPathRejected() {
        assertSingleIssue(
            replacement(process, "bin/macos-arm64/text-tools", #"bin\\a"#),
            path: "$.execution.entrypoints[\"macos-arm64\"]",
            code: .invalidPath("拒绝反斜杠 \\")
        )
    }

    func testRedundantDotSegmentRejected() {
        assertSingleIssue(
            replacement(process, "bin/macos-arm64/text-tools", "a/../b"),
            path: "$.execution.entrypoints[\"macos-arm64\"]",
            code: .invalidPath("拒绝目录穿越段 ..")
        )
    }

    func testEmptySegmentRejected() {
        let found = ManifestValidator.validateManifest(
            replacement(process, "bin/macos-arm64/text-tools", "bin//x")
        )
        XCTAssertEqual(found.count, 1, "\(found)")
        XCTAssertTrue(isInvalidPath(found[0].code), "\(found[0])")
        XCTAssertTrue(
            found[0].message.contains("空路径段"), "\(found[0])"
        )
    }

    func testControlCharacterInWorkflowPathRejected() {
        let pathManifest = ManifestFixtures.declarativePathManifestJSON
        let control = ManifestFixtures.replacing(
            pathManifest, "workflows/main.json", "work/\\u0001main.json"
        )
        let found = ManifestValidator.validateManifest(control)
        XCTAssertEqual(found.count, 1, "\(found)")
        XCTAssertTrue(isInvalidPath(found[0].code), "\(found)")
    }

    // MARK: 入口缺失与执行方式交叉字段

    func testProcessWithoutEntrypointsKey() {
        // 整块移除 entrypoints：Schema 不要求该键（可选），
        // 由语义校验报告缺失入口。
        let armLine = "      \"macos-arm64\": \"bin/macos-arm64/text-tools\","
        let x64Line = "      \"macos-x86_64\": \"bin/macos-x86_64/text-tools\""
        let step1 = replacement(process, armLine + "\n", "")
        let step2 = replacement(step1, x64Line + "\n    ", "")
        let mutated = replacement(step2, ",\n    \"entrypoints\": {\n}\n", "")
        let found = ManifestValidator.validateManifest(mutated)
        XCTAssertEqual(found.count, 1, "\(found)")
        XCTAssertTrue(isMissingEntrypoint(found[0].code), "\(found)")
        XCTAssertEqual(found[0].path.description, "$.execution.entrypoints")
    }

    func testProcessWithEmptyEntrypoints() {
        let armLine = "      \"macos-arm64\": \"bin/macos-arm64/text-tools\","
        let x64Line = "      \"macos-x86_64\": \"bin/macos-x86_64/text-tools\""
        let step1 = replacement(process, armLine + "\n", "")
        let mutated = replacement(step1, x64Line + "\n    ", "")
        assertSingleIssue(
            mutated,
            path: "$.execution.entrypoints",
            code: .missingEntrypoint("entrypoints 映射为空")
        )
    }

    func testDeclarativeWithoutWorkflowDefinition() {
        let manifest = #"""
        {
          "manifestVersion": 1,
          "id": "com.example.noflow",
          "name": "无工作流",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": { "mode": "declarative" }
        }
        """#
        assertSingleIssue(
            manifest,
            path: "$.execution",
            code: .missingEntrypoint("declarative 执行缺少工作流定义")
        )
    }

    func testInProcessWithProcessOnlyFieldRejected() {
        assertSingleIssue(
            replacement(
                inProcess,
                "\"entrySymbol\": \"mactool_watcher_entry\"",
                "\"entrySymbol\": \"mactool_watcher_entry\", \"entrypoints\": { \"macos-arm64\": \"bin/x\" }"
            ),
            path: "$.execution.entrypoints",
            code: .fieldNotAllowedForMode("entrypoints 不适用于执行方式 inProcess")
        )
    }

    func testProcessWithInvalidPlatformKey() {
        assertSingleIssue(
            replacement(process, "\"macos-arm64\":", "\"macos-ARM64\":"),
            path: "$.execution.entrypoints[\"macos-ARM64\"]",
            code: .invalidIdentifier("入口平台键含非法字符 A")
        )
    }

    func testProcessWithoutProtocolVersion() {
        let mutated = replacement(process, "\"protocolVersion\": 1,", "")
        let found = ManifestValidator.validateManifest(mutated)
        XCTAssertEqual(found.count, 1, "\(found)")
        XCTAssertEqual(found[0].path.description, "$.execution.protocolVersion")
        XCTAssertEqual(found[0].code, .missingField("protocolVersion"))
    }

    // MARK: ID 与版本格式

    func testInvalidPluginIDFormat() {
        assertSingleIssue(
            replacement(process, "\"id\": \"com.example.text-tools\"", "\"id\": \"Com.Example\""),
            path: "$.id",
            code: .invalidIdentifier("pluginID: invalidCharacter(\"C\")")
        )
    }

    func testInvalidSemanticVersion() {
        let mutated = replacement(process, "\"version\": \"1.0.0\"", "\"version\": \"1.0\"")
        let found = ManifestValidator.validateManifest(mutated)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .decodeFailure = found[0].code, found[0].path.description == "$.version" else {
            return XCTFail("应报告 $.version 解码失败：\(found)")
        }
    }

    func testInvalidHostAPIRange() {
        let mutated = replacement(
            process, "\"hostAPI\": \">=1.0.0 <2.0.0\"", "\"hostAPI\": \"^1.0.0\""
        )
        let found = ManifestValidator.validateManifest(mutated)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .decodeFailure = found[0].code, found[0].path.description == "$.hostAPI" else {
            return XCTFail("应报告 $.hostAPI 解码失败：\(found)")
        }
    }

    func testInvalidActivationEventFormat() {
        assertSingleIssue(
            replacement(
                inProcess,
                "\"activation\": [\"onCommand:com.example.watcher.toggle\", \"onStartup\"],",
                "\"activation\": [\"onLaunch\"],"
            ),
            path: "$.activation[0]",
            code: .invalidIdentifier("activation 事件非法：onLaunch")
        )
    }

    // MARK: 直接的路径约束单元

    func testPackagePathConfinementDirectly() {
        let cases: [(String, PackagePathViolation)] = [
            ("", .emptyPath),
            ("/usr/bin/foo", .absolutePath),
            ("../escape", .parentDirectorySegment),
            ("a/../b", .parentDirectorySegment),
            (#"bin\\a"#, .backslash),
            ("bin//x", .emptySegment),
            ("bin/./x", .currentDirectorySegment),
            ("bin/\u{01}x", .controlCharacter),
            ("bin/\u{00}x", .nullByte)
        ]
        for (raw, expected) in cases {
            let violations = PackagePathConfinement.violations(in: raw)
            XCTAssertTrue(
                violations.contains(expected), "路径 \(raw) 应报 \(expected)：\(violations)"
            )
        }
        XCTAssertTrue(PackagePathConfinement.violations(in: "bin/macos-arm64/text-tools").isEmpty)
        XCTAssertTrue(PackagePathConfinement.violations(in: "workflows/main.json").isEmpty)
    }
}
