//
// BiometricSecretsCapabilityHandler.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// secrets.get / set / delete 与 auth.biometric 标准能力后端（design 第 4 节）：
// - 钥匙串按插件隔离：service = com.mactool.plugin.secret.<pluginID>，
//   account = 请求 key；pluginID 只取宿主权威 context，绝不信任输入自报，
//   因此异插件以同一 key 访问必然命中不同 service，天然互不可见；
// - 存储经可注入 PluginSecretStore 缝隙：生产为真实 SecItem 实现，
//   测试使用内存替身（零钥匙串弹窗、确定性）；
// - auth.biometric 经可注入 BiometricAuthenticating 缝隙：生产为
//   LocalAuthentication 的 LAContext，测试替身可控返回成功/失败。
//

import Foundation
import LocalAuthentication
import PluginSDK
import Security

// MARK: - 秘密存储缝隙

/// 插件秘密存储：以 (service, account) 为键，service 已由处理器按插件拼好。
public protocol PluginSecretStore: Sendable {
    /// 读取秘密；不存在返回 nil。
    func get(service: String, account: String) throws -> String?

    /// 保存秘密（覆盖同键既有值）。
    func set(service: String, account: String, value: String) throws

    /// 删除秘密；返回是否确实移除了条目。
    @discardableResult
    func delete(service: String, account: String) throws -> Bool
}

/// 内存秘密存储替身：仅进程内保存，不落盘、不触发系统钥匙串。
public final class InMemoryPluginSecretStore: PluginSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]

    /// 公开构造（空存储）。
    public init() {}

    public func get(service: String, account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return entries[Self.key(service: service, account: account)]
    }

    public func set(service: String, account: String, value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        entries[Self.key(service: service, account: account)] = value
    }

    @discardableResult
    public func delete(service: String, account: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.removeValue(forKey: Self.key(service: service, account: account)) != nil
    }

    private static func key(service: String, account: String) -> String {
        "\(service)\u{1}\(account)"
    }
}

/// 真实钥匙串秘密存储：generic password 条目，AfterFirstUnlockThisDeviceOnly。
public struct KeychainPluginSecretStore: PluginSecretStore, Sendable {
    /// 公开构造（无状态；条目本身按 service/account 隔离）。
    public init() {}

    public func get(service: String, account: String) throws -> String? {
        var query = Self.baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
            let value = String(data: data, encoding: .utf8) else {
            throw PluginError.permissionDenied("钥匙串读取失败或无访问权限（OSStatus \(status)）")
        }
        return value
    }

    public func set(service: String, account: String, value: String) throws {
        let lookup = Self.baseQuery(service: service, account: account)
        let payload = Data(value.utf8)
        let updated = SecItemUpdate(
            lookup as CFDictionary, [kSecValueData as String: payload] as CFDictionary
        )
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else {
            throw PluginError.permissionDenied("钥匙串写入失败或无访问权限（OSStatus \(updated)）")
        }
        var item = lookup
        item[kSecValueData as String] = payload
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw PluginError.permissionDenied("钥匙串写入失败或无访问权限（OSStatus \(addStatus)）")
        }
    }

    @discardableResult
    public func delete(service: String, account: String) throws -> Bool {
        let status = SecItemDelete(
            Self.baseQuery(service: service, account: account) as CFDictionary
        )
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound { return false }
        throw PluginError.permissionDenied("钥匙串删除失败或无访问权限（OSStatus \(status)）")
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

// MARK: - 生物识别缝隙

/// 一次生物识别验证的结果（错误文本为系统原样描述，不含秘密）。
public struct BiometricAuthenticationOutcome: Sendable, Hashable {
    /// 是否验证通过。
    public let authenticated: Bool
    /// 失败原因（系统描述）；通过时为 nil。
    public let errorMessage: String?

    /// 公开构造。
    public init(authenticated: Bool, errorMessage: String? = nil) {
        self.authenticated = authenticated
        self.errorMessage = authenticated ? nil : errorMessage
    }
}

/// 生物识别验证缝隙：生产为 LAContext，测试替身可控成功/失败且不弹窗。
public protocol BiometricAuthenticating: Sendable {
    /// 以给定原因文本发起验证并返回结果（不抛错；失败用 outcome 表达）。
    func authenticate(reason: String) async -> BiometricAuthenticationOutcome
}

/// 真实 LocalAuthentication 实现：优先 deviceOwnerAuthenticationWithBiometrics，
/// 无 Touch ID/不可用时回退 deviceOwnerAuthentication（设备密码）。
public struct LocalAuthBiometricAuthenticator: BiometricAuthenticating, Sendable {
    /// 公开构造（无状态；每次验证新建 LAContext）。
    public init() {}

    public func authenticate(reason: String) async -> BiometricAuthenticationOutcome {
        let context = LAContext()
        var policyError: NSError?
        let policy: LAPolicy
        if context.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics, error: &policyError
        ) {
            policy = .deviceOwnerAuthenticationWithBiometrics
        } else {
            var fallbackError: NSError?
            guard context.canEvaluatePolicy(
                .deviceOwnerAuthentication, error: &fallbackError
            ) else {
                return BiometricAuthenticationOutcome(
                    authenticated: false,
                    errorMessage: fallbackError?.localizedDescription
                        ?? policyError?.localizedDescription ?? "生物识别不可用"
                )
            }
            policy = .deviceOwnerAuthentication
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { success, error in
                continuation.resume(returning: BiometricAuthenticationOutcome(
                    authenticated: success,
                    errorMessage: success
                        ? nil
                        : (error?.localizedDescription ?? "生物识别验证失败")
                ))
            }
        }
    }
}

