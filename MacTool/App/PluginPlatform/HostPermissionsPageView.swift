//
// HostPermissionsPageView.swift
// MacTool App · PluginPlatform（应用组装面，不引用业务 Controller）
//
// 宿主统一设置页的「权限与系统」页：集中呈现插件所需的系统权限状态
// （屏幕录制 / 辅助功能 / Finder 自动化）与授权入口，免去用户从插件
// 各自设置窗口里寻找授权页。插件进程由宿主直接 exec，TCC 按宿主
// （responsible process）定性，故宿主进程内的检测结果即插件实际
// 生效值；检测语义与插件侧 PermissionsSettingsView / AppPermissions
// （Plugins/NativeFeatures/Runtime）保持一致，两处修改需同步。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import AppKit
import ApplicationServices
import CoreGraphics
import PluginUI
import SwiftUI

/// Finder 自动化授权状态（与插件侧 FinderAutomationStatus 同口径）。
enum HostFinderAutomationStatus: Equatable, Sendable {
    case checking, notRequested, granted, denied, finderNotRunning, unavailable(Int32)

    init(result: OSStatus) {
        switch result {
        case noErr: self = .granted
        case OSStatus(errAEEventWouldRequireUserConsent): self = .notRequested
        case OSStatus(errAEEventNotPermitted): self = .denied
        case OSStatus(procNotFound): self = .finderNotRunning
        default: self = .unavailable(result)
        }
    }

    var title: String {
        switch self {
        case .checking: "检测中"
        case .notRequested: "尚未授权"
        case .granted: "已授权"
        case .denied: "未授权"
        case .finderNotRunning: "Finder 未运行"
        case .unavailable: "检测失败"
        }
    }
}

/// 保持未响应的系统授权框远离主线程（与插件侧同实现：actor 串行查询）。
actor HostFinderAutomationAuthorization {
    static let shared = HostFinderAutomationAuthorization()

    func status(askUser: Bool = false) -> HostFinderAutomationStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let result = AEDeterminePermissionToAutomateTarget(
            target.aeDesc, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), askUser
        )
        return HostFinderAutomationStatus(result: result)
    }
}

/// 宿主设置页「权限与系统」详情：三项授权卡片 + 重新检测 + 遇到问题时的指引。
/// 检测永不弹窗；请求只发生在用户显式点击授权按钮时（与插件侧同口径）。
struct HostPermissionsPageView: View {
    @State private var accessibility = AXIsProcessTrusted()
    @State private var screenRecording = CGPreflightScreenCaptureAccess()
    @State private var finderAutomation: HostFinderAutomationStatus = .checking
    @State private var isRefreshing = false
    @State private var requestingFinder = false
    @State private var feedback: String?
    @State private var actionError: String?
    @State private var showHelp = false

