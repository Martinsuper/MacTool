import Foundation
import PluginSDK

/// 插件清单生成：字段口径镜像 MacTool 内置插件的 NativeFeatureCatalog，
/// 仅插件 ID、命令集与能力声明不同。打包脚本经 `--print-manifest` 取本清单。
enum VoiceInputCatalog {
    static let pluginIDString = "com.folo.voiceinput"
    static let version = "1.0.0"
    static let feature = "voiceinput"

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
                }),
                "menus": .array(actions.map { action in
                    .object([
                        "location": .string("native-voiceinput"),
                        "command": .string(pluginID.rawValue + "." + action.id),
                    ])
                }),
            ]),
        ]))
    }
}
