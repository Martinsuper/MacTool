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
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity, alignment: .center)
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

    // MARK: - 同步页签

    /// 同步页提示条：网络类错误降级为橙色非打断提示（本地保险库使用不受
    /// 任何影响），鉴权/协议类才用红色；原始错误收进可展开的详情；
    /// 恢复后（error_friendly 清空）自动消失，也可手动收起。
    @ViewBuilder
    private var syncNoticeBar: some View {
        if !syncNoticeDismissed, let notice = viewModel.syncFriendlyNotice {
            let kind = viewModel.syncErrorKind ?? "other"
            let tint: Color = kind == "network" ? .orange : .red
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: kind == "network" ? "wifi.slash" : "exclamationmark.triangle.fill")
                        .foregroundStyle(tint)
                    Text(notice)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !viewModel.syncEnabled {
                    Text("守护进程启动同步失败：请确认插件为最新版，重启 MacTool 后再点「立即同步」重试。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let detail = viewModel.syncErrorDetail {
                    if syncNoticeExpanded {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("收起详情") { syncNoticeExpanded = false }
                            .controlSize(.small)
                    } else {
                        HStack(spacing: 12) {
                            Button("详情") { syncNoticeExpanded = true }
                                .controlSize(.small)
                            Button("知道了，隐藏") { syncNoticeDismissed = true }
                                .controlSize(.small)
                        }
                    }
                }
            }
            .padding(10)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(tint.opacity(0.35), lineWidth: 0.5))
            .onChange(of: viewModel.syncFriendlyNotice) { _, _ in
                syncNoticeDismissed = false
                syncNoticeExpanded = false
            }
        }
    }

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
                syncNoticeBar
                if viewModel.syncEnabled {
                    syncEnabledView
                } else {
                    syncEnableForm
                }
            }
            .padding(16)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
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
                    Text("主中继（必选）")
                        .font(.subheadline.weight(.semibold))
                    relayFields
                    Toggle("同时写入第二个中继（双写备份）", isOn: $addSecondaryRelay)
                    if addSecondaryRelay {
                        Text("第二中继（可选）")
                            .font(.subheadline.weight(.semibold))
                        secondaryRelayFields
                    }
                    PassVaultFormRow("轮询间隔（秒）") {
                        TextField("300", text: $syncPollSecs)
                            .frame(maxWidth: 120)
                        Text("最小 5 秒；写入/解锁会立即唤醒同步，不必等轮询。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
            }

            HStack(spacing: 8) {
                Button("启用同步") {
                    Task {
                        await viewModel.enableSyncMulti(
                            deviceName: syncDeviceName,
                            relays: addSecondaryRelay
                                ? [makeRelayJSON(), makeSecondaryRelayJSON()]
                                : [makeRelayJSON()],
                            pollSecs: Int64(syncPollSecs.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 300)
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

    /// 中继配置字段（启用同步与轮换中继共用同一表单状态；主中继）。
    private var relayFields: some View {
        relayFieldsView(
            kind: $relayKind, fsPath: $fsPath,
            s3Endpoint: $s3Endpoint, s3Region: $s3Region, s3Bucket: $s3Bucket,
            s3Prefix: $s3Prefix, s3AccessKey: $s3AccessKey, s3SecretKey: $s3SecretKey,
            virtualHostStyle: $s3VirtualHostStyle)
    }

    // 参数化的中继配置字段（主中继与双写第二中继共用同一套表单）。
    // swiftlint:disable:next function_parameter_count
    private func relayFieldsView(
        kind: Binding<RelayKind>,
        fsPath: Binding<String>,
        s3Endpoint: Binding<String>,
        s3Region: Binding<String>,
        s3Bucket: Binding<String>,
        s3Prefix: Binding<String>,
        s3AccessKey: Binding<String>,
        s3SecretKey: Binding<String>,
        virtualHostStyle: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            PassVaultFormRow("中继类型") {
                Picker("", selection: kind) {
                    ForEach(RelayKind.allCases) { k in
                        Text(k.title).tag(k)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
            }
            if kind.wrappedValue == .fs {
                PassVaultFormRow("文件夹路径") {
                    TextField("/path/to/relay", text: fsPath)
                }
            } else {
                PassVaultFormRow("Endpoint") {
                    TextField("https://s3.example.com", text: s3Endpoint)
                }
                PassVaultFormRow("Region") {
                    TextField("region", text: s3Region)
                }
                PassVaultFormRow("Bucket") {
                    TextField("bucket", text: s3Bucket)
                }
                PassVaultFormRow("Prefix") {
                    TextField("prefix（可空）", text: s3Prefix)
                }
                PassVaultFormRow("Access Key") {
                    TextField("access key", text: s3AccessKey)
                }
                PassVaultFormRow("Secret Key") {
                    SecureField("secret key", text: s3SecretKey)
                }
                PassVaultFormRow("虚拟主机") {
                    Toggle("", isOn: virtualHostStyle)
                        .labelsHidden()
                        .toggleStyle(.switch)
                    Text("阿里云 OSS 等三级域名寻址端点必需")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 第二中继的配置字段（双写启用表单与已启用后的中继管理共用）。
    private var secondaryRelayFields: some View {
        relayFieldsView(
            kind: $secRelayKind, fsPath: $secFsPath,
            s3Endpoint: $secS3Endpoint, s3Region: $secS3Region, s3Bucket: $secS3Bucket,
            s3Prefix: $secS3Prefix, s3AccessKey: $secS3AccessKey, s3SecretKey: $secS3SecretKey,
            virtualHostStyle: $secVirtualHostStyle)
    }

    private func relayFieldsValid(
        kind: RelayKind, fsPathValue: String, endpoint: String, region: String,
        bucket: String, accessKey: String, secretKey: String
    ) -> Bool {
        switch kind {
        case .fs:
            return !fsPathValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .s3:
            return ![endpoint, region, bucket, accessKey, secretKey]
                .allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    private var relayFormValid: Bool {
        relayFieldsValid(
            kind: relayKind, fsPathValue: fsPath, endpoint: s3Endpoint,
            region: s3Region, bucket: s3Bucket, accessKey: s3AccessKey,
            secretKey: s3SecretKey)
    }

    private var secRelayFormValid: Bool {
        relayFieldsValid(
            kind: secRelayKind, fsPathValue: secFsPath, endpoint: secS3Endpoint,
            region: secS3Region, bucket: secS3Bucket, accessKey: secS3AccessKey,
            secretKey: secS3SecretKey)
    }

    private var syncEnableFormValid: Bool {
        !syncDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && relayFormValid
            && (!addSecondaryRelay || secRelayFormValid)
    }

    // swiftlint:disable:next function_parameter_count
    private func makeRelayJSON(
        kind: RelayKind, fsPathValue: String, endpoint: String, region: String,
        bucket: String, prefix: String, accessKey: String, secretKey: String,
        virtualHostStyle: Bool
    ) -> JSONValue {
        switch kind {
        case .fs:
            return .object([
                "kind": .string("fs"),
                "path": .string(fsPathValue.trimmingCharacters(in: .whitespacesAndNewlines))
            ])
        case .s3:
            return .object([
                "kind": .string("s3"),
                "endpoint": .string(endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
                "region": .string(region.trimmingCharacters(in: .whitespacesAndNewlines)),
                "bucket": .string(bucket.trimmingCharacters(in: .whitespacesAndNewlines)),
                "prefix": .string(prefix.trimmingCharacters(in: .whitespacesAndNewlines)),
                "access_key": .string(accessKey.trimmingCharacters(in: .whitespacesAndNewlines)),
                "secret_key": .string(secretKey),
                "virtual_host_style": .bool(virtualHostStyle)
            ])
        }
    }

    /// 主中继 JSON（启用同步与更换中继共用）。
    private func makeRelayJSON() -> JSONValue {
        makeRelayJSON(
            kind: relayKind, fsPathValue: fsPath, endpoint: s3Endpoint,
            region: s3Region, bucket: s3Bucket, prefix: s3Prefix,
            accessKey: s3AccessKey, secretKey: s3SecretKey,
            virtualHostStyle: s3VirtualHostStyle)
    }

    /// 第二中继 JSON（双写，ADR-0010）。
    private func makeSecondaryRelayJSON() -> JSONValue {
        makeRelayJSON(
            kind: secRelayKind, fsPathValue: secFsPath, endpoint: secS3Endpoint,
            region: secS3Region, bucket: secS3Bucket, prefix: secS3Prefix,
            accessKey: secS3AccessKey, secretKey: secS3SecretKey,
            virtualHostStyle: secVirtualHostStyle)
    }

    /// 打开中继编辑器（新增或编辑指定下标）：预填非秘密定位字段，
    /// 凭据不保留——替换中继时需重新填写 AK/SK（状态里不下发凭据）。
    private func openRelayEditor(_ mode: RelayEditorMode) {
        switch mode {
        case .add:
            secRelayKind = .s3
            secFsPath = ""
            secS3Endpoint = ""
            secS3Region = ""
            secS3Bucket = ""
            secS3Prefix = "passvault"
            secS3AccessKey = ""
            secS3SecretKey = ""
            secVirtualHostStyle = false
        case .edit(let i):
            guard let r = viewModel.syncRelays.first(where: { $0.index == i }) else { return }
            secRelayKind = r.kind == "fs" ? .fs : .s3
            secFsPath = r.path ?? ""
            secS3Endpoint = r.endpoint ?? ""
            secS3Region = r.region ?? ""
            secS3Bucket = r.bucket ?? ""
            secS3Prefix = r.prefix ?? ""
            secS3AccessKey = ""
            secS3SecretKey = ""
            secVirtualHostStyle = r.virtualHostStyle ?? false
        }
        relayEditorMode = mode
    }

    private func saveRelayEditor() async {
        guard let mode = relayEditorMode else { return }
        switch mode {
        case .add:
            await viewModel.relayAction(
                .object(["kind": .string("add"), "relay": makeSecondaryRelayJSON()]),
                successText: "中继已添加并完成回填")
        case .edit(let i):
            await viewModel.relayAction(
                .object([
                    "kind": .string("replace"),
                    "index": .number(.int(Int64(i))),
                    "relay": makeSecondaryRelayJSON()
                ]),
                successText: "中继已替换")
        }
        relayEditorMode = nil
    }

    /// 中继列表行（统一中继卡片内）：主/副、定位信息、滞后量与编辑/移除入口。
    @ViewBuilder
    private var relayListRows: some View {
        if viewModel.syncRelays.isEmpty {
            Text("中继类型：\(syncStatusText("relay_kind"))")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(viewModel.syncRelays) { relay in
                HStack(spacing: 8) {
                    Image(systemName: relay.kind == "fs" ? "folder" : "externaldrive")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(relay.index == 0 ? "主中继" : "副中继")
                            .font(.callout)
                        if !relay.subtitle.isEmpty {
                            Text(relay.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer()
                    if viewModel.relayLagObjects.indices.contains(relay.index),
                       viewModel.relayLagObjects[relay.index] > 0 {
                        Text("滞后 \(viewModel.relayLagObjects[relay.index]) 对象")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text(relay.kind)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button("编辑") { openRelayEditor(.edit(relay.index)) }
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                    if relay.index > 0 {
                        Button("移除", role: .destructive) { removeRelayIndex = relay.index }
                            .controlSize(.small)
                            .disabled(viewModel.busy)
                    }
                }
            }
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
                    LabeledContent(
                        "中继数量",
                        value: viewModel.syncRelays.isEmpty ? "1" : "\(viewModel.syncRelays.count)")
                    if viewModel.relayLagObjects.contains(where: { $0 > 0 }) {
                        LabeledContent(
                            "滞后对象",
                            value: viewModel.relayLagObjects.enumerated()
                                .filter { $0.element > 0 }
                                .map { "中继\($0.offset)：\($0.element)" }
                                .joined(separator: "，"))
                    }
                    LabeledContent("轮询间隔（秒）", value: syncStatusText("poll_secs"))
                    LabeledContent("元数据版本", value: syncStatusText("meta_version"))
                    LabeledContent("待推送操作", value: syncStatusText("queued_ops"))
                }
                .padding(14)
            }

            PassVaultCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("中继", systemImage: "server.rack")
                            .font(.headline)
                        Spacer()
                        if viewModel.syncRelays.count < 2 {
                            Button("添加中继") { openRelayEditor(.add) }
                                .controlSize(.small)
                                .disabled(viewModel.busy)
                        }
                    }
                    Text("所有同步对象写入全部中继、读取自动合并；某台中继故障时同步降级继续，恢复后自动对账追齐。编辑、添加或移除均需 Touch ID 确认；其他设备仍需各自更新一次中继配置，此前新旧中继上的更新互不可见。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    relayListRows
                    if let mode = relayEditorMode {
                        Divider()
                        Text(mode.title)
                            .font(.subheadline.weight(.semibold))
                        if case .edit = mode {
                            Text("定位信息已预填；凭据不保留，替换时请重新填写 Access Key 与 Secret Key。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        secondaryRelayFields
                        HStack(spacing: 8) {
                            Button("保存") {
                                Task { await saveRelayEditor() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(viewModel.busy || !secRelayFormValid)
                            Button("取消") { relayEditorMode = nil }
                                .controlSize(.small)
                                .disabled(viewModel.busy)
                            Text("保存需要通过 Touch ID 确认（守护进程侧审批）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(14)
            }

            PassVaultCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label("新设备接入", systemImage: "person.badge.plus")
                        .font(.headline)
                    Text("生成配对码发给新设备：在新设备上粘贴即可直接加入（码内含保险库密钥，等同密码；生成需要通过 Touch ID 确认）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let code = viewModel.generatedPairingCode {
                        Text(code)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color(nsColor: .controlBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 8))
                        HStack(spacing: 8) {
                            Button("复制配对码") {
                                let pasteboard = NSPasteboard.general
                                pasteboard.clearContents()
                                pasteboard.setString(code, forType: .string)
                            }
                            .controlSize(.small)
                            Button("隐藏") { viewModel.clearPairingCode() }
                                .controlSize(.small)
                        }
                    } else {
                        Button("生成配对码") {
                            Task { await viewModel.generatePairingCode() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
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
                                if !peer.isSelf {
                                    Button("撤销", role: .destructive) {
                                        revokeTarget = peer
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.busy)
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }

            // 「待授权设备」卡已随旧式授权加入流程一并删除（ADR-0010 后续清理）。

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

    /// MCP command 路径：优先宿主维护的稳定包目录
    /// `packages/<ID>/current/.../Resources/pwb`（`current` 软链由宿主在
    /// 启动扫描/激活前对齐到活动版本，升级插件不需改配置）；
    /// 环境变量缺失（旧宿主）时回退包内直连路径。
    private var mcpPwbCommandPath: String {
        if let pkg = PassVaultPaths.stablePackageDirectoryFromEnvironment {
            let candidate = pkg + "/MacToolPassVaultPlugin.app/Contents/Resources/pwb"
            if FileManager.default.fileExists(atPath: candidate) {
                return candidate
            }
        }
        return Bundle.main.path(forResource: "pwb", ofType: "") ?? "pwb"
    }

    private var mcpConfigText: String {
        let config: JSONValue = .object([
            "mcpServers": .object([
                "passvault": .object([
                    "command": .string(mcpPwbCommandPath),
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
                    VStack(alignment: .leading, spacing: 6) {
                        Label("唤出快捷键", systemImage: "keyboard")
                            .font(.headline)
                        Text(viewModel.windowHotkeyLabelText.isEmpty
                            ? "未设置"
                            : viewModel.windowHotkeyLabelText)
                            .font(.system(size: 13, weight: .semibold))
                        Text("在任意界面按下可唤出/隐藏密码库窗口（默认 ⌥⌘P）；在 MacTool 插件管理页录制修改或清除。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                }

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
                        Text("将以上 JSON 粘贴到 MCP 客户端配置：command 指向宿主维护的稳定路径 packages/<插件ID>/current/.../Resources/pwb（current 软链始终指向当前活动版本，升级插件后无需改配置），args 固定为 --vault/--socket 与子命令 mcp；resolve 的批准方式可用参数 approval=popup（默认，应用内弹窗）或 headless（终端 pwb approve）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                }
            }
            .padding(16)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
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
