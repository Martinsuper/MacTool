import Foundation
import PluginSDK
import Security

/// Plugin credentials live in a separate Keychain service per plugin.
/// Queries never include other plugins' service namespaces.
public final class KeychainPluginCredentialVault: CredentialVaultProtocol, Sendable {
    private let namespace: String
    public init(namespace: String = "com.mactool.plugin.credentials") { self.namespace = namespace }
    private func service(_ plugin: PluginID) -> String { namespace + "." + plugin.rawValue }
    private func query(_ reference: CredentialReference, plugin: PluginID, account: PluginAccountID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service(plugin),
         kSecAttrAccount as String: account.rawValue + ":" + reference.storageIdentifier]
    }

    public func store(_ secret: String, reference: CredentialReference, plugin: PluginID, account: PluginAccountID) throws {
        guard !secret.isEmpty else { throw PluginError.permissionDenied("凭据不能为空") }
        let lookup = query(reference, plugin: plugin, account: account)
        let bytes = Data(secret.utf8)
        let updated = SecItemUpdate(lookup as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw failure() }
        var item = lookup
        item[kSecValueData as String] = bytes
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw failure() }
    }

    public func resolve(_ reference: CredentialReference, plugin: PluginID, account: PluginAccountID) throws -> CredentialUse {
        var lookup = query(reference, plugin: plugin, account: account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let secret = String(data: data, encoding: .utf8) else { throw failure() }
        return CredentialUse(secret: secret, reference: reference, ownerPluginID: plugin, ownerAccountID: account)
    }

    public func revoke(_ reference: CredentialReference, plugin: PluginID, account: PluginAccountID) -> Bool {
        SecItemDelete(query(reference, plugin: plugin, account: account) as CFDictionary) == errSecSuccess
    }

    public func purgeCredentials(for pluginID: PluginID) throws {
        let lookup: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(pluginID)]
        let status = SecItemDelete(lookup as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure() }
    }

    public func redactedSummary() -> String { "KeychainPluginCredentialVault" }
    private func failure() -> PluginError { PluginError.permissionDenied("插件凭据设施操作失败或无访问权限") }
}
