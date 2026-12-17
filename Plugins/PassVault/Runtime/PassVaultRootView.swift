import AppKit
import Foundation
import PluginSDK
import SwiftUI

/// 表单行：左标签固定宽，右控件填满。
struct PassVaultFormRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: () -> Content

    init(_ label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .frame(width: 86, alignment: .leading)
                .foregroundStyle(.secondary)
            content()
        }
    }
}

/// 条目头像色板（系统色，按标题哈希取色，避免自定义色值偏离系统外观）。
private let pvAvatarColors: [Color] = [.blue, .purple, .pink, .orange, .teal, .green, .indigo, .brown]

private func pvAvatarColor(_ title: String) -> Color {
    let seed = title.unicodeScalars.map(\.value).reduce(0, +)
    return pvAvatarColors[Int(seed) % pvAvatarColors.count]
}

/// 条目头像：标题首字 + 系统色圆底。internal 供同类型扩展（列表行）复用。
struct PassVaultAvatar: View {
    let title: String
    var size: CGFloat = 30

    var body: some View {
        Text(String(title.prefix(1)).uppercased())
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(pvAvatarColor(title), in: Circle())
    }
}

/// 分组卡片容器：系统分组背景 + 细边框，macOS 设置页同款观感。
struct PassVaultCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
    }
}

