import Foundation
import PluginSDK

/// MarkReview 插件清单：独立进程原生插件，与 PassVault 同构。
/// 设计见 docs/mark-review-native-plugin-design.md §3.1/§3.4。
public enum MarkReviewCatalog {
    public static let pluginID = "com.mactool.feature.markreview"
    public static let version = "1.0.2"

    /// 人工审阅命令的期限（毫秒）：等待用户阅读/编辑/裁决，按 30 分钟声明；
    /// 宿主侧上限由 MECH-4 核对结论定版（见设计 §4.5）。
    public static let reviewTimeoutMs = 1_800_000

    /// 能力声明（id + 用途说明），供宿主审批界面展示。
    public static let capabilities: [(id: String, purpose: String)] = [
        ("files.read", "读取待审阅 Markdown 文件"),
        ("files.write", "确认通过后将修改写回原文件"),
        ("window.float", "审阅窗口跨 Space 置顶显示")
    ]

    /// 命令声明（后缀 + 标题）。完整命令 ID 为 pluginID + "." + 后缀。
    public static let commands: [(id: String, title: String)] = [
        ("open", "打开审阅"),
        ("review", "审阅并等待结论"),
        ("inbox", "评审列表"),
        ("status", "状态")
    ]

    /// 仅以下命令贡献到宿主菜单。
    public static let menuCommandIDs = ["open", "inbox"]

    /// 文档输入 schema（open/review 共用）：字段均为可选字符串，
    /// content 与 file_path 至少其一的业务校验由命令处理器负责
    /// （与 MCP 侧错误文案对等需要处理器层报错，schema 只约束类型）。
    static let documentInputSchema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "content": .object(["type": .string("string")]),
            "file_path": .object(["type": .string("string")]),
            "title": .object(["type": .string("string")])
        ]),
        "additionalProperties": .bool(false)
    ])

    /// 清单主体（打包脚本经 --print-manifest 取本清单）。
    public static var manifest: PluginManifest {
        get throws {
            let executable = "MacToolMarkReviewPlugin.app/Contents/MacOS/MacToolMarkReviewPlugin"
            let objectSchema: JSONValue = .object(["type": .string("object")])
            func commandObject(_ suffix: String, _ title: String, input: JSONValue, timeoutMs: Int? = nil) -> JSONValue {
                var object: [String: JSONValue] = [
                    "id": .string(pluginID + "." + suffix),
                    "title": .string(title),
                    "inputSchema": input,
                    "outputSchema": objectSchema,
                    "effect": .string("localMutation")
                ]
                if let timeoutMs {
                    object["timeoutMs"] = .number(.int(Int64(timeoutMs)))
                }
                return .object(object)
            }
            return try PluginManifest(json: .object([
                "manifestVersion": .number(.int(1)),
                "id": .string(pluginID),
                "name": .string("Markdown 审阅"),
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
                "activation": .array([.string("onCommand:\(pluginID).open")]),
                "capabilities": .array(capabilities.map {
                    .object(["id": .string($0.id), "purpose": .string($0.purpose)])
                }),
                "contributions": .object([
                    "commands": .array([
                        commandObject("open", "打开审阅", input: documentInputSchema),
                        commandObject("review", "审阅并等待结论", input: documentInputSchema, timeoutMs: reviewTimeoutMs),
                        commandObject("inbox", "评审列表", input: objectSchema),
                        commandObject("status", "状态", input: objectSchema)
                    ]),
                    "menus": .array(menuCommandIDs.map {
                        .object([
                            "location": .string("native-markreview"),
                            "command": .string(pluginID + "." + $0)
                        ])
                    })
                ])
            ]))
        }
    }
}
