//
// SettingsDesignSystem.swift
// MacTool 插件平台 · PluginUI 模块 · SettingsUI
//
// 统一设置页共享设计系统（单一事实源）：宿主统一设置页（HostSettingsPageView
// 等，App 层）与插件内设置窗（NativeFeatureRuntime 的 MTSettings*）共用同一套
// 度量与容器组件（section 卡片/页头/状态点/统计卡/空状态），消除两套窗口的
// 视觉割裂。各侧页面只做结构组织，不再各自发明卡片外观。

import AppKit
import SwiftUI

/// 共享设计度量：页面内边距、分节间距、卡片圆角与内边距的单一来源。
/// 紧凑档：横向比纵向略宽，行高由控件本身决定，页面只收外围留白。
public enum SettingsDesignMetrics {
    /// 详情页四周内边距。
    public static let pagePadding: CGFloat = 16
    /// 分组卡片之间的垂直间距。
    public static let sectionSpacing: CGFloat = 10
    /// 卡片圆角半径。
    public static let cardRadius: CGFloat = 10
    /// 卡片横向内边距。
    public static let cardPaddingHorizontal: CGFloat = 12
    /// 卡片纵向内边距。
    public static let cardPaddingVertical: CGFloat = 8
    /// 卡片内行间距。
    public static let rowSpacing: CGFloat = 6
    /// 页头图标瓦片尺寸。
    public static let headerIconSize: CGFloat = 30
    /// 表单标签列宽：左对齐固定宽，使各行控件左边缘对齐。
    public static let labelColumnWidth: CGFloat = 150

    /// 卡片描边色：深色模式下提高不透明度，避免卡片边界与背景融为一体。
    public static func cardBorderColor(_ scheme: ColorScheme) -> Color {
        Color(nsColor: .separatorColor).opacity(scheme == .dark ? 0.55 : 0.3)
    }
}

/// 分节标题：11pt 半粗、次级色、大写追踪（中文不受大写变换影响，仅拉开字距）。
public struct SettingsDesignSectionLabel: View {
    private let title: String

    public init(_ title: String) { self.title = title }

    public var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.8)
    }
}

/// 统一分组卡片：标题在卡外上方、内容在控制背景卡内、脚注在卡外下方，
/// 与插件侧历史外观（MTSettingsSection）同构，此处为收敛后的单一实现。
/// 危险变体（isDanger）：破坏性操作分区专用——浅红底 + 红色描边，与普通操作卡
/// 拉开距离防误点；是否进入危险区由动作的 destructive 标志通用决定，不按插件区分。
public struct SettingsDesignSectionCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    private let title: String?
    /// 标题右侧的计数徽标（如列表条目数）。
    private let badge: String?
    private let footer: String?
    private let isDanger: Bool
    /// 标题行右侧操作区（状态点/还原/保存等）：与标题同一行，避免卡片底部多出一行。
    private let headerAccessory: AnyView?
    @ViewBuilder private let content: Content

    public init(
        title: String? = nil,
        badge: String? = nil,
        footer: String? = nil,
        isDanger: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.badge = badge
        self.footer = footer
        self.isDanger = isDanger
        self.headerAccessory = nil
        self.content = content()
    }

    /// 带标题行右侧操作区的分节卡：标题与状态/按钮同一行，下方以细线分隔正文。
    public init<Accessory: View>(
        title: String? = nil,
        badge: String? = nil,
        footer: String? = nil,
        isDanger: Bool = false,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.badge = badge
        self.footer = footer
        self.isDanger = isDanger
        self.headerAccessory = AnyView(accessory())
        self.content = content()
    }

    var showsHeaderDivider: Bool { headerAccessory != nil }

    public var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // 标题收进卡片内：卡间只剩 sectionSpacing，省掉卡外标题行带来的额外留白。
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.rowSpacing) {
                if title != nil || headerAccessory != nil {
                    HStack(alignment: .center, spacing: 8) {
                        if let title {
                            titleLabel(title)
                        }
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        Spacer(minLength: 8)
                        if let headerAccessory {
                            headerAccessory
                        }
                    }
                    .padding(.bottom, 2)
                    Divider().opacity(0.5)
                }
                content
            }
            .padding(.horizontal, SettingsDesignMetrics.cardPaddingHorizontal)
            .padding(.vertical, SettingsDesignMetrics.cardPaddingVertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isDanger
                    ? Color(nsColor: .systemRed).opacity(0.05)
                    : Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
                    .strokeBorder(
                        isDanger
                            ? Color(nsColor: .systemRed).opacity(0.35)
                            : SettingsDesignMetrics.cardBorderColor(colorScheme),
                        lineWidth: 0.5
                    )
            }
            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func titleLabel(_ title: String) -> some View {
        SettingsDesignSectionLabel(title)
            .foregroundStyle(isDanger ? Color(nsColor: .systemRed) : Color.secondary)
    }
}

