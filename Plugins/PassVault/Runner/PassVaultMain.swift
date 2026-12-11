import AppKit
import ExtensionTransport
import Foundation
import PluginSDK

/// PassVault 独立进程入口。--print-manifest 输出清单 JSON；
/// 正常启动走标准 IO 进程协议（如 NativeFeatureProcess.run），
/// 窗口由插件进程自身持有，宿主只见命令/生命周期协议。
@main
struct PassVaultMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--print-manifest") {
            guard let manifest = try? PassVaultCatalog.manifest else { exit(2) }
            FileHandle.standardOutput.write(Data(StrictJSON.encode(manifest.jsonRepresentation)))
            return
        }
        PassVaultProcess.run()
    }
}

@MainActor
enum PassVaultProcess {
    static func run() {
        guard let manifest = try? PassVaultCatalog.manifest else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let descriptor = ExternalPluginDescriptor(
            identity: PluginIdentity(pluginID: manifest.id, pluginVersion: manifest.version),
            supportedFeatures: ["typedCommands", "nativeWindows"],
            declaredCommandIDs: manifest.contributions.commands.map(\.id))
        Task {
            await ExternalPluginProcessEntry.runStandardIO(descriptor: descriptor, makeInstance: {
                let plugin = PassVaultInstance(manifest: manifest)
                return ExternalPluginInstance(module: plugin, plugin: plugin)
            })
            app.terminate(nil)
        }
        app.run()
    }
}
