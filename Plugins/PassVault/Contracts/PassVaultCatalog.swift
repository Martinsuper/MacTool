import Foundation
import PluginSDK

/// PassVault 插件清单：独立进程原生插件，与 NativeFeatures 四插件同构。
public enum PassVaultCatalog {
    public static let pluginID = "com.mactool.feature.passvault"
    public static let version = "1.0.9"

    /// 能力声明（id + 用途说明），供宿主审批界面展示。
    public static let capabilities: [(id: String, purpose: String)] = [
        ("vault.read", "读取保险库元数据"),
        ("vault.write", "新增/修改条目"),
        ("secret.resolve", "经审批向剪贴板投放口令"),
        ("clipboard.write", "将口令投放到系统剪贴板"),
        ("network.egress", "同步中继")
    ]

    /// 命令声明（action 后缀 + 标题）。完整命令 ID 为 pluginID + "." + 后缀。
    /// 注意：平台命名空间 ID 校验拒绝下划线（Identifiers.swift），故清单中
    /// 命令 ID 一律以连字符书写（如 item-add）；此处保留下划线形式作为
    /// pv-ipc 方法名，分发时经 ipcMethodName(forManifestSuffix:) 还原。
    public static let commands: [(id: String, title: String)] = [
        ("open", "打开密码库"),
        ("status", "状态"),
        ("search", "搜索"),
        ("resolve", "读取口令"),
        ("item_add", "新增条目"),
        ("item_update", "修改条目"),
        ("item_remove", "删除条目"),
        ("item_get", "读取条目"),
        ("item_list", "条目列表"),
        ("item_set_field", "设置字段"),
        ("item_remove_field", "删除字段"),
        ("audit_tail", "审计日志"),
        ("lock", "锁定"),
        ("unlock", "解锁"),
        ("pending_list", "待批准列表"),
        ("approve_headless", "远程批准"),
        ("sync_status", "同步状态"),
        ("sync_now", "立即同步"),
        ("sync_devices", "同步设备"),
        ("sync_enable", "启用同步"),
        ("sync_authorize", "授权设备"),
        ("sync_relay_update", "更新中继"),
        ("sync_device_remove", "撤销设备"),
        ("sync_disable", "停用同步"),
        ("settings", "密码库设置"),
        ("manage", "宿主管理")
    ]

    /// 仅以下命令贡献到宿主菜单。
    public static let menuCommandIDs = ["open", "lock", "unlock", "settings"]

    /// 清单命令后缀：下划线改为连字符，以满足命名空间 ID 格式校验。
    public static func manifestCommandSuffix(_ action: String) -> String {
        action.replacingOccurrences(of: "_", with: "-")
    }

    /// pv-ipc 方法名：把清单后缀的连字符还原为下划线。
    public static func ipcMethodName(forManifestSuffix suffix: String) -> String {
        suffix.replacingOccurrences(of: "-", with: "_")
    }

    /// 输出为 JSON 数组的命令（pv-service 对应 handler 返回 Vec），
    /// 其余命令输出均为对象；schema 只约束顶层类型。
    public static let arrayOutputCommands: Set<String> = ["search", "item_list", "audit_tail"]

    public static var manifest: PluginManifest {
        get throws {
            let executable = "MacToolPassVaultPlugin.app/Contents/MacOS/MacToolPassVaultPlugin"
            let schema: JSONValue = .object(["type": .string("object")])
            let arraySchema: JSONValue = .object(["type": .string("array")])
            return try PluginManifest(json: .object([
                "manifestVersion": .number(.int(1)),
                "id": .string(pluginID),
                "name": .string("密码库"),
                "version": .string(version),
                "hostAPI": .string(">=1.0.0 <2.0.0"),
                "execution": .object([
                    "mode": .string("process"),
                    "protocolVersion": .number(.int(1)),
                    "entrypoints": .object([
                        "macos-arm64": .string(executable),
                        "macos-x86_64": .string(executable)
                    ])
                ]),
                "platform": .object([
                    "os": .string("macos"),
                    "minimumVersion": .string("14.0")
                ]),
                "activation": .array([.string("onStartup")]),
                "capabilities": .array(capabilities.map {
                    .object(["id": .string($0.id), "purpose": .string($0.purpose)])
                }),
                "contributions": .object([
                    "commands": .array(commands.map { command in
                        .object([
                            "id": .string(pluginID + "." + manifestCommandSuffix(command.id)),
                            "title": .string(command.title),
                            "inputSchema": schema,
                            "outputSchema": arrayOutputCommands.contains(command.id) ? arraySchema : schema,
                            "effect": .string("localMutation")
                        ])
                    }),
                    "menus": .array(menuCommandIDs.map {
                        .object([
                            "location": .string("native-passvault"),
                            "command": .string(pluginID + "." + manifestCommandSuffix($0))
                        ])
                    })
                ])
            ]))
        }
    }
}
