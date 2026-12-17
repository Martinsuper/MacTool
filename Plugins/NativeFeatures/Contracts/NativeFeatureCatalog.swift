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
        // 全部原生功能设置已进宿主统一页（标量走声明式贡献，列表/动作/服务配置
        // 走 manage），不再声明 .settings 命令：宿主统一页因此不再渲染
        // “打开插件设置页面”，插件内亦无独立设置页入口。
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
    public static let version = "2.0.4"

    /// 宿主管理命令后缀（不进菜单）：宿主统一设置页经此取状态/动作/热键/列表描述并执行变更。
    public static let manageActionID = "manage"

    /// 剪贴板标量设置路由（宿主声明式表单与插件内同步层共用同一路由），
    /// 字段短名与插件 UserDefaults 键的映射在运行时 ClipboardController。
    public static let clipboardSettingsRouteRaw = "com.mactool.feature.clipboard.general"
    /// 截图标量设置路由（服务商选择/凭据仍只在插件窗口；捕获快捷键与上传历史经 manage 进宿主）。
    public static let screenshotSettingsRouteRaw = "com.mactool.feature.screenshot.general"
    /// 启动器标量设置路由（应用列表与逐应用快捷键经 manage 进宿主）。
    public static let launcherSettingsRouteRaw = "com.mactool.feature.launcher.general"
    /// 输入增强（滚动）标量设置路由（按键绑定规则经 manage 进宿主）。
    public static let scrollSettingsRouteRaw = "com.mactool.feature.scroll.general"

    /// 按功能分发的声明式设置贡献：仅标量字段进宿主统一页，复杂/敏感项
    /// （服务商凭据保留插件窗口；快捷键录制、规则编辑、列表管理经 manage 进宿主）。
    /// 剪贴板与启动器已去掉无必要的标量开关（暂停记录 / 启用启动快捷键），
    /// 不再声明通用设置贡献；自动粘贴、唤出位置、检查间隔、保留策略、清理、
    /// 白名单与紧凑条数等低频项按默认值运行。
    private static func settingsContribution(for kind: NativeFeatureKind) throws -> JSONValue? {
        switch kind {
        case .clipboard, .launcher:
            return nil
        case .screenshot:
            return try screenshotSettingsContribution()
        case .scroll:
            return try scrollSettingsContribution()
        }
    }

    private static func screenshotSettingsContribution() throws -> JSONValue {
        func prop(_ type: String, title: String, _ defaultValue: JSONValue, description: String? = nil) -> JSONValue {
            var object: [String: JSONValue] = ["type": .string(type), "default": defaultValue, "title": .string(title)]
            if let description { object["description"] = .string(description) }
            return .object(object)
        }
        let properties: [String: JSONValue] = [
            "saveToDesktop": prop("boolean", title: "保存 PNG 到桌面", .bool(false),
                description: "复制截图时同时保存一份 PNG 到桌面。"),
            "copyAsMarkdown": prop("boolean", title: "复制为 Markdown 链接", .bool(false),
                description: "上传成功后复制 Markdown 图片标签而非裸链接。"),
            "searchEngine": .object([
                "type": .string("string"),
                "title": .string("识别结果搜索引擎"),
                "description": .string("在识别结果页用浏览器搜索文字时使用。"),
                "enum": .array([.string("bing"), .string("google"), .string("baidu")]),
                "x-enumTitles": .object([
                    "bing": .string("Bing"), "google": .string("Google"), "baidu": .string("百度")
                ]),
                "x-widget": .string("segmented"),
                "default": .string("bing")
            ]),
            "dictionaryMode": prop("boolean", title: "词典模式", .bool(false),
                description: "翻译结果以词典形式展示。")
        ]
        return .object([
            "route": .string(screenshotSettingsRouteRaw),
            "title": .string("通用设置"),
            "schema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "x-fieldOrder": .array(["saveToDesktop", "copyAsMarkdown", "searchEngine", "dictionaryMode"].map { .string($0) }),
                "properties": .object(properties)
            ])
        ])
    }

    private static func scrollSettingsContribution() throws -> JSONValue {
        func prop(_ type: String, title: String, _ defaultValue: JSONValue, description: String? = nil, minimum: JSONValue? = nil, maximum: JSONValue? = nil, widget: String? = nil, visibleWhenField: String? = nil) -> JSONValue {
            var object: [String: JSONValue] = ["type": .string(type), "default": defaultValue, "title": .string(title)]
            if let description { object["description"] = .string(description) }
            if let minimum { object["minimum"] = minimum }
            if let maximum { object["maximum"] = maximum }
            if let widget { object["x-widget"] = .string(widget) }
            if let visibleWhenField {
                object["x-visibleWhen"] = .object(["field": .string(visibleWhenField), "equals": .bool(true)])
            }
            return .object(object)
        }
        let properties: [String: JSONValue] = [
            "smoothScrolling": prop("boolean", title: "平滑滚动", .bool(true),
                description: "适用于普通鼠标，触控板沿用系统设置。"),
            // 增益仅平滑滚动路径生效（InputController guard smooth），关闭时隐藏。
            "scrollSpeed": prop("number", title: "滚动速度", .number(try JSONNumber(2.7)),
                minimum: .number(try JSONNumber(1.0)), maximum: .number(try JSONNumber(10.0)),
                widget: "slider", visibleWhenField: "smoothScrolling"),
            "reverseScrolling": prop("boolean", title: "反转滚轮方向", .bool(true),
                description: "仅影响鼠标的上下滚动。")
        ]
        return .object([
            "route": .string(scrollSettingsRouteRaw),
            "title": .string("通用设置"),
            "schema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "x-fieldOrder": .array(["smoothScrolling", "scrollSpeed", "reverseScrolling"].map { .string($0) }),
                "properties": .object(properties)
            ])
        ])
    }

    public static func manifest(for kind: NativeFeatureKind) throws -> PluginManifest {
        let pluginID = try kind.pluginID
        let executable = kind.productName + ".app/Contents/MacOS/" + kind.productName
        let schema: JSONValue = .object(["type": .string("object")])
        let settingsContribution = try settingsContribution(for: kind)
        let manageCommand: JSONValue = .object([
            "id": .string(pluginID.rawValue + "." + manageActionID), "title": .string("宿主管理"),
            "inputSchema": schema, "outputSchema": schema, "effect": .string("localMutation")
        ])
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
                ]) } + [manageCommand]),
                "menus": .array(kind.actions.map { action in .object([
                    "location": .string("native-" + kind.rawValue), "command": .string(pluginID.rawValue + "." + action.id)
                ]) }),
                "settings": .array([settingsContribution].compactMap { $0 })
            ])
        ]))
    }
}
