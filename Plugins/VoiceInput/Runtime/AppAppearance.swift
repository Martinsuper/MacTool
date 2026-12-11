import AppKit
import SwiftUI

enum AppAppearance: String, Codable, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Observe the application (system) appearance, independently of a window's override.
@MainActor
final class SystemAppearanceObserver: ObservableObject {
    @Published private(set) var colorScheme: ColorScheme
    private var observation: NSKeyValueObservation?

    init() {
        let application = NSApplication.shared
        colorScheme = Self.scheme(for: application.effectiveAppearance)
        observation = application.observe(\.effectiveAppearance, options: [.new]) { [weak self] application, _ in
            let appearance = application.effectiveAppearance
            DispatchQueue.main.async { self?.colorScheme = Self.scheme(for: appearance) }
        }
    }

    private static func scheme(for appearance: NSAppearance) -> ColorScheme {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

@MainActor
private struct VoiceAppearanceModifier: ViewModifier {
    let appearance: AppAppearance
    @StateObject private var system = SystemAppearanceObserver()

    func body(content: Content) -> some View {
        content.preferredColorScheme(appearance.colorScheme ?? system.colorScheme)
    }
}

extension View {
    @MainActor func voiceAppearance(_ appearance: AppAppearance) -> some View {
        modifier(VoiceAppearanceModifier(appearance: appearance))
    }
}
