import AppKit
import ApplicationServices
import Foundation
import Security

enum PasswordScope: String, Codable, CaseIterable, Identifiable {
    case application, website, administrator
    var id: String { rawValue }
    var title: String {
        switch self {
        case .application: return "App 密码"
        case .website: return "网站密码"
        case .administrator: return "Mac 管理员密码"
        }
    }
}

/// Metadata only. Secrets never enter the shared config, logs, clipboard or BLE.
struct PasswordProfile: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var name = ""
    var scope: PasswordScope = .application
    var target = ""
    var submit = false

    static let browsers: Set<String> = ["com.apple.Safari", "com.google.Chrome",
        "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox"]
    static let administratorApps: Set<String> = ["com.apple.SecurityAgent",
        "com.apple.LocalAuthentication.UIAgent"]
    static let forbiddenApps: Set<String> = ["com.apple.loginwindow", "com.folo.voiceinput",
        "com.apple.systempreferences", "com.apple.SystemSettings", "com.apple.Terminal",
        "com.googlecode.iterm2"]

    /// Exact HTTPS origin, including non-default port; never suffix/substring matching.
    static func origin(_ string: String) -> String? {
        guard let url = URLComponents(string: string), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        if let portNumber = url.port, !(1...65535).contains(portNumber) { return nil }
        let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
        let port = url.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
        return "https://\(formattedHost)\(port)"
    }

    func validate() throws {
        guard UUID(uuidString: id) != nil, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw PasswordInputError.message("请填写密码名称")
        }
        switch scope {
        case .website:
            guard Self.origin(target) == target else {
                throw PasswordInputError.message("网站请填写完整 HTTPS 来源，例如 https://example.com（不含路径）")
            }
        case .application:
            guard !target.isEmpty, !Self.browsers.contains(target),
                  !Self.administratorApps.contains(target), !Self.forbiddenApps.contains(target) else {
                throw PasswordInputError.message("请选择普通 App；浏览器请使用网站密码，系统授权请使用管理员密码")
            }
        case .administrator: break
        }
    }

    func matches(_ context: PasswordContext) -> Bool {
        guard context.secure, !Self.forbiddenApps.contains(context.bundleID) else { return false }
        switch scope {
        case .administrator:
            return Self.administratorApps.contains(context.bundleID) && !context.webContent
        case .application:
            return context.bundleID == target && !context.webContent &&
                !Self.browsers.contains(context.bundleID) && !Self.administratorApps.contains(context.bundleID)
        case .website:
            return Self.browsers.contains(context.bundleID) && context.webContent && context.origin == target
        }
    }
}

struct PasswordInputConfig: Codable, Equatable {
    var enabled = false
    var deviceID: String?
    var profiles: [PasswordProfile] = []

    func validate() throws {
        if enabled && (deviceID.flatMap(UUID.init(uuidString:)) == nil || profiles.isEmpty) {
            throw PasswordInputError.message("请先绑定设备并添加密码，再启用按键填充")
        }
        var ids = Set<String>(), targets = Set<String>()
        for profile in profiles {
            try profile.validate()
            let key = profile.scope.rawValue + ":" + (profile.scope == .administrator ? "" : profile.target)
            guard ids.insert(profile.id).inserted, targets.insert(key).inserted else {
                throw PasswordInputError.message("每个 App／网站仅能配置一个密码，管理员密码也仅能配置一个")
            }
        }
    }
}

enum PasswordInputError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}

protocol PasswordSecretStore {
    func read(id: String) throws -> String
}

struct PasswordKeychain: PasswordSecretStore {
    var service = "com.mactool.plugin.credentials.com.folo.voiceinput.passwords"
    private static let lock = NSRecursiveLock()
    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id]
    }

    func read(id: String) throws -> String {
        try read(id: id, allowUserInteraction: false)
    }

    /// Called only by an explicit settings action. A device press never prompts.
    func authorize(id: String) throws {
        _ = try read(id: id, allowUserInteraction: true)
    }

    private func read(id: String, allowUserInteraction: Bool) throws -> String {
        Self.lock.lock(); defer { Self.lock.unlock() }
        // This project ships ad-hoc signed apps, without a provisioning profile.
        // Use the local login keychain; Data Protection SecItemAdd returns -34018.
        // Its UI suppression is process-wide, so serialize ALL vault operations
        // and restore the previous setting, including on failure.
        var previous: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(allowUserInteraction) == errSecSuccess else {
            throw PasswordInputError.message("无法以无弹窗方式访问钥匙串，请手动输入")
        }
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        var request = query(id)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            throw PasswordInputError.message("无法读取钥匙串密码，请在密码设置中点击「验证钥匙串访问」（\(status)）")
        }
        return password
    }

    func save(id: String, password: String) throws {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard !password.isEmpty, password.utf8.count <= 4096,
              !password.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw PasswordInputError.message("密码不能为空、包含控制字符或超过 4096 字节")
        }
        let values: [String: Any] = [kSecValueData as String: Data(password.utf8)]
        var status = SecItemUpdate(query(id) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var request = query(id)
            request.merge(values) { _, new in new }
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw PasswordInputError.message("钥匙串保存失败（\(status)），请使用打包后的应用")
        }
    }

    func delete(id: String) throws {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PasswordInputError.message("钥匙串删除失败（\(status)）")
        }
    }

    /// Exercises this signed executable's own ACL without accessing user secrets.
    static func selfTest() -> Int32 {
        lock.lock(); defer { Self.lock.unlock() }
        let store = PasswordKeychain(service: "com.mactool.plugin.credentials.com.folo.voiceinput.self-test." + UUID().uuidString)
        let id = UUID().uuidString
        do {
            var previous: DarwinBoolean = true
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
                throw PasswordInputError.message("无法禁用自检的授权弹窗")
            }
            defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            let random = UUID().uuidString
            try store.save(id: id, password: random)
            defer { try? store.delete(id: id) }
            let restored = try store.read(id: id)
            guard restored == random else { throw PasswordInputError.message("测试值读取不一致") }
            let updated = UUID().uuidString
            try store.save(id: id, password: updated)
            let reread = try store.read(id: id)
            guard reread == updated else { throw PasswordInputError.message("测试值更新不一致") }
            try store.delete(id: id)
            Log.line("[keychain-test] 当前签名程序的临时条目保存／读取／更新／删除通过")
            return 0
        } catch {
            Log.line("[keychain-test] 失败：\(error.localizedDescription)")
            return 1
        }
    }
}

