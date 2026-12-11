import Foundation
import Security

/// OpenCode Go 登录 Cookie 的钥匙串存储：明文 Cookie 只存系统钥匙串，
/// 不进入 voice-config.json（旧版本曾明文落盘，由迁移层一次性剥离）。
protocol QuotaCookieStore: Sendable {
    /// 读不到（未配置/失败）时返回空串，不弹窗打扰后台轮询。
    func readCookie() -> String
    /// 空串等价于清除已存 Cookie。
    func saveCookie(_ cookie: String) throws
    func deleteCookie() throws
}

struct QuotaKeychainStore: QuotaCookieStore {
    var service = "com.mactool.plugin.credentials.com.folo.voiceinput.quota"
    var account = "opencode-go-cookie"

    // 钥匙串交互开关是进程级全局状态，必须串行化并恢复原值（同 PasswordKeychain）。
    private static let lock = NSRecursiveLock()

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func readCookie() -> String {
        withSilentKeychain {
            var request = query
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data,
                  let cookie = String(data: data, encoding: .utf8) else { return "" }
            return cookie
        }
    }

    func saveCookie(_ cookie: String) throws {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try deleteCookie()
            return
        }
        let status = withSilentKeychain { () -> OSStatus in
            let values: [String: Any] = [kSecValueData as String: Data(trimmed.utf8)]
            var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
                if status == errSecDuplicateItem {
                    status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
                }
            }
            return status
        }
        guard status == errSecSuccess else {
            throw SettingsError.invalid("Cookie 无法存入钥匙串（\(status)），请解锁登录钥匙串后重试")
        }
    }

    func deleteCookie() throws {
        let status = withSilentKeychain {
            SecItemDelete(query as CFDictionary)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SettingsError.invalid("Cookie 无法从钥匙串删除（\(status)）")
        }
    }

    /// 静默（禁止系统授权弹窗）执行钥匙串操作并恢复原交互开关。
    /// 后台轮询与老配置自动迁移均不得弹窗；新建条目归本进程 ACL，无弹窗即可完成。
    private func withSilentKeychain<T>(_ body: () -> T) -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var previous: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
            return body()
        }
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return body()
    }
}

/// 一次性迁移：把旧版 voice-config.json 里的明文 opencode_go_cookie 移入钥匙串。
/// 迁移完成后由 AppConfig.save() 把该键从配置文件中剥离（编码已不含该字段）。
enum LegacyQuotaCookieMigration {
    enum Outcome {
        case noLegacyCookie
        case migrated
        /// 钥匙串已有值时以新值为准，旧明文直接丢弃。
        case alreadyStored
        case failed
        /// 节流窗口内跳过重试（配置 watcher 高频加载时防日志刷屏），仅收紧权限。
        case suppressed
    }

    private static let throttleLock = NSLock()
    // 读写均由 throttleLock 保护。
    nonisolated(unsafe) private static var lastFailureAt = Date.distantPast

    /// 失败后 60 秒内抑制重试（成功不计时，无遗留时也不计时）。
    private static func failureThrottled() -> Bool {
        throttleLock.lock()
        defer { throttleLock.unlock() }
        return Date().timeIntervalSince(lastFailureAt) < 60
    }

    private static func recordFailure() {
        throttleLock.lock()
        defer { throttleLock.unlock() }
        lastFailureAt = Date()
    }

    /// 从旧配置文件原始数据提取明文 Cookie（仅迁移层使用，不打日志、不回显）。
    static func legacyCookie(in data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let quota = root["quota_monitor"] as? [String: Any],
              let raw = quota["opencode_go_cookie"] as? String else { return nil }
        let cookie = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return cookie.isEmpty ? nil : cookie
    }

    static func migrate(data: Data, store: any QuotaCookieStore) -> Outcome {
        guard let legacy = legacyCookie(in: data) else { return .noLegacyCookie }
        if !store.readCookie().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .alreadyStored
        }
        guard !failureThrottled() else { return .suppressed }
        do {
            try store.saveCookie(legacy)
            return .migrated
        } catch {
            recordFailure()
            return .failed
        }
    }
}
