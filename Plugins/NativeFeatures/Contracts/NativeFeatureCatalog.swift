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

    /// 剪贴板标量设置路由（宿主声明式表单与插件内同步层共用同一路由），
    /// 字段短名与插件 UserDefaults 键的映射在运行时 ClipboardSettingsSync。
    public static let clipboardSettingsRouteRaw = "com.mactool.feature.clipboard.general"

    /// 剪贴板声明式设置贡献：仅标量字段（开关/数值/枚举）进宿主统一页；
    /// 快捷键录制、规则、固定、短语、导入导出、清空等操作仍留在插件窗口。
    /// 各字段 default 与插件 boot 注册缺省一致（checkInterval 取运行期
    /// 注册缺省 0.15 而非设置页 @AppStorage 展示缺省 0.5）。
    private static func clipboardSettingsContribution() throws -> JSONValue {
        func prop(
            _ type: String, title: String, _ defaultValue: JSONValue,
            description: String? = nil, minimum: JSONValue? = nil, maximum: JSONValue? = nil
        ) -> JSONValue {
            var object: [String: JSONValue] = [
                "type": .string(type), "default": defaultValue, "title": .string(title)
            ]
            if let description { object["description"] = .string(description) }
            if let minimum { object["minimum"] = minimum }
            if let maximum { object["maximum"] = maximum }
            return .object(object)
        }
        let properties: [String: JSONValue] = [
            "pauseRecording": prop("boolean", title: "暂停记录剪贴板", .bool(false),
                description: "开启后不再记录新的剪贴板内容。"),
            "pasteByDefault": prop("boolean", title: "选择后自动粘贴", .bool(false),
                description: "选择记录后粘贴到前一个应用。"),
            "pasteSequenceInterval": prop("number", title: "依次粘贴间隔（秒）", .number(try JSONNumber(0.6)),
                minimum: .number(try JSONNumber(0.1)), maximum: .number(try JSONNumber(5.0))),
            "checkInterval": prop("number", title: "空闲检查间隔（秒）", .number(try JSONNumber(0.15)),
                description: "复制后会自动短时加速检查，长时间空闲则回到该间隔。",
                minimum: .number(try JSONNumber(0.1)), maximum: .number(try JSONNumber(10.0))),
            "onlyRecordListedApps": prop("boolean", title: "仅记录列表中的应用", .bool(false),
                description: "开启后只记录在插件窗口规则页所列应用的内容。"),
            "historySize": prop("integer", title: "最近记录上限（条）", .number(.int(200)),
                minimum: .number(.int(1)), maximum: .number(.int(5000))),
            "retentionDays": prop("integer", title: "保留天数", .number(.int(30)),
                description: "0 表示按容量保留，不按天数清理。",
                minimum: .number(.int(0)), maximum: .number(.int(365))),
            "clearOnQuit": prop("boolean", title: "退出时清理未固定历史", .bool(false)),
            "clearSystemClipboard": prop("boolean", title: "清理时清空系统剪贴板", .bool(false)),
            "popupPosition": .object([
                "type": .string("string"),
                "title": .string("唤出位置"),
                "enum": .array([.string("cursor"), .string("center")]),
                "x-enumTitles": .object([
                    "cursor": .string("指针附近"),
                    "center": .string("屏幕中央")
                ]),
                "default": .string("cursor")
            ]),
            "compactCount": prop("integer", title: "紧凑面板显示条数", .number(.int(25)),
                minimum: .number(.int(5)), maximum: .number(.int(80)))
        ]
        return .object([
            "route": .string(clipboardSettingsRouteRaw),
            "title": .string("通用设置"),
            "schema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "x-fieldOrder": .array([
                    "pauseRecording", "pasteByDefault", "pasteSequenceInterval", "checkInterval",
                    "onlyRecordListedApps", "historySize", "retentionDays", "clearOnQuit",
                    "clearSystemClipboard", "popupPosition", "compactCount"
                ].map { .string($0) }),
                "properties": .object(properties)
            ])
        ])
    }

    public static func manifest(for kind: NativeFeatureKind) throws -> PluginManifest {
        let pluginID = try kind.pluginID
        let executable = kind.productName + ".app/Contents/MacOS/" + kind.productName
        let schema: JSONValue = .object(["type": .string("object")])
        let settingsContribution: JSONValue?
        if kind == .clipboard { settingsContribution = try clipboardSettingsContribution() } else { settingsContribution = nil }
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
                ]) }),
                "settings": .array([settingsContribution].compactMap { $0 })
            ])
        ]))
    }
}