    /// 已授权项数（屏幕录制/辅助功能/Finder 自动化）。
    private var grantedCount: Int {
        [screenRecording, accessibility, finderAutomation == .granted].filter { $0 }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                SettingsDesignPageHeader(
                    symbol: "lock.shield",
                    title: "权限与系统",
                    subtitle: "按功能授权，返回此窗口后自动更新状态。"
                ) {
                    Button(isRefreshing ? "检测中…" : "重新检测权限") { refresh(showFeedback: true) }
                        .controlSize(.small)
                        .disabled(isRefreshing || requestingFinder)
                        .accessibilityIdentifier("host-permissions-refresh")
                }
                // 汇总行：三项授权进度一目了然（检测中状态计为未授权）。
                HStack(spacing: 6) {
                    SettingsDesignStatusDot(
                        tone: grantedCount == 3 ? .good : .warn,
                        label: "已授权 \(grantedCount)/3 项"
                    )
                }
                .accessibilityIdentifier("host-permissions-summary")
                if !screenRecording {
                    Label("截图需要屏幕录制权限。授权后，请再次使用截图快捷键。", systemImage: "info.circle")
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("截图需要屏幕录制权限。授权后，请再次使用截图快捷键。")
                        .accessibilityIdentifier("host-permissions-context")
                }
                if let actionError {
                    Label(actionError, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("host-permissions-error")
                }
                if let feedback {
                    Text(feedback).font(.system(size: 12)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("host-permissions-feedback")
                }
                permissionCard(
                    title: "屏幕录制",
                    granted: screenRecording,
                    status: screenRecording ? "已授权" : "未授权",
                    explanation: "用于截取屏幕画面。未授权时仍可编辑已有图片。",
                    action: { requestScreenRecording() },
                    manage: { openSettingsPane("Privacy_ScreenCapture") }
                )
                permissionCard(
                    title: "辅助功能",
                    granted: accessibility,
                    status: accessibility ? "已授权" : "未授权",
                    explanation: "用于自动粘贴、平滑滚动与按键绑定。未授权时仍可记录剪贴板历史、启动应用。",
                    action: { requestAccessibility() },
                    manage: { openSettingsPane("Privacy_Accessibility") }
                )
                finderCard
                DisclosureGroup("授权遇到问题", isExpanded: $showHelp) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("请确认系统授权列表中的 MacTool 是当前版本。若存在旧副本，可移除旧条目，再添加当前应用。授权后如系统提示重新打开应用，请按提示操作。")
                            .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        Button("在访达中显示当前应用") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.system(size: 12))
                .accessibilityIdentifier("host-permissions-help")
            }
            .padding(SettingsDesignMetrics.pagePadding)
            .frame(maxWidth: 640, alignment: .leading)
        }
        .onAppear { refresh() }
    }

    // MARK: - 卡片

    private func permissionCard(
        title: String, granted: Bool, status: String, explanation: String,
        action: @escaping () -> Void, manage: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Label {
                    Text(status).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: granted ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(granted ? Color(nsColor: .systemGreen) : .secondary)
                }
                .font(.system(size: 12, weight: .medium))
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title)：\(status)")
                if granted {
                    Button("管理…", action: manage)
                        .controlSize(.small)
                        .accessibilityLabel("管理\(title)权限")
                }
            }
            if !granted {
                Text(explanation).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("前往授权…", action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .settingsDesignCard()
        .accessibilityElement(children: .contain)
    }

    private var finderCard: some View {
        let granted = finderAutomation == .granted
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Finder 自动化").font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Label {
                    Text(finderAutomation.title).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: granted ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(granted ? Color(nsColor: .systemGreen) : .secondary)
                }
                .font(.system(size: 12, weight: .medium))
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Finder 自动化：\(finderAutomation.title)")
                if granted {
                    Button("管理…") { openSettingsPane("Privacy_Automation") }
                        .controlSize(.small)
                        .accessibilityLabel("管理Finder 自动化权限")
                }
            }
            if !granted {
                Text("用于钉住 Finder 所选图片、上传所选文件。首次使用可点击“授权 Finder…”。")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    if finderAutomation != .denied {
                        Button(requestingFinder ? "等待系统授权…" : "授权 Finder…") { requestFinderAutomation() }
                            .controlSize(.small)
                            .disabled(requestingFinder || isRefreshing)
                    } else {
                        Button("前往授权…") { openSettingsPane("Privacy_Automation") }
                            .controlSize(.small)
                    }
                    if finderAutomation != .denied {
                        Button("打开自动化设置…") { openSettingsPane("Privacy_Automation") }
                            .controlSize(.small)
                    }
                }
            }
            if finderAutomation == .denied {
                Text("在系统设置 → 隐私与安全性 → 自动化中，开启 MacTool 下的 Finder。")
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            } else if case .unavailable(let code) = finderAutomation {
                Text("检测失败（\(code)）。请确认 Finder 已打开后重试。")
                    .font(.system(size: 12))
            }
        }
        .settingsDesignCard()
        .accessibilityElement(children: .contain)
    }

    // MARK: - 检测与请求（与插件侧 AppPermissions 同口径）

    private func refresh(showFeedback: Bool = false) {
        if showFeedback { actionError = nil }
        accessibility = AXIsProcessTrusted()
        screenRecording = CGPreflightScreenCaptureAccess()
        guard !isRefreshing else { return }
        isRefreshing = true
        if showFeedback { feedback = nil }
        Task {
            let finderStatus = await HostFinderAutomationAuthorization.shared.status()
            if !requestingFinder { finderAutomation = finderStatus }
            isRefreshing = false
            if showFeedback {
                feedback = "检测完成。权限状态已更新。"
            }
        }
    }

    private func requestAccessibility() {
        if !accessibility {
            // 字面量与 kAXTrustedCheckOptionPrompt 等值；后者为全局可变符号，
            // Swift 6 下不可并发安全引用。
            let options = ["AXTrustedCheckOptionPrompt": true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        openSettingsPane("Privacy_Accessibility")
        refresh()
    }

    private func requestScreenRecording() {
        if !screenRecording { _ = CGRequestScreenCaptureAccess() }
        openSettingsPane("Privacy_ScreenCapture")
        refresh()
    }

    private func requestFinderAutomation() {
        guard !requestingFinder else { return }
        requestingFinder = true
        actionError = nil
        Task {
            // AEDeterminePermissionToAutomateTarget requires a running target.
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty {
                do {
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                } catch {
                    actionError = "无法启动 Finder，请先打开 Finder 后重试。"
                    requestingFinder = false
                    return
                }
            }
            finderAutomation = await HostFinderAutomationAuthorization.shared.status(askUser: true)
            requestingFinder = false
            switch finderAutomation {
            case .denied:
                actionError = "Finder 自动化未获授权。请在系统设置 → 隐私与安全性 → 自动化中开启 MacTool 下的 Finder。"
            case .unavailable(let code):
                actionError = "无法检测 Finder 自动化权限（\(code)），请稍后重试。"
            case .finderNotRunning:
                actionError = "Finder 尚未就绪，请稍后重试。"
            default: break
            }
        }
    }

    private func openSettingsPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        if !NSWorkspace.shared.open(url) {
            actionError = "无法打开系统设置，请手动前往系统设置检查权限。"
        }
    }
}
