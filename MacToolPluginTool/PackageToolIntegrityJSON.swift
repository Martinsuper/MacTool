//
// PackageToolIntegrityJSON.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 integrity.json 编解码与 verify 枚举过滤后端（PackageTool 扩展）。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK

extension PackageTool {
    // MARK: integrity.json 编解码

    /// 序列化完整性清单（仅相对路径、摘要与签名字节的 base64，无绝对路径）。
    static func integrityJSONData(_ manifest: PackageIntegrityManifest) throws -> Data {
        let files: [JSONValue] = manifest.files
            .sorted { $0.relativePath < $1.relativePath }
            .map { entry in
                var object: [String: JSONValue] = [
                    "relativePath": .string(entry.relativePath),
                    "byteCount": .number(.int(entry.byteCount)),
                    "sha256Hex": .string(entry.sha256Hex),
                    "kind": .string(entry.kind.rawValue)
                ]
                if let linkTarget = entry.linkTarget {
                    object["linkTarget"] = .string(linkTarget)
                }
                return .object(object)
            }
        var root: [String: JSONValue] = [
            "pluginID": .string(manifest.pluginID.rawValue),
            "packageVersion": .string(manifest.packageVersion.description),
            "declaredArchitectures": .array(manifest.declaredArchitectures.sorted().map { .string($0) }),
            "files": .array(files)
        ]
        if let signature = manifest.publisherSignature {
            root["publisherSignature"] = .object([
                "algorithm": .string(signature.algorithm),
                "signature": .string(signature.signature.base64EncodedString())
            ])
        }
        return try encodeJSON(.object(root))
    }

    static func decodeIntegrityManifest(from data: Data) throws -> PackageIntegrityManifest {
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse([UInt8](data))
        } catch {
            throw PackageToolError.integrityInvalid("StrictJSON 解析失败")
        }
        guard case .object(let root) = parsed else {
            throw PackageToolError.integrityInvalid("根必须是对象")
        }
        let allowedRootKeys: Set<String> = ["pluginID", "packageVersion", "declaredArchitectures", "files", "publisherSignature"]
        for key in root.keys where !allowedRootKeys.contains(key) {
            throw PackageToolError.integrityInvalid("未知字段")
        }
        let pluginIDRaw = try requiredString(root, "pluginID")
        let pluginID: PluginID
        do {
            pluginID = try PluginID(pluginIDRaw)
        } catch {
            throw PackageToolError.integrityInvalid("pluginID 格式非法")
        }
        let versionRaw = try requiredString(root, "packageVersion")
        let version: SemanticVersion
        do {
            version = try SemanticVersion(parsing: versionRaw)
        } catch {
            throw PackageToolError.integrityInvalid("packageVersion 格式非法")
        }
        guard let archJSON = root["declaredArchitectures"], case .array(let archValues) = archJSON else {
            throw PackageToolError.integrityInvalid("declaredArchitectures 必须是数组")
        }
        var architectures: [String] = []
        for value in archValues {
            guard case .string(let arch) = value else {
                throw PackageToolError.integrityInvalid("declaredArchitectures 元素必须是字符串")
            }
            architectures.append(arch)
        }
        guard let filesJSON = root["files"], case .array(let fileValues) = filesJSON else {
            throw PackageToolError.integrityInvalid("files 必须是数组")
        }
        let allowedFileKeys: Set<String> = ["relativePath", "byteCount", "sha256Hex", "kind", "linkTarget"]
        var entries: [PackageFileEntry] = []
        for value in fileValues {
            guard case .object(let object) = value else {
                throw PackageToolError.integrityInvalid("files 元素必须是对象")
            }
            for key in object.keys where !allowedFileKeys.contains(key) {
                throw PackageToolError.integrityInvalid("files 含未知字段")
            }
            let relativePath = try requiredString(object, "relativePath")
            guard let byteCountJSON = object["byteCount"], case .number(let number) = byteCountJSON,
                let byteCount = number.intValue else {
                throw PackageToolError.integrityInvalid("byteCount 必须是整数")
            }
            let sha256Hex = try requiredString(object, "sha256Hex")
            let kindRaw = try requiredString(object, "kind")
            guard let kind = PackageFileKind(rawValue: kindRaw) else {
                throw PackageToolError.integrityInvalid("kind 枚举非法")
            }
            var linkTarget: String?
            if let targetValue = object["linkTarget"], !Self.isNullJSON(targetValue) {
                guard case .string(let target) = targetValue else {
                    throw PackageToolError.integrityInvalid("linkTarget 必须是字符串")
                }
                linkTarget = target
            }
            entries.append(PackageFileEntry(
                relativePath: relativePath, byteCount: byteCount,
                sha256Hex: sha256Hex, kind: kind, linkTarget: linkTarget
            ))
        }
        var signature: PackagePublisherSignature?
        if let signatureValue = root["publisherSignature"], !Self.isNullJSON(signatureValue) {
            guard case .object(let object) = signatureValue else {
                throw PackageToolError.integrityInvalid("publisherSignature 必须是对象")
            }
            let allowedSignatureKeys: Set<String> = ["algorithm", "signature"]
            for key in object.keys where !allowedSignatureKeys.contains(key) {
                throw PackageToolError.integrityInvalid("publisherSignature 含未知字段")
            }
            let algorithm = try requiredString(object, "algorithm")
            let signatureRaw = try requiredString(object, "signature")
            guard let signatureBytes = Data(base64Encoded: signatureRaw) else {
                throw PackageToolError.integrityInvalid("signature 必须是 base64")
            }
            signature = PackagePublisherSignature(algorithm: algorithm, signature: signatureBytes)
        }
        return PackageIntegrityManifest(
            pluginID: pluginID,
            packageVersion: version,
            declaredArchitectures: architectures,
            files: entries,
            publisherSignature: signature
        )
    }

    static func isNullJSON(_ value: JSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }

    private static func requiredString(_ object: [String: JSONValue], _ key: String) throws -> String {
        guard let field = object[key], case .string(let value) = field else {
            throw PackageToolError.integrityInvalid("字段 \(key) 缺失或非字符串")
        }
        return value
    }
}

// MARK: - 排除 integrity.json 的后端装饰

/// verify 专用后端：integrity.json 本体不登记在自身清单内，
/// 须从枚举视图排除，其余条目与字节读取委托真实目录后端。
struct ExcludingFileBackend: PackageFileSystemBackend {
    let base: DirectoryPackageFileSystemBackend
    let excludedRelativePaths: Set<String>

    func enumeratePackageEntries() throws -> [PackageEnumeratedEntry] {
        try base.enumeratePackageEntries().filter { !excludedRelativePaths.contains($0.relativePath) }
    }

    func readPackageFileBytes(relativePath: String) throws -> Data {
        try base.readPackageFileBytes(relativePath: relativePath)
    }
}
