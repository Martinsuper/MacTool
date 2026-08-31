//  AppModel.swift
//  MacTool
//  启动器的应用条目模型。SwiftUI 迁移后不再依赖 MASShortcut:
//  - 应用身份 = bundle URL;顺序与列表由 apps.json 持久化(见 AppsManager)。
//  - 每个应用的启动热键改由 KeyboardShortcuts 管理,通过稳定的 `shortcutName` 关联。

import AppKit
import KeyboardShortcuts
import OSLog

@available(macOS 11.0, *)
extension os.Logger {
    static let app = os.Logger(subsystem: Bundle.main.bundleIdentifier!, category: "app")
    static let shortcut = os.Logger(subsystem: Bundle.main.bundleIdentifier!, category: "shortcut")
}

/// Disambiguates from swift-log's Logger, which is also linked into MacTool.
typealias LauncherLog = os.Logger

final class AppModel: Identifiable {

    let appBundleURL: URL
    let appDisplayName: String

    /// SwiftUI List 的稳定标识(也是 apps.json 的身份键)。
    var id: String { appBundleURL.absoluteString }

    /// 该应用启动热键在 KeyboardShortcuts 中的具名标识。
    /// 用 bundle URL 派生,保证跨启动稳定、且不同应用之间不冲突。
    var shortcutName: KeyboardShortcuts.Name {
        KeyboardShortcuts.Name("launcher.\(appBundleURL.absoluteString)")
    }

    /// 当前已配置的启动热键(读自 KeyboardShortcuts 存储)。
    var shortcut: KeyboardShortcuts.Shortcut? {
        KeyboardShortcuts.getShortcut(for: shortcutName)
    }

    private enum InfoKeys: String {
        case appBundleURL, appDisplayName, shortcut, bookmark
    }

  private var cachedIcon: NSImage?

  @MainActor
  func loadIcon() async -> NSImage? {
    if let cachedIcon { return cachedIcon }
    let bundleURL = appBundleURL
    let result = await Task.detached(priority: .utility) {
      LauncherIconResult(image: Self.loadIcon(from: bundleURL))
    }.value
    cachedIcon = result.image
    return result.image
  }

    private static func loadIcon(from appBundleURL: URL) -> NSImage? {
        guard let bundle = Bundle(url: appBundleURL) else {
            return nil
        }

        var iconImage: NSImage?

        if let iconFileName = (bundle.infoDictionary?["CFBundleIconFile"]) as? String,
           let iconFilePath = bundle.pathForImageResource(iconFileName) {
            iconImage = NSImage(contentsOfFile: iconFilePath)
        } else if let iconName = (bundle.infoDictionary?["CFBundleIconName"]) as? String,
                  let image = bundle.image(forResource: iconName) {
            iconImage = image
        }

        iconImage?.size = NSSize(width: 36, height: 36)

        return iconImage
    }

    init(appBundleURL: URL, appDisplayName: String) {
        self.appBundleURL = appBundleURL
        self.appDisplayName = appDisplayName
    }

    /// 从系统文件选择面板返回的元数据构造。
    convenience init?(item: NSMetadataItem) {
        guard let path = item.value(forAttribute: kMDItemPath as String) as? String,
              let displayName = item.value(forAttribute: kMDItemDisplayName as String) as? String,
              let appBundle = Bundle(path: path) else {
            return nil
        }
        self.init(appBundleURL: appBundle.bundleURL, appDisplayName: displayName)
    }

    /// 从选中的应用 URL 构造(SwiftUI .fileImporter 返回 URL)。
    convenience init?(bundleURL: URL) {
        guard let bundle = Bundle(url: bundleURL) else { return nil }
        let name = FileManager.default.displayName(atPath: bundleURL.path)
        let displayName = (name as NSString).deletingPathExtension
        self.init(appBundleURL: bundle.bundleURL, appDisplayName: displayName)
    }

    /// 从 apps.json 的条目构造。`shortcut` 字段仅在一次性迁移时读取(见 LauncherShortcutMigration)。
    convenience init?(jsonValue: [String: String]) {
        guard let appBundle = jsonValue[InfoKeys.appBundleURL.rawValue],
              let bundleURL = URL(string: appBundle), Bundle(url: bundleURL) != nil,
              let displayName = jsonValue[InfoKeys.appDisplayName.rawValue] else {
            if #available(macOS 11.0, *) {
                LauncherLog.app.error("invalid app: \(jsonValue)")
            }
            return nil
        }
        self.init(appBundleURL: bundleURL, appDisplayName: displayName)
    }

    /// 序列化到 apps.json。快捷键不再写此处(由 KeyboardShortcuts 自行持久化),
    /// 仅保留 URL 与名称;顺序由数组次序表达。
    func encodeToJSONValue() -> [String: String] {
        return [
            InfoKeys.appBundleURL.rawValue: appBundleURL.absoluteString,
            InfoKeys.appDisplayName.rawValue: appDisplayName
        ]
    }
}

private struct LauncherIconResult: @unchecked Sendable {
  let image: NSImage?
}

func == (lhs: AppModel, rhs: AppModel) -> Bool {
    return lhs.appBundleURL.absoluteString == rhs.appBundleURL.absoluteString
}
