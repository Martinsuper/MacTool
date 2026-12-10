//
// FileNetworkCapabilityHandler.swift
// MacTool 插件平台 · PlatformServices 模块 · FileNetwork
//
// 本地能力分发（T26）：
// - 按能力常量把 file.read / file.write / network.egress 分发到受管文件访问、
//   网络出口与凭据库；调用者身份与代次只取 context，不信任 input 自报字段；
// - 输入/输出均为 JSONValue；输出只含规范化相对路径、主机、状态码、字节数
//   与经 DiagnosticsRedactor 脱敏的摘要，不含秘密、根外路径或凭据原文；
// - 执行前后调用 context.checkCancellation()，取消检查点在触达后端前生效。
//

import Foundation
import PluginSDK

/// T26 能力后端处理器：形态对齐内核 `CapabilityBackendHandler`，由组装侧桥接。
public final class FileNetworkCapabilityHandler: FileNetworkBackendHandler, @unchecked Sendable {
    private let files: ManagedFileAccess
    private let network: NetworkEgress
    private let credentials: any CredentialVaultProtocol

    public init(
        files: ManagedFileAccess,
        network: NetworkEgress,
        credentials: any CredentialVaultProtocol
    ) {
        self.files = files
        self.network = network
        self.credentials = credentials
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: FileNetworkBackendContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        guard case .object(let object) = input else {
            throw PluginError.invalidState("能力输入必须是 JSON 对象")
        }
        let account = try pluginAccount(from: object)

        switch capability {
        case FileNetworkCapability.fileRead:
            let path = try requiredString("path", in: object, capability: capability)
            let maximumBytes = try optionalPositiveInt("maximumBytes", in: object)
            let result = try await files.read(
                plugin: context.callerPluginID,
                account: account,
                relativePath: path,
                maximumBytes: maximumBytes,
                context: context
            )
            return Self.fileOutput(
                operation: "file.read",
                path: result.normalizedRelativePath,
                byteCount: result.byteCount
            )

        case FileNetworkCapability.fileWrite:
            let path = try requiredString("path", in: object, capability: capability)
            let encoded = try requiredString("dataBase64", in: object, capability: capability)
            guard let data = Data(base64Encoded: encoded) else {
                throw PluginError.invalidState("dataBase64 字段不是合法 Base64")
            }
            let result = try await files.write(
                plugin: context.callerPluginID,
                account: account,
                relativePath: path,
                data: data,
                context: context
            )
            return Self.fileOutput(
                operation: "file.write",
                path: result.normalizedRelativePath,
                byteCount: result.byteCount
            )

        case FileNetworkCapability.networkEgress:
            let url = try requiredString("url", in: object, capability: capability)
            let method = try optionalString("method", in: object) ?? "GET"
            let headers = try stringDictionary("headers", in: object)
            let body = try optionalData("bodyBase64", in: object)
            var credential: CredentialUse?
            if let referenceValue = try optionalString("credentialRef", in: object) {
                let reference: CredentialReference
                do {
                    reference = try CredentialReference(referenceValue)
                } catch {
                    throw PluginError.permissionDenied("凭据引用不合法")
                }
                credential = try credentials.resolve(
                    reference,
                    plugin: context.callerPluginID,
                    account: account
                )
            }
            let (destination, response) = try await network.send(
                url: url,
                method: method,
                headers: headers,
                body: body,
                credential: credential,
                context: context
            )
            try context.checkCancellation()
            return Self.networkOutput(destination: destination, response: response)

        default:
            throw PluginError.permissionDenied("能力 \(capability.rawValue) 不属于文件网络处理范围")
        }
    }

    // MARK: 输入解析

    private func pluginAccount(from object: [String: JSONValue]) throws -> PluginAccountID {
        guard let value = object["account"], case .string(let raw) = value, !raw.isEmpty else {
            throw PluginError.invalidState("能力输入缺少 account 字符串字段")
        }
        do {
            return try PluginAccountID(raw)
        } catch {
            throw PluginError.permissionDenied("账户标识不合法")
        }
    }

    private func requiredString(
        _ key: String, in object: [String: JSONValue], capability: CapabilityID
    ) throws -> String {
        guard let value = object[key], case .string(let text) = value, !text.isEmpty else {
            throw PluginError.invalidState(
                "能力 \(capability.rawValue) 缺少非空字符串字段 \(key)"
            )
        }
        return text
    }

    private func optionalString(_ key: String, in object: [String: JSONValue]) throws -> String? {
        guard let value = object[key] else { return nil }
        guard case .string(let text) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是字符串")
        }
        return text
    }

    private func optionalPositiveInt(
        _ key: String, in object: [String: JSONValue]
    ) throws -> Int? {
        guard let value = object[key] else { return nil }
        guard case .number(let number) = value,
            let integer = number.intValue, integer > 0,
            integer <= Int64(Int.max) else {
            throw PluginError.invalidState("字段 \(key) 必须是正整数")
        }
        return Int(integer)
    }

    private func optionalData(
        _ key: String, in object: [String: JSONValue]
    ) throws -> Data {
        guard let text = try optionalString(key, in: object) else { return Data() }
        guard let data = Data(base64Encoded: text) else {
            throw PluginError.invalidState("字段 \(key) 不是合法 Base64")
        }
        return data
    }

    private func stringDictionary(
        _ key: String, in object: [String: JSONValue]
    ) throws -> [String: String] {
        guard let value = object[key] else { return [:] }
        guard case .object(let raw) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是字符串对象")
        }
        var result: [String: String] = [:]
        for (name, entry) in raw {
            guard case .string(let text) = entry else {
                throw PluginError.invalidState("字段 \(key).\(name) 必须是字符串")
            }
            result[name] = text
        }
        return result
    }

    // MARK: 输出构造

    private static func fileOutput(
        operation: String, path: String, byteCount: Int
    ) -> JSONValue {
        .object([
            "path": .string(path),
            "byteCount": .number(.int(Int64(byteCount))),
            "summary": .string(FileNetworkSupport.summary(
                "\(operation) path=\(path) bytes=\(byteCount)"
            ))
        ])
    }

    private static func networkOutput(
        destination: ValidatedNetworkDestination,
        response: NetworkEgressResponse
    ) -> JSONValue {
        .object([
            "host": .string(destination.host),
            "scheme": .string(destination.scheme),
            "statusCode": .number(.int(Int64(response.statusCode))),
            "byteCount": .number(.int(Int64(response.byteCount))),
            "summary": .string(FileNetworkSupport.summary(
                "network.egress host=\(destination.host) "
                    + "status=\(response.statusCode) bytes=\(response.byteCount)"
            ))
        ])
    }
}
