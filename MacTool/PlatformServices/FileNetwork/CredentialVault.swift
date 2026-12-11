import Foundation
import PluginSDK

// MARK: - 内存实现

/// 内存凭据库：仅保存内存条目，不落盘、不输出秘密、可精确撤销。
public final class InMemoryCredentialVault: CredentialVaultProtocol, @unchecked Sendable {
    private struct Entry {
        let secret: String
        let plugin: PluginID
        let account: PluginAccountID
    }

    private let lock = NSLock()
    private struct Key: Hashable { let reference: CredentialReference; let plugin: PluginID; let account: PluginAccountID }
    private var entries: [Key: Entry] = [:]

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
    ) -> Key {
        Key(reference: reference, plugin: plugin, account: account)
    }
}
