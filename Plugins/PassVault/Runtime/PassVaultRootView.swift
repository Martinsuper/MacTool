import AppKit
import Foundation
import PluginSDK
import SwiftUI

/// 表单行：左标签固定宽，右控件填满。
private struct PassVaultFormRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: () -> Content

    init(_ label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: 88, alignment: .leading)
            content()
        }
    }
}

/// JSON 美化输出（MCP 配置只读文本框用）。
private func pvPrettyJSON(_ value: JSONValue, indent: Int = 0) -> String {
    let pad = String(repeating: "  ", count: indent)
    let innerPad = String(repeating: "  ", count: indent + 1)
    switch value {
    case .object(let dict):
        let entries = dict.keys.sorted().map { key in
            "\(innerPad)\(StrictJSON.encodeString(.string(key))): \(pvPrettyJSON(dict[key] ?? .null, indent: indent + 1))"
        }
        return "{\n" + entries.joined(separator: ",\n") + "\n\(pad)}"
    case .array(let items):
        let lines = items.map { "\(innerPad)\(pvPrettyJSON($0, indent: indent + 1))" }
        return "[\n" + lines.joined(separator: ",\n") + "\n\(pad)]"
    default:
        return StrictJSON.encodeString(value)
    }
}

/// 设值请求：existingName 非空为已有字段（名只读），为空为新增字段。
private struct PassVaultSetFieldRequest: Identifiable {
    let id = UUID()
    let existingName: String?
}

/// 主窗口根视图：状态行 + 分段页签 + 各页内容 + 底部消息条。
struct PassVaultRootView: View {
    @ObservedObject var viewModel: PassVaultViewModel

    // 弹窗状态
    @State private var showingAddItem = false
    @State private var showingEditItem = false
    @State private var setFieldRequest: PassVaultSetFieldRequest?
    @State private var showingDeleteConfirm = false
    @State private var showingDisableSyncConfirm = false
    @State private var authorizeTarget: PendingJoinDTO?

    // 引导表单（建库/入网格）
    @State private var joinCode = ""
    @State private var joinDeviceName = Host.current().localizedName ?? "本机"

    // 待确认页口令（行内批准共用）
    @State private var pendingPassphrase = ""

    // 同步启用表单
    @State private var syncDeviceName = Host.current().localizedName ?? "本机"
    @State private var relayKind: RelayKind = .fs
    @State private var fsPath = ""
    @State private var s3Endpoint = ""
    @State private var s3Region = ""
    @State private var s3Bucket = ""
    @State private var s3Prefix = ""
    @State private var s3AccessKey = ""
    @State private var s3SecretKey = ""

    private enum RelayKind: String, CaseIterable, Identifiable {
        case fs
        case s3
        var id: String { rawValue }
        var title: String { self == .fs ? "文件夹" : "S3 对象存储" }
    }

