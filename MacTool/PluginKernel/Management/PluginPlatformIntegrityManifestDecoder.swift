//
// PluginPlatformIntegrityManifestDecoder.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 完整性清单解码（自 PluginPlatformHost.swift 拆出）：T36 integrity.json
// 磁盘格式口径的模块内复刻，字段名、键白名单与类型裁决与打包工具一致；
// 失败只抛结构化 invalidState 错误类别，不回显任何原始内容。
//

import Foundation
import PluginSDK

/// 完整性清单解码（T36 integrity.json 磁盘格式口径的模块内复刻：
/// 字段名、键白名单与类型裁决与打包工具一致；失败只抛结构化
/// invalidState 错误类别，不回显任何原始内容）。
enum PluginPlatformIntegrityManifestDecoder {
    static func decode(_ data: Data) throws -> PackageIntegrityManifest {
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse(data)
        } catch {
            throw failure("undecodable")
        }
        guard case .object(let root) = parsed else {
            throw failure("invalidShape")
        }
        let allowedRootKeys: Set<String> = [
            "pluginID", "packageVersion", "declaredArchitectures", "files",
            "publisherSignature"
        ]
        for key in root.keys where !allowedRootKeys.contains(key) {
            throw failure("invalidShape")
        }
        let pluginIDRaw = try requiredString(root, "pluginID")
        let pluginID: PluginID
        do {
            pluginID = try PluginID(pluginIDRaw)
        } catch {
            throw failure("invalidPluginID")
        }
        let versionRaw = try requiredString(root, "packageVersion")
        let version: SemanticVersion
        do {
            version = try SemanticVersion(parsing: versionRaw)
        } catch {
            throw failure("invalidPackageVersion")
        }
        guard let archJSON = root["declaredArchitectures"],
            case .array(let archValues) = archJSON else {
            throw failure("invalidShape")
        }
        var architectures: [String] = []
        for value in archValues {
            guard case .string(let arch) = value else {
                throw failure("invalidShape")
            }
            architectures.append(arch)
        }
        guard let filesJSON = root["files"], case .array(let fileValues) = filesJSON else {
            throw failure("invalidShape")
        }
        let allowedFileKeys: Set<String> = [
            "relativePath", "byteCount", "sha256Hex", "kind", "linkTarget"
        ]
        var entries: [PackageFileEntry] = []
        for value in fileValues {
            guard case .object(let object) = value else {
                throw failure("invalidShape")
            }
            for key in object.keys where !allowedFileKeys.contains(key) {
                throw failure("invalidShape")
            }
            let relativePath = try requiredString(object, "relativePath")
            guard let byteCountJSON = object["byteCount"],
                case .number(let number) = byteCountJSON,
                let byteCount = number.intValue else {
                throw failure("invalidShape")
            }
            let sha256Hex = try requiredString(object, "sha256Hex")
            let kindRaw = try requiredString(object, "kind")
            guard let kind = PackageFileKind(rawValue: kindRaw) else {
                throw failure("invalidShape")
            }
            var linkTarget: String?
            if let targetValue = object["linkTarget"], !isNullJSON(targetValue) {
                guard case .string(let target) = targetValue else {
                    throw failure("invalidShape")
                }
                linkTarget = target
            }
            entries.append(PackageFileEntry(
                relativePath: relativePath, byteCount: byteCount,
                sha256Hex: sha256Hex, kind: kind, linkTarget: linkTarget
            ))
        }
        var signature: PackagePublisherSignature?
        if let signatureValue = root["publisherSignature"], !isNullJSON(signatureValue) {
            guard case .object(let object) = signatureValue else {
                throw failure("invalidShape")
            }
            let allowedSignatureKeys: Set<String> = ["algorithm", "signature"]
            for key in object.keys where !allowedSignatureKeys.contains(key) {
                throw failure("invalidShape")
            }
            let algorithm = try requiredString(object, "algorithm")
            let signatureRaw = try requiredString(object, "signature")
            guard let signatureBytes = Data(base64Encoded: signatureRaw) else {
                throw failure("invalidShape")
            }
            signature = PackagePublisherSignature(
                algorithm: algorithm, signature: signatureBytes
            )
        }
        return PackageIntegrityManifest(
            pluginID: pluginID,
            packageVersion: version,
            declaredArchitectures: architectures,
            files: entries,
            publisherSignature: signature
        )
    }

    private static func failure(_ category: String) -> PluginError {
        PluginError.invalidState(
            "插件包完整性清单无效（类别 \(category)）",
            details: .object(["category": .string(category)])
        )
    }

    private static func requiredString(
        _ object: [String: JSONValue], _ key: String
    ) throws -> String {
        guard let field = object[key], case .string(let value) = field else {
            throw failure("invalidShape")
        }
        return value
    }

    private static func isNullJSON(_ value: JSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }
}
