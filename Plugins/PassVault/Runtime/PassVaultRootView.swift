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

/// 条目头像：标题首字 + 系统色圆底。
private struct PassVaultAvatar: View {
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

/// 主窗口根视图：头部（状态 + 分段页签）+ 各页内容 + 悬浮消息条。
struct PassVaultRootView: View {
    @ObservedObject var viewModel: PassVaultViewModel

    // 弹窗状态
    @State var showingAddItem = false
    @State var showingEditItem = false
    @State var setFieldRequest: PassVaultSetFieldRequest?
    @State var showingDeleteConfirm = false
    @State var showingDisableSyncConfirm = false
    @State var authorizeTarget: PendingJoinDTO?

    // 引导表单（建库/入网格）
    @State var joinCode = ""
    @State var joinDeviceName = Host.current().localizedName ?? "本机"

    // 待确认页口令（行内批准共用）
    @State var pendingPassphrase = ""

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

    enum RelayKind: String, CaseIterable, Identifiable {
        case fs
        case s3
        var id: String { rawValue }
        var title: String { self == .fs ? "文件夹" : "S3 对象存储" }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if viewModel.needsSetup {
                setupGuideView
            } else {
                tabContent
            }
        }
        .frame(minWidth: 820, minHeight: 540)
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
            presenting: authorizeTarget) { join in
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

    // MARK: - 头部与消息条

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    ForEach(PassVaultTab.allCases) { tab in
                        Button(tab.title) {
                            viewModel.selectedTab = tab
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

                HStack(spacing: 5) {
                    Image(systemName: viewModel.locked ? "lock.fill" : "lock.open.fill")
                        .font(.caption)
                    Text(viewModel.needsSetup ? "尚未创建保险库" : (viewModel.locked ? "已锁定" : "已解锁"))
                        .font(.caption)
                }
                .foregroundStyle(viewModel.locked ? Color.primary : Color.secondary)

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
            }

            if viewModel.selectedTab == .vault && !viewModel.needsSetup {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索标题、用户名、标签", text: $viewModel.query)
                        .textFieldStyle(.plain)
                        .onSubmit {
                            Task { await viewModel.search(query: viewModel.query) }
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color(nsColor: .textBackgroundColor), in: Capsule())
                .overlay(Capsule().stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, viewModel.selectedTab == .vault && !viewModel.needsSetup ? 12 : 10)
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
            HStack(alignment: .top, spacing: 16) {
                entryGrid
                detailPanel
                    .frame(width: 302)
            }
            .padding(16)
        }
    }

    private var entryGrid: some View {
        Group {
            if viewModel.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("暂无条目")
                        .foregroundStyle(.secondary)
                    Button("新增条目") { showingAddItem = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.busy)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10)
                    ], spacing: 10) {
                        ForEach(viewModel.items) { item in
                            entryCard(item)
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func entryCard(_ item: ItemMetaDTO) -> some View {
        let selected = viewModel.selectedID == item.id
        return Button {
            viewModel.selectedID = item.id
            Task { await viewModel.select(id: item.id) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                PassVaultAvatar(title: item.title, size: 34)
                Text(item.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.username ?? item.url ?? "—")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    ForEach(item.tags.prefix(2), id: \.self) { tag in
                        Text(tag)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                    }
                    Spacer()
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(selected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.6),
                            lineWidth: selected ? 2 : 0.5))
            .shadow(color: selected ? Color.accentColor.opacity(0.15) : .clear, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(viewModel.busy)
    }

    @ViewBuilder
    private var detailPanel: some View {
        if let detail = viewModel.detail {
            VStack(alignment: .leading, spacing: 12) {
                PassVaultAvatar(title: detail.title, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(detail.title)
                        .font(.system(size: 16, weight: .semibold))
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
                if let notes = detail.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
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

                Divider()

                HStack {
                    Text("字段")
                        .font(.headline)
                    Spacer()
                    Button("+ 新增字段") {
                        setFieldRequest = PassVaultSetFieldRequest(existingName: nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.busy)
                }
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
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .background(Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 9))
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    Button("新增条目") { showingAddItem = true }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                    Button("编辑元数据") { showingEditItem = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                }
                HStack(spacing: 8) {
                    Button("删除条目", role: .destructive) { showingDeleteConfirm = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.busy)
                    Spacer()
                    Button("锁定") {
                        Task { await viewModel.lock() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.busy)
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
                    .buttonStyle(.bordered)
                Button("保存") {
                    Task {
                        await viewModel.updateItem(
                            title: title, url: url, username: username,
                            notes: notes, tagsText: tagsText)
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