/// 卡片容器修饰：把已有内容块收进与分节卡同一外观（权限卡等既有卡片迁移用）。
public struct SettingsDesignCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public func body(content: Content) -> some View {
        content
            .padding(.horizontal, SettingsDesignMetrics.cardPaddingHorizontal)
            .padding(.vertical, SettingsDesignMetrics.cardPaddingVertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
                    .strokeBorder(SettingsDesignMetrics.cardBorderColor(colorScheme), lineWidth: 0.5)
            }
    }
}

extension View {
    /// 应用共享卡片容器外观（内边距 + 背景 + 描边）。
    public func settingsDesignCard() -> some View {
        modifier(SettingsDesignCardModifier())
    }
}

/// 页面页头：图标瓦片 + 标题/副题 + 右侧操作区。宿主固定页与插件详情共用。
public struct SettingsDesignPageHeader<Actions: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    private let symbol: String
    private let title: String
    private let subtitle: String?
    @ViewBuilder private let actions: Actions

    public init(
        symbol: String,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.symbol = symbol
        self.title = title
        self.subtitle = subtitle
        self.actions = actions()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                // 与侧栏一致用强调色着色（跟随系统强调色设置）；浅色瓦片与主色呼应。
                .foregroundStyle(.tint)
                .frame(width: SettingsDesignMetrics.headerIconSize, height: SettingsDesignMetrics.headerIconSize)
                .background(
                    Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.5)
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            actions
        }
    }
}

/// 状态语义色：由状态文本启发式判定（仅呈现层，不参与任何逻辑判定）。
public enum SettingsDesignStatusTone: Sendable {
    case good, warn, bad, neutral, info

    public var color: Color {
        switch self {
        case .good: Color(nsColor: .systemGreen)
        case .warn: Color(nsColor: .systemOrange)
        case .bad: Color(nsColor: .systemRed)
        case .neutral: Color.secondary
        case .info: Color(nsColor: .systemBlue)
        }
    }

    /// 文本→语义色：先否定类（未授权/失败等）再警告类，避免「未启用」被「已启用」误判。
    public init(text: String) {
        let badWords = ["失败", "不可用", "异常", "错误", "未授权", "未连接", "已损坏", "无权限"]
        let warnWords = ["未启用", "已暂停", "暂停中", "等待", "检测中", "未打开", "尚未", "未配置"]
        let goodWords = ["已授权", "已启用", "运行中", "已打开", "已连接", "正常", "成功", "已就绪"]
        if badWords.contains(where: text.contains) {
            self = .bad
        } else if warnWords.contains(where: text.contains) {
            self = .warn
        } else if goodWords.contains(where: text.contains) {
            self = .good
        } else {
            self = .neutral
        }
    }
}

/// 小状态点（可附文字）：状态卡/页头状态片共用。
public struct SettingsDesignStatusDot: View {
    private let tone: SettingsDesignStatusTone
    private let label: String?

    public init(tone: SettingsDesignStatusTone, label: String? = nil) {
        self.tone = tone
        self.label = label
    }

    public init(text: String) {
        tone = SettingsDesignStatusTone(text: text)
        label = nil
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone.color)
                .frame(width: 7, height: 7)
            if let label {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize()
    }
}

/// 横向统计小卡：管理区状态原文的卡片化呈现（标签 + 状态点 + 值）。
public struct SettingsDesignStatCard: View {
    @Environment(\.colorScheme) private var colorScheme
    private let label: String
    private let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                SettingsDesignStatusDot(text: value)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                // 窄列下长值允许两行回绕并略缩小字号兜底，避免截断（如「本地识别（Apple …）」）。
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsDesignMetrics.cardBorderColor(colorScheme), lineWidth: 0.5)
        }
        .help(value)
    }
}

/// 统一空/错状态：图标 + 标题 + 说明 + 可选主操作。
public struct SettingsDesignEmptyState<Action: View>: View {
    private let symbol: String
    private let title: String
    private let message: String?
    @ViewBuilder private let action: Action

