//
// CredentialVault.swift
// MacTool 插件平台 · PlatformServices 模块 · FileNetwork
//
// 凭据引用与账户隔离（T26；docs/plugin-sdk-protocol.md 第 4、12 节）：
// - 不透明凭据引用：强类型值，校验非空、无空白/控制字符、长度上限；
// - 条目绑定（插件, 账户）：异插件或异账户取用一律 permissionDenied；
//   撤销后取用拒绝；
// - 秘密只在 `CredentialUse.withSecret` 的闭包内暴露给后端调用边界；
//   引用、凭据使用值都不提供包含秘密的描述、序列化或错误文本；
//   诊断摘要统一经 DiagnosticsRedactor 脱敏。
//

import Foundation
import PluginSDK

// MARK: - 不透明引用

/// 不透明凭据引用：仅作为查表令牌，不等于秘密本身。刻意不实现 Codable，
/// 避免经由日志/报告序列化泄漏；描述只返回遮蔽标记。
public struct CredentialReference: Sendable, Hashable, CustomStringConvertible {
    /// 凭据引用最大字节数。
    public static let maximumBytes = 128

    /// 仅供本模块查表使用的原始令牌（不公开）。
    let rawValue: String

    /// 公开构造：非空、可见 ASCII、无空白/控制字符与路径分隔符。
    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.permissionDenied("凭据引用不能为空")
        }
        guard rawValue.utf8.count <= Self.maximumBytes else {
            throw PluginError.permissionDenied("凭据引用超过长度上限")
        }
        for scalar in rawValue.unicodeScalars {
            let value = scalar.value
            let visibleASCII = value >= 0x21 && value <= 0x7E
            let pathSeparator = value == 0x2F || value == 0x5C
            guard visibleASCII, !pathSeparator else {
                throw PluginError.permissionDenied("凭据引用含非法字符")
            }
        }
        self.rawValue = rawValue
    }

    public var description: String {
        "CredentialReference(\(DiagnosticsRedactor.redactionMarker))"
    }
}

// MARK: - 受限使用值

/// 凭据使用值：只在后端调用边界内通过 `withSecret` 暴露秘密。
/// 不提供任何包含秘密的属性或 Codable 实现；描述仅输出遮蔽标记，
/// 防止默认反射描述（`String(describing:)`）泄漏秘密值。
public struct CredentialUse: Sendable, CustomStringConvertible {
    private let secretValue: String

    /// 凭据引用（已遮蔽形态）。
    public let reference: CredentialReference
    /// 归属插件（宿主权威身份）。
    public let ownerPluginID: PluginID
    /// 归属账户。
    public let ownerAccountID: PluginAccountID

    init(
        secret: String,
        reference: CredentialReference,
        ownerPluginID: PluginID,
        ownerAccountID: PluginAccountID
    ) {
        self.secretValue = secret
        self.reference = reference
        self.ownerPluginID = ownerPluginID
        self.ownerAccountID = ownerAccountID
    }

    /// 在后端边界内使用秘密；秘密不会进入返回值之外的任何结构。
    public func withSecret<T>(_ body: (String) throws -> T) rethrows -> T {
        try body(secretValue)
    }

    public var description: String {
        "CredentialUse(\(DiagnosticsRedactor.redactionMarker))"
    }
}

// MARK: - 凭据库协议

/// 凭据库协议：宿主注入；所有取用按（插件, 账户, 引用）精确绑定。
public protocol CredentialVaultProtocol: Sendable {
    /// 存储秘密；引用与归属已由调用方校验。
    func store(
        _ secret: String,
        reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) throws

    /// 取用凭据；归属不符或已撤销一律 permissionDenied。
    func resolve(
        _ reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) throws -> CredentialUse

    /// 撤销指定归属的凭据；返回是否确实移除了条目。
    @discardableResult
    func revoke(
        _ reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) -> Bool

    /// 不含秘密的诊断摘要（已脱敏）。
    func redactedSummary() -> String
}

// MARK: - 内存实现

/// 内存凭据库：仅保存内存条目，不落盘、不输出秘密、可精确撤销。
public final class InMemoryCredentialVault: CredentialVaultProtocol, @unchecked Sendable {
    private struct Entry {
        let secret: String
        let plugin: PluginID
        let account: PluginAccountID
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func store(
        _ secret: String,
        reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) throws {
        guard !secret.isEmpty else {
            throw PluginError.permissionDenied("凭据值不能为空")
        }
        let key = Self.key(reference: reference, plugin: plugin, account: account)
        lock.lock()
        entries[key] = Entry(secret: secret, plugin: plugin, account: account)
        lock.unlock()
    }

    public func resolve(
        _ reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) throws -> CredentialUse {
        let key = Self.key(reference: reference, plugin: plugin, account: account)
        lock.lock()
        let entry = entries[key]
        lock.unlock()
        guard let entry else {
            // 错误文本不含引用原文与任何秘密。
            throw PluginError.permissionDenied(
                "凭据不存在、已撤销或不属于当前插件/账户"
            )
        }
        return CredentialUse(
            secret: entry.secret,
            reference: reference,
            ownerPluginID: plugin,
            ownerAccountID: account
        )
    }

    @discardableResult
    public func revoke(
        _ reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) -> Bool {
        let key = Self.key(reference: reference, plugin: plugin, account: account)
        lock.lock()
        defer { lock.unlock() }
        return entries.removeValue(forKey: key) != nil
    }

    public func redactedSummary() -> String {
        lock.lock()
        let count = entries.count
        lock.unlock()
        return FileNetworkSupport.summary("InMemoryCredentialVault(entries=\(count))")
    }

    private static func key(
        reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) -> String {
        "\(plugin.rawValue)\u{1F}\(account.rawValue)\u{1F}\(reference.rawValue)"
    }
}
