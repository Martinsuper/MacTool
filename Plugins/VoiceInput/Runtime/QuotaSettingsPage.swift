import SwiftUI

// MARK: - 设置窗口「AI 额度」独立页（原生分组表单）

struct QuotaSettingsView: View {
    @ObservedObject var monitor: QuotaMonitor
    @State private var draft: QuotaMonitorConfig
    @State private var savedDraft: QuotaMonitorConfig
    /// Cookie 只经钥匙串持久化：输入框不回填已存明文，留空不改动、粘贴新值覆盖。
    @State private var cookieText = ""
    @State private var clearCookie = false
    @State private var hasStoredCookie = false
    @State private var feedback = ""
    @State private var failed = false
    let onSave: (QuotaMonitorConfig) throws -> String

    init(monitor: QuotaMonitor,
         config: QuotaMonitorConfig,
         onSave: @escaping (QuotaMonitorConfig) throws -> String) {
        self.monitor = monitor
        _draft = State(initialValue: config)
        _savedDraft = State(initialValue: config)
        _hasStoredCookie = State(initialValue: monitor.hasStoredCookie)
        self.onSave = onSave
    }

    private var cookieDirty: Bool {
        clearCookie || !cookieText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isDirty: Bool { savedDraft != draft || cookieDirty }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("上次更新") {
                        Text(relativeUpdateText(monitor.lastUpdatedAt))
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text("AI 额度")
                        Spacer()
                        Button {
                            monitor.refreshNow(force: true)
                        } label: {
                            Label(monitor.isRefreshing ? "刷新中…" : "立即刷新",
                                  systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                        .disabled(!draft.enabled || !monitor.config.enabled || monitor.isRefreshing)
                    }
                }

                providerSection(
                    snapshot: monitor.gpt,
                    firmwareSelectedPoolID: monitor.firmwareGPTSummary.selectedPoolID,
                    emptyGuidance: "未检测到 Codex 本地登录态。请在本机终端运行 `codex login` 后点击刷新。")

                providerSection(
                    snapshot: monitor.antigravity,
                    firmwareSelectedPoolID: monitor.firmwareAntigravitySummary.selectedPoolID,
                    emptyGuidance: "未检测到运行中的 Antigravity 本地服务。打开 Antigravity 后将自动读取，离线时保留上次缓存。")

                providerSection(
                    snapshot: monitor.opencodeGo,
                    firmwareSelectedPoolID: monitor.firmwareOpenCodeGoSummary.selectedPoolID,
                    emptyGuidance: "未查到本机 opencode 服务的 Go 额度，且未配置 Cookie。可保持 opencode 客户端处于登录状态（服务运行时自动读取），或在下方粘贴浏览器中 opencode.ai 的登录 Cookie 作为兜底。")

                Section {
                    Toggle("启用 AI 额度监控", isOn: $draft.enabled)
                    Toggle("在 AI Passport 屏幕显示", isOn: $draft.showOnFirmware)
                        .disabled(!draft.enabled)
                    Picker("自动刷新间隔", selection: $draft.refreshIntervalSeconds) {
                        ForEach(availableIntervalPresets, id: \.self) { seconds in
                            Text(intervalLabel(seconds)).tag(seconds)
                        }
                    }
                    .disabled(!draft.enabled)
                    Picker("固件端 Gemini 模型池", selection: $draft.antigravityFirmwarePool) {
                        Text("自动（剩余最低）").tag(QuotaMonitorConfig.lowestPoolID)
                        ForEach(availableAntigravityPools) { pool in
                            Text(pool.displayName).tag(pool.id)
                        }
                    }
                    .disabled(!draft.enabled)
                } header: {
                    Text("监控")
                } footer: {
                    Text("定时在后台查询本机 Codex、Antigravity 与 OpenCode Go 额度；蓝牙连接就绪时于设备屏幕常驻三家进度条，仅在额度变化时推送一次，不影响待机续航。硬件小屏仅展示 1 组 Gemini 进度条，默认取剩余最低池。")
                }

                Section {
                    SecureField("登录 Cookie", text: $cookieText,
                                prompt: Text(hasStoredCookie
                                    ? "已存入钥匙串（留空保持不变，粘贴新值覆盖）"
                                    : "粘贴 Cookie（如 auth=...）或 Copy as cURL"))
                        .font(.system(.body, design: .monospaced))
                        .disabled(!draft.enabled)
                        .onChange(of: cookieText) { _, _ in
                            clearCookie = false
                            feedback = ""
                        }
                    TextField("Workspace ID", text: $draft.opencodeGoWorkspaceId,
                              prompt: Text("自动识别"))
                        .font(.system(.body, design: .monospaced))
                        .disabled(!draft.enabled)
                    if hasStoredCookie || clearCookie || !cookieText.isEmpty
                        || !draft.opencodeGoWorkspaceId.isEmpty {
                        Button("清空 Cookie 与 Workspace ID", role: .destructive) {
                            cookieText = ""
                            clearCookie = true
                            draft.opencodeGoWorkspaceId = ""
                        }
                        .controlSize(.small)
                    }
                } header: {
                    Text("OpenCode Go")
                } footer: {
                    Text("默认经本机 opencode 服务读取 Go 额度（opencode 客户端已登录时无需 Cookie）。服务不可用时回退到浏览器 Cookie：在 opencode.ai 控制台用 DevTools 复制 Cookie 或 Copy as cURL 粘贴至此并保存；Cookie 只存本机钥匙串，不写入配置文件。Workspace ID 可选，仅 Cookie 路径使用，留空自动识别，如 org_01... 或 wrk_01...。")
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 10) {
                if !feedback.isEmpty {
                    Label(feedback, systemImage: failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.callout)
                        .fontWeight(.medium)
                        .foregroundStyle(failed ? Color.orange : Color.green)
                        .lineLimit(1)
                        .help(feedback)
                } else if isDirty {
                    Text("有未保存的更改")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("保存设置") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!isDirty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .onChange(of: draft) { _, _ in feedback = "" }
    }

    private var availableIntervalPresets: [Int] {
        var presets = QuotaMonitorConfig.intervalPresets
        if !presets.contains(draft.refreshIntervalSeconds) {
            presets.append(draft.refreshIntervalSeconds)
            presets.sort()
        }
        return presets
    }

    private func intervalLabel(_ seconds: Int) -> String {
        if seconds % 60 == 0 { return "\(seconds / 60) 分钟" }
        return "\(seconds) 秒"
    }

    private var availableAntigravityPools: [QuotaPool] {
        var list = monitor.antigravity.pools
        if draft.antigravityFirmwarePool != QuotaMonitorConfig.lowestPoolID,
           !list.contains(where: { $0.id == draft.antigravityFirmwarePool }) {
            list.append(QuotaPool(id: draft.antigravityFirmwarePool,
                                  displayName: draft.antigravityFirmwarePool,
                                  fiveHour: nil, sevenDay: nil))
        }
        return list
    }

    private func providerSection(snapshot: ProviderQuotaSnapshot,
                                 firmwareSelectedPoolID: String?,
                                 emptyGuidance: String) -> some View {
        Section {
            if snapshot.status.isUsable && !snapshot.pools.isEmpty {
                ForEach(Array(snapshot.pools.enumerated()), id: \.element.id) { _, pool in
                    poolSection(
                        pool: pool,
                        showHeader: snapshot.provider == .antigravity || snapshot.pools.count > 1,
                        isFirmwareTarget: snapshot.provider == .antigravity
                            && draft.enabled
                            && draft.showOnFirmware
                            && firmwareSelectedPoolID == pool.id
                    )
                }
                if case .cached = snapshot.status, let err = snapshot.lastError, !err.isEmpty {
                    Text("当前展示上次缓存（最新探测：\(err)）")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if case .disabled = snapshot.status {
                Text("已关闭额度监控。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text(emptyGuidance)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            HStack(spacing: 6) {
                Text(snapshot.provider.detailTitle)
                if let plan = snapshot.planName, !plan.isEmpty {
                    Text(plan)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                statusText(for: snapshot)
            }
        }
    }

    private func poolSection(pool: QuotaPool, showHeader: Bool, isFirmwareTarget: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showHeader {
                HStack(spacing: 6) {
                    Text(pool.displayName)
                        .fontWeight(.medium)
                    if isFirmwareTarget {
                        Text("固件显示")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    Spacer()
                }
            }
            windowRow(
                title: "5 小时可用额度",
                percent: pool.fiveHour?.remainingPercent,
                resetText: pool.fiveHour?.resetShortText() ?? "",
                color: QuotaSeverity.forRemaining(pool.fiveHour?.remainingPercent).color
            )
            windowRow(
                title: "7 天可用额度",
                percent: pool.sevenDay?.remainingPercent,
                resetText: {
                    guard let win = pool.sevenDay else { return "" }
                    let dateStr = win.resetDateCompactText()
                    let relStr = win.resetShortText()
                    if !dateStr.isEmpty && !relStr.isEmpty { return "\(dateStr)（\(relStr)）" }
                    return dateStr.isEmpty ? relStr : "\(dateStr) 重置"
                }(),
                color: QuotaSeverity.forRemaining(pool.sevenDay?.remainingPercent).color
            )
            if let thirtyDay = pool.thirtyDay {
                windowRow(
                    title: "30 天可用额度",
                    percent: thirtyDay.remainingPercent,
                    resetText: {
                        let dateStr = thirtyDay.resetDateCompactText()
                        let relStr = thirtyDay.resetShortText()
                        if !dateStr.isEmpty && !relStr.isEmpty { return "\(dateStr)（\(relStr)）" }
                        return dateStr.isEmpty ? relStr : "\(dateStr) 重置"
                    }(),
                    color: QuotaSeverity.forRemaining(thirtyDay.remainingPercent).color
                )
            }
        }
    }

    private func windowRow(title: String, percent: Int?, resetText: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if !resetText.isEmpty {
                    Text(resetText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(percent.map { "\($0)%" } ?? "--")
                    .font(.system(.callout, design: .monospaced))
                    .fontWeight(.semibold)
                    .foregroundStyle(percent == nil ? .secondary : .primary)
                    .frame(minWidth: 38, alignment: .trailing)
            }
            QuotaProgressBar(percent: percent, color: color, height: 6)
        }
    }

    private func statusText(for snapshot: ProviderQuotaSnapshot) -> some View {
        let (label, color): (String, Color) = switch snapshot.status {
        case .ok:
            (snapshot.sourceDisplayName, .green)
        case .cached:
            ("已缓存 · \(snapshot.sourceDisplayName)", .secondary)
        case .unavailable(let reason):
            (reason, .orange)
        case .disabled:
            ("已关闭", .secondary)
        }
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .font(.caption)
        .fontWeight(.medium)
    }

    private func save() {
        do {
            // 先落普通配置（不含 Cookie），成功后再写钥匙串并触发额度刷新；
            // 钥匙串写入失败时保留输入与未保存标记，用户可直接重试。
            let result = try onSave(draft)
            let trimmed = cookieText.trimmingCharacters(in: .whitespacesAndNewlines)
            if clearCookie {
                try monitor.deleteStoredCookie()
            } else if !trimmed.isEmpty {
                try monitor.saveStoredCookie(trimmed)
            }
            cookieText = ""
            clearCookie = false
            hasStoredCookie = monitor.hasStoredCookie
            feedback = result
            savedDraft = draft
            failed = false
        } catch {
            feedback = error.localizedDescription
            failed = true
        }
    }
}
