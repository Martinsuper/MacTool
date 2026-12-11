import Foundation
import PluginSDK

public enum NativeFeatureKind: String, CaseIterable, Sendable {
    case clipboard, screenshot, launcher, scroll

    public var pluginID: PluginID { get throws { try PluginID("com.mactool.feature." + rawValue) } }
    public var productName: String {
        switch self {
        case .clipboard: return "MacToolClipboardPlugin"
        case .screenshot: return "MacToolScreenshotPlugin"
        case .launcher: return "MacToolLauncherPlugin"
        case .scroll: return "MacToolInputPlugin"
        }
    }

    public var title: String {
        switch self {
        case .clipboard: return "剪贴板"
        case .screenshot: return "截图"
        case .launcher: return "启动器"
        case .scroll: return "输入增强"
        }
    }

    public var actions: [(id: String, title: String)] {
        var result = [("open", title == "截图" ? "开始截图…" : "打开" + title)]
        if self == .screenshot {
            result += [("editor", "截图到独立编辑器…"), ("edit-clipboard", "编辑剪贴板图片…"),
                       ("pick-color", "屏幕取色…"), ("pin-images", "钉住 Finder 所选图片…"),
                       ("upload-files", "上传 Finder 所选文件…"), ("upload-history", "上传历史…")]
        }
        result.append(("settings", title + "设置…"))
        return result
    }

    public var capabilities: [String] {
        switch self {
        case .clipboard: return ["clipboard.read", "clipboard.write", "input.post"]
        case .screenshot: return ["screen.capture", "clipboard.read", "clipboard.write", "file.read", "file.write", "network.egress"]
        case .launcher: return ["applications.enumerate", "applications.activate", "input.listen"]
        case .scroll: return ["input.listen", "input.post"]
        }
    }
}

public enum NativeFeatureCatalog {
    public static let version = "2.0.0"
    public static func manifest(for kind: NativeFeatureKind) throws -> PluginManifest {
        let pluginID = try kind.pluginID
        let executable = kind.productName + ".app/Contents/MacOS/" + kind.productName
        let schema: JSONValue = .object(["type": .string("object")])
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)), "id": .string(pluginID.rawValue), "name": .string(kind.title),
            "version": .string(version), "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object(["mode": .string("process"), "protocolVersion": .number(.int(1)),
                "entrypoints": .object(["macos-arm64": .string(executable), "macos-x86_64": .string(executable)])]),
            "platform": .object(["os": .string("macos"), "minimumVersion": .string("14.0")]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array(kind.capabilities.map { .object(["id": .string($0), "purpose": .string("提供" + kind.title + "功能")]) }),
            "contributions": .object([
                "commands": .array(kind.actions.map { action in .object([
                    "id": .string(pluginID.rawValue + "." + action.id), "title": .string(action.title),
                    "inputSchema": schema, "outputSchema": schema, "effect": .string("localMutation")
                ]) }),
                "menus": .array(kind.actions.map { action in .object([
                    "location": .string("native-" + kind.rawValue), "command": .string(pluginID.rawValue + "." + action.id)
                ]) })
            ])
        ]))
    }
}
