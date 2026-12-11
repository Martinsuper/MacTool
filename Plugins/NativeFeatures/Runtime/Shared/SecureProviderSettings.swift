import Foundation
import Security

/// Stores ordinary configuration in preferences and credentials in the user's keychain.
struct SecureProviderSettings {
    let key: String
    let secretFields: Set<String>
    var defaults: UserDefaults = .standard
    private static let storageLock = NSLock()

    func load() throws -> [String: String]? {
        Self.storageLock.lock()
        defer { Self.storageLock.unlock() }
        guard let data = defaults.data(forKey: key) else { return nil }
        let fields = try JSONDecoder().decode([String: String].self, from: data)
        let preferences = fields.filter { !secretFields.contains($0.key) }
        let legacy = fields.filter { secretFields.contains($0.key) && !$0.value.isEmpty }
        let credentials: [String: String]

        if let stored = try readCredentials() {
            credentials = stored
        } else {
            credentials = legacy
            if !legacy.isEmpty { try writeCredentials(legacy) }
        }

        if preferences.count != fields.count {
            defaults.set(try JSONEncoder().encode(preferences), forKey: key)
        }
        return preferences.merging(credentials) { _, credential in credential }
    }

    func save(_ fields: [String: String]) throws {
        Self.storageLock.lock()
        defer { Self.storageLock.unlock() }
        let preferences = fields.filter { !secretFields.contains($0.key) }
        let credentials = fields.filter { secretFields.contains($0.key) && !$0.value.isEmpty }
        let data = try JSONEncoder().encode(preferences)
        // An empty record also supersedes any old credential if saving is interrupted.
        try writeCredentials(credentials)
        defaults.set(data, forKey: key)
    }

    func clear() throws {
        Self.storageLock.lock()
        defer { Self.storageLock.unlock() }
        try writeCredentials([:])
        defaults.removeObject(forKey: key)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mactool.plugin.credentials." + (Bundle.main.bundleIdentifier ?? "com.mactool.MacTool"),
            kSecAttrAccount as String: key
        ]
    }

    private func readCredentials() throws -> [String: String]? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound {
            // One-way migration from the former monolithic app. Never delete the
            // legacy credential and never re-import it after an explicit purge.
            guard Bundle.main.bundleIdentifier?.hasPrefix("com.mactool.feature.") == true,
                  ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_ALLOW_LEGACY_IMPORT"] != "0" else { return nil }
            request[kSecAttrService as String] = "com.mactool.MacTool.providers"
            var legacyValue: CFTypeRef?
            let legacyStatus = SecItemCopyMatching(request as CFDictionary, &legacyValue)
            if legacyStatus == errSecItemNotFound { return nil }
            guard legacyStatus == errSecSuccess, let legacyData = legacyValue as? Data else { throw KeychainError(status: legacyStatus) }
            let credentials = try JSONDecoder().decode([String: String].self, from: legacyData)
            try writeCredentials(credentials)
            return credentials
        }
        guard status == errSecSuccess, let data = value as? Data else {
            throw KeychainError(status: status)
        }
        return try JSONDecoder().decode([String: String].self, from: data)
            .filter { secretFields.contains($0.key) }
    }

    private func writeCredentials(_ fields: [String: String]) throws {
        let attributes = [kSecValueData as String: try JSONEncoder().encode(fields)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

private struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        String(localized: "无法访问 macOS 钥匙串。请解锁登录钥匙串后重试。")
    }
}
