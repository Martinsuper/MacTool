import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 设备密码填充设置页。遵循 macOS 系统设置惯例：分组表单、语义字号、原生控件，
/// 仅保留钥匙串读写与校验逻辑，视觉层不自定义字体 / 颜色 / 按钮样式。
struct PasswordSettingsView: View {
    @State var config: PasswordInputConfig
    var appearance: AppAppearance = .system
    let onSave: (PasswordInputConfig) throws -> String

    @State private var savedConfig: PasswordInputConfig
    @State private var editingProfile: PasswordProfile?
    @State private var pendingDeletion: PasswordProfile?
    @State private var message = ""
    @State private var messageFailed = false
    @State private var checkingID: String?
    private let keychain = PasswordKeychain()

    init(config: PasswordInputConfig, appearance: AppAppearance = .system,
         onSave: @escaping (PasswordInputConfig) throws -> String) {
        _config = State(initialValue: config)
        _savedConfig = State(initialValue: config)
        self.appearance = appearance
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("启用长按 OK 填充", isOn: $config.enabled)
                    LabeledContent("绑定设备") {
                        HStack(spacing: 8) {
                            Text(config.deviceID ?? "尚未绑定")
                                .font(config.deviceID == nil ? .body : .system(.body, design: .monospaced))
                                .foregroundStyle(config.deviceID == nil ? Color.orange : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(config.deviceID ?? "设备连接一次后可在此绑定")
                            Button("绑定最近设备", action: bindRecentDevice)
                                .controlSize(.small)
                        }
                    }
                } header: {
                    Text("设备密码填充")
                } footer: {
                    Text("聚焦目标密码框后，长按设备 OK 键 2 秒自动安全填充。持有已绑定设备的人也可触发。")
                }

                Section {
                    if config.profiles.isEmpty {
                        ContentUnavailableView(
                            "尚未添加密码条目",
                            systemImage: "key.fill",
                            description: Text("点击「添加密码」开始配置，支持普通 App、HTTPS 网站与 Mac 管理员授权框。"))
                    } else {
                        ForEach(config.profiles) { item in
                            profileRow(item)
                        }
                    }
                } header: {
                    HStack {
                        Text("密码（\(config.profiles.count)）")
                        Spacer()
                        Button {
                            editingProfile = PasswordProfile()
                        } label: {
                            Label("添加密码", systemImage: "plus")
                        }
                        .controlSize(.small)
                        .disabled(checkingID != nil)
                    }
                } footer: {
                    Text("每个 App、网站或管理员场景仅可配置一个密码。")
                }

                if !message.isEmpty {
                    Section {
                        Label {
                            Text(message)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: messageFailed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(messageFailed ? Color.orange : Color.green)
                        }
                        .font(.callout)
                    }
                }

            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 10) {
                Text(config != savedConfig ? "有未保存的更改" : "密码仅保存在登录钥匙串，不经过蓝牙、日志或剪贴板")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("保存开关与绑定") { commit(config) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(config == savedConfig || checkingID != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .voiceAppearance(appearance)
        .sheet(item: $editingProfile) { target in
            PasswordProfileEditorSheet(
                initialProfile: target,
                isEditingExisting: config.profiles.contains(where: { $0.id == target.id }),
                appearance: appearance
            ) { edited, secret in
                try saveProfile(edited, password: secret)
            }
        }
        .confirmationDialog(
            "删除此密码条目？",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { item in
            Button("删除“\(item.name)”", role: .destructive) {
                pendingDeletion = nil
                remove(item)
            }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: { _ in
            Text("将同时删除登录钥匙串中的对应凭据，此操作无法撤销。")
        }
    }

    // MARK: - Rows

    private func profileRow(_ item: PasswordProfile) -> some View {
        HStack(spacing: 10) {
            scopeIcon(for: item)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(detailText(for: item))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if checkingID == item.id {
                ProgressView()
                    .controlSize(.small)
            }
            Menu {
                profileActions(item)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(checkingID != nil)
            .help("更多操作")
        }
        .contextMenu { profileActions(item) }
    }

    @ViewBuilder
    private func profileActions(_ item: PasswordProfile) -> some View {
        Button("验证钥匙串访问") { authorize(item) }
        Button("编辑…") { editingProfile = item }
        Divider()
        Button("删除…", role: .destructive) { pendingDeletion = item }
    }

    private func detailText(for item: PasswordProfile) -> String {
        var parts: [String] = []
        switch item.scope {
        case .administrator:
            parts.append("Mac 管理员授权框")
        case .application, .website:
            parts.append(item.target)
        }
        if item.submit { parts.append("自动回车") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func scopeIcon(for item: PasswordProfile) -> some View {
        switch item.scope {
        case .administrator:
            symbolIcon("lock.shield.fill")
        case .website:
            symbolIcon("globe")
        case .application:
            ApplicationIcon(bundleID: item.target, size: 30)
        }
    }

    private func symbolIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 30, height: 30)
            .background(VoiceTheme.subtleFill,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    // MARK: - Actions

    private func bindRecentDevice() {
        guard let id = UserDefaults.standard.string(forKey: BLELink.lastPeripheralKey) else {
            message = "请先让设备与伴侣程序成功连接一次"
            messageFailed = true
            return
        }
        config.deviceID = id
        message = "已选择最近连接设备，点击底部「保存开关与绑定」后生效"
        messageFailed = false
    }

    private func saveProfile(_ profile: PasswordProfile, password: String) throws {
        var stagedID: String?
        do {
            var item = profile
            let previousID = config.profiles.first(where: { $0.id == item.id })?.id
            // Stage a new item so a failed config save cannot replace the secret
            // still associated with an old App / website.
            item.id = UUID().uuidString
            item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            item.target = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
            if item.scope == .administrator { item.target = "" }
            if item.scope == .website, let origin = PasswordProfile.origin(item.target) { item.target = origin }
            try item.validate()
            var updated = config
            if let index = updated.profiles.firstIndex(where: { $0.id == previousID }) { updated.profiles[index] = item }
            else { updated.profiles.append(item) }
            try updated.validate()
            // Metadata validation happens before touching Keychain.
            let secret: String
            if password.isEmpty {
                guard previousID != nil else {
                    throw PasswordInputError.message("请输入要保存的密码")
                }
                secret = try keychain.read(id: profile.id)
            } else {
                secret = password
            }
            try keychain.save(id: item.id, password: secret)
            stagedID = item.id
            // Writing can succeed even when the saved item's ACL prevents a
            // later device-triggered read. Verify before committing metadata.
            guard try keychain.read(id: item.id) == secret else {
                throw PasswordInputError.message("钥匙串读取校验失败，未更新密码配置")
            }
            var result = try onSave(updated)
            if !updated.enabled { result += "；设备密码填充尚未开启" }
            if updated.deviceID == nil { result += "；尚未绑定设备" }
            config = updated
            savedConfig = updated
            stagedID = nil
            if let previousID {
                do { try keychain.delete(id: previousID) }
                catch { result += "；旧钥匙串条目清理失败，请在钥匙串访问中移除旧条目" }
            }
            message = result
            messageFailed = false
        } catch {
            if let stagedID { try? keychain.delete(id: stagedID) }
            throw error
        }
    }

    private func authorize(_ item: PasswordProfile) {
        checkingID = item.id
        message = "正在验证。若系统请求访问钥匙串，请手动确认；持续使用可选择「始终允许」。"
        messageFailed = false
        let vault = keychain
        let id = item.id
        Task { @MainActor in
            let errorMessage = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try vault.authorize(id: id)
                    _ = try vault.read(id: id) // The same noninteractive path as a device press.
                    return nil
                } catch { return error.localizedDescription }
            }.value
            checkingID = nil
            if let errorMessage {
                message = "钥匙串访问验证失败：" + errorMessage
                messageFailed = true
            } else {
                message = "钥匙串访问验证通过。请回到目标密码框，再长按设备 OK 2 秒。"
                messageFailed = false
            }
        }
    }

    private func commit(_ updated: PasswordInputConfig) {
        do {
            try updated.validate()
            message = try onSave(updated)
            messageFailed = false
            config = updated
            savedConfig = updated
        } catch {
            message = error.localizedDescription
            messageFailed = true
        }
    }

    private func remove(_ item: PasswordProfile) {
        do {
            var updated = config
            updated.profiles.removeAll { $0.id == item.id }
            if updated.profiles.isEmpty { updated.enabled = false }
            _ = try onSave(updated)
            config = updated
            savedConfig = updated
            try keychain.delete(id: item.id)
            message = "已删除密码配置及钥匙串条目"
            messageFailed = false
        } catch {
            message = error.localizedDescription
            messageFailed = true
        }
    }
}

// MARK: - Dedicated Add / Edit Password Sheet

private struct PasswordProfileEditorSheet: View {
    @State private var profile: PasswordProfile
    let isEditingExisting: Bool
    let appearance: AppAppearance
    let onCommit: (PasswordProfile, String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorMessage = ""

    init(initialProfile: PasswordProfile, isEditingExisting: Bool, appearance: AppAppearance,
         onCommit: @escaping (PasswordProfile, String) throws -> Void) {
        _profile = State(initialValue: initialProfile)
        self.isEditingExisting = isEditingExisting
        self.appearance = appearance
        self.onCommit = onCommit
    }

    private var canSave: Bool {
        guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch profile.scope {
        case .application, .website:
            guard !profile.target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        case .administrator:
            break
        }
        return isEditingExisting || !password.isEmpty
    }

    private var scopeHint: String {
        switch profile.scope {
        case .application:
            return "请选择普通 App；浏览器请使用网站密码，系统授权请使用管理员密码。保存时会校验钥匙串无弹窗读取权限，确保长按 OK 时可正常填充。"
        case .website:
            return "仅精确匹配此 HTTPS 来源（含端口），不匹配子域名；浏览器未暴露密码框网址时需手动输入。保存时会校验钥匙串无弹窗读取权限，确保长按 OK 时可正常填充。"
        case .administrator:
            return "仅尝试 SecurityAgent／LocalAuthentication 的安全密码框。系统设置隐私权限、终端 sudo、锁屏及开机登录需手动完成。保存时会校验钥匙串无弹窗读取权限，确保长按 OK 时可正常填充。"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名称", text: $profile.name,
                              prompt: Text("例如：工作邮箱、Mac 管理员"))
                    Picker("使用场景", selection: $profile.scope) {
                        ForEach(PasswordScope.allCases) { scope in
                            Text(scope.title).tag(scope)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("使用场景")
                    switch profile.scope {
                    case .application:
                        HStack(spacing: 8) {
                            TextField("目标 App", text: $profile.target,
                                      prompt: Text("Bundle ID，例如 com.example.app"))
                            Button("选择 App…", action: chooseApp)
                                .controlSize(.small)
                        }
                    case .website:
                        TextField("HTTPS 来源", text: $profile.target,
                                  prompt: Text("例如 https://example.com"))
                    case .administrator:
                        EmptyView()
                    }
                    SecureField("密码", text: $password,
                                prompt: Text(isEditingExisting ? "留空则保留原密码" : "输入要保存的密码"))
                } header: {
                    Text(isEditingExisting ? "编辑密码条目" : "添加密码条目")
                } footer: {
                    Text(scopeHint)
                }

                Section {
                    Toggle("填入后自动按回车提交", isOn: $profile.submit)
                } footer: {
                    Text("自动提交会直接尝试登录或批准当前授权请求，默认仅填充。")
                }

                if !errorMessage.isEmpty {
                    Section {
                        Label {
                            Text(errorMessage)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(Color.orange)
                        }
                        .font(.callout)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    password = ""
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(isEditingExisting ? "保存" : "添加") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(12)
        }
        .frame(width: 480)
        .voiceAppearance(appearance)
        .onDisappear { password = "" }
    }

    private func save() {
        do {
            try onCommit(profile, password)
            password = ""
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
              let identifier = bundle.bundleIdentifier else { return }
        profile.target = identifier
        if profile.name.isEmpty { profile.name = url.deletingPathExtension().lastPathComponent }
    }
}
