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
        // 文本字段的 Cmd+C/X/V/A 快捷键由主菜单 Edit 项路由；无主菜单时
        // 粘贴完全失效（打字与 AX 赋值不受影响，实测配对码粘贴不进去）。
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出密码库", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editMenuItem = NSMenuItem()
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        app.mainMenu = mainMenu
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
