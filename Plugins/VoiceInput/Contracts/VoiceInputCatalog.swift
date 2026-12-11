import Foundation
import PluginSDK

/// 插件清单生成：字段口径镜像 MacTool 内置插件的 NativeFeatureCatalog，
/// 仅插件 ID、命令集与能力声明不同。打包脚本经 `--print-manifest` 取本清单。
enum VoiceInputCatalog {
    static let pluginIDString = "com.folo.voiceinput"
    static let version = "1.0.3"
    static let feature = "voiceinput"

    /// 宿主管理命令后缀（不进菜单）：状态/动作/快捷键/应用快捷键列表经此进宿主统一页。
    static let manageActionID = "manage"

    /// 标量设置路由（宿主声明式表单与插件内同步层共用），字段短名与
    /// AppConfig 属性的映射在运行时 AppState.declarativeSettingValue/setDeclarativeSetting。
    static let settingsRouteRaw = "com.folo.voiceinput.general"

    /// 声明式设置贡献：仅外观/输入来源/链接通知三项标量进宿主统一页；
    /// 默认/应用快捷键经 manage 进宿主；密码填充、配额监控、声卡与凭据仍只在插件窗口。
    static func settingsContribution() -> JSONValue {
        .object([
            "route": .string(settingsRouteRaw),
            "title": .string("通用设置"),
            "schema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "x-fieldOrder": .array(["appearance", "inputSource", "notifyLinkChanges"].map { .string($0) }),
                "properties": .object([
                    "appearance": .object([
                        "type": .string("string"),
                        "title": .string("外观"),
                        "enum": .array([.string("system"), .string("light"), .string("dark")]),
                        "x-enumTitles": .object([
                            "system": .string("跟随系统"),
                            "light": .string("浅色"),
                            "dark": .string("深色")
                        ]),
                        "x-widget": .string("segmented"),
                        "default": .string("system")
                    ]),
                    "inputSource": .object([
                        "type": .string("string"),
                        "title": .string("输入来源"),
                        "enum": .array([.string("software"), .string("input_method")]),
                        "x-enumTitles": .object([
                            "software": .string("软件自带听写"),
                            "input_method": .string("外部输入法")
                        ]),
                        "x-widget": .string("segmented"),
                        "default": .string("software")
                    ]),
                    "notifyLinkChanges": .object([
                        "type": .string("boolean"),
                        "title": .string("链接变化通知"),
                        "description": .string("蓝牙连接状态变化时显示通知。"),
                        "default": .bool(true)
                    ])
                ])
            ])
        ])
    }

    /// 宿主命令：action 后缀即命令 ID 的最后一段（与 register 侧分发口径一致）。
    static let actions: [(id: String, title: String)] = [
        ("open", "打开面板"),
        ("settings", "语音输入设置…"),
    ]

    static func manifest() throws -> PluginManifest {
        let pluginID = try PluginID(pluginIDString)
        let executable = "VoiceInputPlugin.app/Contents/MacOS/VoiceInputPlugin"
        let schema: JSONValue = .object(["type": .string("object")])
        let capabilities: [(String, String)] = [
            ("input.post", "向当前窗口注入按键与回车发送"),
            ("bluetooth.access", "连接 passport-voice 蓝牙语音设备并接收语音流"),
            ("audio.output", "写入 BlackHole 2ch 虚拟音频设备供目标应用识别"),
            ("keychain.write", "保存与读取密码填充所需的钥匙串凭据"),
        ]
        let manageCommand: JSONValue = .object([
            "id": .string(pluginID.rawValue + "." + manageActionID),
            "title": .string("宿主管理"),
            "inputSchema": schema, "outputSchema": schema,
            "effect": .string("localMutation"),
        ])
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID.rawValue),
            "name": .string("语音输入"),
            "version": .string(version),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("process"), "protocolVersion": .number(.int(1)),
                "entrypoints": .object(["macos-arm64": .string(executable), "macos-x86_64": .string(executable)]),
            ]),
            "platform": .object(["os": .string("macos"), "minimumVersion": .string("14.0")]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array(capabilities.map { cap in
                .object(["id": .string(cap.0), "purpose": .string(cap.1)])
            }),
            "contributions": .object([
                "commands": .array(actions.map { action in
                    .object([
                        "id": .string(pluginID.rawValue + "." + action.id),
                        "title": .string(action.title),
                        "inputSchema": schema, "outputSchema": schema,
                        "effect": .string("localMutation"),
                    ])
                } + [manageCommand]),
                "menus": .array(actions.map { action in
                    .object([
                        "location": .string("native-voiceinput"),
                        "command": .string(pluginID.rawValue + "." + action.id),
                    ])
                }),
                "settings": .array([settingsContribution()]),
            ]),
        ]))
    }
}
