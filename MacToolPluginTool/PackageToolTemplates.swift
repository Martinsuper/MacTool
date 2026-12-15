//
// PackageToolTemplates.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 模板生成（PackageTool 扩展）：swift/declarative 模板文件内容，版本值全部来自 PackageToolVersionLock。

import CoreTypes
import Foundation
import PluginSDK

extension PackageTool {
    // MARK: 模板生成

    private static let swiftTemplateModule = "ExamplePluginModule"
    private static let swiftTemplateEntrySymbol = "mactool_example_entry"
    private static let swiftTemplateID = "com.example.swift-template"
    private static let declarativeTemplateID = "com.example.declarative-template"
    private static let swiftProcessTemplateID = "com.example.swift-process-template"
    private static let swiftProcessTemplateVersion = "0.1.0"
    private static let swiftProcessTemplateExecutable = "ExampleProcessPlugin.app/Contents/MacOS/ExampleProcessPlugin"
    private static let swiftProcessTemplateMenuLocation = "native-example"
    private static let tsTemplateID = "com.example.ts-template"
    private static let tsWebviewTemplateID = "com.example.ts-webview-template"
    private static let tsTemplateVersion = "0.1.0"

    /// 模板 JSON 转文本：编码器产出必为 UTF-8，解码失败返回空串兜底。
    private static func utf8Text(_ data: Data) -> String {
        if let text = String(bytes: data, encoding: .utf8) {
            return text
        }
        return ""
    }

    static func templateFiles(_ template: PackageToolTemplate) throws -> [String: String] {
        switch template {
        case .swift:
            let manifest = try manifestJSONData(swiftTemplateManifest())
            return [
                "manifest.json": utf8Text(manifest),
                "plugin.lock": lockFileText(),
                "README.md": swiftTemplateReadme(),
                "Sources/ExamplePlugin.swift": swiftTemplateSource()
            ]
        case .declarative:
            let manifest = try manifestJSONData(declarativeTemplateManifest())
            let workflow = try manifestJSONData(declarativeWorkflow())
            return [
                "manifest.json": utf8Text(manifest),
                "plugin.lock": lockFileText(),
                "README.md": declarativeTemplateReadme(),
                "workflows/main.json": utf8Text(workflow)
            ]
        case .swiftProcess:
            let manifest = try manifestJSONData(swiftProcessTemplateManifest())
            return [
                "manifest.json": utf8Text(manifest),
                "plugin.lock": lockFileText(),
                "README.md": swiftProcessTemplateReadme(),
                "Sources/Contracts/ExampleCatalog.swift": swiftProcessTemplateCatalogSource(),
                "Sources/Runner/ExampleMain.swift": swiftProcessTemplateRunnerSource(),
                "Sources/Runtime/ExampleInstance.swift": swiftProcessTemplateInstanceSource()
            ]
        case .ts:
            return try tsTemplateFiles(webview: false)
        case .tsWebview:
            return try tsTemplateFiles(webview: true)
        }
    }

    /// 版本锁定文件：值全部来自 PackageToolVersionLock 单一来源常量。
    private static func lockFileText() -> String {
        """
        manifestVersion: \(PackageToolVersionLock.manifestVersion)
        protocolVersion: \(PackageToolVersionLock.protocolVersion.major)
        hostAPI: \(PackageToolVersionLock.hostAPI.description)
        workflowVersion: \(PackageToolVersionLock.workflowVersion)
        """
    }

