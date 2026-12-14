//
// ExtensionHostContractsTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// W0 契约冻结单测（docs/unified-ts-plugin-platform-design.md）：
// - extensionHost 清单与新增贡献（hotkeys / views / mcpTools / command 扩展字段）校验与往返；
// - PackageIntegrityVerifier 对 "noarch" 架构通配及 extensionHost 入口校验；
// - ExtensionHostMessages DTO、StandardCapabilities 目录与 InteractiveUIModels 编解码往返。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

final class ExtensionHostContractsTests: XCTestCase {
    private let validManifestJSON = #"""
    {
      "manifestVersion": 1,
      "id": "com.example.ts-toolkit",
      "name": "TS 工具箱",
      "version": "1.0.0",
      "hostAPI": ">=1.0.0 <2.0.0",
      "execution": {
        "mode": "extensionHost",
        "entry": "dist/index.mjs",
        "webviewRoot": "dist/web"
      },
      "platform": { "os": "macos", "minimumVersion": "14.0" },
      "activation": ["onCommand:com.example.ts-toolkit.search"],
      "capabilities": [
        { "id": "clipboard.read", "purpose": "读取剪贴板" },
        { "id": "ui.webview.open", "purpose": "打开 Web 界面" }
      ],
      "contributions": {
        "commands": [
          {
            "id": "com.example.ts-toolkit.search",
            "title": "搜索",
            "subtitle": "快速查找项目",
            "keywords": ["search", "find"],
            "mode": "view",
            "inputSchema": { "type": "object" },
            "outputSchema": { "type": "object" },
            "effect": "pure"
          },
          {
            "id": "com.example.ts-toolkit.open",
            "title": "打开界面",
            "mode": "view",
            "inputSchema": { "type": "object" },
            "outputSchema": { "type": "object" }
          }
        ],
        "hotkeys": [
          { "command": "com.example.ts-toolkit.search", "defaultShortcut": "Option+Command+K" }
        ],
        "views": [
          {
            "id": "main",
            "title": "主面板",
            "command": "com.example.ts-toolkit.open",
            "kind": "webview",
            "entry": "index.html",
            "window": { "style": "floatingPanel", "width": 960, "height": 680, "pinnable": true }
          },
          {
            "id": "list-view",
            "title": "列表视图",
            "command": "com.example.ts-toolkit.search",
            "kind": "declarative"
          }
        ],
        "mcpTools": [
          {
            "name": "toolkit_search",
            "description": "搜索工具箱条目",
            "command": "com.example.ts-toolkit.search",
            "inputSchema": { "type": "object" }
          }
        ]
      }
    }
    """#

    func testExtensionHostManifestPassesValidationAndRoundTrips() throws {
        let issues = ManifestValidator.validateManifest(validManifestJSON)
        XCTAssertTrue(issues.isEmpty, "预期通过校验，实际：\(issues)")

        let manifest = try PluginManifest(json: try StrictJSON.parse(validManifestJSON), path: .root)
        guard case .extensionHost(let ext) = manifest.execution else {
            return XCTFail("执行方式应为 extensionHost")
        }
        XCTAssertEqual(ext.entry, "dist/index.mjs")
        XCTAssertEqual(ext.webviewRoot, "dist/web")
        XCTAssertEqual(manifest.contributions.commands[0].mode, .view)
        XCTAssertEqual(manifest.contributions.commands[0].subtitle, "快速查找项目")
        XCTAssertEqual(manifest.contributions.commands[0].keywords, ["search", "find"])
        XCTAssertEqual(manifest.contributions.hotkeys.count, 1)
        XCTAssertEqual(manifest.contributions.views.count, 2)
        XCTAssertEqual(manifest.contributions.mcpTools.count, 1)

        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(PluginManifest.self, from: data)
        XCTAssertEqual(decoded, manifest)
    }

    func testExtensionHostManifestRejectsInvalidCrossFieldsAndMissingEntry() {
        let missingEntry = validManifestJSON.replacingOccurrences(
            of: "\"entry\": \"dist/index.mjs\",",
            with: ""
        )
        XCTAssertFalse(ManifestValidator.validateManifest(missingEntry).isEmpty)

        let crossField = validManifestJSON.replacingOccurrences(
            of: "\"webviewRoot\": \"dist/web\"",
            with: "\"workflowPath\": \"workflows/main.json\""
        )
        let issues = ManifestValidator.validateManifest(crossField)
        XCTAssertTrue(issues.contains {
            if case .fieldNotAllowedForMode = $0.code { return true }
            return false
        })
    }

    func testExtendedContributionSemanticValidationRejectsBrokenReferencesAndConflicts() {
        let badHotkeyRef = validManifestJSON.replacingOccurrences(
            of: "\"command\": \"com.example.ts-toolkit.search\", \"defaultShortcut\"",
            with: "\"command\": \"com.example.ts-toolkit.missing\", \"defaultShortcut\""
        )
        XCTAssertTrue(ManifestValidator.validateManifest(badHotkeyRef).contains {
            if case .invalidReference = $0.code { return true }
            return false
        })

        let missingWebviewRoot = validManifestJSON.replacingOccurrences(
            of: "\"webviewRoot\": \"dist/web\"",
            with: "\"webviewRoot\": null"
        )
        XCTAssertFalse(ManifestValidator.validateManifest(missingWebviewRoot).isEmpty)

        let badMCPName = validManifestJSON.replacingOccurrences(
            of: "\"name\": \"toolkit_search\"",
            with: "\"name\": \"toolkit.bad/name\""
        )
        XCTAssertTrue(ManifestValidator.validateManifest(badMCPName).contains {
            if case .invalidIdentifier = $0.code { return true }
            return false
        })
    }

    func testPackageIntegrityVerifierAcceptsNoarchForExtensionHost() throws {
        let manifest = try PluginManifest(json: try StrictJSON.parse(validManifestJSON), path: .root)
        let entryData = Data("export default {};\n".utf8)
        let manifestData = Data(validManifestJSON.utf8)
        let files: [PackageFileEntry] = [
            .regularFile(relativePath: "dist/index.mjs", contents: entryData),
            .regularFile(relativePath: "manifest.json", contents: manifestData)
        ]
        let integrity = PackageIntegrityManifest(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            declaredArchitectures: ["noarch"],
            files: files
        )

        struct StubBackend: PackageFileSystemBackend {
            let entries: [PackageEnumeratedEntry]
            let contents: [String: Data]
            func enumeratePackageEntries() throws -> [PackageEnumeratedEntry] { entries }
            func readPackageFileBytes(relativePath: String) throws -> Data {
                contents[relativePath] ?? Data()
            }
        }
        struct NoopSig: PackageSignatureVerifier {
            func verifyPackageSignature(
                _ signature: PackagePublisherSignature, signedBytes: Data
            ) -> PackageSignatureVerificationResult { .invalid(reason: "none") }
        }

        let backend = StubBackend(
            entries: [
                PackageEnumeratedEntry(relativePath: "dist/index.mjs", byteCount: Int64(entryData.count), kind: .regularFile),
                PackageEnumeratedEntry(relativePath: "manifest.json", byteCount: Int64(manifestData.count), kind: .regularFile)
            ],
            contents: ["dist/index.mjs": entryData, "manifest.json": manifestData]
        )

        for arch in ["macos-arm64", "macos-x86_64"] {
            let verifier = PackageIntegrityVerifier(
                fileSystem: backend,
                signatureVerifier: NoopSig(),
                hostArchitecture: arch
            )
            let report = try verifier.verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
            XCTAssertEqual(report.declaredArchitectures, ["noarch"])
            XCTAssertEqual(report.hostArchitecture, arch)
        }
    }

    func testExtensionHostMessagesRoundTrip() throws {
        let sessionID = try SessionID("sess-1")
        let generation = try GenerationID("gen-1")
        let operationID = try OperationID("op-1")
        let pluginID = try PluginID("com.example.ts-toolkit")
        let commandID = try CommandID("com.example.ts-toolkit.search")
        let wireContext = OperationWireContext(
            sessionID: sessionID,
            generation: generation,
            operationID: operationID,
            remainingBudgetMs: 5000
        )

        let initParams = ExtHostInitializeParams(hostSessionID: sessionID, protocolVersion: 1)
        let initDecoded = try ExtHostInitializeParams(json: initParams.jsonRepresentation, path: .root)
        XCTAssertEqual(initDecoded, initParams)

        let loadParams = ExtHostPluginLoadParams(
            pluginID: pluginID,
            pluginVersion: try SemanticVersion(parsing: "1.0.0"),
            entryPath: "dist/index.mjs",
            packageDir: "/tmp/pkg",
            dataDir: "/tmp/data",
            pluginToken: "tok-abc",
            grantedCapabilities: ["clipboard.read"],
            webviewRoot: "dist/web"
        )
        XCTAssertEqual(try ExtHostPluginLoadParams(json: loadParams.jsonRepresentation, path: .root), loadParams)

        let execParams = ExtHostCommandExecuteParams(
            pluginID: pluginID,
            context: wireContext,
            commandID: commandID,
            input: .object(["query": .string("hello")])
        )
        XCTAssertEqual(try ExtHostCommandExecuteParams(json: execParams.jsonRepresentation, path: .root), execParams)

        let uiEvent = ExtHostUIEventParams(
            pluginID: pluginID,
            viewSessionID: "view-1",
            event: .actionTriggered(actionID: "copy", itemID: "row-1", values: ["k": .string("v")])
        )
        XCTAssertEqual(try ExtHostUIEventParams(json: uiEvent.jsonRepresentation, path: .root), uiEvent)

        let inbound = ExtHostInboundRequestEnvelope(
            pluginToken: "tok-abc",
            request: .object(["capabilityID": .string("clipboard.read")])
        )
        XCTAssertEqual(try ExtHostInboundRequestEnvelope(json: inbound.jsonRepresentation, path: .root), inbound)
    }

    func testStandardCapabilitiesAndInteractiveUIModelsRoundTrip() throws {
        XCTAssertEqual(StandardCapabilities.allDefinitions.count, StandardCapabilityID.all.count)
        XCTAssertNotNil(StandardCapabilities.definition(for: StandardCapabilityID.processExec))

        let listView = InteractiveUIView.list(InteractiveListView(
            id: "main-list",
            navigationTitle: "搜索",
            searchPlaceholder: "输入关键词",
            sections: [
                InteractiveListSection(
                    id: "sec-1",
                    title: "结果",
                    items: [
                        InteractiveListItem(
                            id: "item-1",
                            title: "条目 A",
                            subtitle: "说明",
                            accessories: [InteractiveAccessory(tag: "JSON")],
                            actions: [InteractiveAction(id: "copy", title: "复制", kind: .copy, payload: .string("abc"))]
                        )
                    ]
                )
            ]
        ))
        XCTAssertEqual(try InteractiveUIView(json: listView.jsonRepresentation, path: .root), listView)

        let formView = InteractiveUIView.form(InteractiveFormView(
            id: "edit-form",
            submitTitle: "保存",
            fields: [
                InteractiveFormField(
                    id: "mode",
                    kind: .dropdown,
                    title: "模式",
                    options: [InteractiveFormOption(label: "快速", value: "fast")]
                )
            ]
        ))
        XCTAssertEqual(try InteractiveUIView(json: formView.jsonRepresentation, path: .root), formView)

        let approval = ApprovalRequestSpec(
            title: "口令披露审批",
            reason: "Agent 请求读取条目",
            fields: [ApprovalField(label: "条目", value: "prod-db")]
        )
        XCTAssertEqual(try ApprovalRequestSpec(json: approval.jsonRepresentation, path: .root), approval)
    }
}