/// JSON 美化输出（MCP 配置只读文本框用）。
func pvPrettyJSON(_ value: JSONValue, indent: Int = 0) -> String {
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
struct PassVaultSetFieldRequest: Identifiable {
    let id = UUID()
    let existingName: String?
}

// 主窗口根视图：头部（顶部标签 + 状态）+ 待确认横幅 + 各页内容 + 悬浮消息条。
// swiftlint:disable:next type_body_length
struct PassVaultRootView: View {
    @ObservedObject var viewModel: PassVaultViewModel

    // 弹窗状态
    @State var showingAddItem = false
    @State var showingEditItem = false
    @State var setFieldRequest: PassVaultSetFieldRequest?
    @State var showingDeleteConfirm = false
    /// 待确认删除的字段名（nil = 无确认弹窗）。
    @State var removeFieldName: String?
    @State var showingDisableSyncConfirm = false
    @State var revokeTarget: PeerDTO?
    /// 待确认移除的中继下标（双写，ADR-0010；仅副中继可移除）。
    @State var removeRelayIndex: Int?

    // 引导表单（建库/入网格）
    @State var joinCode = ""
    @State var joinDeviceName = Host.current().localizedName ?? "本机"

    // 待确认横幅：展开态共用确认口令；剩余秒数本地每秒递减，轮询到服务端值时校正
    @State var pendingPassphrase = ""
    @State var pendingBannerExpanded = false
    @State var pendingBannerRemaining: Int = 0
    @State var bannerHasStoredPassphrase = false
    @State var bannerRememberPassphrase = true

    // 同步启用表单
    @State var syncDeviceName = Host.current().localizedName ?? "本机"
    @State var relayKind: RelayKind = .fs
    @State var fsPath = ""
    @State var s3Endpoint = ""
    @State var s3Region = ""
    @State var s3Bucket = ""
    @State var s3Prefix = ""
    @State var s3AccessKey = ""
    @State var s3SecretKey = ""
    @State var s3VirtualHostStyle = false
    // 双写第二中继（启用表单的可选第二中继 + 已启用后的管理动作共用）
    @State var addSecondaryRelay = false
    @State var secRelayKind: RelayKind = .s3
    @State var secFsPath = ""
    @State var secS3Endpoint = ""
    @State var secS3Region = ""
    @State var secS3Bucket = ""
    @State var secS3Prefix = ""
    @State var secS3AccessKey = ""
    @State var secS3SecretKey = ""
    @State var secVirtualHostStyle = false
    /// 同步页提示条是否已收起 / 详情是否展开（新错误出现时由 onChange 重置）。
    @State var syncNoticeDismissed = false
    @State var syncNoticeExpanded = false
    /// 中继编辑器模式（双写中继卡片内联展开；nil = 关闭）。
    @State var relayEditorMode: RelayEditorMode?
    @State var syncPollSecs = "300"

    enum RelayKind: String, CaseIterable, Identifiable {
        case fs
        case s3
        var id: String { rawValue }
        var title: String { self == .fs ? "文件夹" : "S3 对象存储" }
    }

    /// 双写（ADR-0010）中继编辑器模式：新增一个中继，或替换指定下标的中继。
    enum RelayEditorMode: Equatable {
        case add
        case edit(Int)

        var title: String {
            switch self {
            case .add: return "添加中继"
            case .edit(let i): return "编辑中继 \(i)\(i == 0 ? "（主）" : "")"
            }
        }
    }

    /// 条目详情卡内分段页：备注（Markdown 渲染）/ 字段。切换条目时由 onChange 重置为备注。
    enum DetailTab: String, CaseIterable, Hashable {
        case notes
        case fields
    }

    @State var detailTab: DetailTab = .notes

    /// 备注就地编辑草稿：nil 表示不在编辑态；notesBase 为进入编辑时的库内原文，
    /// 供“未改动禁用保存”与“其他来源已更新”冲突提示判定（静默刷新只更新 detail，不触碰草稿）。
    @State var notesDraft: String?
    @State var notesBase: String?
    @State var showingNotesEditor = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            popupApprovalBannerView
            pendingBannerView
            Divider()

            if viewModel.needsSetup {
                setupGuideView
            } else {
                tabContent
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        .task {
            // 待确认横幅常驻顶部：窗口出现即拉，此后每 5 秒静默刷新（不 toggle busy）：
            // headless 待确认 + 弹窗审批 + 条目列表（远端同步应用后跟随，保留选中）。
            await viewModel.refreshPendingSilent()
            await viewModel.refreshItemsSilent()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await viewModel.refreshPendingSilent()
                await viewModel.refreshItemsSilent()
            }
        }
        .onChange(of: viewModel.detail?.id) { _, _ in
            detailTab = .notes
            notesDraft = nil
            notesBase = nil
        }
        .overlay(alignment: .bottom) {
            if let message = viewModel.message {
                messagePill(message)
                    .padding(.bottom, 14)
            }
        }
        .sheet(isPresented: $showingAddItem) {
            PassVaultAddItemSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showingEditItem) {
            if let detail = viewModel.detail {
                PassVaultEditItemSheet(viewModel: viewModel, detail: detail)
            }
        }
        .sheet(isPresented: $showingNotesEditor) {
            if notesDraft != nil, let detail = viewModel.detail {
                PassVaultNotesEditorSheet(
                    viewModel: viewModel, title: detail.title,
                    draft: notesDraftBinding(),
                    onSaved: {
                        notesDraft = nil
                        notesBase = nil
                    })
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
        .confirmationDialog(
            "删除字段？",
            isPresented: Binding(
                get: { removeFieldName != nil },
                set: { if !$0 { removeFieldName = nil } }),
            presenting: removeFieldName) { name in
            Button("删除", role: .destructive) {
                removeFieldName = nil
                Task { await viewModel.removeField(name: name) }
            }
            Button("取消", role: .cancel) { removeFieldName = nil }
        } message: { name in
            Text("字段「\(name)」将被永久删除，此操作不可撤销。")
        }
        .alert("停用同步？", isPresented: $showingDisableSyncConfirm) {
            Button("停用", role: .destructive) {
                Task { await viewModel.disableSync() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("停用后本地同步配置将被移除，中继上的数据保留。")
        }
        // 旧式授权加入（authorizeTarget 确认弹窗）已随方式 B 一并删除。
        .confirmationDialog(
            "撤销设备",
            isPresented: Binding(
                get: { revokeTarget != nil },
                set: { if !$0 { revokeTarget = nil } }),
            presenting: revokeTarget) { peer in
            Button("撤销设备", role: .destructive) {
                revokeTarget = nil
                Task { await viewModel.removeDevice(deviceID: peer.deviceID) }
            }
            Button("取消", role: .cancel) { revokeTarget = nil }
        } message: { peer in
            Text("设备「\(peer.name)」将被撤销出同步网格：它不再接收或发送同步更新，对端也将忽略其后续操作；其本地保险库副本不受影响。")
        }
        .confirmationDialog(
            "移除第二个中继？",
            isPresented: Binding(
                get: { removeRelayIndex != nil },
                set: { if !$0 { removeRelayIndex = nil } }),
            presenting: removeRelayIndex) { index in
            Button("移除", role: .destructive) {
                removeRelayIndex = nil
                Task {
                    await viewModel.relayAction(
                        .object(["kind": .string("remove"), "index": .number(.int(Int64(index)))]),
                        successText: "第二中继已移除")
                }
            }
            Button("取消", role: .cancel) { removeRelayIndex = nil }
        } message: { _ in
            Text("只删除本机配置，不删除远端对象；本机将只通过主中继同步，其他设备不受影响。")
        }
    }

    // MARK: - 头部与消息条

    /// 顶部标签栏：四个页面标签 + 同步状态 + 锁定徽标按钮；搜索下沉到保险库列表列。
    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(PassVaultTab.allCases) { tab in
                    Button {
                        viewModel.selectedTab = tab
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 11))
                            Text(tab.title)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: viewModel.selectedTab == tab ? .semibold : .regular))
                    .foregroundStyle(viewModel.selectedTab == tab ? Color.white : Color.secondary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5)
                    .background(viewModel.selectedTab == tab ? Color.primary : Color.clear,
                                in: Capsule())
                    .disabled(viewModel.busy)
                }
            }

            Spacer()

            if viewModel.syncEnabled, !viewModel.needsSetup {
                Text(viewModel.syncPeers.isEmpty
                    ? "同步已启用"
                    : "同步已启用 · \(viewModel.syncPeers.count) 台设备")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }

            if viewModel.busy {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                Task { await viewModel.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(viewModel.busy || viewModel.needsSetup)
            .accessibilityLabel("刷新")
            .help("刷新")

            Button {
                showingAddItem = true
            } label: {
                Label("新增条目", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(viewModel.busy || viewModel.needsSetup || viewModel.locked)
            .accessibilityLabel("新增条目")
            .help("新增条目")

            Button {
                if viewModel.locked {
                    Task { await viewModel.unlock() }
                } else if !viewModel.needsSetup {
                    Task { await viewModel.lock() }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: viewModel.needsSetup || viewModel.locked ? "lock.fill" : "lock.open.fill")
                        .font(.system(size: 11))
                    Text(viewModel.needsSetup ? "尚未创建保险库" : (viewModel.locked ? "已锁定 · 解锁" : "已解锁 · 锁定"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(lockPillForeground)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(lockPillBackground, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.busy || viewModel.needsSetup)
            .accessibilityLabel(viewModel.locked ? "解锁保险库" : "锁定保险库")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var lockPillForeground: Color {
        if viewModel.needsSetup { return .secondary }
        return viewModel.locked ? .orange : .green
    }

    private var lockPillBackground: Color {
        if viewModel.needsSetup { return Color(nsColor: .controlBackgroundColor) }
        return viewModel.locked ? Color.orange.opacity(0.16) : Color.green.opacity(0.14)
    }

    private func messagePill(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: viewModel.messageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(viewModel.messageIsError ? Color.red : Color.green)
            Text(message)
                .font(.callout)
                .foregroundStyle(viewModel.messageIsError ? Color.red : Color.primary)
                .lineLimit(2)
            Button("关闭") { viewModel.message = nil }
                .buttonStyle(.link)
                .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    // MARK: - 页签分发

    @ViewBuilder
    private var tabContent: some View {
        switch viewModel.selectedTab {
        case .vault:
            vaultTab
        case .audit:
            auditTab
        case .sync:
            syncTab
        case .settings:
            settingsTab
        }
    }

    // MARK: - 待设置引导（建库 / 配对码加入）

    private var setupGuideView: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.tint)
                        .frame(width: 58, height: 58)
                        .background(Color.accentColor.opacity(0.14), in: Circle())
                    Text("尚未创建保险库")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("创建新保险库后即可在此管理密码条目；也可以使用配对码加入已有同步网格。")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .padding(.top, 28)

                Button("创建新保险库") {
                    Task { await viewModel.createVault() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.busy)

                HStack(spacing: 12) {
                    Divider()
                    Text("或")
                        .foregroundStyle(.secondary)
                    Divider()
                }
                .frame(maxWidth: 420)

                PassVaultCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("使用配对码加入")
                            .font(.headline)
                        PassVaultFormRow("配对码") {
                            // 配对码长达数百字符且常经剪贴板粘贴：SecureField
                            // 粘贴无反馈且实测无效，改明文等宽便于核对完整性。
                            TextField("粘贴配对码", text: $joinCode)
                                .font(.system(.callout, design: .monospaced))
                                .autocorrectionDisabled()
                        }
                        Text("配对码等同密码（内含保险库密钥）：仅在本机粘贴，不要截图外传；加入成功后输入框会自动清空。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        PassVaultFormRow("设备名称") {
                            TextField("本机名称", text: $joinDeviceName)
                        }
                        HStack {
                            Spacer()
                            Button("加入同步网格") {
                                Task {
                                    if await viewModel.joinMesh(code: joinCode, deviceName: joinDeviceName) {
                                        joinCode = ""
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(viewModel.busy
                                || joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || joinDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if !viewModel.joinProgress.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(viewModel.joinProgress.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(16)
                }
                .frame(width: 460)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        }
    }

    // MARK: - 保险库页签

    @ViewBuilder
    private var vaultTab: some View {
        if viewModel.locked {
            VStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
                    .frame(width: 76, height: 76)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                Text("保险库已锁定")
                    .font(.title3)
                    .fontWeight(.semibold)
                Text("解锁后可查看与管理条目。")
                    .foregroundStyle(.secondary)
                Button("解锁") {
                    Task { await viewModel.unlock() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.busy)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .top, spacing: 0) {
                entryListColumn
                    .frame(width: 300)
                Divider()
                ScrollView {
                    detailPanel
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private var detailPanel: some View {
        if let detail = viewModel.detail {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    PassVaultAvatar(title: detail.title, size: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(detail.title)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(2)
                        let subtitle = [detail.username, detail.url]
                            .compactMap { $0 }
                            .filter { !$0.isEmpty }
                            .joined(separator: " · ")
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Button("编辑元数据") { showingEditItem = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                }
                if !detail.tags.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(detail.tags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                        }
                    }
                }

                HStack(alignment: .bottom, spacing: 24) {
                    detailTabButton(title: "备注", tab: .notes, count: nil)
                    detailTabButton(title: "字段", tab: .fields,
                                    count: detail.fields.isEmpty ? nil : detail.fields.count)
                    Spacer()
                    if detailTab == .fields {
                        Button("+ 新增字段") {
                            setFieldRequest = PassVaultSetFieldRequest(existingName: nil)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                        .padding(.bottom, 6)
                    } else if notesDraft == nil {
                        Button("编辑备注") {
                            beginEditingNotes(detail)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                        .padding(.bottom, 6)
                    }
                }
                .padding(.top, 4)
                .background(alignment: .bottom) {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.6))
                        .frame(height: 1)
                }

                switch detailTab {
                case .notes:
                    if notesDraft != nil {
                        notesInlineEditor
                    } else if let notes = detail.notes,
                              !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        PassVaultMarkdownView(notes)
                    } else {
                        HStack(spacing: 10) {
                            Text("暂无备注")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Button("添加备注") {
                                beginEditingNotes(detail)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(viewModel.busy)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .fields:
                    VStack(alignment: .leading, spacing: 8) {
                        Text("明文不显示，点复制经守护进程写入剪贴板")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if detail.fields.isEmpty {
                            Text("尚未设置字段")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(detail.fields) { field in
                                HStack(spacing: 8) {
                                    Image(systemName: "key.fill")
                                        .foregroundStyle(.secondary)
                                    Text(field.name)
                                        .font(.system(size: 13, weight: .medium))
                                    if field.sensitive {
                                        Text("敏感")
                                            .font(.caption2)
                                            .fontWeight(.semibold)
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.14), in: Capsule())
                                    }
                                    Spacer()
                                    Button("设值") {
                                        setFieldRequest = PassVaultSetFieldRequest(existingName: field.name)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.busy)
                                    Button("复制") {
                                        Task { await viewModel.copyField(name: field.name) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(viewModel.busy)
                                    Button(role: .destructive) {
                                        removeFieldName = field.name
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.busy)
                                    .accessibilityLabel("删除字段 \(field.name)")
                                    .help("删除字段（需二次确认）")
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 9)
                                .background(Color(nsColor: .controlBackgroundColor),
                                            in: RoundedRectangle(cornerRadius: 9))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider()

                // 新增入口已在顶部标签栏右侧（全局），底部只保留危险操作：删除右对齐弱化呈现
                HStack(spacing: 8) {
                    Spacer()
                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("删除条目", systemImage: "trash")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .disabled(viewModel.busy)
                    .accessibilityLabel("删除条目")
                    .help("删除当前条目（需二次确认）")
                }
            }
            .padding(16)
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.06), radius: 10, y: 4)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "tray")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
                Text("请选择条目")
                    .foregroundStyle(.secondary)
                Button("新增条目") { showingAddItem = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.busy)
            }
            .frame(maxWidth: .infinity, minHeight: 260)
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
        }
    }

    /// 详情页签按钮：选中态为字重变化 + 底部 2pt 主色下划线（借页签栏底边，见 detailPanel）。
    private func detailTabButton(title: String, tab: DetailTab, count: Int?) -> some View {
        let selected = detailTab == tab
        return Button {
            detailTab = tab
        } label: {
            VStack(spacing: 7) {
                HStack(spacing: 6) {
                    Text(title)
                    if let count {
                        Text("\(count)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(selected ? 0.09 : 0.06), in: Capsule())
                    }
                }
                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                RoundedRectangle(cornerRadius: 1)
                    .fill(selected ? Color.primary : Color.clear)
                    .frame(height: 2)
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(title)，\($0) 个字段" } ?? title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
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
        VStack(alignment: .leading, spacing: 14) {
            Text("新增条目")
                .font(.title3)
                .fontWeight(.semibold)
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
                VStack(alignment: .leading, spacing: 4) {
                    TextEditor(text: $notes)
                        .frame(height: 120)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
                    Text("支持 Markdown：## 标题、- 列表、`代码`、表格、[链接](url)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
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
            .buttonStyle(.borderless)
            .controlSize(.small)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                Button("保存") {
                    let draftFields = fields.map { (name: $0.name, value: $0.value) }
                    Task {
                        await viewModel.addItem(
                            title: title, username: username, url: url,
                            notes: notes, tagsText: tagsText, fields: draftFields)
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.busy
                    || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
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
    @State private var tagsText: String
    /// 备注不在此弹框编辑（见详情「备注」页签就地编辑）；保存元数据时原样带回，避免清空备注。
    private let preservedNotes: String?

    init(viewModel: PassVaultViewModel, detail: ItemDetailDTO) {
        self.viewModel = viewModel
        _title = State(initialValue: detail.title)
        _url = State(initialValue: detail.url ?? "")
        _username = State(initialValue: detail.username ?? "")
        preservedNotes = detail.notes
        _tagsText = State(initialValue: detail.tags.joined(separator: ", "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑元数据")
                .font(.title3)
                .fontWeight(.semibold)
            PassVaultFormRow("标题 *") {
                TextField("标题", text: $title)
            }
            PassVaultFormRow("URL") {
                TextField("https://", text: $url)
            }
            PassVaultFormRow("用户名") {
                TextField("用户名", text: $username)
            }
            PassVaultFormRow("标签") {
                TextField("逗号分隔，如 工作, 登录", text: $tagsText)
            }
            Text("URL 或用户名留空保存后将清空该字段。备注请在详情的「备注」页签中编辑。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                Button("保存") {
                    Task {
                        await viewModel.updateItem(
                            title: title, url: url, username: username,
                            notes: preservedNotes, tagsText: tagsText)
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.busy
                    || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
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
        VStack(alignment: .leading, spacing: 14) {
            Text(request.existingName == nil ? "新增字段" : "设置字段值")
                .font(.title3)
                .fontWeight(.semibold)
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
                    .buttonStyle(.bordered)
                Button("保存") {
                    Task { await viewModel.setField(name: name, value: value) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.busy
                    || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