struct PasswordContext: Equatable {
    var bundleID: String
    var processID: pid_t
    var secure: Bool
    var webContent = false
    var origin: String?
}

/// An opaque handle binds the write to the originally inspected password field.
protocol PasswordField: AnyObject {
    var context: PasswordContext { get }
    func isCurrent() -> Bool
    func fill(_ password: String) throws
    func submit() throws
}

protocol PasswordInputHandling: AnyObject {
    @discardableResult func trigger(config: PasswordInputConfig, deviceID: String?) throws -> Bool
}

final class PasswordInput: PasswordInputHandling {
    private let store: PasswordSecretStore
    private let focus: () throws -> PasswordField
    private let clock: () -> TimeInterval
    private var lastAttempt = -Double.infinity

    init(store: PasswordSecretStore = PasswordKeychain(),
         focus: @escaping () throws -> PasswordField = { try AXPasswordField.capture() },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.store = store; self.focus = focus; self.clock = clock
    }

    @discardableResult
    func trigger(config: PasswordInputConfig, deviceID: String?) throws -> Bool {
        guard config.enabled else { throw PasswordInputError.message("请先在设置中启用设备密码填充") }
        try config.validate()
        guard let deviceID, deviceID == config.deviceID else {
            throw PasswordInputError.message("密码操作来自未绑定设备，已忽略")
        }
        guard clock() - lastAttempt >= 3 else {
            Log.line("[password] 重复触发已忽略（3 秒间隔）")
            return false
        }
        lastAttempt = clock() // Debounce failures too; no automatic retries.
        let field = try focus()
        let matches = config.profiles.filter { $0.matches(field.context) }
        guard matches.count == 1, let profile = matches.first else {
            throw PasswordInputError.message("当前密码框没有唯一匹配的 App／网站密码配置")
        }
        Log.line("[password] 已匹配安全密码框，开始读取钥匙串")
        let password = try store.read(id: profile.id)
        Log.line("[password] 钥匙串读取成功，重新核对焦点")
        guard field.isCurrent() else { throw PasswordInputError.message("焦点已变化，已取消密码填充") }
        try field.fill(password)
        Log.line("[password] 密码框填充完成")
        if profile.submit {
            guard field.isCurrent() else { throw PasswordInputError.message("密码已填入，焦点变化后未提交") }
            try field.submit()
            Log.line("[password] 已发送提交按键")
        }
        return true
    }
}

private final class AXPasswordField: PasswordField {
    let context: PasswordContext
    private let element: AXUIElement
    private init(element: AXUIElement, context: PasswordContext) { self.element = element; self.context = context }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // 类型已由上方 CFGetTypeID 校验，此处 unsafeBitCast 等价且免 force_cast。
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    static func capture() throws -> AXPasswordField {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess(),
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey] as? Bool == true,
              session[kCGSessionLoginDoneKey] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else {
            throw PasswordInputError.message("需要已解锁的 Mac 会话与已手动授予的辅助功能权限")
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard let element = axElement(value(system, kAXFocusedUIElementAttribute)) else {
            throw PasswordInputError.message("请先点击密码框；此窗口未提供可识别的安全密码框")
        }
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard value(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole else {
            throw PasswordInputError.message("请先点击密码框；此窗口未提供可识别的安全密码框")
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid), let bundleID = app.bundleIdentifier,
              !PasswordProfile.forbiddenApps.contains(bundleID) else {
            throw PasswordInputError.message("当前窗口需要手动操作，不能使用设备密码填充")
        }
        var context = PasswordContext(bundleID: bundleID, processID: pid, secure: true)
        var ancestor: AXUIElement? = element
        for _ in 0..<128 {
            guard let node = ancestor else { break }
            AXUIElementSetMessagingTimeout(node, 0.5)
            if value(node, kAXRoleAttribute) as? String == "AXWebArea" {
                context.webContent = true
                if let url = value(node, "AXURL") as? URL { context.origin = PasswordProfile.origin(url.absoluteString) }
                else if let url = value(node, "AXURL") as? String { context.origin = PasswordProfile.origin(url) }
                // Never fall back to a parent document: an iframe may be another origin.
                break
            }
            ancestor = axElement(value(node, kAXParentAttribute))
        }
        return AXPasswordField(element: element, context: context)
    }

    func isCurrent() -> Bool {
        guard let current = try? Self.capture() else { return false }
        return current.context == context && CFEqual(current.element, element)
    }

    func fill(_ password: String) throws {
        var settable: DarwinBoolean = false
        guard isCurrent(),
              AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            throw PasswordInputError.message("此密码框不允许直接填充，请手动输入")
        }
        guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, password as CFString) == .success else {
            throw PasswordInputError.message("系统拒绝填充此密码框，请手动输入")
        }
    }

    func submit() throws {
        guard isCurrent(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false) else {
            throw PasswordInputError.message("密码已填入，请手动确认")
        }
        down.flags = []; up.flags = []
        // Target the inspected process rather than the global keyboard stream.
        down.postToPid(context.processID); up.postToPid(context.processID)
    }
}
