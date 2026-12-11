import SwiftUI
import AppKit

enum VoiceTheme {
    private static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    // MARK: - Core Palette (macOS Light-first adaptive)
    static let backgroundColor = adaptive(
        light: NSColor(srgbRed: 0.961, green: 0.961, blue: 0.969, alpha: 1), // #F5F5F7
        dark: NSColor(srgbRed: 0.110, green: 0.110, blue: 0.118, alpha: 1)   // #1C1C1E
    )
    static let sidebarColor = adaptive(
        light: NSColor(srgbRed: 0.922, green: 0.929, blue: 0.945, alpha: 1), // #EBEDF1
        dark: NSColor(srgbRed: 0.145, green: 0.145, blue: 0.157, alpha: 1)   // #252528
    )
    static let cardColor = adaptive(
        light: .white,
        dark: NSColor(srgbRed: 0.173, green: 0.173, blue: 0.184, alpha: 1)   // #2C2C2F
    )
    static let textColor = adaptive(
        light: NSColor(srgbRed: 0.114, green: 0.114, blue: 0.122, alpha: 1), // #1D1D1F
        dark: NSColor(srgbRed: 0.961, green: 0.961, blue: 0.969, alpha: 1)   // #F5F5F7
    )
    static let primaryFillColor = adaptive(
        light: NSColor(srgbRed: 0.000, green: 0.400, blue: 0.840, alpha: 1), // #0066D6 (contrast >= 5.4:1)
        dark: NSColor(srgbRed: 0.040, green: 0.430, blue: 0.900, alpha: 1)   // #0A6EE6 (contrast >= 4.8:1)
    )
    static let primaryTextColor = adaptive(light: .white, dark: .white)

    static let statusGreenColor = adaptive(
        light: NSColor(srgbRed: 0.098, green: 0.529, blue: 0.235, alpha: 1), // #19873C
        dark: NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1)   // #30D158
    )
    static let statusAmberColor = adaptive(
        light: NSColor(srgbRed: 0.706, green: 0.325, blue: 0.035, alpha: 1), // #B45309
        dark: NSColor(srgbRed: 1.000, green: 0.624, blue: 0.039, alpha: 1)   // #FF9F0A
    )

    static let background = Color(nsColor: backgroundColor)
    static let sidebar = Color(nsColor: sidebarColor)
    static let card = Color(nsColor: cardColor)
    static let text = Color(nsColor: textColor)
    static let primaryFill = Color(nsColor: primaryFillColor)
    static let primaryText = Color(nsColor: primaryTextColor)
    static let accent = Color(nsColor: primaryFillColor)
    static let mint = Color(nsColor: statusGreenColor)
    static let statusGreen = Color(nsColor: statusGreenColor)
    static let statusAmber = Color(nsColor: statusAmberColor)

    static let raised = Color(nsColor: adaptive(
        light: .white,
        dark: NSColor.white.withAlphaComponent(0.08)
    ))
    static let subtleFill = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.035),
        dark: NSColor.white.withAlphaComponent(0.055)
    ))
    static let separator = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.085),
        dark: NSColor.white.withAlphaComponent(0.10)
    ))
    static let cardBorder = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.075),
        dark: NSColor.white.withAlphaComponent(0.09)
    ))
    static let controlBorder = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.13),
        dark: NSColor.white.withAlphaComponent(0.15)
    ))
    static let secondary = Color(nsColor: adaptive(
        light: NSColor(srgbRed: 0.431, green: 0.431, blue: 0.451, alpha: 1), // #6E6E73
        dark: NSColor(srgbRed: 0.600, green: 0.600, blue: 0.620, alpha: 1)   // #99999E
    ))
    static let selection = Color(nsColor: adaptive(
        light: NSColor(srgbRed: 0.000, green: 0.478, blue: 1.000, alpha: 0.12),
        dark: NSColor(srgbRed: 0.039, green: 0.518, blue: 1.000, alpha: 0.22)
    ))
    static let keyBorder = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.15),
        dark: NSColor.white.withAlphaComponent(0.16)
    ))
    static let keyTop = Color(nsColor: adaptive(
        light: .white,
        dark: NSColor(srgbRed: 0.245, green: 0.245, blue: 0.262, alpha: 1)
    ))
    static let keyBottom = Color(nsColor: adaptive(
        light: NSColor(srgbRed: 0.955, green: 0.958, blue: 0.968, alpha: 1),
        dark: NSColor(srgbRed: 0.188, green: 0.188, blue: 0.204, alpha: 1)
    ))
    static let keyShadow = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.12),
        dark: NSColor.black.withAlphaComponent(0.45)
    ))
    static let cardShadow = Color(nsColor: adaptive(
        light: NSColor.black.withAlphaComponent(0.045),
        dark: .clear
    ))

    static var divider: some View { Rectangle().fill(separator).frame(height: 1) }

    @MainActor static func configure(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.appearance = nil
        window.backgroundColor = backgroundColor
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 760, height: 520)
        window.setContentSize(NSSize(width: 820, height: 560))
    }
}