    var body: some View {
        VStack(spacing: 0) {
            statusHeader
            Divider()
            Picker("", selection: $viewModel.selectedTab) {
                ForEach(PassVaultTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if viewModel.needsSetup {
                setupGuideView
            } else {
                tabContent
            }

            if let message = viewModel.message {
                Divider()
                messageBar(message)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .sheet(isPresented: $showingAddItem) {
            PassVaultAddItemSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showingEditItem) {
            if let detail = viewModel.detail {
                PassVaultEditItemSheet(viewModel: viewModel, detail: detail)
            }
        }
        .sheet(item: $setFieldRequest) { request in
            PassVaultSetFieldSheet(viewModel: viewModel, request: request)
        }
        .alert("删除条目？", isPresented: $showingDeleteConfirm) {
            Button("删除", role: .destructive) {
                Task { await viewModel.removeItem() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("条目「\(viewModel.detail?.title ?? "")」将被永久删除，此操作不可撤销。")
        }
        .alert("停用同步？", isPresented: $showingDisableSyncConfirm) {
            Button("停用", role: .destructive) {
                Task { await viewModel.disableSync() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("停用后本地同步配置将被移除，中继上的数据保留。")
        }
        .confirmationDialog(
            "授权新设备",
            isPresented: Binding(
                get: { authorizeTarget != nil },
                set: { if !$0 { authorizeTarget = nil } }),
            presenting: authorizeTarget)
        { join in
            Button("确认授权") {
                authorizeTarget = nil
                Task { await viewModel.authorizeDevice(deviceID: join.deviceID) }
            }
            Button("取消", role: .cancel) { authorizeTarget = nil }
        } message: { join in
            Text("设备「\(join.name)」指纹：\n\(join.fingerprint)\n请与对方设备显示的指纹核对一致后再授权。")
                .textSelection(.enabled)
        }
    }

    // MARK: - 状态行与消息条

    private var statusHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: viewModel.locked ? "lock.fill" : "lock.open.fill")
                .foregroundStyle(viewModel.locked ? .primary : .secondary)
            Text(viewModel.needsSetup ? "尚未创建保险库" : (viewModel.locked ? "已锁定" : "已解锁"))
            Text(viewModel.vaultPathText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer()
            if viewModel.busy {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                Task { await viewModel.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(viewModel.busy || viewModel.needsSetup)
            .help("刷新")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func messageBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: viewModel.messageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(viewModel.messageIsError ? Color.red : Color.secondary)
            Text(message)
                .font(.caption)
                .foregroundStyle(viewModel.messageIsError ? Color.red : Color.primary)
                .lineLimit(2)
            Spacer()
            Button("关闭") { viewModel.message = nil }
                .buttonStyle(.link)
                .font(.caption)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // MARK: - 页签分发

    @ViewBuilder
    private var tabContent: some View {
        switch viewModel.selectedTab {
        case .vault:
            vaultTab
        case .audit:
            auditTab
        case .pending:
            pendingTab
        case .sync:
            syncTab
        case .settings:
            settingsTab
        }
    }

    // MARK: - 待设置引导（建库 / 配对码加入）

    private var setupGuideView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("尚未创建保险库")
                    .font(.title2)
                    .bold()
                Text("创建新保险库后即可在此管理密码条目；也可以使用配对码加入已有同步网格。")
                    .foregroundStyle(.secondary)
                Button("创建新保险库") {
                    Task { await viewModel.createVault() }
                }
                .disabled(viewModel.busy)

                Divider()
                HStack {
                    Spacer()
                    Text("或").foregroundStyle(.secondary)
                    Spacer()
                }

                Text("使用配对码加入")
                    .font(.headline)
                PassVaultFormRow("配对码") {
                    SecureField("粘贴配对码", text: $joinCode)
                }
                PassVaultFormRow("设备名称") {
                    TextField("本机名称", text: $joinDeviceName)
                }
                Button("加入同步网格") {
                    Task { await viewModel.joinMesh(code: joinCode, deviceName: joinDeviceName) }
                }
                .disabled(viewModel.busy
                    || joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || joinDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !viewModel.joinProgress.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(viewModel.joinProgress.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 保险库页签

    @ViewBuilder
    private var vaultTab: some View {
        if viewModel.locked {
            VStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("保险库已锁定")
                    .font(.headline)
                Text("解锁后可查看与管理条目。")
                    .foregroundStyle(.secondary)
                Button("解锁") {
                    Task { await viewModel.unlock() }
                }
                .disabled(viewModel.busy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 0) {
                itemListColumn
                    .frame(width: 260)
                Divider()
                itemDetailColumn
            }
        }
    }

    private var itemListColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索标题、用户名、标签", text: $viewModel.query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await viewModel.search(query: viewModel.query) }
                    }
            }
            .padding(8)
            List(viewModel.items, selection: $viewModel.selectedID) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .bold()
                        .lineLimit(1)
                    if let username = item.username, !username.isEmpty {
                        Text(username)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .tag(item.id)
            }
            .onChange(of: viewModel.selectedID) { _, newID in
                Task { await viewModel.select(id: newID) }
            }
        }
    }

    @ViewBuilder
    private var itemDetailColumn: some View {
        if let detail = viewModel.detail {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(detail.title)
                        .font(.title2)
                        .bold()
                    LabeledContent("用户名", value: detail.username ?? "—")
                        .textSelection(.enabled)
                    LabeledContent("URL") {
                        Text(detail.url ?? "—")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    if let notes = detail.notes, !notes.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("备注")
                                .foregroundStyle(.secondary)
                            Text(notes)
                                .textSelection(.enabled)
                        }
                    }
                    if !detail.tags.isEmpty {
                        LabeledContent("标签", value: detail.tags.joined(separator: ", "))
                    }

                    Divider()
                    HStack {
                        Text("字段")
                            .font(.headline)
                        Spacer()
                        Button("+ 新增字段") {
                            setFieldRequest = PassVaultSetFieldRequest(existingName: nil)
                        }
                        .disabled(viewModel.busy)
                    }
                    ForEach(detail.fields) { field in
                        HStack(spacing: 8) {
                            Text(field.name)
                            if field.sensitive {
                                Text("敏感")
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(nsColor: .selectedContentBackgroundColor),
                                                in: RoundedRectangle(cornerRadius: 4))
                            }
                            Spacer()
                            Button("设值") {
                                setFieldRequest = PassVaultSetFieldRequest(existingName: field.name)
                            }
                            .disabled(viewModel.busy)
                            Button("复制") {
                                Task { await viewModel.copyField(name: field.name) }
                            }
                            .disabled(viewModel.busy)
                        }
                    }
                    if detail.fields.isEmpty {
                        Text("尚未设置字段")
                            .foregroundStyle(.secondary)
                    }

                    Divider()
                    HStack(spacing: 8) {
                        Button("新增条目") { showingAddItem = true }
                            .disabled(viewModel.busy)
                        Button("编辑元数据") { showingEditItem = true }
                            .disabled(viewModel.busy)
                        Spacer()
                        Button("删除条目", role: .destructive) { showingDeleteConfirm = true }
                            .disabled(viewModel.busy)
                        Button("锁定") {
                            Task { await viewModel.lock() }
                        }
                        .disabled(viewModel.busy)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(spacing: 8) {
                Text("请选择条目")
                    .foregroundStyle(.secondary)
                Button("新增条目") { showingAddItem = true }
                    .disabled(viewModel.busy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 审计页签

    private var auditTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("审计日志")
                    .font(.headline)
                Spacer()
                Button("刷新") {
                    Task { await viewModel.loadAudit() }
                }
                .disabled(viewModel.busy)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            List {
                ForEach(Array(viewModel.auditRows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(row.action).bold()
                                Text(row.subject)
                            }
                            if !row.detail.isEmpty {
                                Text(row.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(row.actor)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(formatTimestamp(row.ts))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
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

    private var pendingTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("通过 SSH 会话发起的口令请求，需要在此输入确认口令批准（口令仅在本机与守护进程之间传递）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
            HStack(spacing: 8) {
                SecureField("确认口令", text: $pendingPassphrase)
                    .frame(maxWidth: 320)
                Button("刷新") {
                    Task { await viewModel.loadPending() }
                }
                .disabled(viewModel.busy)
                Spacer()
            }
            .padding(.horizontal, 12)
            if viewModel.pendingList.isEmpty {
                Text("没有待确认的请求")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            } else {
                List(viewModel.pendingList) { request in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(request.caller).bold()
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
                        .disabled(viewModel.busy || pendingPassphrase.isEmpty)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .onAppear {
            Task { await viewModel.loadPending() }
        }
    }

    // MARK: - 同步页签

    private var syncTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("同步")
                    .font(.headline)
                Spacer()
                Button("刷新") {
                    Task { await viewModel.loadSync() }
                }
                .disabled(viewModel.busy)
            }
            if viewModel.syncEnabled {
                syncEnabledView
            } else {
                syncEnableForm
            }
            // TODO: 中继轮换（sync_relay_update）暂不在 UI 提供，后续迭代补表单。
            Spacer(minLength: 0)
        }
        .padding(12)
        .onAppear {
            Task { await viewModel.loadSync() }
        }
    }

    private var syncEnableForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("尚未启用同步。启用后本机将成为网格成员，口令的解密密钥可分发给已配对设备。")
                .foregroundStyle(.secondary)
            PassVaultFormRow("设备名称") {
                TextField("本机名称", text: $syncDeviceName)
            }
            PassVaultFormRow("中继类型") {
                Picker("", selection: $relayKind) {
                    ForEach(RelayKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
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
            Button("启用同步") {
                Task {
                    await viewModel.enableSync(deviceName: syncDeviceName, relay: makeRelayJSON())
                }
            }
            .disabled(viewModel.busy || !syncEnableFormValid)
            Text("启用同步需要通过 Touch ID 确认（守护进程侧审批）。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var syncEnableFormValid: Bool {
        guard !syncDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch relayKind {
        case .fs:
            return !fsPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .s3:
            return ![s3Endpoint, s3Region, s3Bucket, s3AccessKey, s3SecretKey]
                .allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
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
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("保险库 ID", value: syncStatusText("vault_id"))
                    .textSelection(.enabled)
                LabeledContent("设备名称", value: syncStatusText("device_name"))
                LabeledContent("中继类型", value: syncStatusText("relay_kind"))
                LabeledContent("轮询间隔（秒）", value: syncStatusText("poll_secs"))
                LabeledContent("元数据版本", value: syncStatusText("meta_version"))
                LabeledContent("待推送操作", value: syncStatusText("queued_ops"))

                Divider()
                Text("设备列表")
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
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(nsColor: .selectedContentBackgroundColor),
                                                in: RoundedRectangle(cornerRadius: 4))
                            }
                            Spacer()
                            Text(peer.fingerprint)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Divider()
                Text("待授权设备")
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
                            .disabled(viewModel.busy)
                        }
                    }
                }

                Divider()
                HStack(spacing: 8) {
                    Button("立即同步") {
                        Task { await viewModel.syncNow() }
                    }
                    .disabled(viewModel.busy)
                    Spacer()
                    Button("停用同步", role: .destructive) {
                        showingDisableSyncConfirm = true
                    }
                    .disabled(viewModel.busy)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 设置页签

    private var pwbPathText: String {
        Bundle.main.path(forResource: "pwb", ofType: "") ?? "未找到（资源缺失）"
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

    private var settingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("保险库路径") {
                    Text(viewModel.vaultPathText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledContent("Socket 路径") {
                    Text(viewModel.socketPathText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledContent("pwb 助手路径") {
                    Text(pwbPathText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }

                Divider()
                HStack {
                    Text("MCP 配置")
                        .font(.headline)
                    Spacer()
                    Button("复制配置") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(mcpConfigText, forType: .string)
                    }
                }
                TextEditor(text: .constant(mcpConfigText))
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 170)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
                Text("将以上 JSON 粘贴到 MCP 客户端配置：command 指向插件包内 pwb 助手，args 固定为 --vault/--socket 与子命令 mcp。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 新增条目 Sheet

private struct PassVaultAddItemSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: PassVaultViewModel

    @State private var title = ""
    @State private var username = ""
    @State private var url = ""
    @State private var notes = ""
    @State private var tagsText = ""
    @State private var fields: [FieldDraft] = [FieldDraft(name: "password", value: "")]

    private struct FieldDraft: Identifiable {
        let id = UUID()
        var name: String
        var value: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("新增条目")
                .font(.headline)
            PassVaultFormRow("标题 *") {
                TextField("标题", text: $title)
            }
            PassVaultFormRow("用户名") {
                TextField("用户名", text: $username)
            }
            PassVaultFormRow("URL") {
                TextField("https://", text: $url)
            }
            PassVaultFormRow("备注") {
                TextEditor(text: $notes)
                    .frame(height: 64)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
            }
            PassVaultFormRow("标签") {
                TextField("逗号分隔，如 工作, 登录", text: $tagsText)
            }

            Text("字段")
                .font(.headline)
            ForEach($fields) { $field in
                HStack(spacing: 8) {
                    TextField("字段名", text: $field.name)
                        .frame(maxWidth: 150)
                    SecureField("字段值", text: $field.value)
                    Button(role: .destructive) {
                        fields.removeAll { $0.id == field.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.link)
                    .help("删除该行")
                }
            }
            Button("+ 添加字段") {
                fields.append(FieldDraft(name: "", value: ""))
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    let draftFields = fields.map { (name: $0.name, value: $0.value) }
                    Task {
                        await viewModel.addItem(
                            title: title, username: username, url: url,
                            notes: notes, tagsText: tagsText, fields: draftFields)
                    }
                    dismiss()
                }
                .disabled(viewModel.busy
                    || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 480)
    }
}

// MARK: - 编辑元数据 Sheet

private struct PassVaultEditItemSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: PassVaultViewModel

    @State private var title: String
    @State private var url: String
    @State private var username: String
    @State private var notes: String
    @State private var tagsText: String

    init(viewModel: PassVaultViewModel, detail: ItemDetailDTO) {
        self.viewModel = viewModel
        _title = State(initialValue: detail.title)
        _url = State(initialValue: detail.url ?? "")
        _username = State(initialValue: detail.username ?? "")
        _notes = State(initialValue: detail.notes ?? "")
        _tagsText = State(initialValue: detail.tags.joined(separator: ", "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("编辑元数据")
                .font(.headline)
            PassVaultFormRow("标题 *") {
                TextField("标题", text: $title)
            }
            PassVaultFormRow("URL") {
                TextField("https://", text: $url)
            }
            PassVaultFormRow("用户名") {
                TextField("用户名", text: $username)
            }
            PassVaultFormRow("备注") {
                TextEditor(text: $notes)
                    .frame(height: 64)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
            }
            PassVaultFormRow("标签") {
                TextField("逗号分隔，如 工作, 登录", text: $tagsText)
            }
            Text("URL、用户名或备注留空保存后将清空该字段。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    Task {
                        await viewModel.updateItem(
                            title: title, url: url, username: username,
                            notes: notes, tagsText: tagsText)
                    }
                    dismiss()
                }
                .disabled(viewModel.busy
                    || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}

// MARK: - 设值 Sheet（已有字段名只读；新字段名可填）

private struct PassVaultSetFieldSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: PassVaultViewModel
    let request: PassVaultSetFieldRequest

    @State private var name: String
    @State private var value = ""

    init(viewModel: PassVaultViewModel, request: PassVaultSetFieldRequest) {
        self.viewModel = viewModel
        self.request = request
        _name = State(initialValue: request.existingName ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.existingName == nil ? "新增字段" : "设置字段值")
                .font(.headline)
            PassVaultFormRow("字段名") {
                TextField("字段名", text: $name)
                    .disabled(request.existingName != nil)
            }
            PassVaultFormRow("字段值") {
                SecureField("新值", text: $value)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    Task { await viewModel.setField(name: name, value: value) }
                    dismiss()
                }
                .disabled(viewModel.busy
                    || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}
