import AppKit
import Foundation
import PluginSDK
import Security
import SwiftUI

/// 确认口令钥匙串存储：首次手输批准成功后记住，后续横幅一键批准；口令失效（批准失败）自动清除。
private enum PassVaultApproveKeychain {
    private static let service = "com.mactool.feature.passvault"
    private static let account = "approve-passphrase"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static var hasStored: Bool {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ passphrase: String) -> Bool {
        delete()
        var query = baseQuery
        query[kSecValueData as String] = Data(passphrase.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// 待确认横幅与保险库条目列表列（自 PassVaultRootView 主体拆分；@State 存储属性保留在主类型）。

extension PassVaultRootView {
    /// 应用内弹窗审批横幅：agent 经 MCP `resolve`（approval=popup）披露口令时，
    /// 守护进程在 Rust 注册表登记请求并阻塞等待；此处点击「批准投放」即应答，
    /// 无需 Touch ID 或输入确认口令。解锁/密钥类操作仍走系统 Touch ID。
    @ViewBuilder
    var popupApprovalBannerView: some View {
        if !viewModel.needsSetup, !viewModel.locked, !viewModel.popupApprovals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(viewModel.popupApprovals) { approval in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "lock.doc.fill")
                            .foregroundStyle(.tint)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Agent 请求披露口令").bold()
                            Text(approval.reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("拒绝") {
                            viewModel.completePopupApproval(approval, approved: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("批准投放") {
                            viewModel.completePopupApproval(approval, approved: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .stroke(Color.accentColor.opacity(0.35), lineWidth: 0.5))
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    /// 待确认横幅：无请求/已锁定/未建库时不显示；点「去批准」在横幅内展开口令输入，批准后随列表变化显示下一条或消失。
    @ViewBuilder
    var pendingBannerView: some View {
        if !viewModel.needsSetup, !viewModel.locked, let request = viewModel.pendingList.first {
            let total = max(Int(request.ageSecs + request.expiresSecs), 1)
            let fraction = Double(min(max(pendingBannerRemaining, 0), total)) / Double(total)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    (
                        Text("SSH 待确认").bold()
                        + Text(" · \(pendingCallerShort(request.caller)) 请求口令，剩余 ")
                        + Text("\(pendingBannerRemaining) 秒").bold()
                        + Text(" · 已尝试 \(request.attempts) 次")
                        + (viewModel.pendingList.count > 1
                            ? Text(" · 共 \(viewModel.pendingList.count) 条待批准") : Text(""))
                    )
                    .font(.callout)
                    .foregroundStyle(.primary)
                    Spacer()
                    if !pendingBannerExpanded {
                        if bannerHasStoredPassphrase {
                            Button(viewModel.pendingList.count > 1 ? "一键批准全部" : "一键批准") {
                                approveAllWithStoredPassphrase()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                            .disabled(viewModel.busy)
                            Button("详情") { pendingBannerExpanded = true }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(viewModel.busy)
                        } else {
                            Button("去批准") { pendingBannerExpanded = true }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                if pendingBannerExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(request.reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if bannerHasStoredPassphrase {
                            HStack(spacing: 8) {
                                Label("已记住确认口令", systemImage: "key.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("更换口令") {
                                    PassVaultApproveKeychain.delete()
                                    bannerHasStoredPassphrase = false
                                }
                                .buttonStyle(.link)
                                .controlSize(.small)
                                .disabled(viewModel.busy)
                                Button("取消") { pendingBannerExpanded = false }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.busy)
                                Button(viewModel.pendingList.count > 1 ? "一键批准全部" : "批准") {
                                    approveAllWithStoredPassphrase()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                                .disabled(viewModel.busy)
                            }
                        } else {
                            HStack(spacing: 8) {
                                SecureField("确认口令", text: $pendingPassphrase)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 210)
                                Button("批准") {
                                    Task {
                                        let approved = await viewModel.approvePending(
                                            id: request.id, passphrase: pendingPassphrase)
                                        if approved {
                                            if bannerRememberPassphrase,
                                               PassVaultApproveKeychain.save(pendingPassphrase) {
                                                bannerHasStoredPassphrase = true
                                            }
                                            pendingPassphrase = ""
                                            pendingBannerExpanded = false
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                                .disabled(viewModel.busy || pendingPassphrase.isEmpty)
                                Button("取消") { pendingBannerExpanded = false }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.busy)
                                if viewModel.pendingList.count > 1 {
                                    Text("批准后横幅消失，将显示下一条")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Toggle("记住确认口令（存钥匙串，下次一键批准）", isOn: $bannerRememberPassphrase)
                                .toggleStyle(.checkbox)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 13)
                    .padding(.bottom, 11)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Color.orange.opacity(0.18)
                        Rectangle()
                            .fill(Color.orange)
                            .frame(width: geo.size.width * fraction)
                    }
                }
                .frame(height: 3)
            }
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(Color.orange.opacity(0.35), lineWidth: 0.5))
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .onAppear {
                bannerHasStoredPassphrase = PassVaultApproveKeychain.hasStored
            }
            .task(id: request.id) {
                pendingBannerRemaining = Int(request.expiresSecs)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { break }
                    if pendingBannerRemaining > 0 { pendingBannerRemaining -= 1 }
                }
            }
            .onChange(of: request.expiresSecs) { _, newValue in
                pendingBannerRemaining = Int(newValue)
            }
        }
    }

    private func pendingCallerShort(_ caller: String) -> String {
        let short = caller.components(separatedBy: CharacterSet(charactersIn: "（(")).first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return short.isEmpty ? caller : short
    }

    /// 一键批准：用钥匙串里记住的确认口令依次批准全部待确认；任一失败则清除已存口令并展开手输。
    func approveAllWithStoredPassphrase() {
        guard let passphrase = PassVaultApproveKeychain.load() else {
            bannerHasStoredPassphrase = false
            pendingBannerExpanded = true
            return
        }
        let ids = viewModel.pendingList.map(\.id)
        Task {
            for id in ids {
                let approved = await viewModel.approvePending(id: id, passphrase: passphrase)
                if !approved {
                    PassVaultApproveKeychain.delete()
                    bannerHasStoredPassphrase = false
                    pendingBannerExpanded = true
                    return
                }
            }
            pendingBannerExpanded = false
        }
    }

    /// 条目列表列：搜索（可按标签关键词筛）+ 行列表 + 计数；标签不再单独展示。
    var entryListColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索标题、用户名或标签", text: $viewModel.query)
                    .textFieldStyle(.plain)
                    .onSubmit {
                        Task { await viewModel.search(query: viewModel.query) }
                    }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))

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
                    LazyVStack(spacing: 4) {
                        ForEach(viewModel.items) { item in
                            entryRow(item)
                        }
                    }
                    .padding(.bottom, 4)
                }
            }

            Text(entryCountHint)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    var entryCountHint: String {
        let query = viewModel.query.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty,
           let tag = viewModel.items.flatMap(\.tags).first(where: {
               $0.caseInsensitiveCompare(query) == .orderedSame
           }) {
            return "按标签「\(tag)」筛选 · 共 \(viewModel.items.count) 个条目"
        }
        return "共 \(viewModel.items.count) 个条目"
    }

    func entryRow(_ item: ItemMetaDTO) -> some View {
        let selected = viewModel.selectedID == item.id
        return Button {
            viewModel.selectedID = item.id
            Task { await viewModel.select(id: item.id) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                PassVaultAvatar(title: item.title, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .lineLimit(1)
                    Text(item.username ?? item.url ?? "—")
                        .font(.caption)
                        .foregroundStyle(selected ? Color.white.opacity(0.88) : Color.secondary)
                        .lineLimit(1)
                    if !item.tags.isEmpty {
                        HStack(spacing: 5) {
                            ForEach(item.tags.prefix(3), id: \.self) { tag in
                                Text(tag)
                                    .font(.caption2)
                                    .foregroundStyle(selected ? Color.white.opacity(0.92) : Color.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        selected ? Color.white.opacity(0.22) : Color(nsColor: .controlBackgroundColor),
                                        in: Capsule())
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor : Color.clear,
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.busy)
    }
}