// MARK: - Buttons & Surfaces

struct VoiceButtonStyle: ButtonStyle {
    var primary = false
    var compact = false
    var destructive = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12.5, weight: primary ? .semibold : .medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, primary ? 14 : (compact ? 9 : 11))
            .frame(height: compact ? 26 : 30)
            .foregroundStyle(foreground)
            .background(background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if !primary {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(VoiceTheme.controlBorder, lineWidth: 1)
                }
            }
            .shadow(color: primary ? VoiceTheme.primaryFill.opacity(0.22) : VoiceTheme.cardShadow,
                    radius: primary ? 2 : 1, x: 0, y: 1)
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.42)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var foreground: Color {
        if primary { return VoiceTheme.primaryText }
        if destructive { return .red }
        return VoiceTheme.text
    }

    private var background: Color {
        primary ? VoiceTheme.primaryFill : VoiceTheme.raised
    }
}

struct SettingsCard<Content: View>: View {
    var padding: CGFloat = 0
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(padding)
        .background(VoiceTheme.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(VoiceTheme.cardBorder, lineWidth: 1)
        }
        .shadow(color: VoiceTheme.cardShadow, radius: 3, x: 0, y: 1)
    }
}

struct SidebarIconBadge: View {
    let systemName: String
    let topColor: Color
    let bottomColor: Color
    var size: CGFloat = 21

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [topColor, bottomColor], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            )
    }

    static func blue(_ symbol: String, size: CGFloat = 21) -> SidebarIconBadge {
        SidebarIconBadge(systemName: symbol, topColor: Color(red: 0.23, green: 0.62, blue: 1.0),
                         bottomColor: Color(red: 0.0, green: 0.48, blue: 1.0), size: size)
    }
    static func amber(_ symbol: String, size: CGFloat = 21) -> SidebarIconBadge {
        SidebarIconBadge(systemName: symbol, topColor: Color(red: 0.99, green: 0.74, blue: 0.16),
                         bottomColor: Color(red: 0.95, green: 0.56, blue: 0.04), size: size)
    }
    static func teal(_ symbol: String, size: CGFloat = 21) -> SidebarIconBadge {
        SidebarIconBadge(systemName: symbol, topColor: Color(red: 0.22, green: 0.83, blue: 0.58),
                         bottomColor: Color(red: 0.06, green: 0.70, blue: 0.46), size: size)
    }
    static func gray(_ symbol: String, size: CGFloat = 21) -> SidebarIconBadge {
        SidebarIconBadge(systemName: symbol, topColor: Color(red: 0.62, green: 0.64, blue: 0.68),
                         bottomColor: Color(red: 0.45, green: 0.47, blue: 0.51), size: size)
    }
    static func red(_ symbol: String, size: CGFloat = 21) -> SidebarIconBadge {
        SidebarIconBadge(systemName: symbol, topColor: Color(red: 1.0, green: 0.38, blue: 0.34),
                         bottomColor: Color(red: 0.90, green: 0.18, blue: 0.18), size: size)
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var showDot = false

    var body: some View {
        HStack(spacing: 5) {
            if showDot {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.13), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Device Status Presentation

struct DevicePresentation {
    enum Kind { case waiting, connected, recording, issue }
    var kind: Kind = .waiting
    var status = "等待设备"
    var detail = "设备开机后自动连接"
    var audioStatus = "正在检查音频通道"
    var inputLevel = "等待语音"

    var color: Color {
        switch kind {
        case .connected: return VoiceTheme.statusGreen
        case .recording: return .red
        case .issue: return .orange
        case .waiting: return VoiceTheme.secondary
        }
    }

    static let connected = DevicePresentation(kind: .connected, status: "设备已连接",
        detail: "蓝牙连接 · 音频通道就绪", audioStatus: "就绪")
}

struct SidebarDeviceCard: View {
    let status: DevicePresentation
    let reconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                ZStack {
                    if status.kind == .connected || status.kind == .recording {
                        Circle().fill(status.color.opacity(0.22)).frame(width: 13, height: 13)
                    }
                    Circle().fill(status.color).frame(width: 7, height: 7)
                }
                Text("AI Passport")
                    .font(.body)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: reconnect) {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("重新连接 AI Passport")
            }
            Text(status.status)
                .font(.callout)
                .fontWeight(.medium)
                .foregroundStyle(status.color)
                .lineLimit(1)
            Text(status.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(status.detail)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
}

// MARK: - Compact Tactile Shortcut Keycaps

struct ShortcutKeycaps: View {
    let shortcut: String
    var compact = false

    private var parts: [String] {
        let normalized = shortcut.lowercased().split(separator: "+").map {
            let value = String($0).trimmingCharacters(in: .whitespaces)
            return KeyCodes.aliases[value] ?? value
        }
        let modifiers = ["left-ctrl", "right-ctrl", "left-option", "right-option", "left-shift",
                         "right-shift", "left-command", "right-command", "fn"]
        return modifiers.filter { normalized.contains($0) } + normalized.filter { !modifiers.contains($0) }
    }

    private func symbol(_ key: String) -> String? {
        switch key {
        case "left-command", "right-command": return "command"
        case "left-shift", "right-shift": return "shift"
        case "left-ctrl", "right-ctrl": return "control"
        case "left-option", "right-option": return "option"
        case "fn": return "globe"
        case "enter": return "return"
        case "backspace": return "delete.left"
        case "escape": return "escape"
        case "tab": return "arrow.right.to.line"
        case "space": return "space"
        default: return nil
        }
    }

    var body: some View {
        let slotCorner: CGFloat = compact ? 6.5 : 8
        HStack(spacing: compact ? 3 : 4) {
            if parts.isEmpty {
                Text("未设置")
                    .font(.system(size: compact ? 11 : 12))
                    .foregroundStyle(VoiceTheme.secondary)
                    .padding(.horizontal, 6)
            } else {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    keycapView(for: part)
                }
            }
        }
        .padding(.horizontal, compact ? 4 : 6)
        .padding(.vertical, compact ? 2.5 : 3.5)
        .background(VoiceTheme.subtleFill, in: RoundedRectangle(cornerRadius: slotCorner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: slotCorner, style: .continuous)
                .strokeBorder(VoiceTheme.separator, lineWidth: 0.75)
        }
        .foregroundStyle(VoiceTheme.text)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("快捷键：\(shortcut)")
    }

    private func keycapView(for part: String) -> some View {
        let corner: CGFloat = compact ? 4.5 : 5.5
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        return Group {
            if let icon = symbol(part) {
                Image(systemName: icon)
            } else {
                Text(part.uppercased())
            }
        }
        .font(.system(size: compact ? 10.5 : 12, weight: .semibold))
        .lineLimit(1)
        .padding(.horizontal, compact ? 4.5 : 6)
        .frame(minWidth: compact ? 20 : 24)
        .frame(height: compact ? 19 : 22)
        .background(Color(nsColor: .controlColor), in: shape)
        .overlay {
            shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        }
    }
}

struct ApplicationIcon: View {
    let bundleID: String
    var size: CGFloat = 20

    var body: some View {
        if !bundleID.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
                .interpolation(.high).frame(width: size, height: size)
        } else {
            Image(systemName: bundleID.isEmpty ? "keyboard" : "app.fill")
                .font(.system(size: size * 0.62, weight: .medium))
                .foregroundStyle(VoiceTheme.secondary)
                .frame(width: size, height: size)
                .background(VoiceTheme.subtleFill, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
        }
    }
}