    private static func swiftTemplateManifest() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(Int64(PackageToolVersionLock.manifestVersion))),
            "id": .string(swiftTemplateID),
            "name": .string("Swift 模板"),
            "version": .string("0.1.0"),
            "hostAPI": .string(PackageToolVersionLock.hostAPI.description),
            "execution": .object([
                "mode": .string(PluginExecutionMode.inProcess.rawValue),
                "module": .string(swiftTemplateModule),
                "entrySymbol": .string(swiftTemplateEntrySymbol)
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:\(swiftTemplateID).run")]),
            "contributions": .object([
                "commands": .array([commandContribution(id: "\(swiftTemplateID).run", title: "运行示例")])
            ])
        ])
    }

    private static func declarativeTemplateManifest() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(Int64(PackageToolVersionLock.manifestVersion))),
            "id": .string(declarativeTemplateID),
            "name": .string("声明式模板"),
            "version": .string("0.1.0"),
            "hostAPI": .string(PackageToolVersionLock.hostAPI.description),
            "execution": .object([
                "mode": .string(PluginExecutionMode.declarative.rawValue),
                "workflowPath": .string("workflows/main.json")
            ]),
            "contributions": .object([
                "workflows": .array([.object(["path": .string("workflows/main.json")])]),
                "commands": .array([
                    commandContribution(id: "\(declarativeTemplateID).prepare", title: "准备文本"),
                    commandContribution(id: "\(declarativeTemplateID).render", title: "渲染结果")
                ])
            ])
        ])
    }

    private static func swiftProcessTemplateManifest() -> JSONValue {
        let objectSchema: JSONValue = .object(["type": .string("object")])
        func command(_ suffix: String, _ title: String) -> JSONValue {
            .object([
                "id": .string("\(swiftProcessTemplateID).\(suffix)"),
                "title": .string(title),
                "inputSchema": objectSchema,
                "outputSchema": objectSchema,
                "effect": .string("localMutation")
            ])
        }
        return .object([
            "manifestVersion": .number(.int(Int64(PackageToolVersionLock.manifestVersion))),
            "id": .string(swiftProcessTemplateID),
            "name": .string("示例进程插件"),
            "version": .string(swiftProcessTemplateVersion),
            "hostAPI": .string(PackageToolVersionLock.hostAPI.description),
            "execution": .object([
                "mode": .string(PluginExecutionMode.process.rawValue),
                "protocolVersion": .number(.int(Int64(PackageToolVersionLock.protocolVersion.major))),
                "entrypoints": .object([
                    "macos-arm64": .string(swiftProcessTemplateExecutable),
                    "macos-x86_64": .string(swiftProcessTemplateExecutable)
                ])
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:\(swiftProcessTemplateID).status")]),
            "capabilities": .array([]),
            "contributions": .object([
                "commands": .array([
                    command("status", "状态"),
                    command("open", "打开示例")
                ]),
                "menus": .array([.object([
                    "location": .string(swiftProcessTemplateMenuLocation),
                    "command": .string("\(swiftProcessTemplateID).open")
                ])])
            ])
        ])
    }

    private static func commandContribution(id: String, title: String) -> JSONValue {
        let textSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "maxLength": .number(.int(100000))
                ])
            ])
        ])
        return .object([
            "id": .string(id),
            "title": .string(title),
            "inputSchema": textSchema,
            "outputSchema": textSchema
        ])
    }

    private static func declarativeWorkflow() -> JSONValue {
        let textSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "maxLength": .number(.int(100000))
                ])
            ])
        ])
        return .object([
            "workflowVersion": .number(.int(Int64(PackageToolVersionLock.workflowVersion))),
            "id": .string("\(declarativeTemplateID).pipeline"),
            "inputSchema": textSchema,
            "outputSchema": textSchema,
            "nodes": .array([
                .object([
                    "id": .string("fetch"),
                    "type": .string("command"),
                    "command": .string("\(declarativeTemplateID).prepare"),
                    "errorPolicy": .string("continue"),
                    "timeoutMs": .number(.int(10000))
                ]),
                .object([
                    "id": .string("render"),
                    "type": .string("command"),
                    "command": .string("\(declarativeTemplateID).render"),
                    "dependsOn": .array([.string("fetch")]),
                    "params": .object(["source": .string("${node.fetch.output}")])
                ])
            ])
        ])
    }

    private static func swiftTemplateSource() -> String {
        """
        import Foundation

        /// Swift 模板入口桩：模块名与入口符号与 manifest.json 的
        /// execution.module / execution.entrySymbol 保持一致。
        public enum \(swiftTemplateModule) {
            public static let moduleName = "\(swiftTemplateModule)"
            public static let entrySymbol = "\(swiftTemplateEntrySymbol)"
        }

        /// 模板入口符号（最小桩，仅返回模块名）。
        public func \(swiftTemplateEntrySymbol)() -> String {
            \(swiftTemplateModule).moduleName
        }
        """
    }

    private static func swiftTemplateReadme() -> String {
        """
        # Swift 模板

        由 mactool-plugin new 生成的 Swift 模板：manifest.json 声明
        inProcess 模块与入口符号，Sources/ExamplePlugin.swift 为最小
        入口桩，plugin.lock 记录版本锁定值。

        在本目录执行 validate 校验清单，package 打包到输出目录，
        verify 核验打包结果。
        """
    }

    private static func declarativeTemplateReadme() -> String {
        """
        # 声明式模板

        由 mactool-plugin new 生成的声明式模板：manifest.json 以
        workflowPath 关联 workflows/main.json，plugin.lock 记录版本
        锁定值。

        在本目录执行 validate 校验清单与工作流，package 打包到
        输出目录，verify 核验打包结果。
        """
    }

    private static func swiftProcessTemplateCatalogSource() -> String {
        """
        import Foundation
        import PluginSDK

        /// 示例进程插件清单：独立进程原生插件骨架，由 swift-process 模板生成，
        /// 与 MarkReview 的清单构造同构。改名时只改本文件常量，再重新构建
        /// 并以 --print-manifest 覆盖生成的 manifest.json。
        public enum ExampleCatalog {
            public static let pluginID = "\(swiftProcessTemplateID)"
            public static let version = "\(swiftProcessTemplateVersion)"
            public static let executable = "\(swiftProcessTemplateExecutable)"

            /// 能力声明（id + 用途说明），供宿主审批界面展示。
            /// 模板骨架不申请宿主能力；实现真实功能时按需在此添加（如 files.read）。
            public static let capabilities: [(id: String, purpose: String)] = []

            /// 命令声明（后缀 + 标题）。完整命令 ID 为 pluginID + "." + 后缀。
            public static let commands: [(id: String, title: String)] = [
                ("status", "状态"),
                ("open", "打开示例"),
            ]

            /// 仅以下命令贡献到宿主菜单。
            public static let menuCommandIDs = ["open"]

            /// 清单主体（打包脚本经 --print-manifest 取本清单）。
            public static var manifest: PluginManifest {
                get throws {
                    let objectSchema: JSONValue = .object(["type": .string("object")])
                    func commandObject(_ suffix: String, _ title: String) -> JSONValue {
                        .object([
                            "id": .string(pluginID + "." + suffix),
                            "title": .string(title),
                            "inputSchema": objectSchema,
                            "outputSchema": objectSchema,
                            "effect": .string("localMutation"),
                        ])
                    }
                    return try PluginManifest(json: .object([
                        "manifestVersion": .number(.int(\(Int64(PackageToolVersionLock.manifestVersion)))),
                        "id": .string(pluginID),
                        "name": .string("示例进程插件"),
                        "version": .string(version),
                        "hostAPI": .string("\(PackageToolVersionLock.hostAPI.description)"),
                        "execution": .object([
                            "mode": .string("process"),
                            "protocolVersion": .number(.int(\(PackageToolVersionLock.protocolVersion.major))),
                            "entrypoints": .object([
                                "macos-arm64": .string(executable),
                                "macos-x86_64": .string(executable),
                            ]),
                        ]),
                        "platform": .object([
                            "os": .string("macos"),
                            "minimumVersion": .string("14.0"),
                        ]),
                        "activation": .array([.string("onCommand:\\(pluginID).status")]),
                        "capabilities": .array(capabilities.map {
                            .object(["id": .string($0.id), "purpose": .string($0.purpose)])
                        }),
                        "contributions": .object([
                            "commands": .array(commands.map { commandObject($0.id, $0.title) }),
                            "menus": .array(menuCommandIDs.map {
                                .object([
                                    "location": .string("native-example"),
                                    "command": .string(pluginID + "." + $0),
                                ])
                            }),
                        ]),
                    ]))
                }
            }
        }
        """
    }

    private static func swiftProcessTemplateRunnerSource() -> String {
        """
        import AppKit
        import Darwin
        import ExtensionTransport
        import Foundation
        import PluginSDK

        /// 示例进程插件独立进程入口。模式分流（与 MarkReviewMain 同构）：
        /// 1. `--mcp`：MCP 转发器模式，必须在任何 AppKit 初始化之前分流，
        ///    且不得向 stdout 写杂讯（MCP stdio 通道）；
        /// 2. `--print-manifest`：最先短路，输出清单后退出；
        /// 3. 其余：GUI / 宿主协议模式（窗口由本进程持有，桥接服务随进程启动）。
        @main
        struct ExampleMain {
            @MainActor
            static func main() {
                ExternalPluginMainModes.ignoreSIGPIPE()

                let arguments = CommandLine.arguments

                if arguments.contains("--mcp") {
                    let done = DispatchSemaphore(value: 0)
                    Task.detached {
                        await ExampleMCP.run()
                        done.signal()
                    }
                    done.wait()
                    return
                }

                switch ExternalPluginMainModes.printManifestIfRequested(
                    arguments: arguments,
                    makeManifest: { try ExampleCatalog.manifest }
                ) {
                case .printed:
                    return
                case .failed:
                    Darwin.exit(2)
                case .notRequested:
                    break
                }

                guard let manifest = try? ExampleCatalog.manifest else { Darwin.exit(2) }

                let app = NSApplication.shared
                app.setActivationPolicy(.accessory)
                installMainMenu(app)

                let descriptor = ExternalPluginDescriptor(
                    identity: PluginIdentity(pluginID: manifest.id, pluginVersion: manifest.version),
                    supportedFeatures: ["typedCommands", "nativeWindows"],
                    declaredCommandIDs: manifest.contributions.commands.map(\\.id)
                )
                Task {
                    await ExternalPluginProcessEntry.runStandardIO(descriptor: descriptor, makeInstance: {
                        let plugin = ExampleInstance(manifest: manifest)
                        return ExternalPluginInstance(module: plugin, plugin: plugin)
                    })
                    app.terminate(nil)
                }
                app.run()
            }

            /// 主菜单：应用菜单（退出）+ 编辑菜单。
            /// 无主菜单时 WebView 内文本字段的 Cmd+C/X/V/A 无法路由。
            @MainActor
            private static func installMainMenu(_ app: NSApplication) {
                let mainMenu = NSMenu()
                let appMenuItem = NSMenuItem()
                let appMenu = NSMenu()
                appMenu.addItem(withTitle: "退出示例进程插件", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
                appMenuItem.submenu = appMenu
                mainMenu.addItem(appMenuItem)

                let editMenu = NSMenu(title: "编辑")
                editMenu.addItem(withTitle: "撤销", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
                editMenu.addItem(withTitle: "重做", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
                editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
                editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
                editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
                editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
                mainMenu.addItem(NSMenuItem(title: "编辑", action: nil, keyEquivalent: ""))
                mainMenu.items.last?.submenu = editMenu

                app.mainMenu = mainMenu
            }
        }

        /// `--mcp` 转发器入口：模板提供一个可运行的 echo 工具
        /// （返回其 text 参数），替换下方 handler 即可接入真实工具。
        enum ExampleMCP {
            /// MCP 工具声明（顺序稳定，tools/list 按此输出）。
            static let tools: [ExternalMCPTool] = [
                ExternalMCPTool(
                    name: "echo",
                    description: "回显输入文本（模板示例工具）。",
                    inputSchema: .object([
                        "type": .string("object"),
                        "properties": .object([
                            "text": .object([
                                "type": .string("string"),
                                "description": .string("要回显的文本。"),
                            ]),
                        ]),
                        "required": .array([.string("text")]),
                    ])
                ),
            ]

            /// 运行 MCP 转发器到 stdin EOF（调用方负责阻塞等待）。
            static func run() async {
                ExternalPluginMainModes.ignoreSIGPIPE()
                ExternalPluginMCP.startParentWatchdog {
                    Darwin.exit(0)
                }
                let dispatcher = ExternalMCPDispatcher(
                    serverName: "example-process-plugin",
                    serverVersion: ExampleCatalog.version,
                    tools: tools
                ) { _, arguments in
                    guard case .object(let object) = arguments,
                          case .string(let text)? = object["text"]
                    else {
                        throw ExternalMCPToolError("echo 工具需要字符串参数 text")
                    }
                    return text
                }
                await ExternalPluginMCP.run(dispatcher: dispatcher)
            }
        }
        """
    }

    private static func swiftProcessTemplateInstanceSource() -> String {
        """
        import Foundation
        import PluginSDK

        /// 示例进程插件实例：清单命令的宿主侧入口（模板骨架）。
        /// status 返回运行快照；open 的窗口尚未实现，以结构化错误明确拒绝，
        /// 避免假成功。接入真实窗口时在本文件扩展窗口状态并更新 status 快照。
        @MainActor
        final class ExampleInstance: PluginModule, NativePlugin {
            private let manifest: PluginManifest
            private var active = false

            init(manifest: PluginManifest) {
                self.manifest = manifest
            }

            func register(in registrar: any PluginRegistrar) throws {
                for command in manifest.contributions.commands {
                    let definition = CommandDefinition<JSONValue, JSONValue>(
                        id: command.id,
                        inputSchema: command.inputSchema,
                        outputSchema: command.outputSchema,
                        effect: .localMutation
                    )
                    try registrar.command(definition, handler: ExampleCommand { [weak self] params in
                        guard let self else { throw PluginError.invalidState("插件已停止") }
                        return try await self.handle(commandID: command.id.rawValue, params: params)
                    })
                }
            }

            func activate(context: any PluginContext) async throws {
                guard !active else { return }
                active = true
            }

            func deactivate(reason: DeactivationReason) async {
                active = false
            }

            private func handle(commandID: String, params: JSONValue) async throws -> JSONValue {
                guard active else { throw PluginError.invalidState("插件未激活") }
                let suffix = String(commandID.dropFirst((ExampleCatalog.pluginID + ".").count))
                switch suffix {
                case "status":
                    return .object([
                        "running": .bool(true),
                        "windows": .array([]),
                        "pending": .number(.int(0)),
                    ])
                case "open":
                    throw PluginError.invalidState("窗口尚未实现（模板骨架）：请在 ExampleInstance 中接入真实窗口")
                default:
                    throw PluginError.invalidState("未声明的命令：\\(commandID)")
                }
            }
        }

        /// 类型擦除命令处理器（与 MarkReviewInstance 同构）：执行前先查取消。
        private struct ExampleCommand: CommandHandler {
            let action: @MainActor @Sendable (JSONValue) async throws -> JSONValue

            init(_ action: @escaping @MainActor @Sendable (JSONValue) async throws -> JSONValue) {
                self.action = action
            }

            func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
                try context.checkCancellation()
                return try await action(input)
            }
        }
        """
    }

    private static func swiftProcessTemplateReadme() -> String {
        """
        # Swift Process 模板（进程插件）

        由 mactool-plugin new --template swift-process 生成的独立进程插件
        骨架：manifest.json 声明 process 执行方式；
        Sources/Contracts/ExampleCatalog.swift 集中维护插件 ID、版本与
        可执行入口；Sources/Runner/ExampleMain.swift 是三态入口
        （--mcp / --print-manifest / GUI 宿主协议）；Sources/Runtime/
        ExampleInstance.swift 实现 status 快照，open 窗口尚未实现
        （模板骨架）；plugin.lock 记录版本锁定值。

        ## 在 MacTool 仓库内适配

        1. 在宿主工程中新建 macOS App target（产品名 ExampleProcessPlugin），
           将 Sources/Runner、Sources/Runtime、Sources/Contracts 三个源码组
           加入该 target；target 依赖 ExtensionTransport、PluginSDK、
           CoreTypes、ServiceContracts 四个库 target。
        2. 改常量：ExampleCatalog.pluginID 改为真实插件 ID，
           PRODUCT_BUNDLE_IDENTIFIER 与之保持一致；version、executable
           按需修改（executable 须等于“产品名.app/Contents/MacOS/产品名”）。
        3. Info.plist 设置 LSUIElement=true（accessory 后台进程）与
           NSPrincipalClass=NSApplication，与 MarkReview 等进程插件一致。

        注意：模板目录此时只有源码、没有构建产物，validate 会报告执行入口
        缺失（missingEntrypoint）；将构建出的 .app 放入 staging 目录后即通过。

        ## 构建与打包

        参照 Scripts/build-markreview-plugin.sh 的模式：构建插件 App 与
        MacToolPluginTool，用 --print-manifest 取清单，validate 后 package：

            xcodebuild -scheme ExampleProcessPlugin -configuration Debug -destination 'generic/platform=macOS' build
            ditto "path/to/ExampleProcessPlugin.app" "staging/ExampleProcessPlugin.app"
            staging/ExampleProcessPlugin.app/Contents/MacOS/ExampleProcessPlugin --print-manifest > staging/manifest.json
            mactool-plugin validate staging
            mactool-plugin package staging example.mactool-plugin --arch macos-arm64
            mactool-plugin verify example.mactool-plugin

        ## 扩展真实功能

        - 窗口：在 ExampleInstance 中实现 open（当前明确抛出“窗口尚未实现
          （模板骨架）”结构化错误），并在 status 快照中反映窗口数与待处理项。
        - MCP 工具：替换 ExampleMain.swift 中 ExampleMCP 的 echo handler
          与工具声明。
        - 命令/菜单/能力：修改 ExampleCatalog 的 commands、menuCommandIDs、
          capabilities 后重新构建，并以 --print-manifest 覆盖 manifest.json。

        在 staging 目录执行 validate 校验清单与入口，package 打包到输出
        目录，verify 核验打包结果。
        """
    }

    // MARK: TypeScript 模板（extensionHost）

    /// `@mactool/sdk` 版本范围：由 PackageToolVersionLock 协议主版本派生。
    private static var tsSDKVersionRange: String {
        "^\(PackageToolVersionLock.protocolVersion.major).0.0"
    }

    private static func tsTemplateFiles(webview: Bool) throws -> [String: String] {
        let pluginID = webview ? tsWebviewTemplateID : tsTemplateID
        var files: [String: String] = [
            "manifest.json": utf8Text(try manifestJSONData(tsTemplateManifest(pluginID: pluginID, webview: webview))),
            "plugin.lock": lockFileText(),
            "README.md": tsTemplateReadme(webview: webview),
            "package.json": utf8Text(try manifestJSONData(tsPackageJSON(pluginID: pluginID, webview: webview))),
            "tsconfig.json": utf8Text(try manifestJSONData(tsconfigJSONValue(webview: webview))),
            "src/index.ts": tsTemplateSource(pluginID: pluginID, webview: webview)
        ]
        if webview {
            files["vite.config.ts"] = tsWebviewViteConfig()
            files["web/index.html"] = tsWebviewHTML()
            files["web/main.ts"] = tsWebviewMainSource(pluginID: pluginID)
        }
        return files
    }

    private static func tsTemplateManifest(pluginID: String, webview: Bool) -> JSONValue {
        let commandRun = commandContribution(id: "\(pluginID).run", title: "运行示例")
        var commands: [JSONValue] = [commandRun]
        var execution: [String: JSONValue] = [
            "mode": .string(PluginExecutionMode.extensionHost.rawValue),
            "entry": .string("dist/index.mjs")
        ]
        var contributions: [String: JSONValue] = [:]
        let mcpInputSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "maxLength": .number(.int(100000))
                ])
            ])
        ])
        contributions["mcpTools"] = .array([.object([
            "name": .string("example_echo"),
            "description": .string("回显输入文本（模板示例 MCP 工具）。"),
            "command": .string("\(pluginID).run"),
            "inputSchema": mcpInputSchema
        ])])
        if webview {
            execution["webviewRoot"] = .string("dist/web")
            commands.append(commandContribution(id: "\(pluginID).open", title: "打开窗口"))
            contributions["views"] = .array([.object([
                "id": .string("main"),
                "title": .string("主窗口"),
                "command": .string("\(pluginID).open"),
                "kind": .string(ViewKind.webview.rawValue),
                "entry": .string("index.html"),
                "window": .object([
                    "style": .string(ViewWindowStyle.floatingPanel.rawValue),
                    "width": .number(.int(960)),
                    "height": .number(.int(680)),
                    "pinnable": .bool(true)
                ])
            ])])
        }
        contributions["commands"] = .array(commands)
        return .object([
            "manifestVersion": .number(.int(Int64(PackageToolVersionLock.manifestVersion))),
            "id": .string(pluginID),
            "name": .string(webview ? "TypeScript WebView 模板" : "TypeScript 模板"),
            "version": .string(tsTemplateVersion),
            "hostAPI": .string(PackageToolVersionLock.hostAPI.description),
            "execution": .object(execution),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([
                .string(webview ? "onCommand:\(pluginID).open" : "onCommand:\(pluginID).run")
            ]),
            "contributions": .object(contributions)
        ])
    }

    private static func tsPackageJSON(pluginID: String, webview: Bool) -> JSONValue {
        let esbuildCommand = "esbuild src/index.ts --bundle --platform=node --format=esm --outfile=dist/index.mjs"
        let buildCommand = webview ? "\(esbuildCommand) && vite build" : esbuildCommand
        var devDependencies: [String: JSONValue] = [
            "esbuild": .string("^0.24.0"),
            "typescript": .string("^5.5.0")
        ]
        if webview {
            devDependencies["vite"] = .string("^5.4.0")
        }
        return .object([
            "name": .string(webview ? "mactool-ts-webview-template" : "mactool-ts-template"),
            "version": .string(tsTemplateVersion),
            "private": .bool(true),
            "type": .string("module"),
            "description": .string("MacTool \(pluginID) TypeScript 插件模板"),
            "scripts": .object([
                "build": .string(buildCommand),
                "dev": .string("\(esbuildCommand) --watch"),
                "typecheck": .string("tsc --noEmit")
            ]),
            "dependencies": .object([
                "@mactool/sdk": .string(tsSDKVersionRange)
            ]),
            "devDependencies": .object(devDependencies)
        ])
    }

    private static func tsconfigJSONValue(webview: Bool) -> JSONValue {
        var include: [JSONValue] = [.string("src")]
        if webview {
            include.append(.string("web"))
        }
        return .object([
            "compilerOptions": .object([
                "target": .string("ES2022"),
                "module": .string("ESNext"),
                "moduleResolution": .string("bundler"),
                "lib": .array([.string("ES2022")]),
                "strict": .bool(true),
                "esModuleInterop": .bool(true),
                "skipLibCheck": .bool(true),
                "forceConsistentCasingInFileNames": .bool(true),
                "declaration": .bool(false),
                "sourceMap": .bool(true)
            ]),
            "include": .array(include)
        ])
    }

    private static func tsTemplateSource(pluginID: String, webview: Bool) -> String {
        let openCommand = webview
            ? """
                "\(pluginID).open": async (_input, ctx) => {
                  const { windowID } = await ctx.api.ui.openWebView({ viewID: "main" });
                  return { windowID };
                },
            """
            : ""
        return """
        import { definePlugin } from "@mactool/sdk";
        import type { JsonValue } from "@mactool/sdk";

        // TypeScript 插件模板入口（extensionHost 模式）：manifest.json 的
        // execution.entry 指向构建产物 dist/index.mjs；本文件经 esbuild
        // 打包（见 package.json 的 build 脚本）。
        export default definePlugin({
          commands: {
            "\(pluginID).run": async (input: unknown) => {
              // 模板示例：回显输入文本；替换为真实业务逻辑（宿主能力经
              // ctx.api 按 manifest capabilities 声明调用）。
              const text =
                typeof input === "object" && input !== null && "text" in input
                  ? String((input as { text?: unknown }).text ?? "")
                  : "";
              return { text } satisfies Record<string, JsonValue>;
            },
        \(openCommand)
          },
        });
        """
    }

    private static func tsWebviewViteConfig() -> String {
        """
        import { defineConfig } from "vite";

        // WebView 前端构建：web/ 为 Vite 根，产物输出到 dist/web（与
        // manifest execution.webviewRoot 对齐），base "./" 适配 mactool-plugin://。
        export default defineConfig({
          root: "web",
          base: "./",
          build: {
            outDir: "../dist/web",
            emptyOutDir: true,
          },
        });
        """
    }

    private static func tsWebviewHTML() -> String {
        """
        <!doctype html>
        <html lang="zh-CN">
          <head>
            <meta charset="utf-8" />
            <meta name="viewport" content="width=device-width, initial-scale=1" />
            <title>MacTool TypeScript WebView 模板</title>
          </head>
          <body>
            <main id="app">加载中…</main>
            <script type="module" src="./main.ts"></script>
          </body>
        </html>
        """
    }

    private static func tsWebviewMainSource(pluginID: String) -> String {
        """
        // WebView 前端入口：宿主在 DocumentStart 注入 window.mactool，
        // 可调用 invoke(commandID, args) 触发插件命令、on(event, handler)
        // 订阅宿主事件。模板仅演示一次 echo 调用与结果渲染。
        const app = document.querySelector("#app");

        async function renderExample(): Promise<void> {
          if (!app) return;
          const host = (window as { mactool?: { invoke: (id: string, args?: unknown) => Promise<unknown> } }).mactool;
          if (!host) {
            app.textContent = "宿主桥接不可用（请在 MacTool 面板中打开）";
            return;
          }
          const result = await host.invoke("\(pluginID).run", { text: "hello from webview" });
          app.textContent = JSON.stringify(result);
        }

        void renderExample();
        """
    }

    private static func tsTemplateReadme(webview: Bool) -> String {
        let webviewSection = webview
            ? """
            WebView 前端在 web/（index.html + main.ts），由 vite.config.ts
            构建到 dist/web（manifest execution.webviewRoot）；视图贡献
            main 以 webview 形式打开 dist/web 的 index.html。

            """
            : ""
        let templateTitle = webview ? "TypeScript 模板（WebView）" : "TypeScript 模板"
        let templateArgument = webview ? "ts-webview" : "ts"
        let webviewRootNote = webview ? "、webviewRoot dist/web" : ""
        let viteBuildNote = webview ? "，vite 产 dist/web" : ""
        return """
        # \(templateTitle)

        由 mactool-plugin new --template \(templateArgument) 生成的
        TypeScript 插件骨架：manifest.json 声明 extensionHost 执行方式
        （entry dist/index.mjs\(webviewRootNote))，
        package.json 声明 @mactool/sdk 版本与 esbuild 构建脚本
        （版本派生自工具版本锁定），tsconfig.json 为类型检查配置，
        src/index.ts 为插件入口。

        \(webviewSection)## 构建与打包

            npm install
            npm run build   # esbuild 产 dist/index.mjs\(viteBuildNote)
            mactool-plugin validate .
            mactool-plugin package . ../\(templateArgument).mactool-plugin
            mactool-plugin verify ../\(templateArgument).mactool-plugin

        package 对 extensionHost 插件自动标记 noarch。开发迭代可用
        `mactool-plugin dev .` 监听构建产物变更并触发重载会话，也可用
        `mactool-plugin install <包> --data-dir <目录> --dev` 覆盖安装。
        """
    }

    private static func manifestJSONData(_ value: JSONValue) throws -> Data {
        try encodeJSON(value)
    }

    static func encodeJSON(_ value: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            var data = try encoder.encode(value)
            data.append(Data("\n".utf8))
            return data
        } catch {
            throw PackageToolError.ioFailed("序列化 JSON 失败")
        }
    }
}