    public init(
        symbol: String,
        title: String,
        message: String? = nil,
        @ViewBuilder action: () -> Action
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.action = action()
    }

    public var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.headline)
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            action
                .padding(.top, 4)
        }
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
    }
}

extension SettingsDesignEmptyState where Action == EmptyView {
    public init(symbol: String, title: String, message: String? = nil) {
        self.symbol = symbol
        self.title = title
        self.message = message
        action = EmptyView()
    }
}

/// 状态胶囊徽标：由语义色调（SettingsDesignStatusTone）决定底色/文字色，
/// 供页头状态片、管理列表状态、权限状态共用同一形态。
public struct SettingsDesignStatusBadge: View {
    private let text: String
    private let tone: SettingsDesignStatusTone

    public init(_ text: String) {
        self.text = text
        self.tone = SettingsDesignStatusTone(text: text)
    }

    public init(_ text: String, tone: SettingsDesignStatusTone) {
        self.text = text
        self.tone = tone
    }

    public var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tone.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(tone.color.opacity(0.13), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

/// 额度类状态卡：供带 fraction/fractions 的状态项使用（剩余比例 + 分层窗口）。
/// 数据全部来自状态项既有可选字段；无分层比例时只显主比例条。比例低于阈值以
/// 橙色提示余量不足，阈值仅呈现层启发式（与 SettingsDesignStatusTone 同口径）。
public struct SettingsDesignQuotaCard: View {
    @Environment(\.colorScheme) private var colorScheme
    private let iconLabel: String?
    private let title: String
    private let value: String
    private let fraction: Double?
    private let fractions: [Double]?
    private let fractionLabels: [String]?
    private let fractionResetTexts: [String]?

    public init(
        iconLabel: String?,
        title: String,
        value: String,
        fraction: Double?,
        fractions: [Double]?,
        fractionLabels: [String]?,
        fractionResetTexts: [String]?
    ) {
        self.iconLabel = iconLabel
        self.title = title
        self.value = value
        self.fraction = fraction
        self.fractions = fractions
        self.fractionLabels = fractionLabels
        self.fractionResetTexts = fractionResetTexts
    }

    /// 低余量阈值（剩余低于 25% 转橙提示）。
    private static let lowRemainderThreshold = 0.25

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let iconLabel, !iconLabel.isEmpty {
                    Text(iconLabel)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .frame(minHeight: 18)
                        .background(
                            Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(SettingsDesignMetrics.cardBorderColor(colorScheme), lineWidth: 0.5)
                        }
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            if let fraction {
                HStack(spacing: 6) {
                    progressBar(fraction)
                    quotaValueText
                }
            } else {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    quotaValueText
                }
            }
            if let fractions {
                ForEach(Array(fractions.enumerated()), id: \.offset) { index, layer in
                    if layer >= 0 {
                        HStack(spacing: 6) {
                            Text(layerLabel(index))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(width: 42, alignment: .leading)
                            progressBar(layer)
                            if let reset = resetText(index), !reset.isEmpty {
                                Text(reset)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .help(value)
    }

    private var quotaValueText: some View {
        Text(value)
            .font(.caption2)
            .foregroundStyle(isLow(fraction) ? Color(nsColor: .systemOrange) : Color.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .layoutPriority(1)
    }

    private func isLow(_ ratio: Double?) -> Bool {
        guard let ratio else { return false }
        return ratio < Self.lowRemainderThreshold
    }

    private func layerLabel(_ index: Int) -> String {
        if let fractionLabels, index < fractionLabels.count, !fractionLabels[index].isEmpty {
            return fractionLabels[index]
        }
        return "第 \(index + 1) 层"
    }

    private func resetText(_ index: Int) -> String? {
        guard let fractionResetTexts, index < fractionResetTexts.count else { return nil }
        return fractionResetTexts[index]
    }

    private func progressBar(_ ratio: Double) -> some View {
        let clamped = min(max(ratio, 0), 1)
        let color: Color = clamped < Self.lowRemainderThreshold
            ? Color(nsColor: .systemOrange)
            : Color(nsColor: .systemGreen)
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(nsColor: .separatorColor).opacity(0.22))
                Capsule().fill(color)
                    .frame(width: proxy.size.width * clamped)
            }
        }
        .frame(height: 4)
    }
}
