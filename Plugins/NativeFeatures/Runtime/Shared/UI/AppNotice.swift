import AppKit
import SwiftUI

/// 非阻塞应用内提示：在屏幕底部浮出一条 HUD，数秒后自动淡出。
///
/// 用于取代会中断主流程的 `NSAlert.runModal()`。HUD 使用 non-activating panel，
/// 只 `orderFrontRegardless()`，不抢焦点、不激活应用，因此不会影响截图/启动器
/// 正在进行的操作，也不会把前台应用从用户手上抢走。
@MainActor
final class AppNoticeCenter {
    static let shared = AppNoticeCenter()

    enum Kind: Equatable {
        case info
        case error
    }

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    /// 当前是否有提示正显示在屏幕上（供诊断与测试使用）。
    var isPresenting: Bool { panel?.isVisible == true }

    func show(_ message: String, kind: Kind = .info, duration: Duration = .seconds(3)) {
        guard !message.isEmpty else { return }
        dismissTask?.cancel()

        let hosting = NSHostingView(rootView: AppNoticeBanner(message: message, kind: kind))
        hosting.layoutSubtreeIfNeeded()
        let fitting = hosting.fittingSize
        let size = NSSize(width: max(240, min(460, fitting.width)), height: max(44, fitting.height))

        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = hosting
        panel.setContentSize(size)
        panel.setFrameOrigin(origin(for: size))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = 1
        }

        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let panel = self?.panel else { return }
                panel.orderOut(nil)
                panel.alphaValue = 1
            }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        return panel
    }

    private func origin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? .zero
        return NSPoint(x: bounds.midX - size.width / 2, y: bounds.minY + 96)
    }
}

private struct AppNoticeBanner: View {
    let message: String
    let kind: AppNoticeCenter.Kind

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: kind == .error ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .imageScale(.small)
                .foregroundStyle(kind == .error ? Color.orange : Color.secondary)
            Text(message)
                .font(.system(size: 12))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 460, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.5)
        }
    }
}
