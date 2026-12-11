import AppKit
import Darwin
import ExtensionTransport
import NativeFeatureContracts
import PluginSDK

/// Official native features own their windows/listeners in their own app process.
/// The empty host only sees the published command/lifecycle protocol.
@MainActor
public enum NativeFeatureProcess {
    public static func run(feature raw: String) {
        if raw == "test-harness" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let controller = FeatureRuntimeController()
            app.delegate = controller
            app.run()
            return
        }
        guard let kind = NativeFeatureKind(rawValue: raw),
              let manifest = try? NativeFeatureCatalog.manifest(for: kind) else { exit(2) }
        if kind == .clipboard {
            // 剪贴板历史为明文：进程级 umask 0077 使运行期新建的 WAL/SHM 等文件
            // 默认 0600（SQLite 按 umask 建文件，启动后 chmod 只能修存量）。
            _ = Darwin.umask(0o077)
        }
        if CommandLine.arguments.contains("--print-manifest") {
            FileHandle.standardOutput.write(Data(StrictJSON.encode(manifest.jsonRepresentation)))
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = FeatureRuntimeController()
        app.delegate = controller
        let descriptor = ExternalPluginDescriptor(
            identity: PluginIdentity(pluginID: manifest.id, pluginVersion: manifest.version),
            supportedFeatures: ["typedCommands", "nativeWindows"],
            declaredCommandIDs: manifest.contributions.commands.map(\.id))
        Task {
            await ExternalPluginProcessEntry.runStandardIO(descriptor: descriptor, makeInstance: {
                let plugin = try NativeFeatureInstance(kind: kind, controller: controller, manifest: manifest)
                return ExternalPluginInstance(module: plugin, plugin: plugin)
            })
            app.terminate(nil)
        }
        app.run()
    }
}

@MainActor
private final class NativeFeatureInstance: PluginModule, NativePlugin {
    private let kind: NativeFeatureKind
    private let controller: FeatureRuntimeController
    private let manifest: PluginManifest
    private var feature: Feature?
    private var active = false
    private let testMode = ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_TEST_MODE"] == "1"

    init(kind: NativeFeatureKind, controller: FeatureRuntimeController, manifest: PluginManifest) throws {
        self.kind = kind; self.controller = controller; self.manifest = manifest
    }

    func register(in registrar: any PluginRegistrar) throws {
        for command in manifest.contributions.commands {
            let definition = CommandDefinition<JSONValue, JSONValue>(id: command.id,
                inputSchema: command.inputSchema, outputSchema: command.outputSchema, effect: .localMutation)
            try registrar.command(definition, handler: NativeFeatureCommand { [weak self] input in
                guard let self else { throw PluginError.invalidState("插件已停止") }
                return try self.invoke(command.id, input: input)
            })
        }
    }

    func activate(context: any PluginContext) async throws {
        try Task.checkCancellation()
        if !testMode {
            try await NativeFeatureStorage.migrateLegacyData(for: kind)
            try Task.checkCancellation()
            let feature = controller.prepare(kind)
            self.feature = feature
            if let clipboard = feature as? ClipboardController {
                await clipboard.attachSettings(context.settings)
            } else if let screenshot = feature as? ScreenshotController {
                await screenshot.attachSettings(context.settings)
            } else if let launcher = feature as? LauncherController {
                await launcher.attachSettings(context.settings)
            } else if let scroll = feature as? ScrollController {
                await scroll.attachSettings(context.settings)
            }
            if kind == .screenshot { EditorImageImportWarmup.warm() }
            feature.start()
        }
        active = true
    }

    func deactivate(reason: DeactivationReason) async {
        guard active else { return }
        active = false
        if reason == .shutdown { feature?.applicationWillTerminate() }
        else { feature?.stop() }
        feature = nil
    }

    private func invoke(_ id: CommandID, input: JSONValue) throws -> JSONValue {
        guard active else { throw PluginError.invalidState("插件未激活") }
        let prefix = try kind.pluginID.rawValue + "."
        let action = String(id.rawValue.dropFirst(prefix.count))
        if action == NativeFeatureCatalog.manageActionID {
            return try manage(input)
        }
        guard kind.actions.contains(where: { $0.id == action }) else { throw PluginError.invalidState("未声明的功能命令") }
        if !testMode, let feature {
            if action == "settings" { feature.openSettings() }
            else if let clipboard = feature as? ClipboardController { clipboard.togglePopup() }
            else if let screenshot = feature as? ScreenshotController {
                if action == "open" { screenshot.beginClassicCapture() }
                else {
                    let selectors = ["editor": "beginCapture", "edit-clipboard": "editClipboardImage", "pick-color": "pickColor",
                                     "pin-images": "pinFinderImages", "upload-files": "uploadFinderFiles", "upload-history": "showUploadHistory"]
                    guard let name = selectors[action], let item = screenshot.imageToolsMenuItem().submenu?.items.first(where: {
                        $0.action.map(NSStringFromSelector) == name
                    }), let selector = item.action else { throw PluginError.invalidState("工具入口不可用") }
                    _ = NSApp.sendAction(selector, to: item.target, from: item)
                }
            } else if let launcher = feature as? LauncherController, let menu = launcher.menuActions().first?.submenu {
                DispatchQueue.main.async {
                    NSApp.activate(ignoringOtherApps: true)
                    menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
                }
            } else { feature.openSettings() }
        }
        return .object(["feature": .string(kind.rawValue), "active": .bool(active), "testMode": .bool(testMode),
                        "processID": .number(.int(Int64(ProcessInfo.processInfo.processIdentifier)))])
    }

    /// 宿主管理（manage）：解析请求后交功能控制器处理；测试模式无功能对象，
    /// 返回仅含特征标识的空描述（与既有测试命令同口径）。
    private func manage(_ input: JSONValue) throws -> JSONValue {
        guard let request = PluginManagementRequest(json: input) else {
            return PluginManagementDescriptor.failure("管理请求缺少 operation")
        }
        guard !testMode, let feature else {
            return PluginManagementDescriptor(status: [
                .init(key: "feature", label: "插件", value: kind.title),
                .init(key: "mode", label: "模式", value: "测试模式"),
            ]).jsonValue
        }
        return feature.manage(request)
    }
}

private struct NativeFeatureCommand: CommandHandler {
    let action: @MainActor @Sendable (JSONValue) throws -> JSONValue
    init(_ action: @escaping @MainActor @Sendable (JSONValue) throws -> JSONValue) { self.action = action }
    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
        try context.checkCancellation()
        return try await action(input)
    }
}