/// 固定结果生物识别替身：记录最近一次原因文本，供测试断言透传。
public final class StubBiometricAuthenticator: BiometricAuthenticating, @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: BiometricAuthenticationOutcome
    private var lastReason: String?

    /// 公开构造：固定返回给定 outcome。
    public init(outcome: BiometricAuthenticationOutcome) {
        self.outcome = outcome
    }

    /// 最近一次验证的原因文本（测试断言用）。
    public var lastReasonText: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastReason
    }

    /// 在测试中途切换固定结果（同一替身实例先后验证成功与失败）。
    public func setOutcome(_ newOutcome: BiometricAuthenticationOutcome) {
        lock.lock()
        defer { lock.unlock() }
        outcome = newOutcome
    }

    public func authenticate(reason: String) async -> BiometricAuthenticationOutcome {
        record(reason: reason)
    }

    /// 同步记录并返回固定结果（锁只在同步上下文持有）。
    private func record(reason: String) -> BiometricAuthenticationOutcome {
        lock.lock()
        defer { lock.unlock() }
        lastReason = reason
        return outcome
    }
}

// MARK: - 能力处理器

/// secrets.* 与 auth.biometric 后端。
public final class BiometricSecretsCapabilityHandler: PlatformCapabilityHandling, @unchecked Sendable {
    private let store: any PluginSecretStore
    private let biometric: any BiometricAuthenticating

    /// 公开构造：注入秘密存储与生物识别实现（缺省为真实钥匙串 + LAContext）。
    public init(
        store: any PluginSecretStore = KeychainPluginSecretStore(),
        biometric: any BiometricAuthenticating = LocalAuthBiometricAuthenticator()
    ) {
        self.store = store
        self.biometric = biometric
    }

    /// 插件的钥匙串 service 名（隔离口径唯一来源）。
    public static func serviceName(for pluginID: PluginID) -> String {
        "com.mactool.plugin.secret.\(pluginID.rawValue)"
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        let object = try CapabilityJSONSupport.object(input, capability: capability)
        let service = Self.serviceName(for: context.callerPluginID)
        switch capability {
        case StandardCapabilityID.secretsGet:
            let key = try Self.requiredKey(object, capability: capability)
            guard let value = try store.get(service: service, account: key) else {
                return .object(["found": .bool(false)])
            }
            return .object(["found": .bool(true), "value": .string(value)])
        case StandardCapabilityID.secretsSet:
            let key = try Self.requiredKey(object, capability: capability)
            guard let rawValue = object["value"], case .string(let value) = rawValue else {
                throw PluginError.invalidState(
                    "能力 \(capability.rawValue) 缺少字符串字段 value"
                )
            }
            try store.set(service: service, account: key, value: value)
            try context.checkCancellation()
            return .object(["saved": .bool(true)])
        case StandardCapabilityID.secretsDelete:
            let key = try Self.requiredKey(object, capability: capability)
            let deleted = try store.delete(service: service, account: key)
            return .object(["deleted": .bool(deleted)])
        case StandardCapabilityID.authBiometric:
            let reason = try CapabilityJSONSupport.requiredString(
                "reason", in: object, capability: capability
            )
            let outcome = await biometric.authenticate(reason: reason)
            try context.checkCancellation()
            var result: [String: JSONValue] = ["authenticated": .bool(outcome.authenticated)]
            if let errorMessage = outcome.errorMessage, !outcome.authenticated {
                result["error"] = .string(errorMessage)
            }
            return .object(result)
        default:
            throw PluginError.permissionDenied(
                "能力 \(capability.rawValue) 不属于秘密/生物识别处理范围",
                operationID: context.childOperationID
            )
        }
    }

    private static func requiredKey(
        _ object: [String: JSONValue], capability: CapabilityID
    ) throws -> String {
        let key = try CapabilityJSONSupport.requiredString(
            "key", in: object, capability: capability
        )
        guard key.utf8.count <= 1024 else {
            throw PluginError.invalidState("字段 key 超过长度上限")
        }
        return key
    }
}
