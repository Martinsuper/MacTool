import SwiftUI

// MARK: - 共享进度条与时间格式化

func relativeUpdateText(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "尚未更新" }
    let delta = Int(max(0, now.timeIntervalSince(date)))
    if delta < 60 { return "刚刚" }
    if delta < 3600 { return "\(delta / 60) 分钟前" }
    if delta < 86400 { return "\(delta / 3600) 小时前" }
    return "\(delta / 86400) 天前"
}

struct QuotaProgressBar: View {
    let percent: Int?
    let color: Color
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            let fraction = CGFloat(max(0, min(100, percent ?? 0))) / 100.0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                if let percent, percent > 0 {
                    Capsule()
                        .fill(color)
                        .frame(width: max(height, geo.size.width * fraction))
                }
            }
        }
        .frame(height: height)
    }
}

// MARK: - 菜单栏弹窗「AI 额度」磁贴（320pt 宽，整行平铺与设置页 windowRow 同结构）

struct MenuBarQuotaCard: View {
    @ObservedObject var monitor: QuotaMonitor
    let onOpenSettings: () -> Void

    var body: some View {
        SettingsCard {
            // 顶栏
            HStack(spacing: 6) {
                Button(action: onOpenSettings) {
                    HStack(spacing: 6) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(VoiceTheme.statusGreen)
                        Text("AI 额度")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VoiceTheme.text)
                            .lineLimit(1)
                        Text(relativeUpdateText(monitor.lastUpdatedAt))
                            .font(.system(size: 10.5))
                            .foregroundStyle(VoiceTheme.secondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button { monitor.refreshNow(force: true) } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VoiceTheme.secondary)
                        .rotationEffect(.degrees(monitor.isRefreshing ? 360 : 0))
                        .animation(monitor.isRefreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default,
                                   value: monitor.isRefreshing)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("立即刷新 AI 额度")

                Button(action: onOpenSettings) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(VoiceTheme.secondary.opacity(0.75))
                        .frame(width: 14, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 7)

            VoiceTheme.divider

            Button(action: onOpenSettings) {
                VStack(spacing: 0) {
                    providerRow(
                        name: "GPT",
                        snapshot: monitor.gpt,
                        summary: monitor.firmwareGPTSummary
                    )
                    VoiceTheme.divider
                        .padding(.horizontal, 12)
                    providerRow(
                        name: "Gemini",
                        snapshot: monitor.antigravity,
                        summary: monitor.firmwareAntigravitySummary
                    )
                    VoiceTheme.divider
                        .padding(.horizontal, 12)
                    providerRow(
                        name: "OpenCode Go",
                        snapshot: monitor.opencodeGo,
                        summary: monitor.firmwareOpenCodeGoSummary
                    )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func providerRow(name: String,
                             snapshot: ProviderQuotaSnapshot,
                             summary: QuotaFirmwareProviderSummary) -> some View {
        let dotColor: Color = switch snapshot.status {
        case .ok: VoiceTheme.statusGreen
        case .cached: VoiceTheme.secondary
        case .unavailable, .disabled: .orange
        }
        // 到期时间已按窗口逐行展示，标题行右侧只留状态，避免误读为整家重置时间。
        let statusHint: String = {
            switch snapshot.status {
            case .ok:
                return "实时"
            case .cached:
                return "已缓存"
            case .unavailable:
                return snapshot.provider.unavailableShortLabel
            case .disabled:
                return "已关闭"
            }
        }()
        let r5: Int? = (snapshot.status.isUsable && summary.rem5 >= 0) ? summary.rem5 : nil
        let r7: Int? = (snapshot.status.isUsable && summary.rem7 >= 0) ? summary.rem7 : nil
        let r30: Int? = (snapshot.status.isUsable && summary.rem30 >= 0) ? summary.rem30 : nil

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 6, height: 6)
                Text(name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VoiceTheme.text)
                    .lineLimit(1)
                if snapshot.provider == .antigravity,
                   snapshot.status.isUsable,
                   let poolName = summary.selectedPoolName {
                    Text(poolName)
                        .font(.system(size: 10))
                        .foregroundStyle(VoiceTheme.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(statusHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(VoiceTheme.secondary)
                    .lineLimit(1)
            }

            VStack(alignment: .leading, spacing: 7) {
                windowRow(
                    title: "5 小时可用额度",
                    percent: r5,
                    resetText: summary.reset5Text,
                    color: QuotaSeverity.forRemaining(r5).color
                )
                windowRow(
                    title: "7 天可用额度",
                    percent: r7,
                    resetText: summary.reset7Text,
                    color: QuotaSeverity.forRemaining(r7).color
                )
                if snapshot.provider == .opencodeGo || r30 != nil {
                    windowRow(
                        title: "30 天可用额度",
                        percent: r30,
                        resetText: summary.reset30Text,
                        color: QuotaSeverity.forRemaining(r30).color
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // 与设置页 windowRow 同结构：标题 + 到期文案 + 百分比一行，进度条在下；字号按下拉框密度缩小。
    private func windowRow(title: String, percent: Int?, resetText: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(VoiceTheme.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !resetText.isEmpty {
                    Text(resetText)
                        .font(.system(size: 9.5))
                        .foregroundStyle(VoiceTheme.secondary)
                        .lineLimit(1)
                }
                Text(percent.map { "\($0)%" } ?? "--")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(percent == nil ? VoiceTheme.secondary : VoiceTheme.text)
                    .frame(minWidth: 34, alignment: .trailing)
            }
            QuotaProgressBar(percent: percent, color: color, height: 4.5)
        }
        .frame(maxWidth: .infinity)
    }
}
