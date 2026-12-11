import AppKit
import Foundation
import PluginSDK
import SwiftUI

/// 同步与设置页签（自 PassVaultRootView 主体拆分；@State 存储属性保留在主类型）。

extension PassVaultRootView {
    // MARK: - 审计页签

    var auditTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("审计日志")
                    .font(.headline)
                Spacer()
                Button("刷新") {
                    Task { await viewModel.loadAudit() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.busy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if viewModel.auditRows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "list.bullet.clipboard")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("暂无审计记录")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(viewModel.auditRows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(row.action).fontWeight(.semibold)
                                    Text(row.subject)
                                }
                                if !row.detail.isEmpty {
                                    Text(row.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Text(row.actor)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Text(formatTimestamp(row.ts))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    }
                }
                .listStyle(.inset)
            }
        }
        .onAppear {
            Task { await viewModel.loadAudit() }
        }
    }

    private func formatTimestamp(_ ts: Int64) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    // MARK: - 待确认页签

    var pendingTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.secondary)
                Text("通过 SSH 会话发起的口令请求，需要在此输入确认口令批准（口令仅在本机与守护进程之间传递）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 8) {
                SecureField("确认口令", text: $pendingPassphrase)
                    .frame(maxWidth: 320)
                Button("刷新") {
                    Task { await viewModel.loadPending() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.busy)
                Spacer()
            }

            if viewModel.pendingList.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("没有待确认的请求")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(viewModel.pendingList) { request in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(request.caller).fontWeight(.semibold)
                                Text(request.reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                Text("剩余 \(request.expiresSecs) 秒 · 已尝试 \(request.attempts) 次")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("批准") {
                                Task {
                                    await viewModel.approvePending(id: request.id, passphrase: pendingPassphrase)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(viewModel.busy || pendingPassphrase.isEmpty)
                        }
                        .padding(.vertical, 3)
                    }
                }
                .listStyle(.inset)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: 720, alignment: .leading)
        .onAppear {
            Task { await viewModel.loadPending() }
        }
    }

    // MARK: - 同步页签

    var syncTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("同步")
                        .font(.headline)
                    Spacer()
                    Button("刷新") {
                        Task { await viewModel.loadSync() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.busy)
                }
                if viewModel.syncEnabled {
                    syncEnabledView
                } else {
                    syncEnableForm
                }
            }
            .padding(16)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            Task { await viewModel.loadSync() }
        }
    }

    private var syncEnableForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "cloud")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("尚未启用同步。启用后本机将成为网格成员，口令的解密密钥可分发给已配对设备。")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 10))

            PassVaultCard {
                VStack(alignment: .leading, spacing: 12) {
                    PassVaultFormRow("设备名称") {
                        TextField("本机名称", text: $syncDeviceName)
                    }
                    relayFields
                }
                .padding(16)
            }

            HStack(spacing: 8) {
                Button("启用同步") {
                    Task {
                        await viewModel.enableSync(deviceName: syncDeviceName, relay: makeRelayJSON())
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.busy || !syncEnableFormValid)
                Text("启用同步需要通过 Touch ID 确认（守护进程侧审批）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 中继配置字段（启用同步与轮换中继共用同一表单状态）。
    private var relayFields: some View {
        VStack(alignment: .leading, spacing: 12) {
                    PassVaultFormRow("中继类型") {
                        Picker("", selection: $relayKind) {
                            ForEach(RelayKind.allCases) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 320)
                    }
                    if relayKind == .fs {
                        PassVaultFormRow("文件夹路径") {
                            TextField("/path/to/relay", text: $fsPath)
                        }
                    } else {
                        PassVaultFormRow("Endpoint") {
                            TextField("https://s3.example.com", text: $s3Endpoint)
                        }
                        PassVaultFormRow("Region") {
                            TextField("region", text: $s3Region)
                        }
                        PassVaultFormRow("Bucket") {
                            TextField("bucket", text: $s3Bucket)
                        }
                        PassVaultFormRow("Prefix") {
                            TextField("prefix（可空）", text: $s3Prefix)
                        }
                        PassVaultFormRow("Access Key") {
                            TextField("access key", text: $s3AccessKey)
                        }
                        PassVaultFormRow("Secret Key") {
                            SecureField("secret key", text: $s3SecretKey)
                        }
                    }
        }
    }

    private var relayFormValid: Bool {
        switch relayKind {
        case .fs:
            return !fsPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .s3:
            return ![s3Endpoint, s3Region, s3Bucket, s3AccessKey, s3SecretKey]
                .allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    private var syncEnableFormValid: Bool {
        !syncDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && relayFormValid
    }

    private func makeRelayJSON() -> JSONValue {
        switch relayKind {
        case .fs:
            return .object([
                "kind": .string("fs"),
                "path": .string(fsPath.trimmingCharacters(in: .whitespacesAndNewlines))
            ])
        case .s3:
            return .object([
                "kind": .string("s3"),
                "endpoint": .string(s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
                "region": .string(s3Region.trimmingCharacters(in: .whitespacesAndNewlines)),
                "bucket": .string(s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines)),
                "prefix": .string(s3Prefix.trimmingCharacters(in: .whitespacesAndNewlines)),
                "access_key": .string(s3AccessKey.trimmingCharacters(in: .whitespacesAndNewlines)),
                "secret_key": .string(s3SecretKey)
            ])
        }
    }

    private func syncStatusText(_ key: String) -> String {
        viewModel.syncStatus[key]?.pvDisplayString ?? "—"
    }

    private var syncEnabledView: some View {
        VStack(alignment: .leading, spacing: 14) {
            PassVaultCard {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("保险库 ID", value: syncStatusText("vault_id"))
                        .textSelection(.enabled)
                    LabeledContent("设备名称", value: syncStatusText("device_name"))
                    LabeledContent("中继类型", value: syncStatusText("relay_kind"))
                    LabeledContent("轮询间隔（秒）", value: syncStatusText("poll_secs"))
                    LabeledContent("元数据版本", value: syncStatusText("meta_version"))
                    LabeledContent("待推送操作", value: syncStatusText("queued_ops"))
                }
                .padding(14)
            }

            PassVaultCard {
                VStack(alignment: .leading, spacing: 12) {
                    Label("更换中继", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                    Text("轮换中继凭据后，旧配对码作废；其他设备需按新中继重新配对。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    relayFields
                    HStack(spacing: 8) {
                        Button("更新中继") {
                            Task { await viewModel.updateRelay(makeRelayJSON()) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.busy || !relayFormValid)
                        Text("更新需要通过 Touch ID 确认（守护进程侧审批）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
            }

            PassVaultCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label("设备列表", systemImage: "laptopcomputer")
                        .font(.headline)
                    if viewModel.syncPeers.isEmpty {
                        Text("暂无设备信息")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.syncPeers) { peer in
                            HStack(spacing: 8) {
                                Text(peer.name)
                                if peer.isSelf {
                                    Text("本机")
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.tint)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                                Spacer()
                                Text(peer.fingerprint)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(14)
            }

            PassVaultCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label("待授权设备", systemImage: "person.badge.key")
                        .font(.headline)
                    if viewModel.syncPendingJoins.isEmpty {
                        Text("没有待授权的设备")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.syncPendingJoins) { join in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(join.name)
                                    Text(join.fingerprint)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Button("授权") {
                                    authorizeTarget = join
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(viewModel.busy)
                            }
                        }
                    }
                }
                .padding(14)
            }

            HStack(spacing: 8) {
                Button("立即同步") {
                    Task { await viewModel.syncNow() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.busy)
                Spacer()
                Button("停用同步", role: .destructive) {
                    showingDisableSyncConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.busy)
            }
        }
    }

    // MARK: - 设置页签

    private var pwbPathText: String {
        Bundle.main.path(forResource: "pwb", ofType: "") ?? "未找到（资源缺失）"
    }

    /// 旧独立版数据目录仍存一份保险库副本（迁移从不删除旧文件）时提示用户手动清理。
    private var legacyVaultExists: Bool {
        let legacy = PassVaultPaths.legacyDirectory.appendingPathComponent("vault.db")
        return legacy.path != viewModel.vaultPathText
            && FileManager.default.fileExists(atPath: legacy.path)
    }

    private var mcpConfigText: String {
        let config: JSONValue = .object([
            "mcpServers": .object([
                "passvault": .object([
                    "command": .string(Bundle.main.path(forResource: "pwb", ofType: "") ?? "pwb"),
                    "args": .array([
                        .string("--vault"),
                        .string(viewModel.vaultPathText),
                        .string("--socket"),
                        .string(viewModel.socketPathText),
                        .string("mcp")
                    ])
                ])
            ])
        ])
        return pvPrettyJSON(config)
    }

    var settingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PassVaultCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("路径", systemImage: "folder")
                            .font(.headline)
                        pathRow(label: "保险库路径", value: viewModel.vaultPathText)
                        Divider()
                        pathRow(label: "Socket 路径", value: viewModel.socketPathText)
                        Divider()
                        pathRow(label: "pwb 助手路径", value: pwbPathText)
                        if legacyVaultExists {
                            Divider()
                            Label("旧版目录 \(PassVaultPaths.legacyDirectory.path) 仍保留一份保险库副本，插件不会自动删除它。确认上方插件保险库可用后，可手动删除旧目录以消除双份副本。",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(14)
                }

                PassVaultCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("MCP 配置", systemImage: "terminal")
                                .font(.headline)
                            Spacer()
                            Button("复制配置") {
                                let pasteboard = NSPasteboard.general
                                pasteboard.clearContents()
                                pasteboard.setString(mcpConfigText, forType: .string)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Text(mcpConfigText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color(nsColor: .controlBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 8))
                        Text("将以上 JSON 粘贴到 MCP 客户端配置：command 指向插件包内 pwb 助手，args 固定为 --vault/--socket 与子命令 mcp。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                }
            }
            .padding(16)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pathRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(2)
        }
    }
}
