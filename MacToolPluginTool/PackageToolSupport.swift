//
// PackageToolSupport.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 清单加载与路径辅助（PackageTool 扩展）：包根约束、入口存在性、目录准备。

import CoreTypes
import Foundation
import PluginSDK

/// 已加载并校验的清单（内部传递类型）。
struct PackageToolLoadedManifest {
    let manifest: PluginManifest
}

extension PackageTool {
    func loadManifest(at directory: URL, requireEntryFiles: Bool) throws -> PackageToolLoadedManifest {
        let root = directory.standardizedFileURL
        guard Self.fileExists(root) else {
            throw PackageToolError.directoryNotFound
        }
        guard Self.isDirectory(root) else {
            throw PackageToolError.notDirectory
        }
        let manifestURL = Self.url(root, relativePath: "manifest.json")
        guard Self.fileExists(manifestURL), !Self.isDirectory(manifestURL) else {
            throw PackageToolError.missingManifest
        }
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw PackageToolError.ioFailed("manifest.json")
        }
        let bytes = [UInt8](data)
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse(bytes)
        } catch {
            let issues = ManifestValidator.validateManifest(bytes)
            throw PackageToolError.invalidManifest(Self.summarize(issues))
        }
        let decoded = try? PluginManifest(json: parsed, path: .root)
        // 声明式包连带校验工作流定义文件内容（存在时）。
        var workflowFiles: [String: [UInt8]] = [:]
        if let decoded, case .declarative(let execution) = decoded.execution,
            let workflowPath = execution.workflowPath,
            let workflowData = try? Data(contentsOf: Self.url(root, relativePath: workflowPath)) {
            workflowFiles[workflowPath] = [UInt8](workflowData)
        }
        let issues = ManifestValidator.validateDeclarativeManifest(bytes, workflowFiles: workflowFiles)
        guard issues.isEmpty else {
            throw PackageToolError.invalidManifest(Self.summarize(issues))
        }
        guard let manifest = decoded else {
            throw PackageToolError.invalidManifest("$ [decodeFailure]")
        }
        // 声明路径包根约束（解码层已校验，此处纵深复核，诊断不回显原值）。
        for path in Self.allDeclaredPaths(of: manifest) {
            if let violation = PackagePathConfinement.violations(in: path).first {
                throw PackageToolError.invalidPath(violation.description)
            }
        }
        if requireEntryFiles {
            for entrypoint in Self.entrypointPaths(of: manifest) {
                try Self.requireEntryFile(root: root, relativePath: entrypoint)
            }
        }
        return PackageToolLoadedManifest(manifest: manifest)
    }

    private static func requireEntryFile(root: URL, relativePath: String) throws {
        let url = Self.url(root, relativePath: relativePath)
        guard fileExists(url), !isDirectory(url) else {
            throw PackageToolError.missingEntrypoint(relativePath)
        }
        guard isInside(root: root, url: url) else {
            throw PackageToolError.invalidPath("\(relativePath) [symlinkEscape]")
        }
    }

    static func executionModeName(_ execution: PluginExecution) -> String {
        switch execution {
        case .inProcess: return PluginExecutionMode.inProcess.rawValue
        case .process: return PluginExecutionMode.process.rawValue
        case .declarative: return PluginExecutionMode.declarative.rawValue
        }
    }

    /// 声明的执行入口相对路径（process 全部入口值、declarative 工作流路径）。
    static func entrypointPaths(of manifest: PluginManifest) -> [String] {
        switch manifest.execution {
        case .process(let execution):
            return Array(Set(execution.entrypoints.values)).sorted()
        case .declarative(let execution):
            return execution.workflowPath.map { [$0] } ?? []
        case .inProcess:
            return []
        }
    }

    /// 全部声明路径（执行入口 + 工作流贡献），排序去重。
    private static func allDeclaredPaths(of manifest: PluginManifest) -> [String] {
        var paths = Set(entrypointPaths(of: manifest))
        for workflow in manifest.contributions.workflows {
            paths.insert(workflow.path)
        }
        return paths.sorted()
    }

    private static func summarize(_ issues: [ManifestValidationIssue]) -> String {
        guard let first = issues.first else { return "$ [decodeFailure]" }
        let suffix = issues.count > 1 ? "（共 \(issues.count) 项）" : ""
        return "\(first.path.description) [\(codeCategory(first.code))]\(suffix)"
    }

    /// 失败类别名（不携带关联原文，避免回显声明值）。
    private static func codeCategory(_ code: ManifestValidationCode) -> String {
        switch code {
        case .invalidJSON: return "invalidJSON"
        case .schemaFailure: return "schemaFailure"
        case .decodeFailure: return "decodeFailure"
        case .unsupportedManifestVersion: return "unsupportedManifestVersion"
        case .unsupportedWorkflowVersion: return "unsupportedWorkflowVersion"
        case .unknownField: return "unknownField"
        case .missingField: return "missingField"
        case .missingEntrypoint: return "missingEntrypoint"
        case .idConflict: return "idConflict"
        case .invalidReference: return "invalidReference"
        case .invalidPath: return "invalidPath"
        case .invalidIdentifier: return "invalidIdentifier"
        case .invalidValue: return "invalidValue"
        case .fieldNotAllowedForMode: return "fieldNotAllowedForMode"
        case .duplicateNode: return "duplicateNode"
        case .danglingDependency: return "danglingDependency"
        case .cyclicDependency: return "cyclicDependency"
        case .invalidParameterReference: return "invalidParameterReference"
        case .unknownNodeType: return "unknownNodeType"
        }
    }

    // MARK: 路径与目录辅助

    /// 相对路径按当前工作目录解析为绝对 URL（不回显于任何诊断）。
    static func absoluteURL(for path: String) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        let cwd = FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: (cwd as NSString).appendingPathComponent(path)).standardizedFileURL
    }

    static func url(_ root: URL, relativePath: String) -> URL {
        var url = root
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        return url
    }

    static func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// 解析符号链接后的路径仍在包根内（词法约束之外的纵深检查）。
    static func isInside(root: URL, url: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let filePath = url.resolvingSymlinksInPath().standardizedFileURL.path
        return filePath == rootPath || filePath.hasPrefix(rootPath + "/")
    }

    /// 输出目录须不存在或为空目录；已存在且非空/为文件时拒绝覆盖。
    static func prepareEmptyDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            guard isDirectory(url) else {
                throw PackageToolError.destinationNotEmpty
            }
            let contents = try? fileManager.contentsOfDirectory(atPath: url.path)
            guard let contents else {
                throw PackageToolError.ioFailed("输出目录")
            }
            guard contents.isEmpty else {
                throw PackageToolError.destinationNotEmpty
            }
            return
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw PackageToolError.ioFailed("输出目录")
        }
    }
}
