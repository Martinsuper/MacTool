import Foundation

/// 用户配置。键名与 Python 版 voice-config.json 完全一致，旧配置直接沿用。
/// transport/udp_port/ble_name 为兼容保留字段：本应用恒走 BLE（按服务 UUID 扫描）。
struct AppConfig: Codable, Equatable {
    var hotkeyKey: String = "f9"
    var hotkeyMode: String = "hold"
    var appShortcuts: [AppShortcut] = []
    var passwordInput = PasswordInputConfig()
    var quotaMonitor = QuotaMonitorConfig()
    var inputSource: VoiceInputSource = .software
    var appearance: AppAppearance = .system
    var outputSubstr: String = "BlackHole 2ch"
    var notifyLinkChanges: Bool = true
    var transport: String = "ble"
    var bleName: String = "passport-voice"
    var udpPort: Int = 33333

    enum CodingKeys: String, CodingKey {
        case hotkeyKey = "hotkey_key"
        case hotkeyMode = "hotkey_mode"
        case appShortcuts = "app_shortcuts"
        case passwordInput = "password_input"
        case quotaMonitor = "quota_monitor"
        case inputSource = "input_source"
        case appearance
        case outputSubstr = "output_substr"
        case notifyLinkChanges = "notify_link_changes"
        case transport
        case bleName = "ble_name"
        case udpPort = "udp_port"
    }

    init() {}

    /* 容错解码：旧配置文件缺新键（或个别键损坏）时逐键回退默认值，
     * 不能整体解码失败——那会把用户自定义配置静默重置。 */
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotkeyKey = (try? c.decodeIfPresent(String.self, forKey: .hotkeyKey)) ?? "f9"
        hotkeyMode = (try? c.decodeIfPresent(String.self, forKey: .hotkeyMode)) ?? "hold"
        appShortcuts = (try? c.decodeIfPresent([AppShortcut].self, forKey: .appShortcuts)) ?? []
        passwordInput = (try? c.decodeIfPresent(PasswordInputConfig.self, forKey: .passwordInput)) ?? PasswordInputConfig()
        quotaMonitor = (try? c.decodeIfPresent(QuotaMonitorConfig.self, forKey: .quotaMonitor)) ?? QuotaMonitorConfig()
        inputSource = (try? c.decode(VoiceInputSource.self, forKey: .inputSource)) ?? .software
        appearance = (try? c.decode(String.self, forKey: .appearance)).flatMap(AppAppearance.init(rawValue:)) ?? .system
        outputSubstr = (try? c.decodeIfPresent(String.self, forKey: .outputSubstr)) ?? "BlackHole 2ch"
        notifyLinkChanges = (try? c.decodeIfPresent(Bool.self, forKey: .notifyLinkChanges)) ?? true
        transport = (try? c.decodeIfPresent(String.self, forKey: .transport)) ?? "ble"
        bleName = (try? c.decodeIfPresent(String.self, forKey: .bleName)) ?? "passport-voice"
        udpPort = (try? c.decodeIfPresent(Int.self, forKey: .udpPort)) ?? 33333
    }

    /// 配置文件当前修改时间：热生效轮询用（.atomic 写入会换 inode，轮询比 vnode 监听可靠）。
    static func modificationDate() -> Date? {
        try? FileManager.default.attributesOfItem(atPath: Log.configFile.path)[.modificationDate] as? Date
    }

    /// 数据目录收紧为 0700：voice-config.json 曾含明文 Cookie（已迁移至钥匙串），
    /// 目录可遍历会让同机其他账户直接读到配置文件。
    static func secureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func load(fallback: AppConfig = AppConfig(),
                     cookieStore: any QuotaCookieStore = QuotaKeychainStore()) -> AppConfig {
        let fm = FileManager.default
        secureDirectory(Log.appSupportDir)
        let url = Log.configFile
        if !fm.fileExists(atPath: url.path) {
            let defaults = AppConfig()
            if let data = try? JSONEncoder().encode(defaults) {
                try? data.write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            Log.line("[config] 已生成默认配置 \(url.path)")
            return defaults
        }
        do {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(AppConfig.self, from: data)
            migrateLegacyCookie(data: data, config: config, fileURL: url, store: cookieStore)
            Log.line("[config] 已加载 \(url.path)")
            return config
        } catch {
            Log.line("[config] 配置解析失败，保留原配置：\(error)")
            return fallback
        }
    }

    /// 旧版明文 Cookie 一次性迁移：移入钥匙串后立即重写配置文件剥离该键；
    /// 迁移失败时不剥离原文，仅把文件权限收紧为 0600 并告警，下次加载再重试。
    private static func migrateLegacyCookie(data: Data, config: AppConfig, fileURL: URL,
                                            store: any QuotaCookieStore) {
        let fm = FileManager.default
        switch LegacyQuotaCookieMigration.migrate(data: data, store: store) {
        case .noLegacyCookie:
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        case .migrated, .alreadyStored:
            do {
                try config.save(to: fileURL)
                Log.line("[config] 旧版明文 Cookie 已迁移至钥匙串并从配置文件剥离")
            } catch {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                Log.line("[config] Cookie 已入钥匙串，但配置文件剥离失败已收紧权限：\(error.localizedDescription)")
            }
        case .failed:
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            Log.line("[config] 旧版明文 Cookie 迁移至钥匙串失败，已收紧文件权限；请在设置页重新填写 Cookie")
        case .suppressed:
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    func validateShortcuts() throws {
        try passwordInput.validate()
        try quotaMonitor.validate()
        func validate(key: String, mode: String, stop: String?, name: String) throws {
            do {
                _ = try KeyCodes.resolve(key)
                _ = try HotkeyMode(mode)
                if mode == "tap", let stop { _ = try KeyCodes.resolve(stop) }
            } catch { throw SettingsError.invalid("\(name)：\(error)") }
        }
        try validate(key: hotkeyKey, mode: hotkeyMode, stop: nil, name: "默认快捷键")
        var identifiers = Set<String>()
        for profile in appShortcuts {
            let trimmedID = profile.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, identifiers.insert(profile.bundleID).inserted else {
                throw SettingsError.invalid("软件配置重复或缺少软件标识")
            }
            try validate(key: profile.hotkeyKey, mode: profile.hotkeyMode,
                         stop: profile.stopHotkeyKey, name: profile.name)
        }
        guard !outputSubstr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SettingsError.invalid("请选择音频输出设备")
        }
    }

    /// Atomic persistence preserves fields owned by other clients of the shared file.
    func save(to url: URL = Log.configFile) throws {
        try validateShortcuts()
        var existing: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path) {
            guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
                throw SettingsError.invalid("现有配置文件格式不正确，请先修复后再保存")
            }
            existing = object
        }
        let encoded = try JSONEncoder().encode(self)
        guard let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw SettingsError.invalid("配置序列化失败")
        }
        existing.merge(fields) { _, updated in updated }
        // 防御纵深：合并结果中若残留旧版明文 Cookie 键（如其他客户端回写），一律剥离。
        if var quota = existing["quota_monitor"] as? [String: Any] {
            quota.removeValue(forKey: "opencode_go_cookie")
            existing["quota_monitor"] = quota
        }
        let data = try JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys])
        Self.secureDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

enum SettingsError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}
