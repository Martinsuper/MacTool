//
// PackageToolTemplates.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 模板生成（PackageTool 扩展）：swift/declarative 模板文件内容，版本值全部来自 PackageToolVersionLock。

import CoreTypes
import Foundation
import PluginSDK

extension PackageTool {
    // MARK: 模板生成

    private static let swiftTemplateModule = "ExamplePluginModule"
    private static let swiftTemplateEntrySymbol = "mactool_example_entry"
    private static let swiftTemplateID = "com.example.swift-template"
    private static let declarativeTemplateID = "com.example.declarative-template"

    /// 模板 JSON 转文本：编码器产出必为 UTF-8，解码失败返回空串兜底。
    private static func utf8Text(_ data: Data) -> String {
        if let text = String(bytes: data, encoding: .utf8) {
            return text
        }
        return ""
    }

    static func templateFiles(_ template: PackageToolTemplate) throws -> [String: String] {
        switch template {
        case .swift:
            let manifest = try manifestJSONData(swiftTemplateManifest())
            return [
                "manifest.json": utf8Text(manifest),
                "plugin.lock": lockFileText(),
                "README.md": swiftTemplateReadme(),
                "Sources/ExamplePlugin.swift": swiftTemplateSource()
            ]
        case .declarative:
            let manifest = try manifestJSONData(declarativeTemplateManifest())
            let workflow = try manifestJSONData(declarativeWorkflow())
            return [
                "manifest.json": utf8Text(manifest),
                "plugin.lock": lockFileText(),
                "README.md": declarativeTemplateReadme(),
                "workflows/main.json": utf8Text(workflow)
            ]
        }
    }

    /// 版本锁定文件：值全部来自 PackageToolVersionLock 单一来源常量。
    private static func lockFileText() -> String {
        """
        manifestVersion: \(PackageToolVersionLock.manifestVersion)
        protocolVersion: \(PackageToolVersionLock.protocolVersion.major)
        hostAPI: \(PackageToolVersionLock.hostAPI.description)
        workflowVersion: \(PackageToolVersionLock.workflowVersion)
        """
    }

    private static func swiftTemplateManifest() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(Int64(PackageToolVersionLock.manifestVersion))),
            "id": .string(swiftTemplateID),
            "name": .string("Swift 模板"),
            "version": .string("0.1.0"),
            "hostAPI": .string(PackageToolVersionLock.hostAPI.description),
            "execution": .object([
                "mode": .string(PluginExecutionMode.inProcess.rawValue),
                "module": .string(swiftTemplateModule),
                "entrySymbol": .string(swiftTemplateEntrySymbol)
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:\(swiftTemplateID).run")]),
            "contributions": .object([
                "commands": .array([commandContribution(id: "\(swiftTemplateID).run", title: "运行示例")])
            ])
        ])
    }

    private static func declarativeTemplateManifest() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(Int64(PackageToolVersionLock.manifestVersion))),
            "id": .string(declarativeTemplateID),
            "name": .string("声明式模板"),
            "version": .string("0.1.0"),
            "hostAPI": .string(PackageToolVersionLock.hostAPI.description),
            "execution": .object([
                "mode": .string(PluginExecutionMode.declarative.rawValue),
                "workflowPath": .string("workflows/main.json")
            ]),
            "contributions": .object([
                "workflows": .array([.object(["path": .string("workflows/main.json")])]),
                "commands": .array([
                    commandContribution(id: "\(declarativeTemplateID).prepare", title: "准备文本"),
                    commandContribution(id: "\(declarativeTemplateID).render", title: "渲染结果")
                ])
            ])
        ])
    }

    private static func commandContribution(id: String, title: String) -> JSONValue {
        let textSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "maxLength": .number(.int(100000))
                ])
            ])
        ])
        return .object([
            "id": .string(id),
            "title": .string(title),
            "inputSchema": textSchema,
            "outputSchema": textSchema
        ])
    }

    private static func declarativeWorkflow() -> JSONValue {
        let textSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "maxLength": .number(.int(100000))
                ])
            ])
        ])
        return .object([
            "workflowVersion": .number(.int(Int64(PackageToolVersionLock.workflowVersion))),
            "id": .string("\(declarativeTemplateID).pipeline"),
            "inputSchema": textSchema,
            "outputSchema": textSchema,
            "nodes": .array([
                .object([
                    "id": .string("fetch"),
                    "type": .string("command"),
                    "command": .string("\(declarativeTemplateID).prepare"),
                    "errorPolicy": .string("continue"),
                    "timeoutMs": .number(.int(10000))
                ]),
                .object([
                    "id": .string("render"),
                    "type": .string("command"),
                    "command": .string("\(declarativeTemplateID).render"),
                    "dependsOn": .array([.string("fetch")]),
                    "params": .object(["source": .string("${node.fetch.output}")])
                ])
            ])
        ])
    }

    private static func swiftTemplateSource() -> String {
        """
        import Foundation

        /// Swift 模板入口桩：模块名与入口符号与 manifest.json 的
        /// execution.module / execution.entrySymbol 保持一致。
        public enum \(swiftTemplateModule) {
            public static let moduleName = "\(swiftTemplateModule)"
            public static let entrySymbol = "\(swiftTemplateEntrySymbol)"
        }

        /// 模板入口符号（最小桩，仅返回模块名）。
        public func \(swiftTemplateEntrySymbol)() -> String {
            \(swiftTemplateModule).moduleName
        }
        """
    }

    private static func swiftTemplateReadme() -> String {
        """
        # Swift 模板

        由 mactool-plugin new 生成的 Swift 模板：manifest.json 声明
        inProcess 模块与入口符号，Sources/ExamplePlugin.swift 为最小
        入口桩，plugin.lock 记录版本锁定值。

        在本目录执行 validate 校验清单，package 打包到输出目录，
        verify 核验打包结果。
        """
    }

    private static func declarativeTemplateReadme() -> String {
        """
        # 声明式模板

        由 mactool-plugin new 生成的声明式模板：manifest.json 以
        workflowPath 关联 workflows/main.json，plugin.lock 记录版本
        锁定值。

        在本目录执行 validate 校验清单与工作流，package 打包到
        输出目录，verify 核验打包结果。
        """
    }

    private static func manifestJSONData(_ value: JSONValue) throws -> Data {
        try encodeJSON(value)
    }

    static func encodeJSON(_ value: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            var data = try encoder.encode(value)
            data.append(Data("\n".utf8))
            return data
        } catch {
            throw PackageToolError.ioFailed("序列化 JSON 失败")
        }
    }
}
